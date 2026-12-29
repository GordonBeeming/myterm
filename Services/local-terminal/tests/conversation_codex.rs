//! Replays recorded `codex app-server` sessions through the adapter, and can run a real one.

use myterm_server::conversation::agent::{
    Agent, AgentEvent, AgentFactory, ItemEnd, ItemStart, PromptAsk, StartOptions,
};
use myterm_server::conversation::codex::{CodexFactory, CodexProgram};
use myterm_server::conversation::environment::login_shell;
use myterm_server::conversation::events::{
    ItemKind, ItemStatus, Permissions, PromptKind, Status, TurnStatus,
};
use myterm_server::conversation::protocol::{kind, read_frame, Decision, ErrorCode};
use myterm_server::conversation::{serve, Config, Host};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::Write;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::Arc;
use std::time::{Duration, Instant};

const LIMIT: Duration = Duration::from_secs(20);

fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/conversation/codex")
}

fn environment(extra: &[(&str, &str)]) -> BTreeMap<String, String> {
    let mut environment = BTreeMap::from([("PATH".to_owned(), "/usr/bin:/bin".to_owned())]);
    environment.extend(
        extra
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned())),
    );
    environment
}

struct Session {
    agent: Box<dyn Agent>,
    events: Receiver<AgentEvent>,
    seen: Vec<AgentEvent>,
    folder: tempfile::TempDir,
}

impl Session {
    fn replay(fixture: &str) -> Self {
        Self::with(fixture, None, Permissions::Ask, &[])
    }

    fn with(
        fixture: &str,
        session_id: Option<&str>,
        permissions: Permissions,
        extra: &[(&str, &str)],
    ) -> Self {
        let recording = fixtures().join(format!("{fixture}.jsonl"));
        Self::of(&recording, session_id, permissions, extra)
    }

    fn of(
        recording: &Path,
        session_id: Option<&str>,
        permissions: Permissions,
        extra: &[(&str, &str)],
    ) -> Self {
        let folder = tempfile::tempdir().unwrap();
        let log = folder.path().join("sent.jsonl");
        let mut environment = environment(extra);
        environment.insert("REPLAY_FIXTURE".into(), recording.display().to_string());
        environment.insert("REPLAY_LOG".into(), log.display().to_string());
        // The factory asks for models in its own environment, away from the recording.
        let codex = CodexProgram::new(fixtures().join("replay.py"), self::environment(extra));
        let (sender, events) = mpsc::channel();
        let agent = codex
            .start(
                StartOptions {
                    folder: folder.path().into(),
                    environment,
                    model: None,
                    reasoning: None,
                    permissions,
                    profile: None,
                    session_id: session_id.map(str::to_owned),
                },
                Arc::new(move |event| {
                    let _ = sender.send(event);
                }),
            )
            .unwrap();
        Self {
            agent,
            events,
            seen: Vec::new(),
            folder,
        }
    }

