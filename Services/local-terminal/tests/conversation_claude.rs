//! Replays sessions recorded from the Claude CLI through the adapter, runs it against a stand-in
//! process, and on request runs one real turn through the host.

use myterm_server::conversation::agent::{
    Agent, AgentEvent, AgentFactory, AgentInfo, AgentSink, ItemStart, Model, StartOptions,
};
use myterm_server::conversation::claude::protocol::Protocol;
use myterm_server::conversation::claude::ClaudeFactory;
use myterm_server::conversation::events::{ItemStatus, Permissions, TurnStatus};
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
        AgentEvent::Permissions(permissions) => format!("permissions {}", name(permissions)),
        AgentEvent::Status(_)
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
                let mut decision = Decision::default();
                let key = if let Some(answers) = answer["updatedInput"]["answers"].as_object() {
                    let chosen = answers.values().next().unwrap().as_str().unwrap();
                    let options = &answer["updatedInput"]["questions"][0]["options"];
                    let index = options
                        .as_array()
                        .unwrap()
                        .iter()
                        .position(|option| option["label"] == chosen)
                        .unwrap();
                    decision.choices = Some(vec![index.to_string()]);
                    format!("{request}#0")
                } else {
                    decision.choice = answer["behavior"].as_str().map(String::from);
                    decision.message = answer["message"].as_str().map(String::from);
                    request.to_owned()
                };
                let output = replay.protocol.answer(&key, &decision).unwrap();
                replay.take(output);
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
    assert_wrote_the_recording(&replay);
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
fn a_crash_ends_with_what_it_said() {
    let (root, mut agent, events) = stand_in(
        "echo \"$@\" > arguments\n\
         echo \"key=$ANTHROPIC_API_KEY\" >> arguments\n\
         read hello\nread message\n\
         echo 'the model fell over' >&2\nexit 3\n",
    );
    agent.send("hi").unwrap();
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
fn dropping_the_agent_stops_everything_it_started() {
    let (root, mut agent, events) = stand_in("sleep 30 &\necho $! > child\nwait\n");
    agent.send("hi").unwrap();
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
    loop {
        let (kind, payload) = read_frame(stream).unwrap().expect("the host closed");
        let body: Value = serde_json::from_slice(&payload).unwrap();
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
fn a_signed_out_profile_is_refused_by_name() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("claude");
    std::fs::write(&path, "#!/bin/sh\necho '{\"loggedIn\": false}'\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let refused = ClaudeFactory.start(
        StartOptions {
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
fn a_message_the_process_cannot_take_is_not_delivered() {
    let (root, mut agent, _events) = stand_in("exec 0<&-\n: > closed\nsleep 30\n");
    let closed = root.path().join("closed");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !closed.exists() {
        assert!(std::time::Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    }
    assert!(agent.send("hi").is_err());
}

#[test]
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
fn a_profile_that_names_no_login_is_refused() {
    let refused = ClaudeFactory.start(
        StartOptions {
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
