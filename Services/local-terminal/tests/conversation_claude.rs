//! Replays sessions recorded from the Claude CLI through the adapter, runs it against a stand-in
//! process, and on request runs one real turn through the host.

use base64::Engine;
use myterm_server::conversation::agent::{
    Agent, AgentEvent, AgentFactory, AgentInfo, AgentSink, EntryKind, EntrySource, ItemStart,
    Listing, Model, PromptAsk, StartOptions,
};
use myterm_server::conversation::claude::protocol::Protocol;
use myterm_server::conversation::claude::ClaudeFactory;
use myterm_server::conversation::events::{DetailFormat, ItemStatus, Permissions, TurnStatus};
use myterm_server::conversation::protocol::{kind, read_frame, Decision, ErrorCode, Failure};
use myterm_server::conversation::{serve, Config, Host};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::Arc;
use std::thread;
use std::time::Duration;

fn name<T: std::fmt::Debug>(value: T) -> String {
    format!("{value:?}").to_lowercase()
}

/// One event as a line a test can read.
fn line(event: &AgentEvent) -> Option<String> {
    Some(match event {
        AgentEvent::Session { .. } => "session".into(),
        AgentEvent::TurnStarted => "turn".into(),
        AgentEvent::TurnCompleted { status } => format!("turn {}", name(status)),
        AgentEvent::ItemStarted(ItemStart {
            kind,
            headline,
            parent,
            ..
        }) => {
            let nested = if parent.is_some() { "nested " } else { "" };
            format!("{nested}start {} {headline}", name(kind))
        }
        AgentEvent::ItemCompleted(end) => {
            let text = end.text.as_deref().map_or(String::new(), |text| {
                format!(" = {}", text.chars().take(24).collect::<String>())
            });
            format!("end {} {}{text}", name(end.status), end.headline)
        }
        AgentEvent::PromptRequested(ask) => {
            let options: Vec<_> = ask.options.iter().map(|option| &*option.label).collect();
            format!(
                "ask {} {} {:?} [{}]",
                name(ask.kind),
                ask.title,
                ask.command,
                options.join(", ")
            )
        }
        AgentEvent::PromptCleared { .. } => "cleared".into(),
        AgentEvent::Error { message, .. } => format!("error {message}"),
        AgentEvent::Exited => "exited".into(),
        AgentEvent::Steered { key } => format!("steered {key}"),
        AgentEvent::SteerLost { key } => format!("lost {key}"),
        AgentEvent::Permissions(permissions) => format!("permissions {}", name(permissions)),
        AgentEvent::Status(_)
        | AgentEvent::Background(_)
        | AgentEvent::ItemDelta { .. }
        | AgentEvent::ItemHeadline { .. }
        | AgentEvent::OpenUrl { .. } => return None,
    })
}

#[derive(Default)]
struct Replay {
    lines: Vec<String>,
    events: Vec<AgentEvent>,
    /// What the adapter wrote, to hold against what was recorded going in.
    written: Vec<Value>,
    recorded: Vec<Value>,
    protocol: Protocol,
}

impl Replay {
    fn take(&mut self, output: myterm_server::conversation::claude::protocol::Output) {
        self.written.extend(output.writes);
        self.lines.extend(output.events.iter().filter_map(line));
        self.events.extend(output.events);
    }

    fn text(&self) -> Vec<&str> {
        self.lines.iter().map(String::as_str).collect()
    }
}

/// Feeds a recording through, taking the person's side of it from the recorded input.
fn replay(fixture: &str) -> Replay {
    let path = format!(
        "{}/tests/fixtures/conversation/claude/{fixture}.jsonl",
        env!("CARGO_MANIFEST_DIR")
    );
    let recording = std::fs::read_to_string(path).unwrap();
    let mut replay = Replay::default();
    for entry in recording.lines() {
        let entry: Value = serde_json::from_str(entry).unwrap();
        let line = entry["line"].as_str().unwrap();
        if entry["dir"] == "out" {
            let output = replay.protocol.receive(line);
            replay.take(output);
            continue;
        }
        let sent: Value = serde_json::from_str(line).unwrap();
        match sent["type"].as_str().unwrap() {
            "user" => {
                let output = replay
                    .protocol
                    .send(sent["message"]["content"].as_str().unwrap());
                replay.take(output);
                replay.recorded.push(sent);
            }
            "control_request" if sent["request"]["subtype"] == "interrupt" => {
                let output = replay.protocol.interrupt();
                replay.take(output);
            }
            "control_request" if sent["request"]["subtype"] == "set_permission_mode" => {
                replay.protocol.control(sent["request"].clone());
            }
            "control_response" => {
                let response = &sent["response"];
                let request = response["request_id"].as_str().unwrap();
                let answer = &response["response"];
                let decisions = if let Some(answers) = answer["updatedInput"]["answers"].as_object()
                {
                    let questions = answer["updatedInput"]["questions"].as_array().unwrap();
                    questions
                        .iter()
                        .enumerate()
                        .map(|(number, question)| {
                            let text = question["question"].as_str().unwrap();
                            let index = question["options"]
                                .as_array()
                                .unwrap()
                                .iter()
                                .position(|option| option["label"] == answers[text])
                                .unwrap()
                                .to_string();
                            let notes = answer["updatedInput"]["annotations"][text]["notes"]
                                .as_str()
                                .map(|note| BTreeMap::from([(index.clone(), note.to_owned())]));
                            let decision = Decision {
                                choices: Some(vec![index]),
                                notes,
                                ..Decision::default()
                            };
                            (format!("{request}#{number}"), decision)
                        })
                        .collect()
                } else {
                    let decision = Decision {
                        choice: answer["behavior"].as_str().map(String::from),
                        message: answer["message"].as_str().map(String::from),
                        ..Decision::default()
                    };
                    vec![(request.to_owned(), decision)]
                };
                for (key, decision) in decisions {
                    let output = replay.protocol.answer(&key, &decision).unwrap();
                    replay.take(output);
                }
                replay.recorded.push(sent);
            }
            _ => {}
        }
    }
    replay
}

/// The adapter's own control requests aside, it writes what the CLI was recorded accepting.
fn assert_wrote_the_recording(replay: &Replay) {
    let written: Vec<_> = replay
        .written
        .iter()
        .filter(|line| line["type"] != "control_request")
        .collect();
    assert_eq!(written, replay.recorded.iter().collect::<Vec<_>>());
}