    /// Reads events until one matches, keeping all of them.
    fn until(&mut self, matches: impl Fn(&AgentEvent) -> bool) -> &AgentEvent {
        let deadline = Instant::now() + LIMIT;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            let event = self
                .events
                .recv_timeout(left)
                .expect("the event never came");
            let found = matches(&event);
            self.seen.push(event);
            if found {
                return self.seen.last().unwrap();
            }
        }
    }

    fn finish(&mut self) -> TurnStatus {
        match self.until(|event| matches!(event, AgentEvent::TurnCompleted { .. })) {
            AgentEvent::TurnCompleted { status } => *status,
            _ => unreachable!(),
        }
    }

    fn prompt(&mut self) -> (String, PromptKind, Option<String>, Vec<String>) {
        match self.until(|event| matches!(event, AgentEvent::PromptRequested(_))) {
            AgentEvent::PromptRequested(PromptAsk {
                key,
                kind,
                command,
                options,
                ..
            }) => (
                key.clone(),
                *kind,
                command.clone(),
                options.iter().map(|option| option.id.clone()).collect(),
            ),
            _ => unreachable!(),
        }
    }

    fn started(&self) -> Vec<&ItemStart> {
        self.seen
            .iter()
            .filter_map(|event| match event {
                AgentEvent::ItemStarted(item) => Some(item),
                _ => None,
            })
            .collect()
    }

    fn completed(&self) -> Vec<&ItemEnd> {
        self.seen
            .iter()
            .filter_map(|event| match event {
                AgentEvent::ItemCompleted(item) => Some(item),
                _ => None,
            })
            .collect()
    }

    fn tool(&self, headline: &str) -> &ItemEnd {
        self.completed()
            .into_iter()
            .find(|item| item.headline.starts_with(headline))
            .unwrap_or_else(|| panic!("no item {headline}"))
    }

    /// Each answer's deltas must add up to its final text.
    fn answers(&self) -> Vec<String> {
        let texts: Vec<_> = self
            .started()
            .into_iter()
            .filter(|item| item.kind == ItemKind::Text)
            .filter_map(|item| {
                let end = self
                    .completed()
                    .into_iter()
                    .find(|end| end.key == item.key)?;
                let streamed: String = self
                    .seen
                    .iter()
                    .filter_map(|event| match event {
                        AgentEvent::ItemDelta { key, text } if *key == item.key => {
                            Some(text.as_str())
                        }
                        _ => None,
                    })
                    .collect();
                let text = end.text.clone()?;
                if !streamed.is_empty() {
                    assert_eq!(streamed, text);
                }
                Some(text)
            })
            .collect();
        texts
    }

    fn status(&self) -> &Status {
        self.seen
            .iter()
            .rev()
            .find_map(|event| match event {
                AgentEvent::Status(status) => Some(status),
                _ => None,
            })
            .expect("no status")
    }

    fn session_id(&self) -> Option<&str> {
        self.seen.iter().find_map(|event| match event {
            AgentEvent::Session { session_id } => Some(session_id.as_str()),
            _ => None,
        })
    }

    fn prompt_blocking(&self) -> bool {
        self.seen
            .iter()
            .find_map(|event| match event {
                AgentEvent::PromptRequested(ask) => Some(ask.blocking),
                _ => None,
            })
            .unwrap()
    }

    fn cleared(&self) -> bool {
        self.seen
            .iter()
            .any(|event| matches!(event, AgentEvent::PromptCleared { .. }))
    }

    /// What the adapter wrote, once the replay has read at least `count` lines.
    fn sent(&self, count: usize) -> Vec<Value> {
        let log = self.folder.path().join("sent.jsonl");
        let deadline = Instant::now() + LIMIT;
        loop {
            let lines: Vec<Value> = std::fs::read_to_string(&log)
                .unwrap_or_default()
                .lines()
                .filter_map(|line| serde_json::from_str(line).ok())
                .collect();
            if lines.len() >= count {
                return lines;
            }
            assert!(Instant::now() < deadline, "only {lines:?} was written");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn request(&self, method: &str, count: usize) -> Value {
        self.sent(count)
            .into_iter()
            .rfind(|message| message["method"] == method)
            .unwrap_or_else(|| panic!("no {method} was written"))
    }
}

fn choose(choice: &str) -> Decision {
    Decision {
        choice: Some(choice.into()),
        ..Decision::default()
    }
}

#[test]
fn a_plain_turn_reports_the_command_the_answer_and_the_context() {
    let mut session = Session::replay("plain");
    session.agent.send("go").unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);

    let run = session.tool("Ran echo hello from codex");
    assert_eq!(run.status, ItemStatus::Ok);
    assert_eq!(run.input, Some(json!({"command": "echo hello from codex"})));
    assert!(run
        .output
        .as_ref()
        .unwrap()
        .as_str()
        .unwrap()
        .contains("hello from codex"));
    assert!(session
        .started()
        .iter()
        .any(|item| item.headline == "Running echo hello from codex"
            && item.tool.as_deref() == Some("shell")));
    assert!(session
        .answers()
        .last()
        .unwrap()
        .contains("hello from codex"));
    assert!(session.session_id().is_some());
    assert!(session
        .seen
        .iter()
        .any(|event| matches!(event, AgentEvent::TurnStarted)));
    let status = session.status();
    assert!(status.context_used.unwrap() > 0);
    assert!(status.context_window.unwrap() > status.context_used.unwrap());
    assert!(status.model.is_some() && status.usage_limit.is_some());

    let turn = session.request("turn/start", 4);
    assert_eq!(turn["params"]["approvalPolicy"], "on-request");
    assert_eq!(
        turn["params"]["sandboxPolicy"],
        json!({"type": "workspaceWrite"})
    );
    let thread = session.request("thread/start", 3);
    assert_eq!(thread["params"]["sandbox"], "workspace-write");
}

