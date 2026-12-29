//! The Claude adapter: one long-lived `claude` process per conversation, spoken to in
//! stream-json.

mod headline;
pub mod protocol;

use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use super::agent::{Agent, AgentEvent, AgentFactory, AgentInfo, AgentSink, Model, StartOptions};
use super::events::Permissions;
use super::protocol::{Decision, ErrorCode, Failure};
use super::util::lock;
use super::{environment, process};
use protocol::{Output, Protocol};

const MISSING: &str = "Claude Code is not installed on this computer. Install it there, then try \
                       again.";
const SIGNED_OUT: &str =
    "Claude is not signed in on this computer. Run `claude auth login` there, \
                          then try again.";
const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];
const PROBE_TIMEOUT: Duration = Duration::from_secs(10);
const CONTROL_TIMEOUT: Duration = Duration::from_secs(10);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);
const EXIT_TIMEOUT: Duration = Duration::from_secs(5);
/// How long a probe's answer stands, so that installing or signing in is noticed.
const AVAILABLE_FOR: Duration = Duration::from_secs(5 * 60);
const UNAVAILABLE_FOR: Duration = Duration::from_secs(10);
const LINE_LIMIT: u64 = 16 * 1024 * 1024;

/// Models the last session reported; until one has, the aliases the CLI accepts.
static MODELS: Mutex<Vec<Model>> = Mutex::new(Vec::new());
static PROBE: Mutex<Option<(Instant, AgentInfo)>> = Mutex::new(None);

pub struct ClaudeFactory;

impl AgentFactory for ClaudeFactory {
    fn name(&self) -> &'static str {
        "claude"
    }

    fn info(&self) -> AgentInfo {
        let mut cached = lock(&PROBE);
        if let Some((at, info)) = cached.as_ref() {
            let age = if info.available {
                AVAILABLE_FOR
            } else {
                UNAVAILABLE_FOR
            };
            if at.elapsed() < age {
                return info.clone();
            }
        }
        static ENVIRONMENT: OnceLock<BTreeMap<String, String>> = OnceLock::new();
        let info = probe(ENVIRONMENT.get_or_init(environment::login_shell));
        *cached = Some((Instant::now(), info.clone()));
        info
    }

    fn models(&self) -> Vec<Model> {
        let reported = lock(&MODELS).clone();
        if !reported.is_empty() {
            return reported;
        }
        [
            ("opus", "Opus"),
            ("sonnet", "Sonnet"),
            ("haiku", "Haiku"),
            ("fable", "Fable"),
        ]
        .map(|(id, label)| Model {
            id: id.into(),
            label: label.into(),
        })
        .into()
    }

    fn reasonings(&self) -> Vec<String> {
        EFFORTS.map(String::from).into()
    }

    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        check_login(&options)?;
        let mut claude = Claude {
            session: Arc::new(Mutex::new(options.session_id.clone())),
            options,
            events,
            process: None,
            restart: false,
        };
        claude.launch()?;
        Ok(Box::new(claude))
    }
}

/// The agent's environment. An API key in it would make the CLI bill that key instead of the
/// signed-in account, and the marker of an enclosing Claude session would change how it behaves.
fn child_environment(environment: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut environment = environment.clone();
    for name in ["ANTHROPIC_API_KEY", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"] {
        environment.remove(name);
    }
    // Empty is how a setup script asks for the standard login over an inherited one.
    if environment
        .get("CLAUDE_CONFIG_DIR")
        .is_some_and(String::is_empty)
    {
        environment.remove("CLAUDE_CONFIG_DIR");
    }
    environment
}

fn executable(environment: &BTreeMap<String, String>) -> Option<PathBuf> {
    let home = environment.get("HOME").map(PathBuf::from);
    environment
        .get("PATH")
        .into_iter()
        .flat_map(std::env::split_paths)
        // Where the native installer puts it, which a service's PATH often misses.
        .chain(home.map(|home| home.join(".local/bin")))
        .map(|folder| folder.join("claude"))
        .find(|path| {
            path.metadata()
                .is_ok_and(|data| data.is_file() && data.permissions().mode() & 0o111 != 0)
        })
}

