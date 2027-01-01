//! Conversations moving from the host of an earlier release to the one that replaces it, each host
//! in a process of its own so that it can be killed.
//!
//! The earlier host here is this build keeping the first log, which takes the requests a release
//! from before the second log takes. `script/test_old_conversation_host.sh` runs the same tests with
//! the host of a real release, whose program it names in `CONVERSATION_TEST_OLD_HOST`.

mod conversation_client;
mod whole_server;

use conversation_client::{contiguous, of_type, your_move, Client};
use myterm_server::conversation::protocol::kind;
use myterm_server::conversation::scripted::{ScriptedFactory, Timing};
use myterm_server::conversation::store::Log;
use myterm_server::conversation::supervisor::{host_command, Paths, Supervisor};
use myterm_server::conversation::{self, serve, Config, Host};
use rusqlite::{types::Value as Cell, Connection, OpenFlags};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};
use whole_server::WholeServer;

const PNG: &[u8] = b"\x89PNG\r\n\x1a\nrest";
/// A release looks once a minute whether it can leave.
const PATIENCE: Duration = Duration::from_secs(100);

/// Runs as a host when a test starts it so, and otherwise does nothing.
#[test]
#[ignore = "subprocess fixture"]
fn host_process_fixture() {
    let Ok(setup) = std::env::var("CONVERSATION_TEST_HOST") else {
        return;
    };
    let setup: Value = serde_json::from_str(&setup).unwrap();
    let root = PathBuf::from(setup["root"].as_str().unwrap());
    let name = setup["name"].as_str().unwrap().to_owned();
    let socket = root.join("conversation-host.sock");
    let lock = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(root.join("conversation-host.sock.lock"))
        .unwrap();
    // SAFETY: the descriptor is open.
    let locked = unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    assert_eq!(locked, 0, "another host has the socket");
    if socket.exists() {
        fs::remove_file(&socket).unwrap();
    }
    let listener = UnixListener::bind(&socket).unwrap();

    let environment = BTreeMap::from([
        ("PATH".into(), format!("{}/bin:/usr/bin:/bin", root.display())),
        ("HOME".into(), root.display().to_string()),
    ]);
    let mut config = Config::new(root.join("state"), environment);
    config.agents.push(Arc::new(ScriptedFactory {
        timing: Timing {
            step: Duration::from_millis(5),
            slow: Duration::from_millis(1500),
        },
    }));
    if real_old_host().is_some() {
        // Another program than this one, which the script signed for the test.
        config.authenticate_host = Box::new(|_| Ok(()));
    }
    let forwards = root.join(format!("{name}.forwards"));
    config.is_frontend = Box::new(move |_| forwards.exists());
    let full = root.join("full");
    config.free_space = Box::new(move |_| full.exists().then_some(1000));
    config.socket_directory = Some(root.clone());
    config.uploads_directory = Some(root.join("server-images"));
    config.build_line = Some(format!("/{name} 1 1\n").into_bytes());
    config.version = setup["version"].as_str().map(str::to_owned);
    config.retire_interval = Duration::from_millis(50);
    config.resume_delays = vec![Duration::from_millis(50); 3];
    config.move_interval = Duration::from_millis(50);
    config.move_quiet = Duration::from_millis(setup["quiet"].as_u64().unwrap());
    if setup["first"] == true {
        config.log = Log::First;
    }
    let (steps, killed) = (root.clone(), setup["killed"].as_str().map(str::to_owned));
    config.after_step = Some(Box::new(move |step| {
        let mut seen = fs::read_to_string(steps.join("steps")).unwrap_or_default();
        seen.push_str(&format!("{step}\n"));
        fs::write(steps.join("steps"), seen).unwrap();
        if killed.as_deref() == Some(step) {
            // SAFETY: ends this process as a crash would, without running anything more.
            unsafe { libc::kill(libc::getpid(), libc::SIGKILL) };
            // It takes effect shortly after.
            thread::park();
        }
        while steps.join(format!("hold-{step}")).exists() {
            thread::sleep(Duration::from_millis(5));
        }
    }));
    let host = Host::new(config)
        .map_err(|failure| failure.message)
        .unwrap();
    // SAFETY: getppid has no preconditions.
    let test = unsafe { libc::getppid() };
    // SAFETY: getppid has no preconditions.
    serve(host, listener, |_| Ok(()), || unsafe { libc::getppid() } != test).unwrap();
}

fn real_old_host() -> Option<PathBuf> {
    std::env::var_os("CONVERSATION_TEST_OLD_HOST").map(PathBuf::from)
}

/// Stands for a command an agent left running, until the file it is given appears.
#[test]
#[ignore = "subprocess fixture"]
fn left_running_fixture() {
    let Some(end) = std::env::var_os("CONVERSATION_TEST_LEFT_UNTIL").map(PathBuf::from) else {
        return;
    };
    let deadline = Instant::now() + PATIENCE * 2;
    while !end.exists() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(20));
    }
}

/// Takes the part of Claude Code. It says that its turn is over while what it started goes on, and
/// does not tell the host about that. Asked to, it lives on without its host, as an agent that is
/// in the middle of something can.
#[test]
#[ignore = "subprocess fixture"]
fn claude_fixture() {
    use std::io::{BufRead, Write};
    use std::os::unix::process::CommandExt;
    let Some(home) = std::env::var_os("CONVERSATION_TEST_CLAUDE").map(PathBuf::from) else {
        return;
    };
    let session = format!("5e551011-0000-4000-8000-{:012}", std::process::id());
    let conversation = std::env::var("MYTERM_CONVERSATION_ID").unwrap_or_default();
    let mut agents = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(home.join("agents"))
        .unwrap();
    writeln!(agents, "{} {conversation}", std::process::id()).unwrap();
    let say = |line: Value| {
        let mut output = std::io::stdout().lock();
        writeln!(output, "{line}").unwrap();
        output.flush().unwrap();
    };
    for line in std::io::stdin().lock().lines() {
        let line: Value = serde_json::from_str(&line.unwrap()).unwrap();
        if line["type"] == "control_request" {
            say(json!({"type": "control_response", "response": {
                "subtype": "success", "request_id": line["request_id"], "response": {},
            }}));
        }
        if line["type"] != "user" {
            continue;
        }
        let text = line["message"]["content"].to_string();
        say(json!({"type": "system", "subtype": "init", "session_id": session, "model": "m",
            "permissionMode": "default", "cwd": home}));
        if text.contains("shell") {
            let mut command = Command::new(std::env::current_exe().unwrap());
            command
                .args(["--ignored", "--exact", "left_running_fixture"])
                .env("CONVERSATION_TEST_LEFT_UNTIL", home.join("end-shell"))
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            // SAFETY: setsid is async-signal-safe.
            unsafe {
                command.pre_exec(|| {
                    libc::setsid();
                    Ok(())
                });
            }
            command.spawn().unwrap();
        }
        if text.contains("stay at work") {
            // SAFETY: ignoring a signal has no memory effects.
            unsafe { libc::signal(libc::SIGTERM, libc::SIG_IGN) };
            thread::sleep(PATIENCE * 2);
        }
        if text.contains("subagent") {
            let folder = home.join(format!(".claude/projects/p/{session}/subagents"));
            fs::create_dir_all(&folder).unwrap();
            fs::write(
                folder.join("agent-1.jsonl"),
                "{\"type\":\"assistant\",\"message\":{\"stop_reason\":\"tool_use\"}}\n",
            )
            .unwrap();
        }
        say(json!({"type": "result", "subtype": "success", "is_error": false, "result": "Done.",
            "session_id": session, "num_turns": 1, "duration_ms": 1}));
    }
}

fn is_running(pid: libc::pid_t) -> bool {
    // SAFETY: no signal is sent.
    unsafe { libc::kill(pid, 0) == 0 }
}

struct Process(Child);

impl Process {
    fn id(&self) -> u32 {
        self.0.id()
    }

    fn kill(&mut self) {
        // One that has already ended is as good.
        let _ = self.0.kill();
        self.0.wait().unwrap();
    }

    fn wait_for_end(&mut self) {
        wait("the host leaves", || self.0.try_wait().unwrap().is_some());
    }

    fn runs(&mut self) -> bool {
        self.0.try_wait().unwrap().is_none()
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        if thread::panicking() {
            eprintln!("host {} ended: {:?}", self.id(), self.0.try_wait());
        }
        self.kill();
    }
}