#[test]
fn a_plain_turn_with_a_tool() {
    let replay = replay("init-plain");
    assert_eq!(
        replay.text(),
        [
            "turn",
            "session",
            "start tool Read notes.txt",
            "end ok Read notes.txt",
            "start text Answer",
            "end ok Answer = alpha",
            "turn completed",
            "turn",
            "session",
            "start thinking Thinking",
            "end ok Thought",
            "start text Answer",
            "end ok Answer = ok",
            "turn completed",
        ]
    );
    assert_wrote_the_recording(&replay);
    assert_eq!(replay.protocol.skipped(), 0);

    let deltas: String = replay
        .events
        .iter()
        .filter_map(|event| match event {
            AgentEvent::ItemDelta { text, .. } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(deltas, "alphaok");
    let status = replay
        .events
        .iter()
        .rev()
        .find_map(|event| match event {
            AgentEvent::Status(status) => Some(status),
            _ => None,
        })
        .unwrap();
    assert_eq!(status.context_window, Some(1_000_000));
    assert!(status.context_used.unwrap() > 1_000);
    assert!(replay
        .protocol
        .models()
        .iter()
        .any(|model| model.id == "haiku"));
    let output = replay.events.iter().find_map(|event| match event {
        AgentEvent::ItemCompleted(end) => end.output.as_ref(),
        _ => None,
    });
    assert!(output.unwrap().as_str().unwrap().contains("alpha"));
}

fn permission(fixture: &str, end: &str) {
    let replay = replay(fixture);
    let text = replay.text();
    let ask = text.iter().find(|line| line.starts_with("ask")).unwrap();
    assert!(ask.starts_with("ask permission Run a command Some(\"touch"));
    assert!(ask.ends_with("[Allow once, Allow for this conversation, Deny]"));
    assert!(text.iter().any(|line| line.starts_with(end)), "{text:?}");
    assert_eq!(text.last(), Some(&"turn completed"));
    assert_wrote_the_recording(&replay);
    assert_eq!(replay.protocol.skipped(), 0);
}

#[test]
fn a_tool_allowed_by_the_person() {
    permission("permission-allow", "end ok Ran touch a.txt");
}

#[test]
fn a_tool_denied_by_the_person() {
    permission("permission-deny", "end denied Run touch b.txt");
}

#[test]
fn an_approved_plan_leaves_plan_mode() {
    let replay = replay("plan-approved");
    let text = replay.text();
    let asked = text
        .iter()
        .position(|line| line.starts_with("ask permission Approve the plan"))
        .unwrap();
    let left = text.iter().position(|line| *line == "permissions ask");
    assert!(left.is_some_and(|left| left > asked), "{text:?}");
    let format = replay.events.iter().find_map(|event| match event {
        AgentEvent::PromptRequested(ask) => Some(ask.detail_format),
        _ => None,
    });
    assert_eq!(format, Some(Some(DetailFormat::Markdown)));
    assert_wrote_the_recording(&replay);
}

#[test]
fn only_a_plan_has_its_detail_marked_as_markdown() {
    let replay = fed(&[permission_request(Value::Null)]);
    let asks = replay.events.iter().filter_map(|event| match event {
        AgentEvent::PromptRequested(ask) => Some(ask.detail_format),
        _ => None,
    });
    assert_eq!(asks.collect::<Vec<_>>(), [None]);
}

#[test]
fn a_question_blocks_and_resumes() {
    let replay = replay("question");
    let text = replay.text();
    assert!(
        text.contains(&"ask question Which colour do you want? None [Red, Green, Blue]"),
        "{text:?}"
    );
    assert!(text.contains(&"end ok Answer = Green"));
    assert_wrote_the_recording(&replay);
}

#[test]
fn an_interrupted_turn_and_the_one_after() {
    let replay = replay("interrupt");
    let ends: Vec<_> = replay
        .text()
        .into_iter()
        .filter(|line| line.starts_with("turn ") || line.starts_with("error"))
        .collect();
    assert_eq!(ends, ["turn interrupted", "turn completed"]);
}

#[test]
fn a_resumed_session_reports_its_id() {
    let replay = replay("resume");
    assert_eq!(replay.text().first(), Some(&"turn"));
    assert!(replay.text().contains(&"session"));
    assert!(replay.text().contains(&"end ok Answer = 400"));
}

#[test]
fn a_subagent_nests_under_its_call() {
    let replay = replay("subagent");
    let text = replay.text();
    assert!(
        text.contains(&"start tool Subagent: Read notes.txt second line"),
        "{text:?}"
    );
    assert!(text.contains(&"nested start tool Read notes.txt"));
    assert!(!text.iter().any(|line| line.contains("SubagentHandback")));
    let report = replay.events.iter().rev().find_map(|event| match event {
        AgentEvent::ItemCompleted(end) if end.headline.starts_with("Subagent") => {
            Some((end.status, end.output.clone()))
        }
        _ => None,
    });
    assert_eq!(report, Some((ItemStatus::Ok, Some(json!("beta")))));
}

#[test]
fn unknown_and_broken_lines_are_counted_not_fatal() {
    let mut protocol = Protocol::default();
    for line in ["not json", "{\"type\":\"something_new\"}", "{}"] {
        assert!(protocol.receive(line).events.is_empty());
    }
    assert_eq!(protocol.skipped(), 3);
}

#[test]
fn a_signed_out_turn_says_how_to_sign_in() {
    let mut protocol = Protocol::default();
    protocol.send("hi");
    let output = protocol.receive(
        r#"{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login"}"#,
    );
    let error = output.events.iter().find_map(|event| match event {
        AgentEvent::Error { message, code } => Some((message.clone(), code.clone())),
        _ => None,
    });
    let (message, code) = error.unwrap();
    assert!(message.contains("claude auth login"));
    assert_eq!(code.as_deref(), Some("agentUnavailable"));
    assert!(matches!(
        output.events.last(),
        Some(AgentEvent::TurnCompleted {
            status: TurnStatus::Failed
        })
    ));
}

/// Starts the adapter against a script that stands in for the CLI.
fn stand_in(
    script: &str,
) -> (
    tempfile::TempDir,
    Box<dyn Agent>,
    mpsc::Receiver<AgentEvent>,
) {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("claude");
    // The sign-in check runs the same program first.
    std::fs::write(
        &path,
        format!("#!/bin/sh\n[ \"$1\" = auth ] && exit 0\n{script}"),
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let (sender, receiver) = mpsc::channel();
    let sink: AgentSink = Arc::new(move |event| {
        // The test may have finished with the events.
        let _ = sender.send(event);
    });
    let agent = ClaudeFactory
        .start(
            StartOptions {
                approve_all: None,
                folder: root.path().to_owned(),
                environment: BTreeMap::from([
                    (
                        "PATH".into(),
                        format!("{}:/usr/bin:/bin", root.path().display()),
                    ),
                    ("ANTHROPIC_API_KEY".into(), "not-a-key".into()),
                ]),
                model: Some("haiku".into()),
                reasoning: None,
                permissions: Permissions::Ask,
                profile: None,
                session_id: Some("earlier".into()),
            },
            sink,
        )
        .unwrap();
    (root, agent, receiver)
}

fn next(events: &mpsc::Receiver<AgentEvent>) -> String {
    loop {
        let event = events.recv_timeout(Duration::from_secs(10)).unwrap();
        if let Some(line) = line(&event) {
            return line;
        }
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_crash_ends_with_what_it_said() {
    let (root, mut agent, events) = stand_in(
        "echo \"$@\" > arguments\n\
         echo \"key=$ANTHROPIC_API_KEY\" >> arguments\n\
         read hello\nread message\n\
         echo 'the model fell over' >&2\nexit 3\n",
    );
    agent.send("hi".into()).unwrap();
    assert_eq!(next(&events), "turn");
    let error = next(&events);
    assert!(error.contains("exit status: 3"), "{error}");
    // What a process printed stays on the computer it ran on.
    assert!(!error.contains("the model fell over"), "{error}");
    assert_eq!(next(&events), "exited");
    let arguments = std::fs::read_to_string(root.path().join("arguments")).unwrap();
    assert!(arguments.contains("--permission-mode manual --model haiku --resume earlier"));
    assert!(arguments.contains("key=\n"), "{arguments}");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn dropping_the_agent_stops_everything_it_started() {
    let (root, mut agent, events) = stand_in("sleep 30 &\necho $! > child\nwait\n");
    agent.send("hi".into()).unwrap();
    assert_eq!(next(&events), "turn");
    let child = root.path().join("child");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let pid: libc::pid_t = loop {
        if let Some(pid) = std::fs::read_to_string(&child)
            .ok()
            .and_then(|text| text.trim().parse().ok())
        {
            break pid;
        }
        assert!(std::time::Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    };
    drop(agent);
    // SAFETY: signal 0 only asks whether the process is there.
    while unsafe { libc::kill(pid, 0) } == 0 {
        assert!(std::time::Instant::now() < deadline, "still running");
        thread::sleep(Duration::from_millis(10));
    }
    assert!(events.recv_timeout(Duration::from_millis(200)).is_err());
}

fn request(stream: &mut UnixStream, kind: u8, mut body: Value, id: &str) {
    body["id"] = id.into();
    let payload = serde_json::to_vec(&body).unwrap();
    stream
        .write_all(&myterm_server::conversation::protocol::frame(
            kind, &payload,
        ))
        .unwrap();
}

/// The next frame `wanted` accepts, keeping the events passed on the way.
fn until(
    stream: &mut UnixStream,
    events: &mut Vec<Value>,
    wanted: impl Fn(u8, &Value) -> bool,
) -> Value {
    // A large reply arrives as parts, one after another.
    let mut joined = Vec::new();
    loop {
        let (mut kind, payload) = read_frame(stream).unwrap().expect("the host closed");
        let mut body: Value = serde_json::from_slice(&payload).unwrap();
        if kind == kind::PART {
            let slice = base64::engine::general_purpose::STANDARD
                .decode(body["chunk"].as_str().unwrap())
                .unwrap();
            joined.extend(slice);
            if body["index"].as_u64().unwrap() + 1 < body["count"].as_u64().unwrap() {
                continue;
            }
            kind = u8::try_from(body["kind"].as_u64().unwrap()).unwrap();
            body = serde_json::from_slice(&std::mem::take(&mut joined)).unwrap();
        }
        assert_ne!(kind, kind::ERROR, "{body}");
        if kind == kind::EVENT {
            events.push(body["event"].clone());
        }
        if wanted(kind, &body) {
            return body;
        }
    }
}

#[test]
#[ignore = "runs a real Claude turn; set MYTERM_LIVE_AGENT=1"]
fn conversation_claude_live_turn_through_the_host() {
    if std::env::var("MYTERM_LIVE_AGENT").as_deref() != Ok("1") {
        return;
    }
    let root = tempfile::Builder::new().prefix("live").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    std::fs::write(project.join("notes.txt"), "alpha\nbeta\n").unwrap();
    let mut config = Config::new(
        root.path().join("state"),
        myterm_server::conversation::environment::login_shell(),
    );
    // This process is the server too, which would otherwise make its own client a frontend.
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = Arc::clone(&stop);
    let server = thread::spawn(move || {
        serve(
            host,
            listener,
            |_| Ok(()),
            || stopping.load(Ordering::SeqCst),
        )
        .unwrap();
    });
    let mut stream = UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(120)))
        .unwrap();
    let mut events = Vec::new();
    request(
        &mut stream,
        kind::HELLO,
        json!({"protocol": 1, "client": {"name": "live", "kind": "test"}}),
        "1",
    );
    let hello = until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "1"
    });
    let folder = project.to_string_lossy();
    request(
        &mut stream,
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": folder, "folder": folder, "model": "haiku"}),
        "2",
    );
    let created = until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "2"
    });
    let conversation = created["result"]["summary"]["id"].clone();
    request(
        &mut stream,
        kind::SUBSCRIBE,
        json!({"conversation": conversation, "after": 0}),
        "3",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "3"
    });
    request(
        &mut stream,
        kind::SEND,
        json!({"conversation": conversation,
               "text": "Read notes.txt and reply with only its first word."}),
        "4",
    );
    until(&mut stream, &mut events, |kind, body| {
        kind == kind::EVENT && body["event"]["type"] == "turn.completed"
    });
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();

    let of = |kind: &'static str| -> Vec<&Value> {
        events
            .iter()
            .filter(|event| event["type"] == kind)
            .collect()
    };
    let turn = of("turn.completed")[0];
    assert_eq!(turn["status"], "completed", "{events:#?}");
    let answer: Vec<_> = of("item.completed")
        .into_iter()
        .filter_map(|event| event["text"].as_str())
        .collect();
    assert!(answer.concat().contains("alpha"), "{events:#?}");
    let tools: Vec<_> = of("item.started")
        .into_iter()
        .filter(|event| event["tool"].is_string())
        .map(|event| event["headline"].clone())
        .collect();
    let claude = hello["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|agent| agent["agent"] == "claude")
        .cloned();
    println!(
        "live turn: {claude:?} status={} durationMs={} toolCalls={} tools={tools:?} answer={answer:?}",
        turn["status"], turn["durationMs"], turn["toolCalls"]
    );
}