fn probe(environment: &BTreeMap<String, String>) -> AgentInfo {
    let info = |available, version, problem: Option<&str>| AgentInfo {
        agent: "claude".into(),
        available,
        version,
        problem: problem.map(String::from),
    };
    let Some(path) = executable(environment) else {
        return info(false, None, Some(MISSING));
    };
    let environment = child_environment(environment);
    let ask = |arguments: &[&str]| {
        let mut command = Command::new(&path);
        command.args(arguments).env_clear().envs(&environment);
        process::run(&mut command, None, PROBE_TIMEOUT, 64 * 1024)
    };
    let version =
        match ask(&["--version"]) {
            Ok(output) if output.status.success() => String::from_utf8_lossy(&output.stdout)
                .split_whitespace()
                .next()
                .map(str::to_owned),
            _ => return info(
                false,
                None,
                Some("Claude Code on this computer does not start. Run `claude --version` there."),
            ),
        };
    // Sign-in belongs to a conversation's profile, so it is checked when one starts.
    info(true, version, None)
}

/// Only a clear "not signed in" counts: an older CLI without this command may still work.
fn signed_out(path: &Path, environment: &BTreeMap<String, String>) -> bool {
    let mut command = Command::new(path);
    command
        .args(["auth", "status"])
        .env_clear()
        .envs(environment);
    process::run(&mut command, None, PROBE_TIMEOUT, 64 * 1024).is_ok_and(|output| {
        serde_json::from_slice::<Value>(&output.stdout)
            .is_ok_and(|status| status["loggedIn"] == false)
    })
}

/// Refuses to start under a login other than the one the conversation shows, or under none.
fn check_login(options: &StartOptions) -> Result<(), Failure> {
    let unavailable = |message: String| Err(Failure::new(ErrorCode::AgentUnavailable, message));
    let folder = options.environment.get("CLAUDE_CONFIG_DIR");
    if let (Some(profile), None) = (&options.profile, folder) {
        return unavailable(format!(
            "The profile {profile} did not say which Claude login to use. The setup script must \
             set CLAUDE_CONFIG_DIR for it, or set it empty for the standard login."
        ));
    }
    let Some(path) = executable(&options.environment) else {
        return Ok(());
    };
    if !signed_out(&path, &child_environment(&options.environment)) {
        return Ok(());
    }
    match folder.filter(|folder| !folder.is_empty()) {
        Some(folder) => unavailable(format!(
            "The Claude profile in {folder} is not signed in. On this computer, run \
             `CLAUDE_CONFIG_DIR='{folder}' claude auth login`, then try again."
        )),
        None => unavailable(SIGNED_OUT.into()),
    }
}

fn mode(permissions: Permissions) -> &'static str {
    match permissions {
        // The interactive default, by the name the CLI's help lists.
        Permissions::Ask => "manual",
        Permissions::Plan => "plan",
        // Skipping the questions still leaves Claude's own check on each action.
        Permissions::Skip => "auto",
        Permissions::Full => "bypassPermissions",
    }
}

/// The command line for one process.
fn arguments(options: &StartOptions, session: Option<&str>) -> Vec<String> {
    let mut arguments: Vec<String> = [
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--include-partial-messages",
        "--replay-user-messages",
        "--permission-prompt-tool",
        "stdio",
    ]
    .map(String::from)
    .into();
    let mut add = |name: &str, value: &str| {
        arguments.push(name.to_owned());
        arguments.push(value.to_owned());
    };
    // Always said, so a default in the person's settings never loosens what was asked for here.
    add("--permission-mode", mode(options.permissions));
    if let Some(model) = &options.model {
        add("--model", model);
    }
    if let Some(reasoning) = &options.reasoning {
        add("--effort", reasoning);
    }
    if let Some(session) = session {
        add("--resume", session);
    }
    if options.permissions == Permissions::Full {
        arguments.push("--allow-dangerously-skip-permissions".into());
    }
    arguments
}

struct Shared {
    protocol: Mutex<Protocol>,
    /// Control requests waiting for their answer.
    waiting: Mutex<HashMap<String, Sender<Result<Value, String>>>>,
    /// Set once the process has ended or been told to, so it is signalled only while it is ours.
    gone: Mutex<Gone>,
    ended: Condvar,
}

#[derive(Default)]
struct Gone {
    exited: bool,
    stopped: bool,
}

/// Bytes for standard input, and where to say whether they were written.
type Line = (Vec<u8>, Option<Sender<bool>>);