fn wait(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + PATIENCE;
    while !done() {
        assert!(Instant::now() < deadline, "never happened: {what}");
        thread::sleep(Duration::from_millis(10));
    }
}

#[derive(Default)]
struct Setup<'a> {
    first: bool,
    quiet: u64,
    killed: Option<&'a str>,
    version: Option<&'a str>,
}

struct Machine {
    root: tempfile::TempDir,
}

impl Drop for Machine {
    fn drop(&mut self) {
        for (agent, _) in self.agents() {
            if is_running(agent) {
                // SAFETY: a plain signal to a process that a host of this test started.
                unsafe { libc::kill(agent, libc::SIGKILL) };
            }
        }
        if !thread::panicking() {
            return;
        }
        for name in ["old.log", "middle.log", "new.log", "steps"] {
            if let Ok(text) = fs::read_to_string(self.path(name)) {
                eprintln!("--- {name}\n{text}");
            }
        }
    }
}

impl Machine {
    fn new() -> Self {
        let root = tempfile::Builder::new().prefix("mv").tempdir().unwrap();
        fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).unwrap();
        fs::create_dir(root.path().join("project")).unwrap();
        fs::create_dir(root.path().join("bin")).unwrap();
        let claude = root.path().join("bin/claude");
        fs::write(
            &claude,
            format!(
                "#!/bin/sh\n[ \"$1\" = auth ] && exit 0\n[ \"$1\" = --version ] && echo 1.0 && exit 0\n\
                 export CONVERSATION_TEST_CLAUDE='{}'\n\
                 exec -a stream-json '{}' --ignored --exact --nocapture claude_fixture\n",
                root.path().display(),
                std::env::current_exe().unwrap().display()
            ),
        )
        .unwrap();
        fs::set_permissions(&claude, fs::Permissions::from_mode(0o755)).unwrap();
        // The login shell is whichever one the account running the tests has.
        for profile in [".zprofile", ".bash_profile"] {
            fs::write(
                root.path().join(profile),
                format!("export PATH='{}/bin:/usr/bin:/bin'\n", root.path().display()),
            )
            .unwrap();
        }
        fs::write(root.path().join("conversations.build"), "").unwrap();
        fs::write(root.path().join("conversations.enabled"), "").unwrap();
        Self { root }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.root.path().join(name)
    }

    /// What the updater's journal says of the update.
    fn update_is(&self, phase: &str) {
        let activation = self.path("server-activation");
        fs::create_dir_all(&activation).unwrap();
        let tried = format!("file://{}", std::env::current_exe().unwrap().display());
        let candidate = json!({"executable": tried});
        let record = json!({"schema": 1, "phase": phase, "candidate": candidate}).to_string();
        fs::write(activation.join("activation.json"), record).unwrap();
    }

    /// Every stand-in for Claude Code that was started, and for which conversation.
    fn agents(&self) -> Vec<(libc::pid_t, String)> {
        fs::read_to_string(self.path("agents"))
            .unwrap_or_default()
            .lines()
            .filter_map(|line| line.split_once(' '))
            .map(|(pid, conversation)| (pid.parse().unwrap(), conversation.to_owned()))
            .collect()
    }

    fn project(&self) -> String {
        self.path("project").to_string_lossy().into_owned()
    }

    fn start(&self, name: &str, setup: Setup) -> Process {
        let body = json!({
            "root": self.root.path(), "name": name, "first": setup.first, "quiet": setup.quiet,
            "killed": setup.killed, "version": setup.version,
        });
        let child = Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", "--nocapture", "host_process_fixture"])
            .env("CONVERSATION_TEST_HOST", body.to_string())
            .env("MYTERM_RESTORE_DIRECTORY", self.path("restore-state"))
            // The login shell it asks finds the stand-in agent, not one installed here.
            .env("HOME", self.root.path())
            .stdout(Stdio::null())
            .stderr(
                fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(self.path(&format!("{name}.log")))
                    .unwrap(),
            )
            .spawn()
            .unwrap();
        let mut process = Process(child);
        let socket = self.path("conversation-host.sock");
        if setup.killed.is_none() {
            wait("the host answers", || {
                assert!(process.runs(), "the host did not start");
                UnixStream::connect(&socket).is_ok()
            });
        }
        process
    }

    /// The host of an earlier release, before the update.
    fn old(&self) -> Process {
        if let Some(program) = real_old_host() {
            let child = Command::new(program)
                .arg("conversation-host")
                .arg(self.path("conversation-host.sock"))
                .arg(self.path("state"))
                .env("HOME", self.root.path())
                .env("MYTERM_CONVERSATION_SCRIPTED", "1")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(fs::File::create(self.path("old.log")).unwrap())
                .spawn()
                .unwrap();
            fs::create_dir_all(self.path("state")).unwrap();
            let mut process = Process(child);
            let socket = self.path("conversation-host.sock");
            wait("the old host answers", || {
                assert!(process.runs(), "the old host did not start");
                UnixStream::connect(&socket).is_ok()
            });
            return process;
        }
        self.start(
            "old",
            Setup {
                first: true,
                version: None,
                ..Setup::default()
            },
        )
    }

    /// What the supervisor does to a host of another build.
    fn set_aside(&self, old: &Process, name: &str) {
        let aside = self.aside(old);
        fs::rename(self.path("conversation-host.sock"), &aside).unwrap();
        fs::rename(
            self.path("conversation-host.sock.lock"),
            self.path(&format!("conversation-host-{}.sock.lock", old.id())),
        )
        .unwrap();
        self.write("conversations.build");
        self.write(&format!("{name}.forwards"));
    }

    fn aside(&self, old: &Process) -> PathBuf {
        self.path(&format!("conversation-host-{}.sock", old.id()))
    }

    fn write(&self, name: &str) {
        fs::write(self.path(name), "").unwrap();
    }

    fn remove(&self, name: &str) {
        fs::remove_file(self.path(name)).unwrap();
    }

    /// A client of the old host itself. A real one takes this test for its frontend, by its
    /// signature, and wants to hear who it speaks for.
    fn client_of_old(&self, socket: &Path) -> Client {
        if real_old_host().is_none() {
            return self.client_at(socket);
        }
        let mut client = Client::connect(socket);
        let reply = client.request(
            kind::VOUCH,
            json!({"clientId": "a".repeat(32), "name": "Studio Mac", "kind": "mac"}),
        );
        assert_eq!(reply.0, kind::OK);
        self.greet(client)
    }

    fn client_at(&self, socket: &Path) -> Client {
        self.greet(Client::connect(socket))
    }

    fn greet(&self, mut client: Client) -> Client {
        let reply = client.request(
            kind::HELLO,
            json!({"protocol": 1, "client": {"name": "Studio Mac", "kind": "mac"}}),
        );
        assert_eq!(reply.0, kind::HELLO_OK);
        client
    }

    fn client(&self) -> Client {
        self.client_at(&self.path("conversation-host.sock"))
    }

    fn took(&self, step: &str) -> bool {
        fs::read_to_string(self.path("steps"))
            .unwrap_or_default()
            .lines()
            .any(|seen| seen == step)
    }

    fn log(&self, name: &str) -> Connection {
        Connection::open_with_flags(
            self.path("state").join(name),
            OpenFlags::SQLITE_OPEN_READ_WRITE,
        )
        .unwrap()
    }

    /// Every row that is about a conversation, by table.
    fn rows(&self, log: &str, conversation: &str) -> BTreeMap<String, Vec<Vec<Cell>>> {
        let log = self.log(log);
        [
            ("conversations", "id"),
            ("events", "conversation"),
            ("details", "conversation"),
            ("messages", "conversation"),
            ("message_images", "conversation"),
            ("prompts", "conversation"),
            ("artifact_keys", "conversation"),
            ("open_work", "conversation"),
        ]
        .map(|(table, key)| {
            let mut statement = log
                .prepare(&format!("SELECT * FROM {table} WHERE {key} = ?1 ORDER BY 1, 2"))
                .unwrap();
            let width = statement.column_count();
            let rows = statement
                .query_map([conversation], |row| {
                    (0..width).map(|index| row.get(index)).collect()
                })
                .unwrap()
                .map(Result::unwrap)
                .collect();
            (table.to_owned(), rows)
        })
        .into()
    }
}

const FIRST: &str = "conversations.sqlite";
const SECOND: &str = "conversations-2.sqlite";

