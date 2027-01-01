//! The Claude adapter: one long-lived `claude` process per conversation, spoken to in
//! stream-json.

pub mod catalogue;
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

use super::agent::{
    Agent, AgentEvent, AgentFactory, AgentInfo, AgentSink, Catalogue, Input, Model, StartOptions,
    Steer,
};
use super::events::Permissions;
use super::images;
use super::process::{end_group, signal_group, GROUP_TIMEOUT};
use super::protocol::{Decision, ErrorCode, Failure};
use super::util::lock;
use super::{environment, process};
use crate::process_end::group_runs;
use protocol::{Output, Protocol};

const MISSING: &str = "Claude Code is not installed on this computer. Install it there, then try \
                       again.";
const SIGNED_OUT: &str =
    "Claude is not signed in on this computer. Run `claude auth login` there, \
                          then try again.";
const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];
const PROBE_TIMEOUT: Duration = Duration::from_secs(10);
const CONTROL_TIMEOUT: Duration = Duration::from_secs(10);
const CATALOGUE_LIMIT: usize = 4 * 1024 * 1024;
const NO_CATALOGUE: &str = "Claude on this computer did not say which commands it has.";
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

    /// Asks a short-lived process for its list. Nothing is said to the model.
    fn probe_catalogue(&self, environment: &BTreeMap<String, String>, folder: &Path) -> Catalogue {
        let Some(path) = executable(environment) else {
            return Catalogue::unavailable(MISSING);
        };
        let options = StartOptions {
            approve_all: None,
            folder: folder.to_owned(),
            environment: environment.clone(),
            model: None,
            reasoning: None,
            permissions: Permissions::Ask,
            profile: None,
            session_id: None,
        };
        let mut protocol = Protocol::default();
        let (_, hello) = protocol.control(json!({"subtype": "initialize"}));
        let mut command = Command::new(path);
        command
            .args(arguments(&options, None))
            .current_dir(folder)
            .env_clear()
            .envs(child_environment(environment));
        // Its input closes after the one request, so it answers and exits.
        let output = match process::run_and_sweep(
            &mut command,
            Some(bytes(&hello)),
            PROBE_TIMEOUT,
            CATALOGUE_LIMIT,
        ) {
            Ok(output) => output,
            Err(error) => {
                log_error!("Could not ask Claude for its commands: {}", error.kind());
                return Catalogue::unavailable(NO_CATALOGUE);
            }
        };
        for line in String::from_utf8_lossy(&output.stdout).lines() {
            protocol.receive(line);
        }
        if !protocol.models().is_empty() {
            *lock(&MODELS) = protocol.models().to_vec();
        }
        protocol
            .catalogue()
            .cloned()
            .unwrap_or_else(|| Catalogue::unavailable(NO_CATALOGUE))
    }

    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        check_login(&options)?;
        let mut claude = Claude {
            session: Arc::new(Mutex::new(options.session_id.clone())),
            options,
            events,
            process: None,
            restart: false,
            ending: Ending::default(),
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
    /// Something in its group outlived the attempt to end it.
    left_behind: bool,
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
    ending: Ending,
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
    /// Ends the process and its group, and says whether all of it was seen to go. Calling it
    /// again after a failure tries again.
    fn stop(&self) -> bool {
        let group = self.group;
        let mut gone = lock(&self.shared.gone);
        gone.stopped = true;
        // A failure here is judged once the process has been waited for.
        let signalled = if !gone.exited {
            (self.ending.signal)(group)
        } else {
            if gone.left_behind {
                gone.left_behind =
                    end_group(group, || (self.ending.signal)(group), GROUP_TIMEOUT).is_err();
            }
            Ok(())
        };
        let (gone, _) = self
            .shared
            .ended
            .wait_timeout_while(gone, self.ending.exit, |gone| !gone.exited)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        // The kernel can keep one that has ended, and its watcher then waits with it.
        if !gone.exited && !(self.ending.runs)(group) {
            return true;
        }
        if let (false, Err(error)) = (gone.exited, signalled) {
            log_error!("Could not stop Claude: {error}");
        }
        gone.exited && !gone.left_behind
    }

    /// Whether it has been told to end, after which nothing more may be said to it.
    fn stopping(&self) -> bool {
        lock(&self.shared.gone).stopped
    }
}