#[test]
fn an_approved_command_runs() {
    let mut session = Session::replay("approve");
    session.agent.send("go").unwrap();
    let (key, kind, command, options) = session.prompt();
    assert_eq!(kind, PromptKind::Permission);
    assert_eq!(command.as_deref(), Some("curl -sI https://example.com"));
    assert_eq!(options, ["allow", "allowSession", "deny"]);
    session.agent.answer(&key, &choose("allow")).unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    assert_eq!(session.tool("Ran curl").status, ItemStatus::Ok);
    assert_eq!(session.sent(5)[4]["result"], json!({"decision": "accept"}));
}

#[test]
fn a_declined_command_is_shown_as_denied() {
    let mut session = Session::replay("decline");
    session.agent.send("go").unwrap();
    let (key, ..) = session.prompt();
    session.agent.answer(&key, &choose("deny")).unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    assert_eq!(session.tool("Ran curl").status, ItemStatus::Denied);
    assert_eq!(session.sent(5)[4]["result"], json!({"decision": "decline"}));
    assert!(session.agent.answer(&key, &choose("allow")).is_err());
}

#[test]
fn a_question_blocks_until_answered_and_the_turn_resumes() {
    let mut session = Session::replay("question");
    session.agent.send("go").unwrap();
    let (key, kind, _, options) = session.prompt();
    assert_eq!(kind, PromptKind::Question);
    assert_eq!(options.len(), 2);
    let answer = Decision {
        choices: Some(vec![options[1].clone()]),
        ..Decision::default()
    };
    session.agent.answer(&key, &answer).unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    assert!(session.answers().last().unwrap().contains("Blue"));
    assert_eq!(
        session.sent(5)[4]["result"],
        json!({"answers": {"colour": {"answers": ["Blue"]}}})
    );
}

#[test]
fn a_question_that_does_not_stop_the_model_is_answered_with_a_message() {
    let mut session = Session::replay("question-async");
    session.agent.send("go").unwrap();
    let (key, kind, _, options) = session.prompt();
    assert_eq!(kind, PromptKind::Question);
    assert_eq!(options, ["Red", "Blue"]);
    assert!(!session.prompt_blocking());
    let answer = Decision {
        choices: Some(vec!["Blue".into()]),
        ..Decision::default()
    };
    session.agent.answer(&key, &answer).unwrap();
    let steer = session.request("turn/steer", 5);
    assert_eq!(
        steer["params"]["input"][0]["text"],
        "Which colour do you want?\nBlue"
    );
    assert!(steer["params"]["expectedTurnId"].is_string());
}

#[test]
fn a_question_left_open_is_answered_after_its_turn_has_ended() {
    let mut session = Session::replay("question-async");
    session.agent.send("go").unwrap();
    let (key, ..) = session.prompt();
    assert_eq!(session.finish(), TurnStatus::Completed);
    assert!(!session.cleared());
    let answer = Decision {
        choices: Some(vec!["Blue".into()]),
        ..Decision::default()
    };
    session.agent.answer(&key, &answer).unwrap();
    let turn = session.request("turn/start", 5);
    assert_eq!(
        turn["params"]["input"][0]["text"],
        "Which colour do you want?\nBlue"
    );
}