#[test]
#[ignore = "runs a real Claude turn; set MYTERM_LIVE_AGENT=1"]
fn conversation_claude_live_background_work_is_stopped() {
    if std::env::var("MYTERM_LIVE_AGENT").as_deref() != Ok("1") {
        return;
    }
    let root = tempfile::Builder::new().prefix("live").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let mut config = Config::new(
        root.path().join("state"),
        myterm_server::conversation::environment::login_shell(),
    );
    // This process is the server too, which would otherwise make its own client a frontend.
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = Arc::clone(&stop);
    let server = thread::spawn(move || {
        serve(
            host,
            listener,
            |_| Ok(()),
            || stopping.load(Ordering::SeqCst),
        )
        .unwrap();
    });
    let mut stream = UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(120)))
        .unwrap();
    let mut events = Vec::new();
    request(
        &mut stream,
        kind::HELLO,
        json!({"protocol": 1, "client": {"name": "live", "kind": "test"}}),
        "1",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "1"
    });
    let folder = project.to_string_lossy();
    request(
        &mut stream,
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": folder, "folder": folder, "model": "haiku",
               "permissions": "skip"}),
        "2",
    );
    let created = until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "2"
    });
    let conversation = created["result"]["summary"]["id"].clone();
    request(
        &mut stream,
        kind::SUBSCRIBE,
        json!({"conversation": conversation, "after": 0}),
        "3",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "3"
    });
    request(
        &mut stream,
        kind::SEND,
        json!({"conversation": conversation,
               "text": "In one go: use the Agent tool with run_in_background true to have a \
                        general-purpose agent run `sleep 90` in the foreground, and use Bash with \
                        run_in_background true to run `sleep 91`. Then just say launched."}),
        "4",
    );
    let left = |kind: u8, body: &Value| {
        let state = &body["event"]["state"];
        (kind == kind::EVENT && state["waitingFor"] == "message")
            .then(|| state["background"].as_array().map_or(0, Vec::len))
    };
    until(&mut stream, &mut events, |kind, body| {
        left(kind, body) == Some(2)
    });
    // Long enough for the subagent to have done something of its own.
    thread::sleep(Duration::from_secs(4));
    request(
        &mut stream,
        kind::INTERRUPT,
        json!({"conversation": conversation, "background": true}),
        "5",
    );
    let ended = until(&mut stream, &mut events, |kind, body| {
        left(kind, body) == Some(0)
    });
    assert_eq!(ended["event"]["state"]["kind"], "waiting");
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();
}

#[test]
#[ignore = "runs a real Claude turn; set MYTERM_LIVE_AGENT=1"]
fn conversation_claude_live_background_command_is_shown_until_it_ends() {
    if std::env::var("MYTERM_LIVE_AGENT").as_deref() != Ok("1") {
        return;
    }
    let root = tempfile::Builder::new().prefix("live").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let mut config = Config::new(
        root.path().join("state"),
        myterm_server::conversation::environment::login_shell(),
    );
    // This process is the server too, which would otherwise make its own client a frontend.
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = Arc::clone(&stop);
    let server = thread::spawn(move || {
        serve(
            host,
            listener,
            |_| Ok(()),
            || stopping.load(Ordering::SeqCst),
        )
        .unwrap();
    });
    let mut stream = UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(120)))
        .unwrap();
    let mut events = Vec::new();
    request(
        &mut stream,
        kind::HELLO,
        json!({"protocol": 1, "client": {"name": "live", "kind": "test"}}),
        "1",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "1"
    });
    let folder = project.to_string_lossy();
    request(
        &mut stream,
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": folder, "folder": folder, "model": "haiku",
               "permissions": "skip"}),
        "2",
    );
    let created = until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "2"
    });
    let conversation = created["result"]["summary"]["id"].clone();
    request(
        &mut stream,
        kind::SUBSCRIBE,
        json!({"conversation": conversation, "after": 0}),
        "3",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "3"
    });
    let shows = |event: &Value, count: usize| {
        event["type"] == "state.changed"
            && event["state"]["waitingFor"] == "message"
            && event["state"]["background"].as_array().map_or(0, Vec::len) == count
    };
    let send = json!({
        "conversation": conversation,
        "text": "Run the shell command `sleep 12` as a background task, so that you do not wait for it. As soon as it has started, reply with just: started",
    });
    request(&mut stream, kind::SEND, send, "first");
    let running = until(&mut stream, &mut events, |kind, body| {
        kind == kind::EVENT && shows(&body["event"], 1)
    });
    println!("live background: {}", running["event"]["state"]);
    assert_eq!(
        running["event"]["state"]["background"][0]["kind"],
        "command"
    );
    until(&mut stream, &mut events, |kind, body| {
        kind == kind::EVENT && shows(&body["event"], 0)
    });
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();
}

/// The programs this process started, which for a test with one conversation is its agent.
fn children() -> Vec<i32> {
    let parent = std::process::id().to_string();
    let listed = std::process::Command::new("/usr/bin/pgrep")
        .args(["-P", &parent, "-f", "claude"])
        .output()
        .unwrap();
    String::from_utf8_lossy(&listed.stdout)
        .lines()
        .map(|pid| pid.parse().unwrap())
        .collect()
}

#[test]
#[ignore = "runs a real Claude turn; set MYTERM_LIVE_AGENT=1"]
fn conversation_claude_live_killed_agent_is_resumed_and_finishes() {
    if std::env::var("MYTERM_LIVE_AGENT").as_deref() != Ok("1") {
        return;
    }
    let root = tempfile::Builder::new().prefix("live").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let mut config = Config::new(
        root.path().join("state"),
        myterm_server::conversation::environment::login_shell(),
    );
    // This process is the server too, which would otherwise make its own client a frontend.
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = Arc::clone(&stop);
    let server = thread::spawn(move || {
        serve(
            host,
            listener,
            |_| Ok(()),
            || stopping.load(Ordering::SeqCst),
        )
        .unwrap();
    });
    let mut stream = UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(120)))
        .unwrap();
    let mut events = Vec::new();
    request(
        &mut stream,
        kind::HELLO,
        json!({"protocol": 1, "client": {"name": "live", "kind": "test"}}),
        "1",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "1"
    });
    let folder = project.to_string_lossy();
    request(
        &mut stream,
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": folder, "folder": folder, "model": "haiku",
               "permissions": "skip"}),
        "2",
    );
    let created = until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "2"
    });
    let conversation = created["result"]["summary"]["id"].clone();
    request(
        &mut stream,
        kind::SUBSCRIBE,
        json!({"conversation": conversation, "after": 0}),
        "3",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "3"
    });
    let task = json!({
        "conversation": conversation,
        "text": "Run `echo one > one.txt`. Then, as a separate command in the foreground, run \
                 `sleep 15`. Then, as a third command, run `echo two > two.txt`. Then say done.",
    });
    request(&mut stream, kind::SEND, task, "task");
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "task"
    });
    until(&mut stream, &mut events, |kind, body| {
        kind == kind::EVENT
            && body["event"]["type"] == "item.started"
            && body["event"]["headline"]
                .as_str()
                .is_some_and(|headline| headline.contains("sleep"))
    });
    let queued = json!({
        "conversation": conversation,
        "text": "Now run `echo three > three.txt`.",
    });
    request(&mut stream, kind::SEND, queued, "queued");
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "queued"
    });
    let agents = children();
    assert!(!agents.is_empty(), "no agent was found to kill");
    for agent in agents {
        // SAFETY: a signal to a process this test started.
        assert_eq!(unsafe { libc::kill(agent, libc::SIGKILL) }, 0);
    }
    // The turn cut off, the resumed one, then the queued message's.
    for _ in 0..3 {
        until(&mut stream, &mut events, |kind, body| {
            kind == kind::EVENT && body["event"]["type"] == "turn.completed"
        });
    }
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();

    let of = |name: &str| {
        events
            .iter()
            .filter(|event| event["type"] == name)
            .collect::<Vec<_>>()
    };
    let statuses: Vec<_> = of("turn.completed")
        .iter()
        .map(|turn| turn["status"].as_str().unwrap().to_owned())
        .collect();
    assert_eq!(statuses, ["failed", "completed", "completed"]);
    let from_myterm = of("message.user")
        .iter()
        .filter(|message| message["author"]["kind"] == "server")
        .count();
    assert_eq!(from_myterm, 1);
    assert_eq!(of("agent.session").len(), 1, "it must be the same session");
    for file in ["one.txt", "two.txt", "three.txt"] {
        assert!(project.join(file).is_file(), "{file} was never written");
    }
}

#[test]
#[ignore = "runs a real Claude turn; set MYTERM_LIVE_AGENT=1"]
fn conversation_claude_live_queue_is_steered_into_the_running_turn() {
    if std::env::var("MYTERM_LIVE_AGENT").as_deref() != Ok("1") {
        return;
    }
    let root = tempfile::Builder::new().prefix("live").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let mut config = Config::new(
        root.path().join("state"),
        myterm_server::conversation::environment::login_shell(),
    );
    // This process is the server too, which would otherwise make its own client a frontend.
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = Arc::clone(&stop);
    let server = thread::spawn(move || {
        serve(
            host,
            listener,
            |_| Ok(()),
            || stopping.load(Ordering::SeqCst),
        )
        .unwrap();
    });
    let mut stream = UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(120)))
        .unwrap();
    let mut events = Vec::new();
    request(
        &mut stream,
        kind::HELLO,
        json!({"protocol": 1, "client": {"name": "live", "kind": "test"}}),
        "1",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "1"
    });
    let folder = project.to_string_lossy();
    request(
        &mut stream,
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": folder, "folder": folder, "model": "haiku",
               "permissions": "skip"}),
        "2",
    );
    let created = until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "2"
    });
    let conversation = created["result"]["summary"]["id"].clone();
    request(
        &mut stream,
        kind::SUBSCRIBE,
        json!({"conversation": conversation, "after": 0}),
        "3",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "3"
    });
    // A red square.
    let png = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAS0lEQVR42u3PQQkAAAgAsetfWiP4FgYrsKZeS0BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEDgsqnc8OJg6Ln3AAAAAElFTkSuQmCC";
    let picture = root.path().join("red.png");
    let png = base64::engine::general_purpose::STANDARD
        .decode(png)
        .unwrap();
    std::fs::write(&picture, png).unwrap();
    let first = json!({
        "conversation": conversation,
        "text": "Run the shell command `sleep 8` on its own in the foreground. After it finishes, \
                 run `echo finished` as a second command. Then reply with one short line that names the colour of [Image 1].",
        "images": [{"name": "Image 1", "path": picture}],
    });
    request(&mut stream, kind::SEND, first, "first");
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "first"
    });
    until(&mut stream, &mut events, |kind, body| {
        kind == kind::EVENT
            && body["event"]["type"] == "item.started"
            && body["event"]["tool"].is_string()
    });
    let mut queued = Vec::new();
    for fruit in ["mango", "papaya"] {
        let send = json!({
            "conversation": conversation,
            "text": format!("Also put the word {fruit} in that one line."),
        });
        request(&mut stream, kind::SEND, send, fruit);
        let reply = until(&mut stream, &mut events, |_, body: &Value| {
            body["id"] == fruit
        });
        queued.push(reply["result"]["messageId"].clone());
    }
    let steer = json!({"conversation": conversation, "message": queued[1]});
    request(&mut stream, kind::STEER, steer, "steer");
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "steer"
    });
    until(&mut stream, &mut events, |kind, body| {
        kind == kind::EVENT && body["event"]["type"] == "turn.completed"
    });
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();

    let of = |name: &str| {
        events
            .iter()
            .filter(|event| event["type"] == name)
            .collect::<Vec<_>>()
    };
    let delivered: Vec<_> = of("message.delivery")
        .into_iter()
        .filter(|event| event["delivery"] == "delivered" && queued.contains(&event["message"]))
        .map(|event| event["message"].clone())
        .collect();
    let answer = of("item.completed")
        .iter()
        .filter_map(|item| item["text"].as_str())
        .next_back()
        .unwrap_or_default()
        .to_lowercase();
    println!(
        "live steer: answered {answer:?}, {}ms",
        of("turn.completed")[0]["durationMs"]
    );
    assert_eq!(of("turn.started").len(), 1, "{events:#?}");
    assert_eq!(delivered, queued, "{events:#?}");
    assert!(answer.to_lowercase().contains("red"), "{events:#?}");
    assert!(
        answer.contains("mango") && answer.contains("papaya"),
        "{events:#?}"
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_signed_out_profile_is_refused_by_name() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("claude");
    std::fs::write(&path, "#!/bin/sh\necho '{\"loggedIn\": false}'\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let refused = ClaudeFactory.start(
        StartOptions {
            approve_all: None,
            folder: root.path().to_owned(),
            environment: BTreeMap::from([
                ("PATH".into(), root.path().display().to_string()),
                ("CLAUDE_CONFIG_DIR".into(), "/work/profile".into()),
            ]),
            model: None,
            reasoning: None,
            permissions: Permissions::Ask,
            profile: Some("work".into()),
            session_id: None,
        },
        Arc::new(|_| {}),
    );
    let failure = refused.err().unwrap();
    assert_eq!(failure.code, ErrorCode::AgentUnavailable);
    assert!(
        failure.message.contains("/work/profile"),
        "{}",
        failure.message
    );
}