/// How a process is ended, and how long it is given. Tests stand in for the signal.
#[derive(Clone, Copy)]
struct Ending {
    signal: fn(libc::pid_t) -> io::Result<()>,
    runs: fn(libc::pid_t) -> bool,
    exit: Duration,
    /// How long it has to answer a refresh.
    reply: Duration,
}

impl Default for Ending {
    fn default() -> Self {
        Self {
            signal: signal_group,
            runs: group_runs,
            exit: EXIT_TIMEOUT,
            reply: CONTROL_TIMEOUT,
        }
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        if !self.stop() {
            log_error!("Claude did not exit when it was stopped.");
        }
    }
}

const NEEDS_RESTART: &str = "Claude has to restart for full access, which would stop what it has \
     running in the background. Choose it again when that has finished.";

struct Claude {
    options: StartOptions,
    events: AgentSink,
    session: Arc<Mutex<Option<String>>>,
    process: Option<Process>,
    /// A setting changed that only a new process can take.
    restart: bool,
    ending: Ending,
}

impl Claude {
    fn has_background(&self) -> bool {
        self.process
            .as_ref()
            .is_some_and(|process| lock(&process.shared.protocol).has_background())
    }

    /// What the running process goes by, which a restart still to come leaves behind.
    fn applied(&self) -> Permissions {
        self.process
            .as_ref()
            .and_then(|process| lock(&process.shared.protocol).permissions())
            .unwrap_or(Permissions::Ask)
    }

    fn launch(&mut self) -> Result<(), Failure> {
        let unavailable = |message: String| Failure::new(ErrorCode::AgentUnavailable, message);
        let path =
            executable(&self.options.environment).ok_or_else(|| unavailable(MISSING.into()))?;
        // The old process goes first: two must never write the same session.
        let is_replacing = self.process.is_some();
        self.stop()?;
        if is_replacing {
            // What it had running went with it, and it can no longer say so.
            (self.events)(AgentEvent::Background(Vec::new()));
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
            if let Err(error) = signal_group(group) {
                log_error!("Could not stop Claude: {error}");
            }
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
            ending: self.ending,
            can_bypass: self.options.permissions == Permissions::Full,
        };
        watch(
            child,
            (stdin, outbox),
            (stdout, stderr),
            (shared, self.ending),
            input,
            Arc::clone(&self.events),
            Arc::clone(&self.session),
        )
        .map_err(|error| Failure::internal(format!("Claude could not be watched: {error}")))?;
        {
            let mut protocol = lock(&process.shared.protocol);
            protocol.launched(mode(self.options.permissions));
            protocol.approve_all_while(self.options.approve_all.clone());
        }
        // Asks what this account offers. The answer is read whenever it comes.
        let hello = lock(&process.shared.protocol).initialize(process.ending.reply);
        // Kept before the write, so that a failure leaves it where it can still be stopped.
        self.process.insert(process).write(&[hello])?;
        self.restart = false;
        Ok(())
    }

    fn running(&self) -> Result<&Process, Failure> {
        self.process
            .as_ref()
            .ok_or_else(|| Failure::internal("Claude is not running."))
    }

    /// Reports what a change to the protocol did before anything read after it can be, then
    /// writes what it has to say.
    fn apply(
        &self,
        process: &Process,
        change: impl FnOnce(&mut Protocol) -> Result<Output, Failure>,
    ) -> Result<(), Failure> {
        let mut protocol = lock(&process.shared.protocol);
        let output = change(&mut protocol)?;
        for event in output.events {
            (self.events)(event);
        }
        drop(protocol);
        process.write(&output.writes)
    }
}

impl Agent for Claude {
    fn process(&self) -> Option<libc::pid_t> {
        self.process.as_ref().map(|process| process.group)
    }