fn listed(client: &mut Client) -> BTreeMap<String, Value> {
    let list = client.ok(kind::LIST, json!({}));
    let summaries = list["conversations"].as_array().unwrap();
    let by_id: BTreeMap<_, _> = summaries
        .iter()
        .map(|summary| (summary["id"].as_str().unwrap().to_owned(), summary.clone()))
        .collect();
    assert_eq!(by_id.len(), summaries.len(), "one is listed twice");
    by_id
}

/// Waits until a conversation is with the new host, and that it never leaves the list.
fn moved(client: &mut Client, conversation: &str) {
    wait("the conversation moves", || {
        listed(client)[conversation]["staying"].is_null()
    });
}

fn stays(client: &mut Client, conversation: &str, why: &str) {
    wait(why, || listed(client)[conversation]["staying"] == why);
}

fn finished(client: &mut Client, conversation: &str, text: &str) -> Vec<Value> {
    let mut log = client.subscribe(conversation);
    let turns = of_type(&log, "turn.completed").len();
    client.send(conversation, text);
    while of_type(&log, "turn.completed").len() == turns {
        log.push(client.next_event());
    }
    while !your_move(&log[log.len() - 1]["event"]) {
        log.push(client.next_event());
    }
    log
}

fn messages(log: &[Value], text: &str) -> usize {
    of_type(log, "message.user")
        .iter()
        .filter(|event| event["text"] == text)
        .count()
}