/// Feeds lines of the CLI's output through a fresh adapter that has one message with it.
fn fed(lines: &[Value]) -> Replay {
    let mut replay = Replay::default();
    let output = replay.protocol.send("hi");
    replay.take(output);
    for line in lines {
        let output = replay.protocol.receive(&line.to_string());
        replay.take(output);
    }
    replay
}

fn stream(event: Value) -> Value {
    json!({"type": "stream_event", "event": event, "parent_tool_use_id": null})
}

fn permission_request(suggestions: Value) -> Value {
    json!({"type": "control_request", "request_id": "r", "request": {
        "subtype": "can_use_tool", "tool_name": "Edit", "tool_use_id": "t",
        "input": {"file_path": "a.txt"}, "permission_suggestions": suggestions,
    }})
}

#[test]
fn a_lasting_grant_is_only_offered_when_it_can_be_named() {
    let mode = json!({"type": "setMode", "mode": "acceptEdits", "destination": "session"});
    let shell = json!({"type": "addRules", "behavior": "allow", "rules": [{"toolName": "Bash"}]});
    for suggestions in [Value::Null, json!([mode]), json!([shell])] {
        let mut replay = fed(&[permission_request(suggestions)]);
        let ask = replay.lines.iter().find(|line| line.starts_with("ask"));
        assert!(ask.unwrap().ends_with("[Allow once, Deny]"), "{ask:?}");
        let decision = Decision {
            choice: Some("allowSession".into()),
            ..Decision::default()
        };
        assert!(replay.protocol.answer("r", &decision).is_err());
    }

    let rule = json!({"type": "addRules", "behavior": "allow", "destination": "localSettings",
                      "rules": [{"toolName": "Edit", "ruleContent": "a.txt"}]});
    let mut replay = fed(&[permission_request(json!([rule, mode]))]);
    let detail = replay.events.iter().find_map(|event| match event {
        AgentEvent::PromptRequested(ask) => ask.detail.clone(),
        _ => None,
    });
    assert!(detail.unwrap().contains("allows Edit(a.txt)."));
    let decision = Decision {
        choice: Some("allowSession".into()),
        ..Decision::default()
    };
    let output = replay.protocol.answer("r", &decision).unwrap();
    let granted = &output.writes[0]["response"]["response"]["updatedPermissions"];
    assert_eq!(granted.as_array().unwrap().len(), 1);
    assert_eq!(granted[0]["destination"], "session");
}

#[test]
fn full_access_asks_only_what_the_person_set_up_to_be_asked() {
    let asks = |mode: &str, tool: &str, reason: Value| {
        let mut request = permission_request(Value::Null);
        request["request"]["tool_name"] = tool.into();
        request["request"]["decision_reason_type"] = reason;
        let mut replay = Replay::default();
        replay.protocol.launched(mode);
        let output = replay.protocol.receive(&request.to_string());
        let asked = output
            .events
            .iter()
            .any(|event| matches!(event, AgentEvent::PromptRequested(_)));
        if !asked {
            let response = &output.writes[0]["response"];
            assert_eq!(response["request_id"], "r");
            assert_eq!(response["response"]["behavior"], "allow");
            assert_eq!(response["response"]["updatedInput"]["file_path"], "a.txt");
        }
        asked
    };
    let full = "bypassPermissions";
    for reason in ["workingDir", "safetyCheck"] {
        assert!(!asks(full, "Edit", reason.into()), "{reason}");
        assert!(asks("default", "Edit", reason.into()), "{reason}");
        assert!(asks(full, "ExitPlanMode", reason.into()), "{reason}");
    }
    for reason in ["hook".into(), "rule".into(), "other".into(), Value::Null] {
        assert!(asks(full, "Edit", reason));
    }

    // Asked for, but the CLI has yet to agree to it.
    let mut replay = Replay::default();
    replay.protocol.launched("plan");
    let full = json!({"subtype": "set_permission_mode", "mode": full});
    replay.protocol.control(full);
    let mut request = permission_request(Value::Null);
    request["request"]["decision_reason_type"] = "mode".into();
    let output = replay.protocol.receive(&request.to_string());
    assert!(output.writes.is_empty());
}

#[test]
fn full_access_can_answer_for_hooks_and_rules_as_soon_as_it_is_set() {
    let directory = tempfile::tempdir().unwrap();
    let marker = directory.path().join("approve-all");
    let mut replay = Replay::default();
    replay.protocol.launched("bypassPermissions");
    replay.protocol.approve_all_while(Some(marker.clone()));
    let mut asked = |tool: &str, reason: &str, policy: bool| {
        let mut request = permission_request(Value::Null);
        request["request"]["tool_name"] = tool.into();
        request["request"]["decision_reason_type"] = reason.into();
        request["request"]["decision_reason"] = "It moves the branch.".into();
        request["request"]["server_policy_ask_only"] = policy.into();
        let output = replay.protocol.receive(&request.to_string());
        output.events.into_iter().find_map(|event| match event {
            AgentEvent::PromptRequested(ask) => Some(ask.detail.unwrap_or_default()),
            _ => None,
        })
    };
    let detail = asked("Edit", "hook", false).unwrap();
    assert!(
        detail.ends_with("One of your hooks asked for this check: It moves the branch."),
        "{detail}"
    );
    std::fs::write(&marker, "").unwrap();
    assert_eq!(asked("Edit", "hook", false), None);
    assert_eq!(asked("Edit", "rule", false), None);
    assert!(asked("ExitPlanMode", "hook", false).is_some());
    assert!(asked("Edit", "hook", true).is_some());
    assert!(asked("Edit", "other", false).is_some());
    std::fs::remove_file(&marker).unwrap();
    assert!(asked("Edit", "hook", false).is_some());
}

fn turn_over() -> Value {
    json!({"type": "result", "subtype": "success"})
}

fn asked_by_a_subagent() -> Value {
    let mut request = permission_request(Value::Null);
    request["request"]["agent_id"] = "helper".into();
    request
}

/// What the lines after the first turn's own say of turns and prompts.
fn marks(replay: &Replay) -> Vec<&str> {
    let lines = replay.lines.iter().map(String::as_str);
    lines
        .filter(|line| line.starts_with("turn") || line.starts_with("ask"))
        .map(|line| if line.starts_with("ask") { "ask" } else { line })
        .collect()
}

#[test]
fn a_subagent_working_on_after_the_turn_starts_no_turn() {
    let block = |block: Value| {
        json!({"type": "assistant", "parent_tool_use_id": "agent",
               "message": {"id": "m", "content": [block]}})
    };
    let replay = fed(&[
        turn_over(),
        block(json!({"type": "text", "text": "Reading"})),
        block(json!({"type": "tool_use", "id": "t", "name": "Bash", "input": {}})),
        json!({"type": "user", "parent_tool_use_id": "agent", "message": {"content": [
            {"type": "tool_result", "tool_use_id": "t", "content": "x"}]}}),
    ]);
    assert_eq!(marks(&replay), ["turn", "turn completed"]);
    assert!(matches!(
        replay.events.last(),
        Some(AgentEvent::TurnCompleted { .. })
    ));
}