    fn catalogue(&self, refresh: bool) -> Catalogue {
        let Some(process) = self.process.as_ref().filter(|process| !process.stopping()) else {
            return Catalogue::unavailable(NO_CATALOGUE);
        };
        let mut protocol = lock(&process.shared.protocol);
        // Not while a list is on its way, which would only ask twice. With none stored and
        // none coming, asking again is the only way out.
        if refresh && !protocol.awaiting_catalogue() {
            let lines = protocol.refresh_catalogue(process.ending.reply);
            if let Err(failure) = process.write(&lines) {
                protocol.abandon_refresh();
                return Catalogue::unavailable(failure.message);
            }
        }
        match protocol.catalogue() {
            Some(catalogue) => catalogue.clone(),
            None if protocol.awaiting_catalogue() => Catalogue::loading(),
            None => Catalogue::unavailable(NO_CATALOGUE),
        }
    }

    fn send(&mut self, input: Input) -> Result<(), Failure> {
        if self.restart && self.has_background() {
            // Started since full access was chosen. Nothing may show it as given when it is not.
            self.restart = false;
            self.options.permissions = self.applied();
            (self.events)(AgentEvent::Error {
                message: NEEDS_RESTART.into(),
                code: None,
            });
            (self.events)(AgentEvent::Permissions(self.options.permissions));
        }
        if self.restart || self.process.as_ref().is_none_or(Process::stopping) {
            self.launch()?;
        }
        let process = self.running()?;
        let output = lock(&process.shared.protocol).send(images::for_claude(input));
        for event in output.events {
            (self.events)(event);
        }
        process.deliver(&output.writes)
    }

    fn steer(&mut self, key: &str, input: Input) -> Result<Steer, Failure> {
        let content = images::for_claude(input);
        let process = self.running()?;
        let Some(output) = lock(&process.shared.protocol).steer(key, content) else {
            return Ok(Steer::Refused);
        };
        process.deliver(&output.writes)?;
        Ok(Steer::Taken)
    }

    fn answer(&mut self, prompt_key: &str, decision: &Decision) -> Result<(), Failure> {
        let process = self.running()?;
        self.apply(process, |protocol| protocol.answer(prompt_key, decision))
    }

    fn interrupt(&mut self) -> Result<(), Failure> {
        let process = self.running()?;
        self.apply(process, |protocol| Ok(protocol.interrupt()))
    }