fn bytes(line: &Value) -> Vec<u8> {
    let mut bytes = line.to_string().into_bytes();
    bytes.push(b'\n');
    bytes
}

struct Process {
    shared: Arc<Shared>,
    input: Sender<Line>,
    group: libc::pid_t,
    /// Whether it can be switched to full access without starting again.
    can_bypass: bool,
}

impl Process {
    fn write(&self, lines: &[Value]) -> Result<(), Failure> {
        for line in lines {
            self.input
                .send((bytes(line), None))
                .map_err(|_| Failure::internal("Claude has stopped."))?;
        }
        Ok(())
    }

    /// Writes lines and waits until the process has them, so that nothing is called delivered
    /// while it sits in a queue.
    fn deliver(&self, lines: &[Value]) -> Result<(), Failure> {
        for line in lines {
            let (written, confirmation) = mpsc::channel();
            self.input
                .send((bytes(line), Some(written)))
                .map_err(|_| Failure::internal("Claude has stopped."))?;
            if confirmation.recv_timeout(WRITE_TIMEOUT) != Ok(true) {
                // A process that is not reading must not act on this later.
                self.stop();
                return Err(Failure::internal("Claude did not take the message."));
            }
        }
        Ok(())
    }

    /// Ends the process and its group, and says whether it was seen to exit.
    fn stop(&self) -> bool {
        let mut gone = lock(&self.shared.gone);
        gone.stopped = true;
        if !gone.exited {
            kill_group(self.group);
        }
        let (gone, _) = self
            .shared
            .ended
            .wait_timeout_while(gone, EXIT_TIMEOUT, |gone| !gone.exited)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        gone.exited
    }

    /// Sends a control request and waits for the CLI to accept it.
    fn control(&self, request: Value) -> Result<(), Failure> {
        let (sender, receiver) = mpsc::channel();
        let (id, line) = lock(&self.shared.protocol).control(request);
        lock(&self.shared.waiting).insert(id.clone(), sender);
        self.write(&[line])?;
        let answer = receiver.recv_timeout(CONTROL_TIMEOUT);
        lock(&self.shared.waiting).remove(&id);
        match answer {
            Ok(Ok(_)) => Ok(()),
            Ok(Err(refusal)) => Err(Failure::invalid(format!(
                "Claude did not accept that: {refusal}"
            ))),
            Err(_) => Err(Failure::internal("Claude did not answer in time.")),
        }
    }
}

fn kill_group(group: libc::pid_t) {
    // SAFETY: signalling a process group has no memory effects.
    if unsafe { libc::killpg(group, libc::SIGKILL) } == -1 {
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::ESRCH) {
            eprintln!("Could not stop Claude: {error}");
        }
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        if !self.stop() {
            eprintln!("Claude did not exit when it was stopped.");
        }
    }
}

struct Claude {
    options: StartOptions,
    events: AgentSink,
    session: Arc<Mutex<Option<String>>>,
    process: Option<Process>,
    /// A setting changed that only a new process can take.
    restart: bool,
}

impl Claude {
    fn launch(&mut self) -> Result<(), Failure> {
        let unavailable = |message: String| Failure::new(ErrorCode::AgentUnavailable, message);
        let path =
            executable(&self.options.environment).ok_or_else(|| unavailable(MISSING.into()))?;
        // The old process goes first: two must never write the same session.
        if let Some(old) = self.process.take() {
            if !old.stop() {
                return Err(Failure::internal(
                    "Claude has not stopped yet. Send the message again shortly.",
                ));
            }
        }
        let session = lock(&self.session).clone();
        let mut child = Command::new(path)
            .args(arguments(&self.options, session.as_deref()))
            .current_dir(&self.options.folder)
            .env_clear()
            .envs(child_environment(&self.options.environment))
            .process_group(0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| unavailable(format!("Claude could not start: {error}")))?;
        let group = child.id() as libc::pid_t;
        let (Some(stdin), Some(stdout), Some(stderr)) =
            (child.stdin.take(), child.stdout.take(), child.stderr.take())
        else {
            kill_group(group);
            return Err(Failure::internal("Claude started without its pipes."));
        };
        let shared = Arc::new(Shared {
            protocol: Mutex::default(),
            waiting: Mutex::default(),
            gone: Mutex::default(),
            ended: Condvar::new(),
        });
        let (input, outbox) = mpsc::channel();
        let process = Process {
            shared: Arc::clone(&shared),
            input: input.clone(),
            group,
            can_bypass: self.options.permissions == Permissions::Full,
        };
        watch(
            child,
            (stdin, outbox),
            (stdout, stderr),
            shared,
            input,
            Arc::clone(&self.events),
            Arc::clone(&self.session),
        )
        .map_err(|error| Failure::internal(format!("Claude could not be watched: {error}")))?;
        lock(&process.shared.protocol).launched(mode(self.options.permissions));
        // Asks what this account offers. The answer is read whenever it comes.
        let (_, hello) = lock(&process.shared.protocol).control(json!({"subtype": "initialize"}));
        process.write(&[hello])?;
        self.process = Some(process);
        self.restart = false;
        Ok(())
    }