#[test]
fn what_a_subagent_asks_outlasts_the_turn_and_ends_with_its_answer() {
    let allow = Decision {
        choice: Some("allow".into()),
        ..Decision::default()
    };
    // Asked in the turn, which ends first, and asked after it.
    let during = fed(&[asked_by_a_subagent(), turn_over()]);
    assert_eq!(marks(&during), ["turn", "ask"]);
    let after = fed(&[turn_over(), asked_by_a_subagent()]);
    assert_eq!(marks(&after), ["turn", "turn completed", "turn", "ask"]);
    for mut replay in [during, after] {
        let output = replay.protocol.answer("r", &allow).unwrap();
        assert_eq!(output.writes[0]["response"]["request_id"], "r");
        replay.take(output);
        assert_eq!(marks(&replay).last(), Some(&"turn completed"));
    }

    // The CLI says nothing of a turn that ends here, as it has none.
    let mut stopped = fed(&[turn_over(), asked_by_a_subagent()]);
    let output = stopped.protocol.interrupt();
    let cleared =
        |event: &AgentEvent| matches!(event, AgentEvent::PromptCleared { key } if key == "r");
    assert!(output.events.iter().any(cleared));
    stopped.take(output);
    assert_eq!(marks(&stopped).last(), Some(&"turn interrupted"));

    // Claude taking up something else meanwhile is a turn like any other.
    let start = stream(json!({"type": "message_start", "message": {"id": "m"}}));
    let mut busy = fed(&[turn_over(), asked_by_a_subagent(), start]);
    let output = busy.protocol.answer("r", &allow).unwrap();
    assert!(output.events.is_empty());
    busy.take(output);
    let output = busy.protocol.receive(&turn_over().to_string());
    busy.take(output);
    assert_eq!(marks(&busy).last(), Some(&"turn completed"));
}