#[test]
fn a_late_answer_that_fails_can_be_given_again() {
    let mut session = Session::with(
        "question-async",
        None,
        Permissions::Ask,
        &[("REPLAY_REFUSE_ONCE", "1")],
    );
    session.agent.send("go").unwrap();
    let (key, ..) = session.prompt();
    session.finish();
    let answer = Decision {
        choices: Some(vec!["Blue".into()]),
        ..Decision::default()
    };
    assert!(session.agent.answer(&key, &answer).is_err());
    session.agent.answer(&key, &answer).unwrap();
    assert!(session.agent.answer(&key, &answer).is_err());
}

#[test]
fn a_requested_question_the_model_did_not_wait_on_survives_its_turn() {
    let folder = tempfile::tempdir().unwrap();
    let recording = folder.path().join("unblocking.jsonl");
    // The recording, with the turn ending before anyone answers.
    let mut lines = Vec::new();
    for line in std::fs::read_to_string(fixtures().join("question.jsonl"))
        .unwrap()
        .lines()
    {
        let mut entry: Value = serde_json::from_str(line).unwrap();
        if entry["msg"]["method"] == "item/tool/requestUserInput" {
            entry["msg"]["params"]["isBlocking"] = json!(false);
            let params = entry["msg"]["params"].clone();
            lines.push(entry.to_string());
            lines.push(
                json!({"dir": "in", "msg": {"method": "turn/completed", "params": {
                    "threadId": params["threadId"],
                    "turn": {"id": params["turnId"], "status": "completed"},
                }}})
                .to_string(),
            );
            break;
        }
        lines.push(entry.to_string());
    }
    std::fs::write(&recording, lines.join("\n")).unwrap();

    let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
    session.agent.send("go").unwrap();
    let (key, ..) = session.prompt();
    assert!(!session.prompt_blocking());
    session.finish();
    assert!(!session.cleared());
    let answer = Decision {
        choices: Some(vec!["Blue".into()]),
        ..Decision::default()
    };
    session.agent.answer(&key, &answer).unwrap();
    assert_eq!(
        session.sent(5)[4]["result"],
        json!({"answers": {"colour": {"answers": ["Blue"]}}})
    );
}

#[test]
fn a_model_list_that_fails_is_not_asked_for_again_at_once() {
    let folder = tempfile::tempdir().unwrap();
    let log = folder.path().join("asked.jsonl");
    let environment = environment(&[
        ("REPLAY_LOG", log.to_str().unwrap()),
        ("REPLAY_FAIL_LIST", "1"),
    ]);
    let codex = CodexProgram::new(fixtures().join("replay.py"), environment);
    assert!(codex.models().is_empty());
    assert!(codex.reasonings().is_empty());
    assert!(codex.models().is_empty());
    let asked = std::fs::read_to_string(&log).unwrap();
    assert_eq!(asked.matches("\"model/list\"").count(), 1);
}

#[test]
fn progress_notes_are_not_answers() {
    let mut session = Session::replay("plain");
    session.agent.send("go").unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    assert_eq!(session.answers().len(), 1);
    let note = session
        .started()
        .into_iter()
        .find(|item| item.kind == ItemKind::Thinking)
        .expect("no progress note")
        .key
        .clone();
    let end = session
        .completed()
        .into_iter()
        .find(|end| end.key == note)
        .unwrap();
    assert!(end.text.as_ref().unwrap().starts_with(&end.headline));
    assert!(!session.seen.iter().any(|event| matches!(
        event,
        AgentEvent::ItemDelta { key, .. } if *key == note
    )));
}