    fn running(&self) -> Result<&Process, Failure> {
        self.process
            .as_ref()
            .ok_or_else(|| Failure::internal("Claude is not running."))
    }

    fn apply(&self, process: &Process, output: Output) -> Result<(), Failure> {
        for event in output.events {
            (self.events)(event);
        }
        process.write(&output.writes)
    }
}

impl Agent for Claude {
    fn send(&mut self, text: &str) -> Result<(), Failure> {
        if self.restart || self.process.is_none() {
            self.launch()?;
        }
        let process = self.running()?;
        let output = lock(&process.shared.protocol).send(text);
        for event in output.events {
            (self.events)(event);
        }
        process.deliver(&output.writes)
    }

    fn answer(&mut self, prompt_key: &str, decision: &Decision) -> Result<(), Failure> {
        let process = self.running()?;
        let output = lock(&process.shared.protocol).answer(prompt_key, decision)?;
        self.apply(process, output)
    }

    fn interrupt(&mut self) -> Result<(), Failure> {
        let process = self.running()?;
        let output = lock(&process.shared.protocol).interrupt();
        self.apply(process, output)
    }

    fn set_model(&mut self, model: &str) -> Result<(), Failure> {
        self.running()?
            .control(json!({"subtype": "set_model", "model": model}))?;
        self.options.model = Some(model.to_owned());
        Ok(())
    }

    fn set_reasoning(&mut self, reasoning: &str) -> Result<(), Failure> {
        // The CLI accepts an unknown level and ignores it.
        if !EFFORTS.contains(&reasoning) {
            return Err(Failure::invalid(
                "Claude does not have that reasoning level.",
            ));
        }
        self.running()?.control(json!({
            "subtype": "apply_flag_settings",
            "settings": {"effortLevel": reasoning},
        }))?;
        self.options.reasoning = Some(reasoning.to_owned());
        Ok(())
    }

    fn set_permissions(&mut self, permissions: Permissions) -> Result<(), Failure> {
        let process = self.running()?;
        if permissions == Permissions::Full && !process.can_bypass {
            // Only a process started for it may bypass, so the next message starts one.
            self.restart = true;
        } else {
            process
                .control(json!({"subtype": "set_permission_mode", "mode": mode(permissions)}))
                .map_err(|failure| {
                    if permissions == Permissions::Skip {
                        Failure::invalid(format!(
                            "Auto mode is not available for this login. {}",
                            failure.message
                        ))
                    } else {
                        failure
                    }
                })?;
            self.restart = false;
        }
        self.options.permissions = permissions;
        Ok(())
    }
}