/// Everything in the log that is on the disk, which leaves out an answer as it is written.
fn kept(log: &[Value]) -> Vec<Value> {
    log.iter()
        .filter(|line| !line["seq"].is_null())
        .map(|line| json!({"seq": line["seq"], "event": line["event"]}))
        .collect()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn idle_conversations_move_one_by_one_and_a_busy_one_holds_back_none() {
    let machine = Machine::new();
    let mut old = machine.old();
    let mut client = machine.client_of_old(&machine.path("conversation-host.sock"));
    let project = machine.project();
    let [idle, busy, archived, empty] = [(); 4].map(|()| client.create(&project));
    let left = ["leave a shell", "leave a subagent"].map(|text| {
        let result = client.ok(
            kind::CREATE,
            json!({"agent": "claude", "baseFolder": project, "folder": project}),
        );
        let conversation = result["summary"]["id"].as_str().unwrap().to_owned();
        finished(&mut client, &conversation, text);
        let state = listed(&mut client)[&conversation]["state"].clone();
        assert_eq!(state["kind"], "waiting", "the old host takes it for idle: {state}");
        conversation
    });
    let before = finished(&mut client, &idle, "hello there");
    client.ok(
        kind::SET_MODEL,
        json!({"conversation": idle, "model": "script-2"}),
    );
    finished(&mut client, &archived, "an old story");
    client.ok(kind::ARCHIVE, json!({"conversation": archived}));
    let mut log = client.subscribe(&busy);
    client.send(&busy, "ask permission");
    client.until(&mut log, |event| event["type"] == "prompt.requested");
    drop(client);
    let rows = [&idle, &archived, &empty].map(|id| machine.rows(FIRST, id));

    machine.set_aside(&old, "old");
    let mut new = machine.start("new", Setup::default());
    let mut client = machine.client();
    assert_eq!(listed(&mut client).len(), 6, "all are listed from the first moment");
    for conversation in [&idle, &archived, &empty] {
        moved(&mut client, conversation);
    }
    stays(&mut client, &busy, "awaitingInput");
    for conversation in &left {
        stays(&mut client, conversation, "backgroundJobs");
    }
    assert!(old.runs());
    for (id, rows) in [&idle, &archived, &empty].into_iter().zip(rows) {
        assert_eq!(machine.rows(SECOND, id), rows);
    }
    let after = client.subscribe(&idle);
    assert_eq!(kept(&after)[..kept(&before).len()], kept(&before));

    // The busy one works on where it is, for a client that only knows the new host.
    let mut log = client.subscribe(&busy);
    let prompt = of_type(&log, "prompt.requested")[0]["prompt"].clone();
    client.ok(
        kind::ANSWER,
        json!({"conversation": busy, "prompt": prompt, "decision": {"choice": "allow"}}),
    );
    client.until(&mut log, |event| event["type"] == "turn.completed");
    moved(&mut client, &busy);
    client.send(&busy, "and now here");
    while of_type(&log, "turn.completed").len() < 2 {
        log.push(client.next_event());
    }
    contiguous(&log);
    assert_eq!(messages(&log, "ask permission"), 1);
    assert_eq!(messages(&log, "and now here"), 1);

    for conversation in &left {
        assert_eq!(listed(&mut client)[conversation]["staying"], "backgroundJobs");
    }
    machine.write("end-shell");
    moved(&mut client, &left[0]);
    assert_eq!(listed(&mut client)[&left[1]]["staying"], "backgroundJobs");
    let sessions = fs::read_dir(machine.path(".claude/projects/p")).unwrap();
    let [session] = &sessions.map(Result::unwrap).collect::<Vec<_>>()[..] else {
        panic!("one session has a subagent");
    };
    let transcript = session.path().join("subagents/agent-1.jsonl");
    fs::write(
        transcript,
        "{\"type\":\"assistant\",\"message\":{\"stop_reason\":\"end_turn\"}}\n",
    )
    .unwrap();
    moved(&mut client, &left[1]);

    old.wait_for_end();
    assert!(new.runs());
    wait("its socket is tidied away", || !machine.aside(&old).exists());
    assert_eq!(listed(&mut client).len(), 6);
    finished(&mut client, &idle, "still going");
}

/// An old host with one conversation that has had a turn, made room for.
fn one_idle(machine: &Machine) -> (Process, String, BTreeMap<String, Vec<Vec<Cell>>>) {
    let old = machine.old();
    let mut client = machine.client_of_old(&machine.path("conversation-host.sock"));
    let conversation = client.create(&machine.project());
    finished(&mut client, &conversation, "hello there");
    drop(client);
    let rows = machine.rows(FIRST, &conversation);
    machine.set_aside(&old, "old");
    (old, conversation, rows)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_new_host_that_dies_after_any_step_loses_and_repeats_nothing() {
    for step in ["recorded", "checked", "archived", "copied", "served"] {
        let machine = Machine::new();
        let (old, conversation, rows) = one_idle(&machine);
        let mut new = machine.start(
            "new",
            Setup {
                killed: Some(step),
                ..Setup::default()
            },
        );
        new.wait_for_end();
        assert!(machine.took(step), "{step}");
        let _new = machine.start("new", Setup::default());
        let mut client = machine.client();
        moved(&mut client, &conversation);
        assert_eq!(machine.rows(SECOND, &conversation), rows, "{step}");
        let log = finished(&mut client, &conversation, "after the move");
        contiguous(&log);
        assert_eq!(of_type(&log, "turn.completed").len(), 2, "{step}");
        assert_eq!(listed(&mut client).len(), 1);
        drop(old);
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_old_host_that_dies_after_any_step_loses_and_repeats_nothing() {
    for step in ["recorded", "checked", "archived", "copied", "served"] {
        let machine = Machine::new();
        let (mut old, conversation, rows) = one_idle(&machine);
        machine.write(&format!("hold-{step}"));
        let _new = machine.start("new", Setup::default());
        wait(step, || machine.took(step));
        old.kill();
        machine.remove(&format!("hold-{step}"));
        let mut client = machine.client();
        moved(&mut client, &conversation);
        assert_eq!(machine.rows(SECOND, &conversation), rows, "{step}");
        let log = finished(&mut client, &conversation, "after the move");
        contiguous(&log);
        assert_eq!(of_type(&log, "turn.completed").len(), 2, "{step}");
    }
}

/// The old host starts a turn after it was found idle and before it is asked to stop, which only
/// a client connected straight to it can cause.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_turn_cut_off_by_a_move_is_resumed_once_even_if_the_new_host_dies() {
    for killed in [None, Some("archived"), Some("copied"), Some("served")] {
        let machine = Machine::new();
        let (old, conversation, _) = one_idle(&machine);
        machine.write("hold-checked");
        let mut new = machine.start(
            "new",
            Setup {
                killed,
                ..Setup::default()
            },
        );
        wait("the last look", || machine.took("checked"));
        machine.remove("old.forwards");
        let mut late = machine.client_of_old(&machine.aside(&old));
        late.send(&conversation, "a slow one");
        late.send(&conversation, "the queued one");
        let mut log = late.subscribe(&conversation);
        late.until(&mut log, |event| {
            event["type"] == "item.started" && event["item"].as_str().is_some()
        });
        machine.write("old.forwards");
        machine.remove("hold-checked");
        if killed.is_some() {
            new.wait_for_end();
            new = machine.start("new", Setup::default());
        }
        let mut client = machine.client();
        moved(&mut client, &conversation);
        let mut log = client.subscribe(&conversation);
        while of_type(&log, "turn.completed").len() < 4 {
            log.push(client.next_event());
        }
        contiguous(&log);
        let ends: Vec<_> = of_type(&log, "turn.completed")
            .iter()
            .map(|event| event["status"].clone())
            .collect();
        assert_eq!(
            ends,
            ["completed", "interrupted", "completed", "completed"],
            "{killed:?}"
        );
        for text in ["a slow one", "the queued one"] {
            assert_eq!(messages(&log, text), 1, "{killed:?}");
        }
        thread::sleep(Duration::from_millis(300));
        assert_eq!(
            of_type(&client.subscribe(&conversation), "turn.completed").len(),
            4,
            "nothing more runs"
        );
        drop((old, new));
    }
}

/// The agent starts something by itself after the move was recorded.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_turn_that_starts_before_the_last_look_is_not_cut_off() {
    let machine = Machine::new();
    let (old, conversation, _) = one_idle(&machine);
    machine.write("hold-recorded");
    let _new = machine.start("new", Setup::default());
    wait("the move is recorded", || machine.took("recorded"));
    machine.remove("old.forwards");
    let mut late = machine.client_of_old(&machine.aside(&old));
    late.send(&conversation, "a slow one");
    let mut log = late.subscribe(&conversation);
    late.until(&mut log, |event| event["type"] == "item.started");
    drop(late);
    machine.write("old.forwards");
    machine.remove("hold-recorded");
    let mut client = machine.client();
    moved(&mut client, &conversation);
    let log = client.subscribe(&conversation);
    contiguous(&log);
    let ends = of_type(&log, "turn.completed");
    let ends: Vec<_> = ends.iter().map(|event| &event["status"]).collect();
    assert_eq!(ends, ["completed", "completed"]);
}

/// A process this stops goes on when dropped, so that it can be ended.
struct Paused(libc::pid_t);

impl Paused {
    fn new(process: &Process) -> Self {
        let pid = libc::pid_t::try_from(process.id()).unwrap();
        // SAFETY: a plain signal to a process this test started.
        unsafe { libc::kill(pid, libc::SIGSTOP) };
        Self(pid)
    }
}

impl Drop for Paused {
    fn drop(&mut self) {
        // SAFETY: as above.
        unsafe { libc::kill(self.0, libc::SIGCONT) };
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_archiving_that_comes_long_after_it_was_asked_for_is_finished_as_a_move() {
    let machine = Machine::new();
    let (old, conversation, rows) = one_idle(&machine);
    machine.write("hold-checked");
    let mut new = machine.start("new", Setup::default());
    wait("the last look", || machine.took("checked"));
    let paused = Paused::new(&old);
    machine.remove("hold-checked");
    thread::sleep(Duration::from_millis(500));
    new.kill();
    let setup = Setup {
        quiet: 600_000,
        ..Setup::default()
    };
    let _new = machine.start("new", setup);
    let mut client = machine.client();
    let given_back = || -> i64 {
        let log = machine.log(SECOND);
        log.query_row("SELECT COUNT(*) FROM given_back", [], |row| row.get(0)).unwrap()
    };
    wait("it is given back", || given_back() == 1);
    client.ok(kind::WATCH_LIST, json!({"on": true}));
    drop(paused);
    wait("it moves after all", || {
        let summary = listed(&mut client)[&conversation].clone();
        assert_eq!(summary["archived"], false, "nobody archived it");
        summary["staying"].is_null()
    });
    assert_eq!(machine.rows(SECOND, &conversation), rows);
    let told = client.pending.iter().filter(|(frame, _)| *frame == kind::LIST_UPDATE);
    assert!(told.into_iter().all(|(_, body)| body["summary"]["archived"] == false));
    let log = finished(&mut client, &conversation, "after the move");
    contiguous(&log);
    assert_eq!(of_type(&log, "turn.completed").len(), 2);
    assert_eq!(given_back(), 0);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn what_a_person_archives_after_a_move_was_given_up_on_stays_archived() {
    let machine = Machine::new();
    let (_old, conversation, _) = one_idle(&machine);
    let mut new = machine.start(
        "new",
        Setup {
            killed: Some("checked"),
            ..Setup::default()
        },
    );
    new.wait_for_end();
    let setup = Setup {
        quiet: 600_000,
        ..Setup::default()
    };
    let _new = machine.start("new", setup);
    let mut client = machine.client();
    stays(&mut client, &conversation, "recentInput");
    client.ok(kind::ARCHIVE, json!({"conversation": conversation}));
    moved(&mut client, &conversation);
    assert_eq!(listed(&mut client)[&conversation]["archived"], true);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_busy_conversation_whose_old_host_dies_is_resumed_once_by_the_new_one() {
    let machine = Machine::new();
    let mut old = machine.old();
    let mut client = machine.client_of_old(&machine.path("conversation-host.sock"));
    let conversation = client.create(&machine.project());
    client.send(&conversation, "ask permission");
    let mut log = client.subscribe(&conversation);
    client.until(&mut log, |event| event["type"] == "prompt.requested");
    drop(client);
    machine.set_aside(&old, "old");
    let _new = machine.start("new", Setup::default());
    let mut client = machine.client();
    stays(&mut client, &conversation, "awaitingInput");
    old.kill();
    moved(&mut client, &conversation);
    let mut log = client.subscribe(&conversation);
    while of_type(&log, "turn.completed").len() < 2 {
        log.push(client.next_event());
    }
    thread::sleep(Duration::from_millis(300));
    let log = client.subscribe(&conversation);
    contiguous(&log);
    let ends = of_type(&log, "turn.completed");
    let ends: Vec<_> = ends.iter().map(|event| &event["status"]).collect();
    assert_eq!(ends, ["failed", "completed"], "cut off, then resumed once");
    assert_eq!(messages(&log, "ask permission"), 1);
}

/// A host that is killed cannot end its agent, and one that is busy does not notice by itself.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_agent_that_outlives_its_host_is_ended_before_another_starts() {
    for from in ["an earlier release", "a host that shares the log", "itself"] {
        let machine = Machine::new();
        let mut old = match from {
            "an earlier release" => machine.old(),
            _ => machine.start("old", Setup::default()),
        };
        let mut client = match from {
            "an earlier release" => machine.client_of_old(&machine.path("conversation-host.sock")),
            _ => machine.client(),
        };
        let project = machine.project();
        let create = |client: &mut Client| {
            let result = client.ok(
                kind::CREATE,
                json!({"agent": "claude", "baseFolder": project, "folder": project}),
            );
            result["summary"]["id"].as_str().unwrap().to_owned()
        };
        let [working, other] = [(); 2].map(|()| create(&mut client));
        finished(&mut client, &working, "hello there");
        client.send(&working, "stay at work");
        let mut log = client.subscribe(&working);
        client.until(&mut log, |event| event["state"]["kind"] == "working");
        // It has the message, and takes no more notice of its host.
        thread::sleep(Duration::from_millis(500));
        let left = machine.agents().into_iter().find(|(_, id)| *id == working).unwrap().0;
        drop(client);
        if from != "itself" {
            machine.set_aside(&old, "old");
        }
        let new = (from != "itself").then(|| machine.start("new", Setup::default()));
        old.kill();
        assert!(is_running(left), "{from}: it lives on");
        let _new = new.unwrap_or_else(|| machine.start("old", Setup::default()));

        let mut client = machine.client();
        moved(&mut client, &working);
        let mut log = client.subscribe(&working);
        while of_type(&log, "turn.completed").len() < 3 {
            log.push(client.next_event());
        }
        contiguous(&log);
        let ends = of_type(&log, "turn.completed");
        let ends: Vec<_> = ends.iter().map(|event| &event["status"]).collect();
        assert_eq!(ends, ["completed", "failed", "completed"], "{from}");
        assert_eq!(messages(&log, "stay at work"), 1, "{from}");
        let agents: Vec<_> = machine
            .agents()
            .into_iter()
            .filter(|(_, id)| *id == working)
            .map(|(agent, _)| agent)
            .collect();
        assert_eq!(agents.len(), 2, "{from}: one resume");
        assert!(!is_running(left), "{from}: two agents work on it");
        assert!(is_running(agents[1]), "{from}");
        assert_eq!(listed(&mut client).len(), 2, "{from}");
        finished(&mut client, &other, "still going");
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_message_sent_while_its_conversation_moves_is_delivered_once() {
    for step in ["recorded", "checked", "archived", "copied"] {
        let machine = Machine::new();
        let (_old, conversation, _) = one_idle(&machine);
        machine.write(&format!("hold-{step}"));
        let _new = machine.start(
            "new",
            Setup {
                quiet: 1500,
                ..Setup::default()
            },
        );
        let mut client = machine.client();
        let mut log = client.subscribe(&conversation);
        wait(step, || machine.took(step));
        let body = json!({"id": "one", "conversation": conversation, "text": "on the way"});
        client.post(kind::SEND, body.clone());
        thread::sleep(Duration::from_millis(200));
        let reached = machine.rows(FIRST, &conversation)["messages"].len();
        assert_eq!(reached, 1, "{step}: it waits for whoever will have the conversation");
        machine.remove(&format!("hold-{step}"));
        let (frame, first) = client.reply("one");
        assert_eq!(frame, kind::OK, "{first}");
        // A client that lost the answer asks again under the same id.
        assert_eq!(client.request(kind::SEND, body).1, first);
        while of_type(&log, "turn.completed").len() < 2 {
            log.push(client.next_event());
        }
        client.until(&mut log, |event| event["type"] == "turn.completed");
        contiguous(&log);
        assert_eq!(messages(&log, "on the way"), 1, "{step}");
        assert_eq!(listed(&mut client).len(), 1);
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_request_an_old_host_answered_is_not_carried_out_again_after_the_move() {
    let machine = Machine::new();
    let old = machine.old();
    // The same client of both hosts, as one that comes over the relay is.
    machine.write("old.forwards");
    machine.write("new.forwards");
    let connect = || {
        let mut client = Client::connect(&machine.path("conversation-host.sock"));
        let vouched = json!({"clientId": "a".repeat(32), "name": "Studio Mac", "kind": "mac"});
        assert_eq!(client.request(kind::VOUCH, vouched).0, kind::OK);
        machine.greet(client)
    };
    let mut client = connect();
    let conversation = client.create(&machine.project());
    let body = json!({"id": "same", "conversation": conversation, "text": "only once"});
    let first = client.request(kind::SEND, body.clone());
    let mut log = client.subscribe(&conversation);
    client.until(&mut log, |event| event["type"] == "turn.completed");
    drop(client);
    machine.set_aside(&old, "old");
    let _new = machine.start(
        "new",
        Setup {
            quiet: 60_000,
            ..Setup::default()
        },
    );
    let mut client = connect();
    stays(&mut client, &conversation, "recentInput");
    assert_eq!(client.request(kind::SEND, body.clone()), first);
    client.ok(kind::MOVE, json!({"conversation": conversation}));
    moved(&mut client, &conversation);
    assert_eq!(client.request(kind::SEND, body), first);
    assert_eq!(messages(&client.subscribe(&conversation), "only once"), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn nothing_moves_until_the_update_is_accepted() {
    let machine = Machine::new();
    let (_old, conversation, rows) = one_idle(&machine);
    machine.update_is("switching");
    let _new = machine.start("new", Setup::default());
    let mut client = machine.client();
    stays(&mut client, &conversation, "unknown");
    // It looks every 50 ms.
    thread::sleep(Duration::from_secs(1));
    let asked = client.ok(kind::MOVE, json!({"all": true}));
    assert_eq!(asked["moved"], json!([]));
    assert_eq!(asked["staying"][0]["staying"], "unknown");
    assert!(!machine.path("steps").exists(), "a move was begun");
    assert_eq!(machine.rows(FIRST, &conversation), rows);

    machine.update_is("activated");
    moved(&mut client, &conversation);
    assert_eq!(machine.rows(SECOND, &conversation), rows);
    let log = finished(&mut client, &conversation, "after the move");
    assert_eq!(of_type(&log, "turn.completed").len(), 2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn what_is_created_before_an_update_is_accepted_is_there_after_going_back() {
    let machine = Machine::new();
    let (mut old, before, rows) = one_idle(&machine);
    machine.update_is("switching");
    let mut new = machine.start("new", Setup::default());
    let mut client = machine.client();
    let project = machine.project();
    let body = json!({"id": "new one", "agent": "scripted", "baseFolder": project, "folder": project});
    let (frame, answer) = client.request(kind::CREATE, body.clone());
    assert_eq!(frame, kind::OK, "{answer}");
    let created = answer["result"]["summary"]["id"].as_str().unwrap().to_owned();
    assert!(!listed(&mut client)[&created]["staying"].is_null());
    assert_eq!(client.request(kind::CREATE, body).1, answer, "asked again");
    finished(&mut client, &created, "hello there");
    assert_eq!(listed(&mut client).len(), 2);

    // The earlier release's frontend runs again, and asks for its own build.
    let build = match real_old_host() {
        Some(program) => conversation::supervisor::build_line(&program).unwrap(),
        None => b"/old 1 1\n".to_vec(),
    };
    machine.update_is("restored");
    // Time enough for a move, if that were taken for an update that is accepted.
    thread::sleep(Duration::from_secs(1));
    fs::write(machine.path("conversations.build"), build).unwrap();
    new.wait_for_end();
    assert!(old.runs(), "the earlier host carries on, and no second one is needed");
    machine.remove("old.forwards");
    let mut client = machine.client_of_old(&machine.path("conversation-host.sock"));
    assert_eq!(listed(&mut client).len(), 2);
    let log = finished(&mut client, &created, "and here");
    contiguous(&log);
    assert_eq!(of_type(&log, "turn.completed").len(), 2);
    assert_eq!(machine.rows(FIRST, &before), rows);
    assert!(!machine.path("steps").exists(), "a move was begun");
    assert!(machine.rows(SECOND, &created)["conversations"].is_empty());
}

/// Nothing may be created or carried on where the earlier release would not see it, or would do
/// it again.
/// The older host has been asked for a new conversation and has not got to it when the host that
/// asked dies. The update is accepted before the client asks again.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_new_conversation_asked_for_again_is_made_by_one_host() {
    for older_dies in [false, true] {
        let machine = Machine::new();
        let (mut old, before, _) = one_idle(&machine);
        machine.update_is("switching");
        let mut new = machine.start("new", Setup::default());
        let mut client = machine.client();
        // Has it connected for this client already.
        client.subscribe(&before);
        let project = machine.project();
        let body = json!({"id": "new one", "agent": "scripted", "baseFolder": project, "folder": project});
        let paused = Paused::new(&old);
        client.post(kind::CREATE, body.clone());
        thread::sleep(Duration::from_millis(500));
        new.kill();
        machine.update_is("activated");
        let _new = machine.start("new", Setup::default());
        let mut client = machine.client();
        let asked = client.post(kind::CREATE, body.clone());
        thread::sleep(Duration::from_secs(1));
        if older_dies {
            old.kill();
        }
        drop(paused);
        let (frame, answer) = client.reply(&asked);
        assert_eq!(frame, kind::OK, "{answer}");
        let created = answer["result"]["summary"]["id"].as_str().unwrap().to_owned();
        moved(&mut client, &created);
        moved(&mut client, &before);
        let (_, again) = client.request(kind::CREATE, body);
        assert_eq!(again["result"]["summary"]["id"], created.as_str());
        assert_eq!(listed(&mut client).len(), 2, "older host died: {older_dies}");
        finished(&mut client, &created, "hello there");
    }
}

/// A conversation made by a client that is still connected to the older host itself, just before
/// that host dies.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn what_an_older_host_took_on_just_before_it_died_is_resumed() {
    let machine = Machine::new();
    let (mut old, before, _) = one_idle(&machine);
    // Leaves something to settle, which is where the next one is held: after it has looked.
    let mut new = machine.start(
        "new",
        Setup {
            killed: Some("checked"),
            ..Setup::default()
        },
    );
    new.wait_for_end();
    machine.remove("old.forwards");
    let mut direct = machine.client_of_old(&machine.aside(&old));
    // The new host cannot reach it, and knows only what the log says each time it looks.
    fs::remove_file(machine.aside(&old)).unwrap();
    machine.write("hold-leftOver");
    let _new = machine.start("new", Setup::default());
    wait("it has looked", || machine.took("leftOver"));
    assert!(!listed(&mut machine.client())[&before]["staying"].is_null());
    let conversation = direct.create(&machine.project());
    direct.send(&conversation, "ask permission");
    let mut log = direct.subscribe(&conversation);
    direct.until(&mut log, |event| event["type"] == "prompt.requested");
    old.kill();
    machine.remove("hold-leftOver");
    let mut client = machine.client();
    wait("it is here", || {
        listed(&mut client).get(&conversation).is_some_and(|one| one["staying"].is_null())
    });
    let mut log = client.subscribe(&conversation);
    while of_type(&log, "turn.completed").len() < 2 {
        log.push(client.next_event());
    }
    let ends = of_type(&log, "turn.completed");
    let ends: Vec<_> = ends.iter().map(|event| &event["status"]).collect();
    assert_eq!(ends, ["failed", "completed"]);
    assert_eq!(messages(&log, "ask permission"), 1);
}

/// A host of the same log that looks for agents left by its predecessor, and is overtaken.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_older_host_leaves_the_agent_of_the_next_host_alone() {
    let machine = Machine::new();
    let mut old = machine.start("old", Setup::default());
    let mut client = machine.client();
    let project = machine.project();
    let result = client.ok(
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": project, "folder": project}),
    );
    let conversation = result["summary"]["id"].as_str().unwrap().to_owned();
    finished(&mut client, &conversation, "hello there");
    old.kill();
    machine.write("hold-leftover");
    let mut old = machine.start("old", Setup::default());
    wait("it is about to look", || machine.took("leftover"));
    // Keeps the older host here.
    let mut client = machine.client();
    let busy = client.create(&project);
    client.send(&busy, "ask permission");
    let mut log = client.subscribe(&busy);
    client.until(&mut log, |event| event["type"] == "prompt.requested");
    machine.set_aside(&old, "old");
    let _new = machine.start("new", Setup::default());
    let mut client = machine.client();
    moved(&mut client, &conversation);
    finished(&mut client, &conversation, "and here");
    let agent = machine.agents().last().unwrap().0;
    assert!(is_running(agent));
    machine.remove("hold-leftover");
    thread::sleep(Duration::from_secs(1));
    assert!(old.runs());
    assert!(is_running(agent), "the older host ended it");
    let recorded: i64 = machine
        .log(SECOND)
        .query_row("SELECT process FROM agents WHERE conversation = ?1", [&conversation], |row| {
            row.get(0)
        })
        .unwrap();
    assert!(recorded > 0);
    let log = finished(&mut client, &conversation, "still the same");
    contiguous(&log);
    assert_eq!(machine.agents().iter().filter(|(_, id)| *id == conversation).count(), 2);
}

/// The new host has read its records of moves, and the person archives before it acts on them.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn what_a_person_archives_while_moves_are_settled_stays_archived() {
    let machine = Machine::new();
    let (_old, conversation, _) = one_idle(&machine);
    let mut new = machine.start(
        "new",
        Setup {
            killed: Some("checked"),
            ..Setup::default()
        },
    );
    new.wait_for_end();
    let setup = Setup {
        quiet: 600_000,
        ..Setup::default()
    };
    let _new = machine.start("new", setup);
    let mut client = machine.client();
    stays(&mut client, &conversation, "recentInput");
    machine.write("hold-leftOver");
    let steps = || fs::read_to_string(machine.path("steps")).unwrap().lines().count();
    let mut seen = 0;
    wait("it has read them", || {
        let before = std::mem::replace(&mut seen, steps());
        thread::sleep(Duration::from_millis(500));
        before == seen
    });
    client.ok(kind::ARCHIVE, json!({"conversation": conversation}));
    machine.remove("hold-leftOver");
    moved(&mut client, &conversation);
    assert_eq!(listed(&mut client)[&conversation]["archived"], true);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn without_its_older_host_everything_waits_until_the_update_is_settled() {
    const UNFINISHED: &str = "The server update is not finished yet. Try again in a moment.";
    let machine = Machine::new();
    let mut old = machine.old();
    let mut client = machine.client_of_old(&machine.path("conversation-host.sock"));
    let conversation = client.create(&machine.project());
    client.send(&conversation, "ask permission");
    let mut log = client.subscribe(&conversation);
    client.until(&mut log, |event| event["type"] == "prompt.requested");
    drop(client);
    machine.set_aside(&old, "old");
    machine.update_is("coldStarting");
    old.kill();
    let rows = machine.rows(FIRST, &conversation);
    let _new = machine.start("new", Setup::default());
    let mut client = machine.client();
    assert_eq!(listed(&mut client).len(), 1);
    let project = machine.project();
    let create = json!({"agent": "scripted", "baseFolder": project, "folder": project});
    let ask = client.post(kind::CREATE, create.clone());
    let said = client.error(kind::SEND, json!({"conversation": conversation, "text": "hello"}));
    assert_eq!(said.1, UNFINISHED);
    let (frame, refused) = client.reply(&ask);
    assert_eq!((frame, &refused["message"]), (kind::ERROR, &json!(UNFINISHED)));
    assert_eq!(machine.rows(FIRST, &conversation), rows);
    assert!(machine.rows(SECOND, &conversation)["conversations"].is_empty());

    let ask = client.post(kind::CREATE, create);
    thread::sleep(Duration::from_millis(500));
    machine.update_is("activated");
    let (frame, created) = client.reply(&ask);
    assert_eq!(frame, kind::OK, "{created}");
    moved(&mut client, &conversation);
    wait("it is resumed", || {
        of_type(&client.subscribe(&conversation), "turn.completed").len() == 2
    });
    thread::sleep(Duration::from_millis(300));
    let log = client.subscribe(&conversation);
    contiguous(&log);
    assert_eq!(of_type(&log, "turn.completed").len(), 2);
    assert_eq!(messages(&log, "ask permission"), 1);
    assert_eq!(listed(&mut client).len(), 2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn move_now_takes_what_is_idle_and_refuses_what_is_busy() {
    let machine = Machine::new();
    let old = machine.old();
    let mut client = machine.client_of_old(&machine.path("conversation-host.sock"));
    let project = machine.project();
    let [one, two, busy] = [(); 3].map(|()| client.create(&project));
    for conversation in [&one, &two] {
        finished(&mut client, conversation, "hello");
    }
    client.send(&busy, "ask permission");
    let mut log = client.subscribe(&busy);
    client.until(&mut log, |event| event["type"] == "prompt.requested");
    drop(client);
    machine.set_aside(&old, "old");
    let _new = machine.start(
        "new",
        Setup {
            quiet: 60_000,
            ..Setup::default()
        },
    );
    let mut client = machine.client();
    for conversation in [&one, &two] {
        stays(&mut client, conversation, "recentInput");
    }
    let socket = machine.path("conversation-host.sock");
    let ask = |conversation: Option<&str>, limit| {
        // Only the server's own program may ask in this way, so it passes for that meanwhile.
        fs::write(machine.path("new.forwards"), "").unwrap();
        let result =
            conversation::move_now(&socket, &|_| Ok(()), conversation, Duration::from_secs(limit));
        machine.remove("new.forwards");
        result
    };
    let result = ask(Some(&one), 60).unwrap();
    assert_eq!((result.moved, result.staying), (vec![one.clone()], vec![]));
    moved(&mut client, &one);
    assert_eq!(listed(&mut client)[&two]["staying"], "recentInput");
    let refused = ask(Some(&busy), 60).unwrap();
    assert!(refused.moved.is_empty());
    assert_eq!(refused.staying[0].conversation, busy);
    assert_eq!(refused.staying[0].staying.as_deref(), Some("awaitingInput"));
    assert!(ask(Some("no-such-conversation"), 60).is_err());
    let result = client.ok(kind::MOVE, json!({"all": true}));
    assert_eq!(result["moved"], json!([two]));
    assert_eq!(result["staying"][0]["conversation"], json!(busy));
    assert_eq!(result["staying"][0]["staying"], "awaitingInput");
    client.error(kind::MOVE, json!({}));
    assert_eq!(ask(None, 0).unwrap_err().kind(), std::io::ErrorKind::TimedOut);
    let after = kept(&client.subscribe(&busy));
    assert!(after.starts_with(&kept(&log)), "nothing of it was touched");
    assert!(of_type(&after, "turn.completed").is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn what_cannot_be_moved_safely_stays_and_says_why() {
    let machine = Machine::new();
    let (old, conversation, _) = one_idle(&machine);
    machine.write("full");
    machine.remove("old.forwards");
    let direct = machine.client_of_old(&machine.aside(&old));
    machine.write("old.forwards");
    let _new = machine.start("new", Setup::default());
    let mut client = machine.client();
    stays(&mut client, &conversation, "clientConnected");
    drop(direct);
    stays(&mut client, &conversation, "lowSpace");
    machine.remove("full");
    moved(&mut client, &conversation);
}

fn pictures(machine: &Machine) -> Vec<Value> {
    (1..=3)
        .map(|number| {
            let path = machine.path(&format!("picture-{number}.png"));
            fs::write(&path, [PNG, &[number]].concat()).unwrap();
            json!({"name": format!("Image {number}"), "path": path})
        })
        .collect()
}

fn same_pictures(machine: &Machine, event: &Value) {
    for (number, image) in (1..=3_u8).zip(event["images"].as_array().unwrap()) {
        assert_eq!(image["name"], format!("Image {number}"));
        let path = Path::new(image["path"].as_str().unwrap());
        assert!(path.starts_with(machine.path("server-images")));
        assert_eq!(fs::read(path).unwrap(), [PNG, &[number]].concat());
    }
    assert_eq!(event["images"].as_array().unwrap().len(), 3);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn images_and_a_file_queued_on_a_busy_conversation_arrive_once_and_survive_the_move() {
    let machine = Machine::new();
    let old = machine.old();
    let mut client = machine.client_of_old(&machine.path("conversation-host.sock"));
    let conversation = client.create(&machine.project());
    client.send(&conversation, "ask permission");
    let mut log = client.subscribe(&conversation);
    client.until(&mut log, |event| event["type"] == "prompt.requested");
    drop(client);
    machine.set_aside(&old, "old");
    let _new = machine.start("new", Setup::default());
    let mut client = machine.client();
    stays(&mut client, &conversation, "awaitingInput");

    let file = machine.path("notes.txt");
    fs::write(&file, "notes").unwrap();
    let text = format!("Look at these\n\n[File 1] is {}", file.display());
    let images = pictures(&machine);
    let body = json!({
        "id": "pictures", "conversation": conversation, "text": text, "images": images,
    });
    let first = client.request(kind::SEND, body.clone());
    assert_eq!(first.0, kind::OK, "{first:?}");
    assert_eq!(client.request(kind::SEND, body.clone()), first);
    // What the client named may go as soon as it has its answer.
    for number in 1..=3 {
        machine.remove(&format!("picture-{number}.png"));
    }
    let mut log = client.subscribe(&conversation);
    let sent = of_type(&log, "message.user")[1]["text"].as_str().unwrap().to_owned();
    assert!(sent.starts_with(&text), "{sent}");
    for number in 1..=3_u8 {
        let marker = format!("[Image {number}] is ");
        let path = sent.lines().find_map(|line| line.strip_prefix(&marker)).unwrap();
        assert_eq!(fs::read(path).unwrap(), [PNG, &[number]].concat());
    }
    // Somebody quotes it, without the images.
    client.send(&conversation, &sent);
    let prompt = of_type(&log, "prompt.requested")[0]["prompt"].clone();
    client.ok(
        kind::ANSWER,
        json!({"conversation": conversation, "prompt": prompt, "decision": {"choice": "allow"}}),
    );
    while of_type(&log, "turn.completed").len() < 3 {
        log.push(client.next_event());
    }
    moved(&mut client, &conversation);
    let log = client.subscribe(&conversation);
    contiguous(&log);
    assert_eq!(of_type(&log, "message.user").len(), 3);
    let quoted = of_type(&log, "message.user")[2];
    assert_eq!((&quoted["text"], &quoted["images"]), (&json!(sent), &Value::Null));
    let shown = of_type(&log, "message.user")[1];
    assert_eq!(shown["text"], text);
    same_pictures(&machine, shown);
    assert_eq!(client.request(kind::SEND, body), first);
    assert_eq!(of_type(&client.subscribe(&conversation), "message.user").len(), 3);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn images_for_an_idle_conversation_move_it_first_and_arrive_as_images() {
    let machine = Machine::new();
    let (_old, conversation, _) = one_idle(&machine);
    let _new = machine.start(
        "new",
        Setup {
            quiet: 60_000,
            ..Setup::default()
        },
    );
    let mut client = machine.client();
    stays(&mut client, &conversation, "recentInput");
    let images = pictures(&machine);
    client.ok(
        kind::SEND,
        json!({"conversation": conversation, "text": "Look", "images": images}),
    );
    assert!(listed(&mut client)[&conversation]["staying"].is_null());
    let log = client.subscribe(&conversation);
    let shown = of_type(&log, "message.user")[1];
    assert_eq!((&shown["text"], &shown["images"]), (&json!("Look"), &json!(images)));
}

/// An update as a person gets it: the release's own host, this server's own program, and the
/// supervisor between them. Only `script/test_old_conversation_host.sh` has all three.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_supervisor_replaces_a_real_release_while_a_conversation_works() {
    let (Some(_), Some(program)) = (
        real_old_host(),
        std::env::var_os("CONVERSATION_TEST_NEW_HOST").map(PathBuf::from),
    ) else {
        return;
    };
    let machine = Machine::new();
    let usual = machine.path("conversation-host.sock");
    let mut old = machine.old();
    let mut client = machine.client_of_old(&usual);
    let project = machine.project();
    let [idle, busy] = [(); 2].map(|()| client.create(&project));
    finished(&mut client, &idle, "hello there");
    client.send(&busy, "ask permission");
    let mut log = client.subscribe(&busy);
    client.until(&mut log, |event| event["type"] == "prompt.requested");
    drop(client);
    let rows = machine.rows(FIRST, &idle);

    let mut paths = Paths::new(&machine.path("terminal.sock"), None).unwrap();
    paths.state = machine.path("state");
    paths.uploads = Some(machine.path("server-images"));
    let (executable, home, log_file) = (
        program.clone(),
        machine.path("."),
        machine.path("new.log"),
    );
    let started = Started::default();
    let pids = Arc::clone(&started.0);
    let mut supervisor = Supervisor::new(
        paths,
        move || Ok(program.clone()),
        move |paths| {
            let child = host_command(&executable, paths)
                .env("HOME", &home)
                .stderr(fs::File::create(&log_file)?)
                .spawn()?;
            pids.lock().unwrap().push(child.id());
            Ok(child)
        },
    );
    let answers = || {
        UnixStream::connect(&usual).is_ok() && machine.aside(&old).exists()
    };
    wait("the new host answers", || {
        supervisor.tick(Instant::now());
        answers()
    });
    let mut client = machine.client_of_old(&usual);
    assert_eq!(listed(&mut client).len(), 2);
    stays(&mut client, &busy, "awaitingInput");
    moved(&mut client, &idle);
    assert_eq!(machine.rows(SECOND, &idle), rows);
    assert!(old.runs());

    let mut log = client.subscribe(&busy);
    let prompt = of_type(&log, "prompt.requested")[0]["prompt"].clone();
    client.ok(
        kind::ANSWER,
        json!({"conversation": busy, "prompt": prompt, "decision": {"choice": "allow"}}),
    );
    client.until(&mut log, |event| event["type"] == "turn.completed");
    moved(&mut client, &busy);
    contiguous(&log);
    old.wait_for_end();
    wait("its socket is tidied away", || !machine.aside(&old).exists());
    finished(&mut client, &busy, "still going");
    supervisor.tick(Instant::now());
    assert_eq!(started.0.lock().unwrap().len(), 1);
}

/// What a person's "Move now" does after a real update, asked of the updated server itself. Only
/// `script/test_old_conversation_host.sh` has both servers.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn move_now_goes_through_the_updated_server_to_what_a_real_release_still_has() {
    let named = |name| std::env::var_os(name).map(PathBuf::from);
    let (Some(release), Some(update), Some(app)) = (
        real_old_host(),
        named("CONVERSATION_TEST_NEW_HOST"),
        named("CONVERSATION_TEST_APP"),
    ) else {
        return;
    };
    const PROMPT: u8 = 0x47;
    const PROGRAM: u8 = 0x48;
    let id = |session: u8| {
        let part = |count: usize| format!("{session:02x}").repeat(count);
        [part(4), part(2), part(2), part(2), part(6)].join("-")
    };
    let machine = Machine::new();
    for folder in ["restore", "restore/conversations"] {
        fs::create_dir(machine.path(folder)).unwrap();
        fs::set_permissions(machine.path(folder), fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::os::unix::fs::symlink("restore/conversations", machine.path("state")).unwrap();
    machine.remove("conversations.build");
    let server = WholeServer {
        root: machine.root.path().to_owned(),
        app,
    };
    let before = server.start(&release, "old.log");
    let usual = machine.path("conversation-host.sock");
    wait("the release's host answers", || UnixStream::connect(&usual).is_ok());
    let shells = [
        server.terminal(PROMPT, "echo is-'ready'\r"),
        server.terminal(PROGRAM, "echo is-'ready'; tail -f /dev/null\r"),
    ];
    let mut client = machine.client_of_old(&usual);
    let project = machine.project();
    let [one, two, working] = [(); 3].map(|()| client.create(&project));
    for conversation in [&one, &two] {
        finished(&mut client, conversation, "hello there");
    }
    let rows = [&one, &two].map(|id| machine.rows(FIRST, id));
    // Each takes some seconds, so it works throughout.
    let turns = 12;
    for turn in 0..turns {
        client.send(&working, &format!("slow {turn}."));
    }
    drop(client);

    // The update: the program is replaced, and what it started goes on.
    before.stop();
    let _after = server.start(&update, "new.log");
    let aside = || {
        fs::read_dir(machine.root.path()).unwrap().flatten().any(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            name.starts_with("conversation-host-") && name.ends_with(".sock")
        })
    };
    wait("the new host answers", || aside() && UnixStream::connect(&usual).is_ok());
    let mut client = machine.client_of_old(&usual);
    assert_eq!(listed(&mut client).len(), 3);
    for conversation in [&one, &two] {
        stays(&mut client, conversation, "recentInput");
    }

    let answer = server.move_now(json!({"conversations": [one, working]}));
    let stays_working = json!({"id": working, "staying": "working"});
    assert_eq!(answer, json!({"sessions": [], "conversations": [{"id": one}, stays_working]}));
    assert!(listed(&mut client)[&one]["staying"].is_null());
    assert_eq!(listed(&mut client)[&two]["staying"], "recentInput", "nobody asked for it");

    let answer = server.move_now(json!({"all": true}));
    assert_eq!(answer["conversations"], json!([{"id": two}, stays_working]), "{answer}");
    for (conversation, rows) in [&one, &two].into_iter().zip(rows) {
        moved(&mut client, conversation);
        assert_eq!(machine.rows(SECOND, conversation), rows);
    }
    moved(&mut client, &working);
    let log = client.subscribe(&working);
    contiguous(&log);
    for turn in 0..turns {
        assert_eq!(messages(&log, &format!("slow {turn}.")), 1);
    }

    let mut sessions = answer["sessions"].as_array().unwrap().clone();
    sessions.sort_by_key(|session| session["id"].to_string());
    let expected = json!([{"id": id(PROMPT)}, {"id": id(PROGRAM), "staying": "programRunning"}]);
    assert_eq!(json!(sessions), expected, "{answer}");
    wait("the idle terminal has moved", || {
        thread::sleep(Duration::from_millis(700));
        server.shell_now(PROMPT).is_some_and(|shell| shell != shells[0])
    });
    assert_eq!(server.shell_now(PROGRAM), Some(shells[1]));
}

/// The hosts a supervisor started, which outlive it by design and not this test.
#[derive(Default)]
struct Started(Arc<std::sync::Mutex<Vec<u32>>>);

impl Drop for Started {
    fn drop(&mut self) {
        for pid in self.0.lock().unwrap().iter() {
            // SAFETY: a plain signal to a process this test started and has not waited for.
            unsafe { libc::kill(*pid as libc::pid_t, libc::SIGKILL) };
        }
    }
}

/// From now on both hosts keep the same log, and a move is only a change of hands.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn hosts_that_share_a_log_hand_over_without_copying() {
    for killed in [None, Some("asked"), Some("served")] {
        let machine = Machine::new();
        let mut old = machine.start(
            "old",
            Setup {
                version: Some("2.0.0"),
                ..Setup::default()
            },
        );
        let mut before = machine.client();
        let project = machine.project();
        let [idle, busy] = [(); 2].map(|()| before.create(&project));
        finished(&mut before, &idle, "hello there");
        before.send(&busy, "ask permission");
        let mut log = before.subscribe(&busy);
        before.until(&mut log, |event| event["type"] == "prompt.requested");
        let rows = machine.rows(SECOND, &idle);
        machine.set_aside(&old, "old");
        let mut new = machine.start(
            "new",
            Setup {
                killed,
                ..Setup::default()
            },
        );
        if killed.is_some() {
            new.wait_for_end();
            new = machine.start("new", Setup::default());
        }
        let mut client = machine.client();
        moved(&mut client, &idle);
        assert_eq!(machine.rows(SECOND, &idle), rows, "{killed:?}");
        stays(&mut client, &busy, "awaitingInput");
        assert_eq!(listed(&mut client)[&busy]["heldBy"], "2.0.0");
        assert_eq!(listed(&mut client).len(), 2);
        // Clients of the older host are sent to the newer one.
        wait("the older host hangs up", || {
            use std::io::Read;
            before.stream.set_nonblocking(true).unwrap();
            matches!(before.stream.read(&mut [0; 4096]), Ok(0))
        });
        let images = pictures(&machine);
        client.ok(
            kind::SEND,
            json!({"conversation": busy, "text": "Look", "images": images}),
        );
        let mut log = client.subscribe(&busy);
        let prompt = of_type(&log, "prompt.requested")[0]["prompt"].clone();
        client.ok(
            kind::ANSWER,
            json!({"conversation": busy, "prompt": prompt, "decision": {"choice": "allow"}}),
        );
        while of_type(&log, "turn.completed").len() < 2 {
            log.push(client.next_event());
        }
        moved(&mut client, &busy);
        contiguous(&log);
        assert_eq!(of_type(&log, "message.user")[1]["images"], json!(images));
        old.wait_for_end();
        finished(&mut client, &busy, "still going");
        assert!(new.runs());
    }
}

/// A second update while the first release still has something running.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_third_host_takes_over_from_both_earlier_ones() {
    for old_dies in [false, true] {
        let machine = Machine::new();
        let mut oldest = machine.old();
        let mut client = machine.client_of_old(&machine.path("conversation-host.sock"));
        let project = machine.project();
        let [idle, oldest_busy] = [(); 2].map(|()| client.create(&project));
        finished(&mut client, &idle, "hello there");
        let ask = |client: &mut Client, conversation: &str| {
            let mut log = client.subscribe(conversation);
            client.send(conversation, "ask permission");
            client.until(&mut log, |event| event["type"] == "prompt.requested");
        };
        ask(&mut client, &oldest_busy);
        drop(client);
        machine.set_aside(&oldest, "old");
        let mut middle = machine.start("middle", Setup::default());
        let mut client = machine.client();
        moved(&mut client, &idle);
        let middle_busy = client.create(&project);
        ask(&mut client, &middle_busy);
        let rows = machine.rows(SECOND, &idle);
        drop(client);

        machine.set_aside(&middle, "middle");
        let mut new = machine.start("new", Setup::default());
        let mut client = machine.client();
        assert_eq!(listed(&mut client).len(), 3);
        moved(&mut client, &idle);
        assert_eq!(machine.rows(SECOND, &idle), rows);
        for conversation in [&oldest_busy, &middle_busy] {
            stays(&mut client, conversation, "awaitingInput");
        }
        if old_dies {
            oldest.kill();
            middle.kill();
        } else {
            for conversation in [&oldest_busy, &middle_busy] {
                let log = client.subscribe(conversation);
                let prompt = of_type(&log, "prompt.requested")[0]["prompt"].clone();
                client.ok(
                    kind::ANSWER,
                    json!({"conversation": conversation, "prompt": prompt,
                        "decision": {"choice": "allow"}}),
                );
            }
        }
        for conversation in [&oldest_busy, &middle_busy] {
            moved(&mut client, conversation);
            let turns = if old_dies { 2 } else { 1 };
            wait("its turns end", || {
                let log = client.subscribe(conversation);
                contiguous(&log);
                assert_eq!(messages(&log, "ask permission"), 1);
                of_type(&log, "turn.completed").len() == turns
            });
        }
        oldest.wait_for_end();
        middle.wait_for_end();
        finished(&mut client, &middle_busy, "still going");
        assert_eq!(listed(&mut client).len(), 3);
        assert!(new.runs());
    }
}