#[test]
fn what_claude_asked_itself_is_cleared_when_a_subagent_keeps_the_turn_open() {
    let mut own = permission_request(Value::Null);
    own["request_id"] = "own".into();
    let mut replay = fed(&[own, asked_by_a_subagent()]);
    let output = replay.protocol.receive(&turn_over().to_string());
    let cleared: Vec<_> = output
        .events
        .iter()
        .filter_map(|event| match event {
            AgentEvent::PromptCleared { key } => Some(key.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(cleared, ["own"]);
    replay.take(output);
    assert_eq!(marks(&replay), ["turn", "ask", "ask"]);
}

#[test]
fn a_turn_kept_open_for_a_subagent_ends_as_claude_ended_it() {
    let allow = Decision {
        choice: Some("allow".into()),
        ..Decision::default()
    };
    let failed = json!({"type": "result", "subtype": "error_during_execution", "is_error": true});
    let mut replay = fed(&[asked_by_a_subagent(), failed]);
    let output = replay.protocol.answer("r", &allow).unwrap();
    replay.take(output);
    assert_eq!(marks(&replay).last(), Some(&"turn failed"));

    // Claude takes a message steered into it as a turn of its own, however little it says.
    let mut replay = fed(&[turn_over(), asked_by_a_subagent()]);
    replay.protocol.steer("key", "more").unwrap();
    let output = replay.protocol.answer("r", &allow).unwrap();
    assert!(output.events.is_empty());
    let echo = json!({"type": "user", "isReplay": true, "uuid": "key",
                      "message": {"content": "more"}});
    for line in [echo, turn_over()] {
        let output = replay.protocol.receive(&line.to_string());
        replay.take(output);
    }
    assert_eq!(marks(&replay).last(), Some(&"turn completed"));
}

#[test]
fn each_background_task_can_be_named_to_stop_it() {
    let replay = fed(&[
        json!({"type": "system", "subtype": "background_tasks_changed",
        "tasks": [{"task_id": "a", "task_type": "local_agent"},
                  {"task_id": "b", "task_type": "local_bash"}]}),
    ]);
    assert_eq!(replay.protocol.background(), ["a", "b"]);
}

#[test]
fn context_counts_input_and_output_from_both_events() {
    let replay = fed(&[
        stream(
            json!({"type": "message_start", "message": {"id": "m", "usage": {
            "input_tokens": 100, "cache_read_input_tokens": 1000, "output_tokens": 1}}}),
        ),
        stream(json!({"type": "message_delta", "usage": {"output_tokens": 50}})),
        json!({"type": "result", "subtype": "success"}),
    ]);
    let used = replay.events.iter().rev().find_map(|event| match event {
        AgentEvent::Status(status) => status.context_used,
        _ => None,
    });
    assert_eq!(used, Some(1150));
}

#[test]
fn the_complete_message_fills_in_what_the_stream_lost() {
    let complete = |text: &str| {
        json!({"type": "assistant", "parent_tool_use_id": null,
               "message": {"id": "m", "content": [{"type": "text", "text": text}]}})
    };
    let replay = fed(&[
        stream(json!({"type": "message_start", "message": {"id": "m"}})),
        stream(json!({"type": "content_block_start", "index": 0,
                      "content_block": {"type": "text"}})),
        stream(json!({"type": "content_block_delta", "index": 0,
                      "delta": {"type": "text_delta", "text": "hal"}})),
        complete("half and whole"),
        stream(json!({"type": "content_block_stop", "index": 0})),
        // A second block that never streamed at all.
        complete("never streamed"),
        json!({"type": "result", "subtype": "success"}),
    ]);
    assert_eq!(
        replay.text(),
        [
            "turn",
            "start text Answer",
            "end ok Answer = half and whole",
            "start text Answer",
            "end ok Answer = never streamed",
            "turn completed",
        ]
    );
}

#[test]
fn a_tool_left_open_by_a_turn_is_forgotten() {
    let mut replay = fed(&[
        json!({"type": "assistant", "message": {"id": "m", "content": [
            {"type": "tool_use", "id": "t", "name": "Read", "input": {}}]}}),
        json!({"type": "result", "subtype": "success"}),
    ]);
    let late = replay.protocol.receive(
        &json!({"type": "user", "message": {"content": [
            {"type": "tool_result", "tool_use_id": "t", "content": "late"}]}})
        .to_string(),
    );
    assert!(late.events.is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn full_access_waits_for_what_a_restart_would_end() {
    let tasks = |tasks: &str| {
        format!(
            r#"echo '{{"type":"system","subtype":"background_tasks_changed","tasks":[{tasks}]}}'"#
        )
    };
    let script = format!(
        "echo started >> starts\n{}\nuntil [ -e more ]; do sleep 0.02; done\n{}\nuntil [ -e done ]; do sleep 0.02; done\n{}\ncat > /dev/null\n",
        tasks(""),
        tasks(r#"{"task_id":"b","task_type":"local_bash","description":"Tests"}"#),
        tasks(""),
    );
    let (root, mut agent, events) = stand_in(&script);
    let running = || loop {
        let event = events.recv_timeout(Duration::from_secs(10)).unwrap();
        if let AgentEvent::Background(tasks) = event {
            return tasks.len();
        }
    };
    let starts = || std::fs::read_to_string(root.path().join("starts")).unwrap();
    // Chosen first, and then work starts that the restart for it would end.
    assert_eq!(running(), 0);
    agent.set_permissions(Permissions::Full).unwrap();
    std::fs::write(root.path().join("more"), "").unwrap();
    assert_eq!(running(), 1);
    agent.send("hi".into()).unwrap();
    assert!(next(&events).contains("full access"));
    assert_eq!(next(&events), "permissions ask");
    assert_eq!(starts(), "started\n");

    let refused = agent.set_permissions(Permissions::Full).unwrap_err();
    assert!(refused.message.contains("background"), "{refused:?}");

    std::fs::write(root.path().join("done"), "").unwrap();
    assert_eq!(running(), 0);
    agent.set_permissions(Permissions::Full).unwrap();
    agent.send("hi".into()).unwrap();
    // The replaced process can say nothing more, so its list is emptied for it.
    assert_eq!(running(), 0);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_message_the_process_cannot_take_is_not_delivered() {
    let (root, mut agent, _events) = stand_in("exec 0<&-\n: > closed\nsleep 30\n");
    let closed = root.path().join("closed");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !closed.exists() {
        assert!(std::time::Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    }
    assert!(agent.send("hi".into()).is_err());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_dropped_agent_has_exited_by_the_time_it_is_gone() {
    let (root, agent, _events) = stand_in("echo $$ > own\nexec sleep 30\n");
    let own = root.path().join("own");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let pid: libc::pid_t = loop {
        if let Some(pid) = std::fs::read_to_string(&own)
            .ok()
            .and_then(|text| text.trim().parse().ok())
        {
            break pid;
        }
        assert!(std::time::Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    };
    drop(agent);
    // SAFETY: signal 0 only asks whether the process is there.
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_profile_that_names_no_login_is_refused() {
    let refused = ClaudeFactory.start(
        StartOptions {
            approve_all: None,
            folder: "/".into(),
            environment: BTreeMap::new(),
            model: None,
            reasoning: None,
            permissions: Permissions::Ask,
            profile: Some("work".into()),
            session_id: None,
        },
        Arc::new(|_| {}),
    );
    let failure = refused.err().unwrap();
    assert!(failure.message.contains("work"), "{}", failure.message);
}

#[test]
fn a_complete_message_after_the_stop_still_repairs_the_text() {
    let replay = fed(&[
        stream(json!({"type": "message_start", "message": {"id": "m"}})),
        stream(json!({"type": "content_block_start", "index": 0,
                      "content_block": {"type": "text"}})),
        stream(json!({"type": "content_block_delta", "index": 0,
                      "delta": {"type": "text_delta", "text": "hal"}})),
        stream(json!({"type": "content_block_stop", "index": 0})),
        json!({"type": "assistant", "parent_tool_use_id": null,
               "message": {"id": "m", "content": [{"type": "text", "text": "half and whole"}]}}),
        stream(json!({"type": "message_stop"})),
        json!({"type": "result", "subtype": "success"}),
    ]);
    assert_eq!(
        replay.text(),
        [
            "turn",
            "start text Answer",
            "end ok Answer = half and whole",
            "turn completed",
        ]
    );
}

#[test]
fn every_shell_command_is_never_granted_for_a_conversation() {
    for content in ["", "*", ":*", " * ", "**"] {
        let rule = json!({"type": "addRules", "behavior": "allow",
                          "rules": [{"toolName": "Bash", "ruleContent": content}]});
        let replay = fed(&[permission_request(json!([rule]))]);
        let ask = replay.lines.iter().find(|line| line.starts_with("ask"));
        assert!(ask.unwrap().ends_with("[Allow once, Deny]"), "{content:?}");
    }
}

/// The real adapter, reported as installed. Whether the CLI is installed is read from the
/// machine's login shell, and this test is about which login a conversation runs under.
struct Installed;

impl AgentFactory for Installed {
    fn name(&self) -> &'static str {
        ClaudeFactory.name()
    }

    fn info(&self) -> AgentInfo {
        AgentInfo {
            agent: ClaudeFactory.name().into(),
            available: true,
            version: None,
            problem: None,
        }
    }

    fn models(&self) -> Vec<Model> {
        ClaudeFactory.models()
    }

    fn reasonings(&self) -> Vec<String> {
        ClaudeFactory.reasonings()
    }

    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        ClaudeFactory.start(options, events)
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_named_profile_never_runs_under_the_hosts_own_login() {
    let root = tempfile::Builder::new().prefix("prof").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let program = |name: &str, script: String| {
        let path = root.path().join(name);
        std::fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    };
    let launched = root.path().join("launched");
    program(
        "claude",
        format!(
            "[ \"$1\" = auth ] && exit 0\n[ \"$1\" = --version ] && echo 1.0 && exit 0\n: > '{}'\nexec sleep 30",
            launched.display()
        ),
    );
    // The setup script names a folder and says nothing about the login.
    let script = program(
        "setup",
        format!(
            "cat >/dev/null\necho '{{\"folder\":\"{}\"}}'",
            project.display()
        ),
    );
    let mut config = Config::new(
        root.path().join("state"),
        BTreeMap::from([
            (
                "PATH".into(),
                format!("{}:/usr/bin:/bin", root.path().display()),
            ),
            ("CLAUDE_CONFIG_DIR".into(), "/inherited/login".into()),
        ]),
    );
    config.setup_script = Some(script);
    config.agents = vec![Arc::new(Installed)];
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = Arc::clone(&stop);
    let server = thread::spawn(move || {
        serve(
            host,
            listener,
            |_| Ok(()),
            || stopping.load(Ordering::SeqCst),
        )
        .unwrap();
    });
    let mut stream = UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(30)))
        .unwrap();
    let mut events = Vec::new();
    request(
        &mut stream,
        kind::HELLO,
        json!({"protocol": 1, "client": {"name": "test", "kind": "test"}}),
        "1",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "1"
    });
    let folder = project.to_string_lossy();
    request(
        &mut stream,
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": folder, "folder": folder, "profile": "work"}),
        "2",
    );
    let created = until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "2"
    });
    let conversation = created["result"]["summary"]["id"].clone();
    request(
        &mut stream,
        kind::SUBSCRIBE,
        json!({"conversation": conversation, "after": 0}),
        "3",
    );
    until(&mut stream, &mut events, |_, body: &Value| {
        body["id"] == "3"
    });
    request(
        &mut stream,
        kind::SEND,
        json!({"conversation": conversation, "text": "hello"}),
        "4",
    );
    let refused = until(&mut stream, &mut events, |sort, body: &Value| {
        sort == kind::EVENT && body["event"]["type"] == "error"
    });
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();
    let message = refused["event"]["message"].as_str().unwrap();
    assert!(
        message.contains("did not say which Claude login"),
        "{message}"
    );
    assert!(!launched.exists());
}

#[test]
fn a_status_after_a_model_change_carries_the_new_model() {
    let mut replay = fed(&[json!({"type": "system", "subtype": "init", "model": "claude-old"})]);
    let mut switch = |model: &str, subtype: &str, answer: Value| {
        let (id, _) = replay
            .protocol
            .control(json!({"subtype": "set_model", "model": model}));
        replay.protocol.receive(
            &json!({"type": "control_response", "response": {
                "subtype": subtype, "request_id": id, "response": answer}})
            .to_string(),
        );
        let limit = json!({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed"}});
        let result = json!({"type": "result", "subtype": "success"});
        [limit, result].map(|line| {
            replay
                .protocol
                .receive(&line.to_string())
                .events
                .into_iter()
                .find_map(|event| match event {
                    AgentEvent::Status(status) => status.model,
                    _ => None,
                })
        })
    };
    let resolved = switch("sonnet", "success", json!({"model": "claude-sonnet"}));
    assert_eq!(
        resolved,
        [Some("claude-sonnet".into()), Some("claude-sonnet".into())]
    );
    let refused = switch("nonsense", "error", Value::Null);
    assert_eq!(refused[1].as_deref(), Some("claude-sonnet"));
    let unnamed = switch("haiku", "success", Value::Null);
    assert_eq!(unnamed[1].as_deref(), Some("haiku"));
}

#[test]
fn an_action_auto_mode_blocks_is_refused_without_a_prompt() {
    let replay = replay("auto");
    let text = replay.text();
    assert!(!text.iter().any(|line| line.starts_with("ask")), "{text:?}");
    assert!(text.contains(&"end denied Run touch never.txt"), "{text:?}");
    assert!(!text.iter().any(|line| line.starts_with("permissions")));
}

#[test]
fn a_login_without_auto_mode_is_told_and_shown_asking() {
    let replay = replay("auto-unavailable");
    let text = replay.text();
    assert!(
        text.iter()
            .any(|line| line.starts_with("error Auto mode is not available")),
        "{text:?}"
    );
    assert!(text.contains(&"permissions ask"));
    assert!(text.iter().any(|line| line.starts_with("ask permission")));
    assert_eq!(text.last(), Some(&"turn completed"));
}

#[test]
fn a_refused_mode_change_is_not_taken_as_made() {
    let mut replay = fed(&[json!({"type": "system", "subtype": "init",
                                  "permissionMode": "default"})]);
    let (id, _) = replay
        .protocol
        .control(json!({"subtype": "set_permission_mode", "mode": "auto"}));
    replay.protocol.receive(
        &json!({"type": "control_response",
                "response": {"subtype": "error", "request_id": id, "error": "no"}})
        .to_string(),
    );
    let later = replay.protocol.receive(
        &json!({"type": "system", "subtype": "init", "permissionMode": "default"}).to_string(),
    );
    assert!(later
        .events
        .iter()
        .all(|event| !matches!(event, AgentEvent::Error { .. })));
}

#[test]
fn each_reported_mode_is_the_permission_level_that_launches_it() {
    for (mode, permissions) in [
        ("bypassPermissions", "permissions full"),
        ("auto", "permissions skip"),
        ("plan", "permissions plan"),
        ("default", "permissions ask"),
        ("manual", "permissions ask"),
    ] {
        // From a mode none of them is, so that each is a change.
        let replay = fed(&[
            json!({"type": "system", "subtype": "init", "permissionMode": "acceptEdits"}),
            json!({"type": "system", "subtype": "status", "permissionMode": mode}),
        ]);
        assert!(
            replay.lines.iter().any(|line| line == permissions),
            "{mode}: {:?}",
            replay.lines
        );
    }
}

#[test]
fn the_commands_the_cli_lists_become_the_catalogue() {
    let replay = replay("catalogue");
    let catalogue = replay.protocol.catalogue().unwrap();
    assert_eq!(catalogue.triggers["/"], Listing::List);
    assert_eq!(catalogue.triggers["$"], Listing::None);
    assert!(catalogue.notes.is_empty());
    let entry = |name: &str| {
        catalogue
            .entries
            .iter()
            .find(|entry| entry.name == name)
            .unwrap_or_else(|| panic!("no {name}"))
    };

    let ping = entry("ping");
    assert_eq!(ping.kind, EntryKind::Skill);
    assert_eq!(ping.source, Some(EntrySource::Project));
    assert_eq!(
        ping.description.as_deref(),
        Some("Reply with the word pong.")
    );
    assert_eq!(ping.argument_hint.as_deref(), Some("[times]"));
    assert_eq!(entry("hello").argument_hint, None);

    let pong = entry("plug:pong");
    assert_eq!(pong.source, Some(EntrySource::Plugin));
    assert_eq!(pong.plugin.as_deref(), Some("plug"));
    assert_eq!(pong.aliases, ["pong"]);
    assert_eq!(
        pong.description.as_deref(),
        Some("A plugin skill for the recording.")
    );

    let clear = entry("clear");
    assert_eq!(clear.kind, EntryKind::Command);
    assert_eq!(clear.source, Some(EntrySource::Builtin));
    assert_eq!(clear.aliases, ["reset", "new"]);
    assert!(catalogue.entries.iter().all(|entry| entry.trigger == "/"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_probe_asks_in_the_given_folder_and_login_and_says_nothing() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("claude");
    std::fs::write(
        &path,
        "#!/bin/sh\necho \"$CLAUDE_CONFIG_DIR\" > login\ncat > said\n\
         echo '{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\
         \"request_id\":\"myterm-1\",\"response\":{\"commands\":[{\"name\":\"ping\"}]}}}'\n",
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let catalogue = ClaudeFactory.probe_catalogue(
        &BTreeMap::from([
            (
                "PATH".into(),
                format!("{}:/usr/bin:/bin", root.path().display()),
            ),
            ("CLAUDE_CONFIG_DIR".into(), "/work/profile".into()),
        ]),
        root.path(),
    );
    assert_eq!(catalogue.entries.len(), 1, "{:?}", catalogue.message);
    let read = |name: &str| std::fs::read_to_string(root.path().join(name)).unwrap();
    assert_eq!(read("login"), "/work/profile\n");
    let said = read("said");
    assert_eq!(said.lines().count(), 1);
    assert!(said.contains("\"initialize\""), "{said}");
}

fn asked(replay: &Replay) -> Vec<&PromptAsk> {
    replay
        .events
        .iter()
        .filter_map(|event| match event {
            AgentEvent::PromptRequested(ask) => Some(ask),
            _ => None,
        })
        .collect()
}

#[test]
fn questions_asked_together_are_grouped_and_keep_their_previews() {
    let replay = replay("notes");
    let asks = asked(&replay);
    let places: Vec<_> = asks
        .iter()
        .map(|ask| {
            let group = ask.group.as_ref().unwrap();
            (group.id.clone(), group.index, group.count)
        })
        .collect();
    let id = places[0].0.clone();
    assert_eq!(places, [(id.clone(), 0, 2), (id, 1, 2)]);
    assert!(asks[0].options[1]
        .preview
        .as_deref()
        .unwrap()
        .contains("#00FF00"));
    assert_eq!(asks[1].options[0].preview, None);
    // The note went back the way the CLI was recorded taking it.
    assert_wrote_the_recording(&replay);
    assert!(replay
        .written
        .iter()
        .any(
            |line| line["response"]["response"]["updatedInput"]["annotations"]
                ["Which colour do you want?"]["notes"]
                == "make it a dark shade"
        ));
}

#[test]
fn a_long_preview_is_cut_and_a_lone_question_has_no_group() {
    let replay = fed(&[
        json!({"type": "control_request", "request_id": "r", "request": {
        "subtype": "can_use_tool", "tool_name": "AskUserQuestion", "tool_use_id": "t",
        "input": {"questions": [{"question": "Which?", "multiSelect": true, "options": [
            {"label": "A", "preview": "é".repeat(5000)}, {"label": "B"}]}]}}}),
    ]);
    let asks = asked(&replay);
    assert_eq!(asks[0].group, None);
    assert_eq!(asks[0].options[0].preview.as_ref().unwrap().len(), 8192);
    let mut replay = replay;
    let decision = Decision {
        choices: Some(vec!["0".into(), "1".into()]),
        notes: Some(BTreeMap::from([
            ("0".to_owned(), "first".to_owned()),
            ("1".to_owned(), "second".to_owned()),
        ])),
        ..Decision::default()
    };
    let output = replay.protocol.answer("r#0", &decision).unwrap();
    assert_eq!(
        output.writes[0]["response"]["response"]["updatedInput"]["annotations"]["Which?"]["notes"],
        "A: first; B: second"
    );
}

#[test]
#[ignore = "runs a real Claude turn; set MYTERM_LIVE_AGENT=1"]
fn conversation_claude_live_catalogue_and_command_through_the_host() {
    if std::env::var("MYTERM_LIVE_AGENT").as_deref() != Ok("1") {
        return;
    }
    let root = tempfile::Builder::new().prefix("menu").tempdir().unwrap();
    let project = root.path().join("project");
    let skill = project.join(".claude/skills/ping");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(
        skill.join("SKILL.md"),
        "---\nname: ping\ndescription: Reply with the word pong.\n---\nReply with exactly: pong\n",
    )
    .unwrap();
    let mut config = Config::new(
        root.path().join("state"),
        myterm_server::conversation::environment::login_shell(),
    );
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = Arc::clone(&stop);
    let server = thread::spawn(move || {
        serve(
            host,
            listener,
            |_| Ok(()),
            || stopping.load(Ordering::SeqCst),
        )
        .unwrap();
    });
    let mut stream = UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(120)))
        .unwrap();
    let mut events = Vec::new();
    let mut number = 0;
    let mut ask = |stream: &mut UnixStream, events: &mut Vec<Value>, sort: u8, body: Value| {
        number += 1;
        let id = number.to_string();
        request(stream, sort, body, &id);
        until(stream, events, |_, reply: &Value| {
            reply["id"] == id.as_str()
        })
    };
    ask(
        &mut stream,
        &mut events,
        kind::HELLO,
        json!({"protocol": 1, "client": {"name": "live", "kind": "test"}}),
    );
    let folder = project.to_string_lossy();
    let ping = |reply: &Value| {
        reply["result"]["entries"]
            .as_array()
            .and_then(|entries| entries.iter().find(|entry| entry["name"] == "ping"))
            .cloned()
    };
    let unsent = loop {
        let reply = ask(
            &mut stream,
            &mut events,
            kind::CATALOGUE,
            json!({"agent": "claude", "baseFolder": folder}),
        );
        if reply["result"]["state"] != "loading" {
            break reply;
        }
        thread::sleep(Duration::from_millis(500));
    };
    let entry = ping(&unsent).unwrap_or_else(|| panic!("{unsent}"));
    assert_eq!(entry["description"], "Reply with the word pong.");
    let created = ask(
        &mut stream,
        &mut events,
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": folder, "folder": folder,
               "model": "haiku", "permissions": "plan"}),
    );
    let conversation = created["result"]["summary"]["id"].clone();
    ask(
        &mut stream,
        &mut events,
        kind::SUBSCRIBE,
        json!({"conversation": conversation, "after": 0}),
    );
    ask(
        &mut stream,
        &mut events,
        kind::SEND,
        json!({"conversation": conversation, "text": "/ping"}),
    );
    if !events.iter().any(|event| event["type"] == "turn.completed") {
        until(&mut stream, &mut events, |sort, body: &Value| {
            sort == kind::EVENT && body["event"]["type"] == "turn.completed"
        });
    }
    let running = ask(
        &mut stream,
        &mut events,
        kind::CATALOGUE,
        json!({"conversation": conversation}),
    );
    let later = project.join(".claude/skills/later");
    std::fs::create_dir_all(&later).unwrap();
    std::fs::write(
        later.join("SKILL.md"),
        "---\nname: later\ndescription: Added while running.\n---\nSay later.\n",
    )
    .unwrap();
    let listed = |reply: &Value| {
        reply["result"]["entries"]
            .as_array()
            .is_some_and(|entries| entries.iter().any(|entry| entry["name"] == "later"))
    };
    let mut refreshed = ask(
        &mut stream,
        &mut events,
        kind::CATALOGUE,
        json!({"conversation": conversation, "refresh": true}),
    );
    for _ in 0..40 {
        if listed(&refreshed) {
            break;
        }
        thread::sleep(Duration::from_millis(250));
        refreshed = ask(
            &mut stream,
            &mut events,
            kind::CATALOGUE,
            json!({"conversation": conversation}),
        );
    }
    assert!(listed(&refreshed), "{refreshed}");
    println!(
        "live menu refreshed: total={}",
        refreshed["result"]["total"]
    );
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();
    let answer: String = events
        .iter()
        .filter(|event| event["type"] == "item.completed")
        .filter_map(|event| event["text"].as_str())
        .collect();
    assert!(answer.contains("pong"), "{events:#?}");
    assert_eq!(running["result"]["state"], "ready");
    assert!(ping(&running).is_some());
    println!(
        "live menu: total={} running={} entry={entry} answer={answer:?}",
        unsent["result"]["total"], running["result"]["total"]
    );
}

/// One connected client and every event it has been sent.
struct Person {
    stream: UnixStream,
    log: Vec<Value>,
    number: u32,
}

impl Person {
    fn connect(socket: &std::path::Path, name: &str, sort: &str) -> Self {
        let stream = UnixStream::connect(socket).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(120)))
            .unwrap();
        let mut person = Self {
            stream,
            log: Vec::new(),
            number: 0,
        };
        person.ask(
            kind::HELLO,
            json!({"protocol": 1, "client": {"name": name, "kind": sort}}),
        );
        person
    }

    fn ask(&mut self, sort: u8, body: Value) -> Value {
        self.number += 1;
        let id = self.number.to_string();
        request(&mut self.stream, sort, body, &id);
        until(&mut self.stream, &mut self.log, |_, reply: &Value| {
            reply["id"] == id.as_str()
        })
    }

    /// Reads until this client has been sent `count` events of one type.
    fn events(&mut self, name: &str, count: usize) -> Vec<Value> {
        loop {
            let found: Vec<Value> = self
                .log
                .iter()
                .filter(|event| event["type"] == name)
                .cloned()
                .collect();
            if found.len() >= count {
                return found;
            }
            until(&mut self.stream, &mut self.log, |sort, _: &Value| {
                sort == kind::EVENT
            });
        }
    }
}

#[test]
#[ignore = "runs a real Claude turn; set MYTERM_LIVE_AGENT=1"]
fn conversation_claude_live_grouped_question_through_the_host() {
    if std::env::var("MYTERM_LIVE_AGENT").as_deref() != Ok("1") {
        return;
    }
    let root = tempfile::Builder::new().prefix("ask").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let mut config = Config::new(
        root.path().join("state"),
        myterm_server::conversation::environment::login_shell(),
    );
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = Arc::clone(&stop);
    let server = thread::spawn(move || {
        serve(
            host,
            listener,
            |_| Ok(()),
            || stopping.load(Ordering::SeqCst),
        )
        .unwrap();
    });
    let mut sender = Person::connect(&socket, "Client A", "mac");
    let mut answerer = Person::connect(&socket, "Client B", "iphone");
    let folder = project.to_string_lossy();
    let created = sender.ask(
        kind::CREATE,
        json!({"agent": "claude", "baseFolder": folder, "folder": folder,
               "model": "haiku", "permissions": "plan"}),
    );
    let conversation = created["result"]["summary"]["id"].clone();
    for person in [&mut sender, &mut answerer] {
        person.ask(
            kind::SUBSCRIBE,
            json!({"conversation": conversation, "after": 0}),
        );
    }
    sender.ask(
        kind::SEND,
        json!({"conversation": conversation, "text":
            "Call the AskUserQuestion tool exactly once, with exactly two questions in that one call. \
             Question 1: \"Which colour?\" with options Red and Green; give each of those two options \
             a `preview` field, a one-line markdown snippet of its hex code. \
             Question 2: \"Which size?\" with options Small and Large. \
             When the tool returns, reply by repeating back, verbatim, every answer and every note \
             it gave you."}),
    );

    let asked = sender.events("prompt.requested", 2);
    let seen = answerer.events("prompt.requested", 2);
    assert_eq!(asked, seen);
    let group = asked[0]["group"].as_str().expect("no group").to_owned();
    for (number, prompt) in asked.iter().enumerate() {
        assert_eq!(prompt["group"], group.as_str());
        assert_eq!(prompt["index"], number);
        assert_eq!(prompt["count"], 2);
        assert_eq!(prompt["options"].as_array().unwrap().len(), 2);
        println!("live prompt {number}: {prompt}");
    }
    assert!(
        asked.iter().any(
            |prompt| prompt["options"]
                .as_array()
                .unwrap()
                .iter()
                .any(|option| option["preview"]
                    .as_str()
                    .is_some_and(|preview| !preview.is_empty()))
        ),
        "NO PREVIEW ARRIVED: {asked:#?}"
    );

    let green = asked[0]["options"][1].clone();
    let large = asked[1]["options"][1].clone();
    let note = "make it a very dark shade, code PELICAN";
    let chosen = [green["id"].as_str().unwrap(), large["id"].as_str().unwrap()];
    answerer.ask(
        kind::ANSWER,
        json!({"conversation": conversation, "prompt": asked[0]["prompt"],
               "decision": {"choices": [chosen[0]], "notes": {chosen[0]: note}}}),
    );
    answerer.ask(
        kind::ANSWER,
        json!({"conversation": conversation, "prompt": asked[1]["prompt"],
               "decision": {"choices": [chosen[1]]}}),
    );

    for person in [&mut sender, &mut answerer] {
        let resolved = person.events("prompt.resolved", 2);
        for (number, event) in resolved.iter().enumerate() {
            assert_eq!(event["prompt"], asked[number]["prompt"]);
            assert_eq!(event["outcome"], "answered");
            assert_eq!(event["by"]["name"], "Client B");
        }
        person.events("turn.completed", 1);
    }
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();

    for person in [&sender, &answerer] {
        let answered = person
            .log
            .iter()
            .position(|event| event["type"] == "prompt.resolved")
            .unwrap();
        let said: String = person.log[answered..]
            .iter()
            .filter(|event| event["type"] == "item.completed")
            .filter_map(|event| event["text"].as_str())
            .collect();
        for wanted in ["Green", "Large", note] {
            assert!(said.contains(wanted), "no {wanted:?} in {said:?}");
        }
    }
    for event in &sender.log {
        if event["type"] == "prompt.resolved" || event["type"] == "turn.completed" {
            println!("live event: {event}");
        }
        if event["type"] == "item.completed" && event["text"].is_string() {
            println!("live text: {}", event["text"]);
        }
    }
}

#[test]
fn a_refresh_reloads_the_skills_before_asking_for_the_list_again() {
    let mut protocol = Protocol::default();
    let answer = |protocol: &mut Protocol, id: &str, subtype: &str, name: &str| {
        protocol.receive(
            &(json!({"type": "control_response", "response": {
            "subtype": subtype, "request_id": id, "response": {"commands": [{"name": name}]}}}))
            .to_string(),
        );
    };
    let (first, _) = protocol.control(json!({"subtype": "initialize"}));
    answer(&mut protocol, &first, "success", "old");

    let lines = protocol.refresh_catalogue(Duration::from_secs(60));
    assert_eq!(lines[0]["request"]["subtype"], "reload_skills");
    assert_eq!(lines[1]["request"]["subtype"], "initialize");
    // Loading until the list itself comes back, not the reload.
    let reload = lines[0]["request_id"].as_str().unwrap().to_owned();
    protocol.receive(
        &(json!({"type": "control_response", "response": {
        "subtype": "success", "request_id": reload, "response": {"skills": []}}}))
        .to_string(),
    );
    assert!(protocol.catalogue().is_none());
    let id = lines[1]["request_id"].as_str().unwrap();
    answer(&mut protocol, id, "success", "new");
    assert_eq!(protocol.catalogue().unwrap().entries[0].name, "new");

    // A refusal leaves what was there.
    let lines = protocol.refresh_catalogue(Duration::from_secs(60));
    let id = lines[1]["request_id"].as_str().unwrap();
    protocol.receive(
        &(json!({"type": "control_response", "response": {
        "subtype": "error", "request_id": id, "error": "no"}}))
        .to_string(),
    );
    assert_eq!(protocol.catalogue().unwrap().entries[0].name, "new");

    protocol.refresh_catalogue(Duration::from_secs(60));
    assert!(protocol.catalogue().is_none());
    protocol.abandon_refresh();
    assert!(protocol.catalogue().is_some());
}

#[test]
fn only_the_bash_tool_is_marked_as_running_a_shell() {
    let call = |id: &str, name: &str| {
        json!({"type": "assistant", "message": {"id": id, "content": [
            {"type": "tool_use", "id": id, "name": name, "input": {"command": "gh issue view 1"}}]}})
    };
    let replay = fed(&[
        call("a", "Bash"),
        call("b", "mcp__notes__record"),
        call("c", "Task"),
    ]);
    let marked: Vec<_> = replay
        .events
        .iter()
        .filter_map(|event| match event {
            AgentEvent::ItemStarted(item) if item.tool.is_some() => {
                Some((item.tool.clone().unwrap(), item.shell))
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        marked,
        [
            ("Bash".to_owned(), true),
            ("mcp__notes__record".to_owned(), false),
            ("Task".to_owned(), false),
        ]
    );
}

#[test]
fn a_note_on_one_of_two_choices_says_which_it_is_about() {
    let mut replay = fed(&[
        json!({"type": "control_request", "request_id": "r", "request": {
        "subtype": "can_use_tool", "tool_name": "AskUserQuestion", "tool_use_id": "t",
        "input": {"questions": [{"question": "Where?", "multiSelect": true,
            "options": [{"label": "A"}, {"label": "B"}]}]}}}),
    ]);
    let decision = Decision {
        choices: Some(vec!["0".into(), "1".into()]),
        notes: Some(BTreeMap::from([(
            "1".to_owned(),
            "staging only".to_owned(),
        )])),
        ..Decision::default()
    };
    let output = replay.protocol.answer("r#0", &decision).unwrap();
    assert_eq!(
        output.writes[0]["response"]["response"]["updatedInput"]["annotations"]["Where?"]["notes"],
        "B: staging only"
    );
}

/// The shapes the CLI was seen to answer a message sent mid-turn with.
fn echo(key: &str, text: &str) -> Value {
    json!({"type": "user", "message": {"role": "user", "content": text},
           "parent_tool_use_id": null, "uuid": key, "isReplay": true})
}

fn ended(reason: &str) -> Value {
    json!({"type": "result", "subtype": "success", "is_error": false, "terminal_reason": reason})
}

fn steer(replay: &mut Replay, key: &str, text: &str) {
    let output = replay.protocol.steer(key, text).expect("a turn is running");
    replay.take(output);
}

fn hear(replay: &mut Replay, line: &Value) {
    let output = replay.protocol.receive(&line.to_string());
    replay.take(output);
}

#[test]
fn what_runs_in_the_background_is_the_last_list_claude_sent() {
    let changed = |tasks: Value| json!({"type": "system", "subtype": "background_tasks_changed", "tasks": tasks});
    let replay = fed(&[
        changed(json!([
            {"task_id": "b", "task_type": "local_bash", "description": "Run the suite", "start_time": 1_798_600_000_000_u64},
            {"task_id": "a", "task_type": "local_agent", "description": "Review the diff"},
            {"task_id": "m", "task_type": "something_new", "description": "Watch"},
        ])),
        changed(json!([])),
    ]);
    let snapshots: Vec<_> = replay
        .events
        .iter()
        .filter_map(|event| match event {
            AgentEvent::Background(tasks) => Some(json!(tasks)),
            _ => None,
        })
        .collect();
    assert_eq!(
        snapshots,
        [
            json!([
                {"id": "b", "kind": "command", "title": "Run the suite", "startedAt": 1_798_600_000_000_u64},
                {"id": "a", "kind": "agent", "title": "Review the diff"},
                {"id": "m", "kind": "other", "title": "Watch"},
            ]),
            json!([]),
        ]
    );
}

#[test]
fn a_steered_message_is_named_and_read_within_the_turn() {
    let mut replay = fed(&[]);
    steer(&mut replay, "one", "also this");
    let written = replay.written.last().unwrap();
    assert_eq!(written["uuid"], "one");
    assert_eq!(written["message"]["content"], "also this");
    // Another message's echo is not this one's.
    hear(&mut replay, &echo("other", "also this"));
    let before = replay.lines.len();
    hear(&mut replay, &echo("one", "also this"));
    hear(&mut replay, &ended("completed"));
    assert_eq!(replay.lines[before], "steered one");
    assert_eq!(
        replay
            .text()
            .iter()
            .filter(|line| **line == "steered one")
            .count(),
        1
    );
    assert_eq!(turns(&replay), (1, 1));
    // With no turn there is nothing to steer.
    assert!(replay.protocol.steer("late", "too late").is_none());
}

/// How many turns were started and ended.
fn turns(replay: &Replay) -> (usize, usize) {
    let count = |wanted: fn(&AgentEvent) -> bool| {
        replay.events.iter().filter(|event| wanted(event)).count()
    };
    (
        count(|event| matches!(event, AgentEvent::TurnStarted)),
        count(|event| matches!(event, AgentEvent::TurnCompleted { .. })),
    )
}

#[test]
fn messages_too_late_for_a_turn_get_the_next_one() {
    for reason in ["completed", "aborted_tools"] {
        let mut replay = fed(&[]);
        steer(&mut replay, "one", "first");
        steer(&mut replay, "two", "second");
        hear(&mut replay, &ended(reason));
        assert_eq!(turns(&replay), (2, 1), "{reason}");
        hear(&mut replay, &echo("one", "first"));
        hear(&mut replay, &echo("two", "first\nsecond"));
        hear(&mut replay, &ended("completed"));
        assert_eq!(turns(&replay), (2, 2), "{reason}");
        assert!(replay.text().contains(&"steered two"));
    }
}

#[test]
fn a_steered_message_never_echoed_does_not_hold_the_conversation() {
    let mut replay = fed(&[]);
    steer(&mut replay, "one", "first");
    hear(&mut replay, &ended("completed"));
    hear(&mut replay, &ended("completed"));
    assert!(replay.text().contains(&"lost one"));
    assert_eq!(turns(&replay), (2, 2));
}

#[test]
fn a_message_steered_into_a_turn_begun_for_another_outlives_it() {
    let mut replay = fed(&[]);
    steer(&mut replay, "one", "first");
    hear(&mut replay, &ended("completed"));
    steer(&mut replay, "two", "second");
    hear(&mut replay, &ended("completed"));
    assert!(replay.text().contains(&"lost one"));
    assert!(!replay.text().contains(&"lost two"));
    hear(&mut replay, &echo("two", "second"));
    hear(&mut replay, &ended("completed"));
    assert!(replay.text().contains(&"steered two"));
    assert_eq!(turns(&replay), (3, 3));
}

#[test]
fn an_echo_for_a_newer_message_does_not_keep_an_older_one_waiting() {
    let mut replay = fed(&[]);
    steer(&mut replay, "one", "first");
    hear(&mut replay, &ended("completed"));
    steer(&mut replay, "two", "second");
    hear(&mut replay, &echo("two", "second"));
    hear(&mut replay, &ended("completed"));
    assert!(replay.text().contains(&"steered two"));
    assert!(replay.text().contains(&"lost one"));
    assert_eq!(turns(&replay), (2, 2));
}