#[test]
fn a_question_that_cannot_be_shown_is_refused_rather_than_left_waiting() {
    for questions in [
        json!([{"id": "a", "prompt": "Unfamiliar shape"}]),
        json!([{"id": "a", "question": "One?"}, {"id": "a", "question": "Again?"}]),
        json!([{"id": "a", "question": "One?"}, {"question": "No id"}]),
    ] {
        let folder = tempfile::tempdir().unwrap();
        let recording = folder.path().join("odd.jsonl");
        let mut lines: Vec<String> = std::fs::read_to_string(fixtures().join("question.jsonl"))
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect();
        let at = lines
            .iter()
            .position(|line| line.contains("item/tool/requestUserInput"))
            .unwrap();
        let mut entry: Value = serde_json::from_str(&lines[at]).unwrap();
        entry["msg"]["params"]["questions"] = questions.clone();
        lines[at] = entry.to_string();
        std::fs::write(&recording, lines.join("\n")).unwrap();

        let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
        session.agent.send("go").unwrap();
        assert_eq!(session.finish(), TurnStatus::Completed, "{questions}");
        assert!(!session
            .seen
            .iter()
            .any(|event| matches!(event, AgentEvent::PromptRequested(_))));
        assert!(session
            .seen
            .iter()
            .any(|event| matches!(event, AgentEvent::Error { .. })));
        assert_eq!(session.sent(5)[4]["result"], json!({"answers": {}}));
    }
}

#[test]
fn a_reasoning_level_the_model_does_not_offer_is_refused() {
    let mut session = Session::replay("plain");
    session.agent.set_model("model-a").unwrap();
    let refused = session.agent.set_reasoning("max").unwrap_err();
    assert_eq!(refused.code, ErrorCode::Invalid);
    assert!(refused.message.contains("low, high"));
    session.agent.set_model("model-b").unwrap();
    session.agent.set_reasoning("max").unwrap();
    assert!(session.agent.set_model("model-a").is_err());
}

#[test]
fn the_model_list_is_asked_once_at_a_time_and_again_when_it_is_old() {
    let folder = tempfile::tempdir().unwrap();
    let log = folder.path().join("asked.jsonl");
    let asked = || {
        std::fs::read_to_string(&log)
            .unwrap()
            .matches("\"model/list\"")
            .count()
    };
    let environment = environment(&[("REPLAY_LOG", log.to_str().unwrap())]);
    let codex = CodexProgram::new(fixtures().join("replay.py"), environment.clone());
    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| assert_eq!(codex.models().len(), 2));
        }
    });
    assert_eq!(asked(), 2, "one fetch of two pages");

    let stale = CodexProgram::new(fixtures().join("replay.py"), environment)
        .with_catalogue_lifetime(Duration::ZERO);
    stale.models();
    stale.models();
    assert_eq!(asked(), 6);
}

#[test]
fn an_interrupted_turn_says_so() {
    let mut session = Session::replay("interrupt");
    session.agent.send("go").unwrap();
    session.until(
        |event| matches!(event, AgentEvent::ItemStarted(item) if item.kind == ItemKind::Tool),
    );
    session.agent.interrupt().unwrap();
    assert_eq!(session.finish(), TurnStatus::Interrupted);
    let interrupt = session.request("turn/interrupt", 5);
    assert!(interrupt["params"]["turnId"].is_string());
}

#[test]
fn a_new_model_and_effort_go_with_the_next_turn() {
    let mut session = Session::replay("model");
    session.agent.send("one").unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    session.agent.set_model("gpt-6-luna").unwrap();
    session.agent.set_reasoning("medium").unwrap();
    session.agent.set_permissions(Permissions::Plan).unwrap();
    session.agent.send("two").unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);

    let turn = session.request("turn/start", 5);
    assert_eq!(turn["params"]["model"], "gpt-6-luna");
    assert_eq!(turn["params"]["effort"], "medium");
    assert_eq!(turn["params"]["approvalPolicy"], "never");
    assert_eq!(turn["params"]["sandboxPolicy"], json!({"type": "readOnly"}));
    let edit = session.tool("Edited notes.txt");
    assert!(edit.input.as_ref().unwrap()[0]["diff"].is_string());
    assert_eq!(session.status().model.as_deref(), Some("gpt-6-luna"));
    assert_eq!(session.status().reasoning.as_deref(), Some("medium"));
}