/// The threads that feed and read one process, and report its end.
fn watch(
    mut child: Child,
    (mut stdin, outbox): (ChildStdin, mpsc::Receiver<Line>),
    (stdout, stderr): (ChildStdout, ChildStderr),
    shared: Arc<Shared>,
    input: Sender<Line>,
    events: AgentSink,
    session: Arc<Mutex<Option<String>>>,
) -> io::Result<()> {
    let group = child.id() as libc::pid_t;
    thread::Builder::new()
        .name("claude-input".into())
        .spawn(move || {
            while let Ok((bytes, written)) = outbox.recv() {
                let done = stdin.write_all(&bytes).and_then(|()| stdin.flush()).is_ok();
                if let Some(written) = written {
                    // The sender may have stopped waiting.
                    let _ = written.send(done);
                }
                // A closed pipe means the process is ending, which the watcher reports.
                if !done {
                    break;
                }
            }
        })?;
    let reading = Arc::clone(&shared);
    let sink = Arc::clone(&events);
    let reader = thread::Builder::new()
        .name("claude-output".into())
        .spawn(move || read(stdout, &reading, &input, &sink, &session))?;
    let errors = thread::Builder::new()
        .name("claude-errors".into())
        .spawn(move || drain(stderr))?;
    thread::Builder::new()
        .name("claude-watch".into())
        .spawn(move || {
            let status = child.wait();
            lock(&shared.gone).exited = true;
            shared.ended.notify_all();
            // Anything it left behind would hold the pipes open.
            kill_group(group);
            if reader.join().is_err() {
                eprintln!("The reader of Claude's output failed.");
            }
            if errors.join().is_err() {
                eprintln!("The reader of Claude's errors failed.");
            }
            lock(&shared.waiting).clear();
            if lock(&shared.gone).stopped {
                return;
            }
            let status = status.map_or_else(|error| error.to_string(), |status| status.to_string());
            eprintln!("Claude stopped ({status}).");
            events(AgentEvent::Error {
                message: format!("Claude stopped ({status}). Send a message to carry on."),
                code: None,
            });
            events(AgentEvent::Exited);
        })?;
    Ok(())
}

fn read(
    stdout: ChildStdout,
    shared: &Shared,
    input: &Sender<Line>,
    events: &AgentSink,
    session: &Mutex<Option<String>>,
) {
    let mut stdout = BufReader::new(stdout);
    let mut line = Vec::new();
    loop {
        line.clear();
        match stdout
            .by_ref()
            .take(LINE_LIMIT)
            .read_until(b'\n', &mut line)
        {
            Ok(0) => break,
            Ok(_) => {}
            Err(error) => {
                eprintln!("Could not read from Claude: {error}");
                break;
            }
        }
        let output = {
            let mut protocol = lock(&shared.protocol);
            let output = protocol.receive(&String::from_utf8_lossy(&line));
            if output.response.is_some() && !protocol.models().is_empty() {
                *lock(&MODELS) = protocol.models().to_vec();
            }
            output
        };
        // A process that was replaced or stopped has nothing left to say.
        if lock(&shared.gone).stopped {
            continue;
        }
        if let Some((id, result)) = output.response {
            if let Some(waiting) = lock(&shared.waiting).remove(&id) {
                // The waiter may have given up.
                let _ = waiting.send(result);
            }
        }
        for event in output.events {
            if let AgentEvent::Session { session_id } = &event {
                *lock(session) = Some(session_id.clone());
            }
            events(event);
        }
        for reply in output.writes {
            // The writer only stops when the process is ending.
            let _ = input.send((bytes(&reply), None));
        }
    }
}

/// Empties standard error so the process never blocks on it. It can hold message text, tool
/// output and environment values, so none of it is kept or logged.
fn drain(mut stderr: ChildStderr) {
    if let Err(error) = io::copy(&mut stderr, &mut io::sink()) {
        eprintln!("Could not read Claude's errors: {}", error.kind());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_permission_level_launches_in_its_own_mode() {
        for (permissions, mode, bypass) in [
            (Permissions::Ask, "manual", false),
            (Permissions::Plan, "plan", false),
            (Permissions::Skip, "auto", false),
            (Permissions::Full, "bypassPermissions", true),
        ] {
            let options = StartOptions {
                folder: "/".into(),
                environment: BTreeMap::new(),
                model: None,
                reasoning: None,
                permissions,
                profile: None,
                session_id: None,
            };
            let line = arguments(&options, None).join(" ");
            assert!(
                line.contains(&format!("--permission-mode {mode}")),
                "{line}"
            );
            assert_eq!(
                line.contains("--allow-dangerously-skip-permissions"),
                bypass,
                "{line}"
            );
        }
    }

    #[test]
    fn a_signed_out_standard_login_leaves_claude_on_offer() {
        let root = tempfile::tempdir().expect("a temporary folder");
        let path = root.path().join("claude");
        let script = "#!/bin/sh\n[ \"$1\" = auth ] && echo '{\"loggedIn\": false}' || echo 1.0\n";
        std::fs::write(&path, script).expect("a script");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("a mode");
        let folder = root.path().display().to_string();
        let info = probe(&BTreeMap::from([("PATH".into(), folder)]));
        assert!(info.available, "{:?}", info.problem);
    }
}