    fn stop_background(&mut self) -> Result<(), Failure> {
        let process = self.running()?;
        let tasks = lock(&process.shared.protocol).background().to_vec();
        for task in tasks {
            let stopped = process.control(json!({"subtype": "stop_task", "task_id": task}));
            // One that ended by itself meanwhile is refused too, and is no longer listed.
            let is_running = lock(&process.shared.protocol).background().contains(&task);
            if is_running {
                stopped?;
            }
        }
        Ok(())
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

    fn stop(&mut self) -> Result<(), Failure> {
        // Kept until it is confirmed gone, so that it can be tried again.
        if self.process.as_ref().is_some_and(|process| !process.stop()) {
            return Err(Failure::internal(
                "Claude has not stopped yet. Try again shortly.",
            ));
        }
        self.process = None;
        Ok(())
    }

    fn set_permissions(&mut self, permissions: Permissions) -> Result<(), Failure> {
        let process = self.running()?;
        if permissions == Permissions::Full && !process.can_bypass {
            if self.has_background() {
                return Err(Failure::invalid(NEEDS_RESTART));
            }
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
    (shared, ending): (Arc<Shared>, Ending),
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
            // Anything it left behind would hold the pipes open.
            let ended = end_group(group, || (ending.signal)(group), GROUP_TIMEOUT);
            if let Err(error) = &ended {
                log_error!("Could not stop everything Claude started: {error}");
            }
            {
                let mut gone = lock(&shared.gone);
                gone.exited = true;
                gone.left_behind = ended.is_err();
            }
            shared.ended.notify_all();
            if reader.join().is_err() {
                log_error!("The reader of Claude's output failed.");
            }
            if errors.join().is_err() {
                log_error!("The reader of Claude's errors failed.");
            }
            lock(&shared.waiting).clear();
            lock(&shared.protocol).abandon_refresh();
            if lock(&shared.gone).stopped {
                return;
            }
            let status = status.map_or_else(|error| error.to_string(), |status| status.to_string());
            log_error!("Claude stopped ({status}).");
            events(AgentEvent::Error {
                message: format!("Claude stopped ({status})."),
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
                log_error!("Could not read from Claude: {error}");
                break;
            }
        }
        // Held until the events are out, or those of an answer given meanwhile could pass them.
        let mut protocol = lock(&shared.protocol);
        let output = protocol.receive(&String::from_utf8_lossy(&line));
        if output.response.is_some() && !protocol.models().is_empty() {
            *lock(&MODELS) = protocol.models().to_vec();
        }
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
        drop(protocol);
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
        log_error!("Could not read Claude's errors: {}", error.kind());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};

    fn group_of(script: &str) -> Child {
        Command::new("/bin/sh")
            .args(["-c", script])
            .stdout(Stdio::piped())
            .process_group(0)
            .spawn()
            .unwrap()
    }

    /// Returns once the script has closed its output, by saying so or by exiting.
    fn settled(child: &mut Child) {
        child
            .stdout
            .take()
            .unwrap()
            .read_to_end(&mut Vec::new())
            .unwrap();
    }

    /// Longer than the host gives, so that a loaded machine is not read as a failure.
    const PATIENCE: Duration = Duration::from_secs(10);

    fn end(group: libc::pid_t) -> io::Result<()> {
        end_group(group, || signal_group(group), PATIENCE)
    }

    fn eventually(what: &str, mut holds: impl FnMut() -> bool) {
        let deadline = Instant::now() + PATIENCE;
        while !holds() {
            assert!(Instant::now() < deadline, "{what}");
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn errno(outcome: io::Result<()>) -> Option<i32> {
        outcome.err().and_then(|error| error.raw_os_error())
    }

    #[cfg(target_os = "macos")]
    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_group_of_only_an_uncollected_process_refuses_until_it_is_collected() {
        let mut child = group_of("exit 0");
        let group = child.id() as libc::pid_t;
        settled(&mut child);
        // The output closes a moment before the process has finished exiting.
        eventually("the group never refused", || {
            errno(signal_group(group)) == Some(libc::EPERM)
        });
        let collector = thread::spawn(move || {
            thread::sleep(Duration::from_millis(50));
            child.wait().unwrap();
        });
        end(group).unwrap();
        collector.join().unwrap();
    }

    #[test]
    fn a_collected_process_with_nothing_left_is_stopped() {
        let mut child = group_of("exit 0");
        child.wait().unwrap();
        end(child.id() as libc::pid_t).unwrap();
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn what_a_process_left_running_is_ended() {
        let mut child = group_of("sleep 30 >/dev/null & echo $!");
        let mut pid = String::new();
        child
            .stdout
            .take()
            .unwrap()
            .read_to_string(&mut pid)
            .unwrap();
        child.wait().unwrap();
        end(child.id() as libc::pid_t).unwrap();
        let pid: libc::pid_t = pid.trim().parse().unwrap();
        // SAFETY: signal 0 only asks whether the process exists.
        eventually(
            "it was left running",
            || unsafe { libc::kill(pid, 0) } == -1,
        );
    }

    /// The host's own order: the running group is killed, its leader collected, and the
    /// group signalled again while its helpers may not have been collected yet.
    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn killing_helpers_along_with_their_leader_is_not_a_failure() {
        for _ in 0..50 {
            let mut child = group_of("sleep 30 & sleep 30 & echo; exec >&-; wait");
            let group = child.id() as libc::pid_t;
            let mut ready = [0];
            child
                .stdout
                .as_mut()
                .unwrap()
                .read_exact(&mut ready)
                .unwrap();
            signal_group(group).unwrap();
            child.wait().unwrap();
            end(group).unwrap();
        }
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_process_that_stays_alive_is_reported() {
        let mut child = group_of("exec sleep 30");
        let group = child.id() as libc::pid_t;
        // A kill that does nothing, against a process that is really there.
        let probe = || {
            // SAFETY: signal 0 only asks whether the group can be signalled.
            match unsafe { libc::killpg(group, 0) } {
                -1 => Err(io::Error::last_os_error()),
                _ => Ok(()),
            }
        };
        let error = end_group(group, probe, Duration::from_millis(50)).unwrap_err();
        assert_eq!(error.to_string(), "it is still running");
        let refused = || Err(io::Error::from_raw_os_error(libc::EPERM));
        let outcome = end_group(group, refused, Duration::from_millis(50));
        assert_eq!(errno(outcome), Some(libc::EPERM));
        signal_group(group).unwrap();
        child.wait().unwrap();
    }

    #[test]
    fn each_permission_level_launches_in_its_own_mode() {
        for (permissions, mode, bypass) in [
            (Permissions::Ask, "manual", false),
            (Permissions::Plan, "plan", false),
            (Permissions::Skip, "auto", false),
            (Permissions::Full, "bypassPermissions", true),
        ] {
            let options = StartOptions {
                approve_all: None,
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
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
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

    /// A conversation running a stand-in that only sleeps.
    fn sleeping(root: &Path, signal: fn(libc::pid_t) -> io::Result<()>) -> Claude {
        let path = root.join("claude");
        std::fs::write(&path, "#!/bin/sh\necho $$ >> started\nexec sleep 30\n").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        Claude {
            options: StartOptions {
                approve_all: None,
                folder: root.to_owned(),
                environment: BTreeMap::from([(
                    "PATH".into(),
                    format!("{}:/usr/bin:/bin", root.display()),
                )]),
                model: None,
                reasoning: None,
                permissions: Permissions::Ask,
                profile: None,
                session_id: None,
            },
            events: Arc::new(|_| {}),
            session: Arc::default(),
            process: None,
            restart: false,
            ending: Ending {
                signal,
                runs: group_runs,
                exit: Duration::from_millis(300),
                reply: Duration::from_millis(100),
            },
        }
    }

    /// Waits for a whole line: the file exists a moment before anything is in it.
    fn starts(root: &Path) -> usize {
        for _ in 0..500 {
            let said = std::fs::read_to_string(root.join("started")).unwrap_or_default();
            if said.ends_with('\n') {
                return said.lines().count();
            }
            thread::sleep(Duration::from_millis(10));
        }
        0
    }

    /// A kill that does land may still take a loaded machine longer than the short wait
    /// these tests give it.
    fn stops(claude: &mut Claude) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while claude.stop().is_err() {
            assert!(Instant::now() < deadline, "it never stopped");
        }
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_process_that_does_not_stop_is_kept_and_nothing_replaces_it() {
        static IGNORED: AtomicUsize = AtomicUsize::new(2);
        fn stubborn(group: libc::pid_t) -> io::Result<()> {
            if IGNORED.load(SeqCst) > 0 {
                IGNORED.fetch_sub(1, SeqCst);
                return Ok(());
            }
            signal_group(group)
        }
        let root = tempfile::tempdir().unwrap();
        let mut claude = sleeping(root.path(), stubborn);
        claude.launch().unwrap();
        assert_eq!(starts(root.path()), 1);

        assert!(claude.stop().is_err());
        assert!(claude.process.is_some());
        // The next message tries to stop it again, and starts nothing while it is there.
        assert!(claude.send("hello".into()).is_err());
        assert!(claude.process.is_some());
        assert_eq!(starts(root.path()), 1);

        stops(&mut claude);
        assert!(claude.process.is_none());
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_process_the_kernel_keeps_after_it_ended_is_stopped() {
        fn nothing(_: libc::pid_t) -> io::Result<()> {
            Ok(())
        }
        let root = tempfile::tempdir().unwrap();
        let mut claude = sleeping(root.path(), nothing);
        // The watcher of this one never hears that it ended, as it would not of a kept one.
        claude.ending.runs = |_| false;
        claude.launch().unwrap();
        let group = claude.process.as_ref().unwrap().group;
        claude.stop().unwrap();
        assert!(claude.process.is_none());
        end(group).unwrap();
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn what_outlived_its_leader_is_checked_again_on_the_next_stop() {
        static DEAF: AtomicBool = AtomicBool::new(true);
        fn deaf(group: libc::pid_t) -> io::Result<()> {
            if DEAF.load(SeqCst) {
                return Ok(());
            }
            signal_group(group)
        }
        let root = tempfile::tempdir().unwrap();
        let mut claude = sleeping(root.path(), deaf);
        std::fs::write(
            root.path().join("claude"),
            "#!/bin/sh\ncase \"$*\" in *) sleep 30 >/dev/null 2>&1 & echo $! >> started;; esac\n",
        )
        .unwrap();
        claude.launch().unwrap_or(());
        assert_eq!(starts(root.path()), 1);

        assert!(claude.stop().is_err());
        DEAF.store(false, SeqCst);
        stops(&mut claude);
        assert!(claude.process.is_none());
    }

    /// A stand-in that answers its first request with `first` and only records the rest.
    fn answering_once(root: &Path, first: &str, reply: Duration) -> Claude {
        let mut claude = sleeping(root, signal_group);
        claude.ending.reply = reply;
        std::fs::write(
            root.join("claude"),
            format!("#!/bin/sh\nread line\necho '{first}'\nexec cat > said\n"),
        )
        .unwrap();
        claude.launch().unwrap();
        claude
    }

    fn asked_again(root: &Path, times: usize) {
        eventually("it was not asked", || {
            let said = std::fs::read_to_string(root.join("said")).unwrap_or_default();
            said.matches("reload_skills").count() >= times
        });
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_refresh_that_is_never_answered_gives_way_to_the_next() {
        let root = tempfile::tempdir().unwrap();
        let claude = answering_once(
            root.path(),
            r#"{"type":"control_response","response":{"subtype":"success","request_id":"myterm-1","response":{"commands":[{"name":"ping"}]}}}"#,
            Duration::from_secs(1),
        );
        eventually("no list", || claude.catalogue(false).entries.len() == 1);
        assert!(claude.catalogue(true).entries.is_empty());
        asked_again(root.path(), 1);
        // What was listed before comes back once the answer is overdue.
        eventually("the list never came back", || {
            claude.catalogue(false).entries.len() == 1
        });
        claude.catalogue(true);
        asked_again(root.path(), 2);
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_first_list_that_was_refused_can_be_asked_for_again() {
        let root = tempfile::tempdir().unwrap();
        let claude = answering_once(
            root.path(),
            r#"{"type":"control_response","response":{"subtype":"error","request_id":"myterm-1","error":"no"}}"#,
            Duration::from_secs(30),
        );
        // Not left loading: it says there is none, so that asking again is offered.
        eventually("still loading", || {
            claude.catalogue(false).message.as_deref() == Some(NO_CATALOGUE)
        });
        assert_eq!(claude.catalogue(true).message, None);
        asked_again(root.path(), 1);
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_probe_leaves_nothing_of_its_group_behind() {
        let mut command = Command::new("/bin/sh");
        command.args(["-c", "sleep 30 </dev/null >/dev/null 2>&1 & echo $!"]);
        let output = process::run_and_sweep(&mut command, None, PROBE_TIMEOUT, 1024).unwrap();
        let pid: libc::pid_t = String::from_utf8_lossy(&output.stdout)
            .trim()
            .parse()
            .unwrap();
        // SAFETY: signal 0 only asks whether the process exists.
        eventually(
            "it was left running",
            || unsafe { libc::kill(pid, 0) } == -1,
        );
    }
}