#[test]
fn a_resumed_thread_keeps_its_id_and_skips_nothing_dangerous() {
    let mut session = Session::with("resume", Some("earlier"), Permissions::Skip, &[]);
    session.agent.send("go").unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    assert_eq!(session.answers(), ["one"]);
    let resume = session.request("thread/resume", 3);
    assert_eq!(resume["params"]["threadId"], "earlier");
    assert_eq!(resume["params"]["approvalPolicy"], "never");
    assert_eq!(resume["params"]["sandbox"], "workspace-write");
}

#[test]
fn only_full_access_leaves_the_sandbox() {
    for (permissions, thread, turn) in [
        (Permissions::Skip, "workspace-write", "workspaceWrite"),
        (Permissions::Full, "danger-full-access", "dangerFullAccess"),
    ] {
        let mut session = Session::with("plain", None, permissions, &[]);
        session.agent.send("go").unwrap();
        session.finish();
        let started = session.request("thread/start", 4);
        assert_eq!(started["params"]["approvalPolicy"], "never");
        assert_eq!(started["params"]["sandbox"], thread);
        let sent = session.request("turn/start", 4);
        assert_eq!(sent["params"]["approvalPolicy"], "never");
        assert_eq!(sent["params"]["sandboxPolicy"], json!({"type": turn}));
    }
}

#[test]
fn a_conversation_can_move_into_and_out_of_full_access() {
    let mut session = Session::replay("model");
    session.agent.set_permissions(Permissions::Full).unwrap();
    session.agent.send("one").unwrap();
    session.finish();
    let turn = session.request("turn/start", 4);
    assert_eq!(
        turn["params"]["sandboxPolicy"],
        json!({"type": "dangerFullAccess"})
    );
    session.agent.set_permissions(Permissions::Ask).unwrap();
    session.agent.send("two").unwrap();
    session.finish();
    let turn = session.request("turn/start", 5);
    assert_eq!(
        turn["params"]["sandboxPolicy"],
        json!({"type": "workspaceWrite"})
    );
    assert_eq!(turn["params"]["approvalPolicy"], "on-request");
}

#[test]
fn a_child_that_dies_is_reported() {
    let mut session = Session::with("plain", None, Permissions::Ask, &[("REPLAY_DIE", "1")]);
    session.agent.send("go").unwrap();
    session.until(|event| matches!(event, AgentEvent::Exited));
}

#[test]
fn models_and_reasonings_come_from_every_page_of_the_list() {
    let codex = CodexProgram::new(fixtures().join("replay.py"), environment(&[]));
    assert_eq!(codex.info().version.as_deref(), Some("9.9.9"));
    let models: Vec<_> = codex.models().into_iter().map(|model| model.id).collect();
    assert_eq!(models, ["model-a", "model-b"]);
    assert_eq!(codex.reasonings(), ["low", "high", "max"]);
}

#[test]
fn a_signed_out_or_missing_codex_says_what_to_do() {
    let signed_out = CodexProgram::new(
        fixtures().join("replay.py"),
        environment(&[("REPLAY_SIGNED_OUT", "1")]),
    );
    let info = signed_out.info();
    assert!(!info.available);
    assert!(info.problem.unwrap().contains("codex login"));

    let missing = CodexProgram::new("/nowhere/codex".into(), environment(&[]));
    assert!(missing.info().problem.unwrap().contains("not installed"));
    let folder = tempfile::tempdir().unwrap();
    let refused = missing.start(
        StartOptions {
            folder: folder.path().into(),
            environment: environment(&[]),
            model: None,
            reasoning: None,
            permissions: Permissions::Ask,
            profile: None,
            session_id: None,
        },
        Arc::new(|_| {}),
    );
    assert_eq!(refused.err().unwrap().code, ErrorCode::AgentUnavailable);
}

fn write(stream: &mut UnixStream, frame: u8, body: &Value) {
    let payload = serde_json::to_vec(body).unwrap();
    let mut bytes = vec![frame];
    bytes.extend_from_slice(&u32::try_from(payload.len()).unwrap().to_be_bytes());
    bytes.extend_from_slice(&payload);
    stream.write_all(&bytes).unwrap();
}

/// The reply to `id`, keeping the events that arrive ahead of it.
fn reply(stream: &mut UnixStream, id: &str, events: &mut Vec<Value>) -> Value {
    loop {
        let (frame, payload) = read_frame(stream).unwrap().expect("the host hung up");
        let body: Value = serde_json::from_slice(&payload).unwrap();
        if frame == kind::EVENT {
            events.push(body);
        } else if body["id"] == id {
            assert_ne!(frame, kind::ERROR, "{body}");
            return body;
        }
    }
}

/// Spends real tokens, so it only runs when asked for.
#[test]
#[ignore = "runs a real Codex turn"]
fn a_live_turn_runs_through_the_host() {
    if std::env::var_os("MYTERM_LIVE_AGENT").is_none() {
        return;
    }
    let started = Instant::now();
    let root = tempfile::Builder::new().prefix("cx").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let mut config = Config::new(root.path().join("state"), login_shell());
    config.is_frontend = Box::new(|_| false);
    assert!(CodexFactory.info().available, "{:?}", CodexFactory.info());
    let model = CodexFactory
        .models()
        .into_iter()
        .find(|model| model.id.ends_with("luna"));
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let server = {
        let stop = Arc::clone(&stop);
        std::thread::spawn(move || {
            serve(host, listener, |_| Ok(()), || stop.load(Ordering::SeqCst)).unwrap();
        })
    };

    let mut stream = UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(150)))
        .unwrap();
    let mut events = Vec::new();
    let hello = json!({"id": "hello", "protocol": 1, "client": {"name": "test", "kind": "test"}});
    write(&mut stream, kind::HELLO, &hello);
    reply(&mut stream, "hello", &mut events);
    let mut create = json!({
        "id": "create", "agent": "codex", "baseFolder": project, "folder": project,
        "reasoning": "low",
    });
    if let Some(model) = &model {
        create["model"] = json!(model.id);
    }
    write(&mut stream, kind::CREATE, &create);
    let created = reply(&mut stream, "create", &mut events);
    let conversation = created["result"]["summary"]["id"].clone();
    let subscribe = json!({"id": "subscribe", "conversation": conversation, "after": 0});
    write(&mut stream, kind::SUBSCRIBE, &subscribe);
    reply(&mut stream, "subscribe", &mut events);
    let send = json!({
        "id": "send", "conversation": conversation,
        "text": "Run `echo myterm-live` and then reply with exactly what it printed.",
    });
    write(&mut stream, kind::SEND, &send);
    reply(&mut stream, "send", &mut events);

    while !events
        .iter()
        .any(|event| event["event"]["type"] == "turn.completed")
    {
        let (frame, payload) = read_frame(&mut stream).unwrap().expect("the host hung up");
        if frame == kind::EVENT {
            events.push(serde_json::from_slice(&payload).unwrap());
        }
    }
    let of = |name: &str| {
        events
            .iter()
            .map(|event| &event["event"])
            .filter(|event| event["type"] == name)
            .collect::<Vec<_>>()
    };
    let turn = of("turn.completed")[0];
    assert_eq!(turn["status"], "completed", "{events:?}");
    let answer = of("item.completed")
        .iter()
        .filter_map(|item| item["text"].as_str())
        .next_back()
        .unwrap_or_default()
        .to_owned();
    assert!(answer.contains("myterm-live"), "{events:?}");
    assert!(!of("agent.session").is_empty());
    println!(
        "live codex turn: {} in {}ms, {} tool call(s), model {}, answered {answer:?}, {}s total",
        turn["status"],
        turn["durationMs"],
        turn["toolCalls"],
        model.map_or_else(|| "default".into(), |model| model.id),
        started.elapsed().as_secs(),
    );
    stop.store(true, Ordering::SeqCst);
    drop(stream);
    server.join().unwrap();
}
