//! Replays recorded `codex app-server` sessions through the adapter, and can run a real one.

use base64::Engine;
use myterm_server::conversation::agent::{
    Agent, AgentEvent, AgentFactory, CatalogueState, EntryKind, EntrySource, ItemEnd, ItemStart,
    Listing, PromptAsk, StartOptions, Steer,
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
                    approve_all: None,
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_plain_turn_reports_the_command_the_answer_and_the_context() {
    let mut session = Session::replay("plain");
    session.agent.send("go".into()).unwrap();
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_approved_command_runs() {
    let mut session = Session::replay("approve");
    session.agent.send("go".into()).unwrap();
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_declined_command_is_shown_as_denied() {
    let mut session = Session::replay("decline");
    session.agent.send("go".into()).unwrap();
    let (key, ..) = session.prompt();
    session.agent.answer(&key, &choose("deny")).unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    assert_eq!(session.tool("Ran curl").status, ItemStatus::Denied);
    assert_eq!(session.sent(5)[4]["result"], json!({"decision": "decline"}));
    assert!(session.agent.answer(&key, &choose("allow")).is_err());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_question_blocks_until_answered_and_the_turn_resumes() {
    let mut session = Session::replay("question");
    session.agent.send("go".into()).unwrap();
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_question_that_does_not_stop_the_model_is_answered_with_a_message() {
    // Without the end of the turn, which the replay could otherwise reach before the answer.
    let folder = tempfile::tempdir().unwrap();
    let recording = folder.path().join("open.jsonl");
    let lines = std::fs::read_to_string(fixtures().join("question-async.jsonl")).unwrap();
    let is_end = |line: &&str| {
        let entry: Value = serde_json::from_str(line).unwrap();
        entry["msg"]["method"] == "turn/completed"
    };
    let open: Vec<_> = lines.lines().take_while(|line| !is_end(line)).collect();
    assert!(open.len() < lines.lines().count());
    std::fs::write(&recording, open.join("\n")).unwrap();
    let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
    session.agent.send("go".into()).unwrap();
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_question_left_open_is_answered_after_its_turn_has_ended() {
    let mut session = Session::replay("question-async");
    session.agent.send("go".into()).unwrap();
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

/// The recorded async question, with a second asked by the same message.
fn two_asides(folder: &Path) -> PathBuf {
    let recording = folder.join("asides.jsonl");
    let lines: Vec<_> = std::fs::read_to_string(fixtures().join("question-async.jsonl"))
        .unwrap()
        .lines()
        .map(|line| {
            let mut entry: Value = serde_json::from_str(line).unwrap();
            if let Some(questions) = entry["msg"]["params"]["item"]["questions"].as_array_mut() {
                questions.push(json!({"title": "Which size?", "options": ["Small", "Large"]}));
            }
            entry.to_string()
        })
        .collect();
    std::fs::write(&recording, lines.join("\n")).unwrap();
    recording
}

fn chosen(option: &str) -> Decision {
    Decision {
        choices: Some(vec![option.into()]),
        ..Decision::default()
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn several_questions_in_one_message_are_one_group_answered_in_one_message() {
    let folder = tempfile::tempdir().unwrap();
    let mut session = Session::of(&two_asides(folder.path()), None, Permissions::Ask, &[]);
    session.agent.send("go".into()).unwrap();
    let asked: Vec<_> = (0..2)
        .map(
            |_| match session.until(|event| matches!(event, AgentEvent::PromptRequested(_))) {
                AgentEvent::PromptRequested(ask) => {
                    let group = ask.group.as_ref().expect("no group");
                    assert!(!ask.blocking);
                    (ask.key.clone(), group.id.clone(), group.index, group.count)
                }
                _ => unreachable!(),
            },
        )
        .collect();
    assert_eq!(asked[0].1, asked[1].1);
    assert_eq!((asked[0].2, asked[0].3), (0, 2));
    assert_eq!((asked[1].2, asked[1].3), (1, 2));
    session.finish();

    // Answered out of order: the message keeps the order they were asked in.
    let mut size = chosen("Small");
    size.notes = Some([("Small".to_owned(), "it must fit".to_owned())].into());
    session.agent.answer(&asked[1].0, &size).unwrap();
    assert!(session.agent.answer(&asked[1].0, &size).is_err());
    session.agent.answer(&asked[0].0, &chosen("Blue")).unwrap();
    let turn = session.request("turn/start", 5);
    assert_eq!(
        turn["params"]["input"][0]["text"],
        "Which colour do you want?: Blue\nWhich size?: Small (note: it must fit)"
    );
    // The turn that began the session and the one with both answers: nothing in between.
    let turns = session
        .sent(5)
        .iter()
        .filter(|message| message["method"] == "turn/start")
        .count();
    assert_eq!(turns, 2);
}

/// Both questions through the host, as a card is answered: one answer per prompt.
fn answer_a_group_over_the_host(recording: &Path) -> Vec<Value> {
    let root = tempfile::Builder::new().prefix("cx").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let log = root.path().join("sent.jsonl");
    let mut replaying = environment(&[]);
    replaying.insert("REPLAY_FIXTURE".into(), recording.display().to_string());
    replaying.insert("REPLAY_LOG".into(), log.display().to_string());
    let mut config = Config::new(root.path().join("state"), replaying);
    config.is_frontend = Box::new(|_| false);
    config.agents = vec![Arc::new(CodexProgram::new(
        fixtures().join("replay.py"),
        environment(&[]),
    ))];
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
    let mut client = Watcher::connect(&socket, "client-a");
    let create =
        json!({"id": "create", "agent": "codex", "baseFolder": project, "folder": project});
    let created = client.request(kind::CREATE, &create);
    let conversation = created["result"]["summary"]["id"].clone();
    let subscribe = json!({"id": "subscribe", "conversation": conversation, "after": 0});
    client.request(kind::SUBSCRIBE, &subscribe);
    client.request(
        kind::SEND,
        &json!({"id": "send", "conversation": conversation, "text": "go"}),
    );
    client.wait(|watcher| watcher.of("prompt.requested").len() == 2);
    let asked = client.of("prompt.requested");
    assert_eq!(asked[0]["group"], asked[1]["group"], "{asked:?}");
    assert!(asked[0]["group"].is_string(), "{asked:?}");
    let read = || -> Vec<Value> {
        std::fs::read_to_string(&log)
            .unwrap_or_default()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    };
    let before = read().len();
    for (index, prompt) in asked.iter().enumerate() {
        let answered = client.request(
            kind::ANSWER,
            &json!({
                "id": format!("answer-{index}"), "conversation": conversation,
                "prompt": prompt["prompt"],
                "decision": {"choices": [prompt["options"][0]["id"]]},
            }),
        );
        assert!(answered.get("error").is_none(), "{answered}");
    }
    client.wait(|watcher| watcher.of("prompt.resolved").len() == 2);
    for event in client.of("prompt.resolved") {
        assert_eq!(event["outcome"], "answered", "{event}");
    }
    let deadline = Instant::now() + LIMIT;
    while read().len() == before {
        assert!(Instant::now() < deadline, "nothing was sent");
        std::thread::sleep(Duration::from_millis(20));
    }
    let sent = read().split_off(before);
    stop.store(true, Ordering::SeqCst);
    drop(client);
    server.join().unwrap();
    sent
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_grouped_message_is_answered_through_the_host() {
    let folder = tempfile::tempdir().unwrap();
    let sent = answer_a_group_over_the_host(&two_asides(folder.path()));
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(
        sent[0]["params"]["input"][0]["text"],
        "Which colour do you want?: Red\nWhich size?: Small"
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_grouped_request_is_answered_through_the_host() {
    let folder = tempfile::tempdir().unwrap();
    let recording = folder.path().join("two.jsonl");
    let lines: Vec<_> = std::fs::read_to_string(fixtures().join("question.jsonl"))
        .unwrap()
        .lines()
        .map(|line| {
            let mut entry: Value = serde_json::from_str(line).unwrap();
            if let Some(questions) = entry["msg"]["params"]["questions"].as_array_mut() {
                let mut size = questions[0].clone();
                size["id"] = json!("size");
                questions.push(size);
            }
            entry.to_string()
        })
        .collect();
    std::fs::write(&recording, lines.join("\n")).unwrap();
    let sent = answer_a_group_over_the_host(&recording);
    assert_eq!(sent.len(), 1, "{sent:?}");
    let answers = &sent[0]["result"]["answers"];
    assert!(
        answers["colour"].is_object() && answers["size"].is_object(),
        "{answers}"
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn declining_one_of_a_grouped_message_clears_the_group() {
    let folder = tempfile::tempdir().unwrap();
    let mut session = Session::of(&two_asides(folder.path()), None, Permissions::Ask, &[]);
    session.agent.send("go".into()).unwrap();
    let (first, ..) = session.prompt();
    let (second, ..) = session.prompt();
    session.agent.decline_question(&first).unwrap();
    session.until(|event| matches!(event, AgentEvent::PromptCleared { key } if *key == second));
    assert!(session.agent.answer(&second, &chosen("Small")).is_err());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_late_answer_that_fails_can_be_given_again() {
    let mut session = Session::with(
        "question-async",
        None,
        Permissions::Ask,
        &[("REPLAY_REFUSE_ONCE", "1")],
    );
    session.agent.send("go".into()).unwrap();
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

fn unblocking_question(folder: &Path) -> PathBuf {
    unblocking_questions(folder, false)
}

/// With `twice`, the same questions are asked again as a second request.
fn unblocking_questions(folder: &Path, twice: bool) -> PathBuf {
    let recording = folder.join("unblocking.jsonl");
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
            if twice {
                let mut second = entry.clone();
                second["msg"]["id"] = json!(77);
                second["msg"]["params"]["itemId"] = json!("second");
                lines.push(second.to_string());
            }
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

    recording
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn stopping_closes_a_question_the_model_did_not_wait_on() {
    let folder = tempfile::tempdir().unwrap();
    let recording = unblocking_question(folder.path());
    let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
    session.agent.send("go".into()).unwrap();
    let (key, ..) = session.prompt();
    session.finish();
    session.agent.interrupt().unwrap();
    session.until(|event| matches!(event, AgentEvent::PromptCleared { .. }));
    assert_eq!(session.sent(5)[4]["result"], json!({"answers": {}}));
    assert!(session.agent.answer(&key, &Decision::default()).is_err());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn only_a_command_execution_is_marked_as_a_shell() {
    let folder = tempfile::tempdir().unwrap();
    let recording = folder.path().join("tools.jsonl");
    let mut lines = Vec::new();
    for line in std::fs::read_to_string(fixtures().join("plain.jsonl"))
        .unwrap()
        .lines()
    {
        let entry: Value = serde_json::from_str(line).unwrap();
        let completes = entry["msg"]["method"] == "turn/completed";
        if completes {
            let params = entry["msg"]["params"].clone();
            let arguments = json!({"command": "gh issue view 42"});
            for item in [
                json!({"type": "commandExecution", "id": "a", "command": "ls"}),
                json!({"type": "mcpToolCall", "id": "b", "arguments": arguments}),
                json!({"type": "dynamicToolCall", "id": "c", "arguments": arguments}),
            ] {
                lines.push(
                    json!({"dir": "in", "msg": {"method": "item/started", "params": {
                        "threadId": params["threadId"], "turnId": params["turn"]["id"],
                        "item": item,
                    }}})
                    .to_string(),
                );
            }
        }
        lines.push(entry.to_string());
    }
    std::fs::write(&recording, lines.join("\n")).unwrap();
    let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
    session.agent.send("go".into()).unwrap();
    session.finish();
    let shells: Vec<_> = session
        .seen
        .iter()
        .filter_map(|event| match event {
            AgentEvent::ItemStarted(item) if ["a", "b", "c"].contains(&item.key.as_str()) => {
                Some((item.key.as_str(), item.shell))
            }
            _ => None,
        })
        .collect();
    assert_eq!(shells, [("a", true), ("b", false), ("c", false)]);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn declining_one_question_leaves_another_request_waiting() {
    let folder = tempfile::tempdir().unwrap();
    let recording = unblocking_questions(folder.path(), true);
    let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
    session.agent.send("go".into()).unwrap();
    let (first, ..) = session.prompt();
    let (second, ..) = session.prompt();
    session.finish();
    session.agent.decline_question(&second).unwrap();
    session.until(|event| matches!(event, AgentEvent::PromptCleared { key } if *key == second));
    assert!(session.agent.answer(&second, &Decision::default()).is_err());
    let answer = Decision {
        choices: Some(vec!["Blue".into()]),
        ..Decision::default()
    };
    session.agent.answer(&first, &answer).unwrap();
    let sent = session.sent(6);
    assert_eq!(sent[4], json!({"id": 77, "result": {"answers": {}}}));
    assert_eq!(
        sent[5]["result"],
        json!({"answers": {"colour": {"answers": ["Blue"]}}})
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_requested_question_the_model_did_not_wait_on_survives_its_turn() {
    let folder = tempfile::tempdir().unwrap();
    let recording = unblocking_question(folder.path());
    let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
    session.agent.send("go".into()).unwrap();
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn commentary_streams_before_the_command_and_stays_separate_from_the_answer() {
    let mut session = Session::replay("plain");
    session.agent.send("go".into()).unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    let update = "I'm running the echo command.";
    assert_eq!(
        session.answers(),
        [update, "The command printed `hello from codex`."]
    );
    let before_command = session.seen.iter().take_while(
        |event| !matches!(event, AgentEvent::ItemStarted(item) if item.kind == ItemKind::Tool),
    );
    let streamed: String = before_command
        .filter_map(|event| match event {
            AgentEvent::ItemDelta { text, .. } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(streamed, update);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_question_that_cannot_be_shown_is_refused_rather_than_left_waiting() {
    for questions in [
        json!([{"id": "a", "prompt": "Unfamiliar shape"}]),
        json!([{"id": "a", "question": "One?"}, {"id": "a", "question": "Again?"}]),
        json!([{"id": "a", "question": "One?"}, {"question": "No id"}]),
        // One of a group that could not be shown takes the other with it.
        json!([{"id": "a", "question": "One?"}, {"id": "b", "question": "Two?",
            "options": vec![json!({"label": "x"}); 65]}]),
        json!([{"id": "a", "question": "One?"}, {"id": "b", "question": "Two?",
            "options": [{"label": "x", "description": "y".repeat(40_000)}]}]),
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
        session.agent.send("go".into()).unwrap();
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_interrupted_turn_says_so() {
    let mut session = Session::replay("interrupt");
    session.agent.send("go".into()).unwrap();
    session.until(
        |event| matches!(event, AgentEvent::ItemStarted(item) if item.kind == ItemKind::Tool),
    );
    session.agent.interrupt().unwrap();
    assert_eq!(session.finish(), TurnStatus::Interrupted);
    let interrupt = session.request("turn/interrupt", 5);
    assert!(interrupt["params"]["turnId"].is_string());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_new_model_and_effort_go_with_the_next_turn() {
    let mut session = Session::replay("model");
    session.agent.send("one".into()).unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    session.agent.set_model("gpt-6-luna").unwrap();
    session.agent.set_reasoning("medium").unwrap();
    session.agent.set_permissions(Permissions::Plan).unwrap();
    session.agent.send("two".into()).unwrap();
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_resumed_thread_keeps_its_id_and_skips_nothing_dangerous() {
    let mut session = Session::with("resume", Some("earlier"), Permissions::Skip, &[]);
    session.agent.send("go".into()).unwrap();
    assert_eq!(session.finish(), TurnStatus::Completed);
    assert_eq!(session.answers(), ["one"]);
    let resume = session.request("thread/resume", 3);
    assert_eq!(resume["params"]["threadId"], "earlier");
    assert_eq!(resume["params"]["approvalPolicy"], "never");
    assert_eq!(resume["params"]["sandbox"], "workspace-write");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn only_full_access_leaves_the_sandbox() {
    for (permissions, thread, turn) in [
        (Permissions::Skip, "workspace-write", "workspaceWrite"),
        (Permissions::Full, "danger-full-access", "dangerFullAccess"),
    ] {
        let mut session = Session::with("plain", None, permissions, &[]);
        session.agent.send("go".into()).unwrap();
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_conversation_can_move_into_and_out_of_full_access() {
    let mut session = Session::replay("model");
    session.agent.set_permissions(Permissions::Full).unwrap();
    session.agent.send("one".into()).unwrap();
    session.finish();
    let turn = session.request("turn/start", 4);
    assert_eq!(
        turn["params"]["sandboxPolicy"],
        json!({"type": "dangerFullAccess"})
    );
    session.agent.set_permissions(Permissions::Ask).unwrap();
    session.agent.send("two".into()).unwrap();
    session.finish();
    let turn = session.request("turn/start", 5);
    assert_eq!(
        turn["params"]["sandboxPolicy"],
        json!({"type": "workspaceWrite"})
    );
    assert_eq!(turn["params"]["approvalPolicy"], "on-request");
}

/// One `skills/list` answer with a skill of each kind, and the files the paths point at.
fn skills_answer(folder: &Path) -> PathBuf {
    let skill = |directory: &str, file: &str, contents: &[u8]| {
        let directory = folder.join(directory);
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(directory.join(file), contents).unwrap();
        directory.join(file).display().to_string()
    };
    let hinted = skill(
        "repo",
        "SKILL.md",
        b"---\nname: r\nargument-hint: \"<pr> [--deep]\"\n---\n",
    );
    let misnamed = skill("user", "notes.md", b"---\nargument-hint: secret\n---\n");
    let mut late = b"---\ndescription: ".to_vec();
    late.extend(std::iter::repeat_n(b'x', 5000));
    late.extend(b"\nargument-hint: beyond\n---\n");
    let oversize = skill("system", "SKILL.md", &late);
    let body = skill(
        "plugin",
        "SKILL.md",
        b"---\nname: p\n---\nargument-hint: body\n",
    );
    let missing = folder.join("gone/SKILL.md").display().to_string();
    let entry = |name: &str, scope: &str, path: &str| {
        json!({"name": name, "description": format!("About {name}"), "path": path,
               "scope": scope, "enabled": true})
    };
    let mut plugin = entry("p:plugged", "user", &body);
    plugin["pluginId"] = json!("p@market");
    let mut off = entry("off", "repo", &missing);
    off["enabled"] = json!(false);
    let answer = json!({"data": [{"cwd": folder, "skills": [
        entry("hinted", "repo", &hinted),
        entry("mine", "user", &misnamed),
        entry("built", "system", &oversize),
        plugin,
        off,
    ]}]});
    let file = folder.join("skills.json");
    std::fs::write(&file, answer.to_string()).unwrap();
    file
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn skills_become_a_catalogue_for_an_unsent_conversation() {
    let folder = tempfile::tempdir().unwrap();
    let answer = skills_answer(&folder.path().canonicalize().unwrap());
    let environment = environment(&[("REPLAY_SKILLS", answer.to_str().unwrap())]);
    let codex = CodexProgram::new(fixtures().join("replay.py"), environment.clone());
    let catalogue = codex.probe_catalogue(&environment, folder.path());

    assert_eq!(catalogue.state, CatalogueState::Ready);
    assert_eq!(catalogue.triggers["$"], Listing::List);
    assert_eq!(catalogue.triggers["/"], Listing::None);
    assert!(catalogue.notes["/"].contains("Type $"));
    let entry = |name: &str| {
        catalogue
            .entries
            .iter()
            .find(|entry| entry.name == name)
            .unwrap()
    };
    assert!(catalogue
        .entries
        .iter()
        .all(|entry| entry.trigger == "$" && entry.kind == EntryKind::Skill));
    assert_eq!(entry("hinted").source, Some(EntrySource::Project));
    assert_eq!(
        entry("hinted").argument_hint.as_deref(),
        Some("<pr> [--deep]")
    );
    assert_eq!(entry("hinted").description.as_deref(), Some("About hinted"));
    assert_eq!(entry("mine").source, Some(EntrySource::User));
    assert_eq!(entry("built").source, Some(EntrySource::Builtin));
    assert_eq!(entry("p:plugged").source, Some(EntrySource::Plugin));
    assert_eq!(entry("p:plugged").plugin.as_deref(), Some("p"));
    assert!(entry("p:plugged").path.is_some());
    assert!(!entry("off").enabled && entry("hinted").enabled);
    // Not a SKILL.md, past the first 4096 bytes, outside the frontmatter, and missing.
    for name in ["mine", "built", "p:plugged", "off"] {
        assert_eq!(entry(name).argument_hint, None, "{name}");
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_running_conversation_keeps_its_skills_and_asks_again_when_they_change() {
    let folder = tempfile::tempdir().unwrap();
    let answer = skills_answer(folder.path());
    let asked = folder.path().join("asked.jsonl");
    let recording = folder.path().join("changed.jsonl");
    let mut plain = std::fs::read_to_string(fixtures().join("plain.jsonl")).unwrap();
    plain.push_str(
        &json!({"dir": "in", "msg": {"method": "skills/changed", "params": {}}}).to_string(),
    );
    std::fs::write(&recording, plain).unwrap();
    let mut session = Session::of(
        &recording,
        None,
        Permissions::Ask,
        &[
            ("REPLAY_SKILLS", answer.to_str().unwrap()),
            ("REPLAY_SKILLS_LOG", asked.to_str().unwrap()),
        ],
    );
    session.agent.send("go".into()).unwrap();
    session.finish();
    let deadline = Instant::now() + LIMIT;
    while session.agent.catalogue(false).state != CatalogueState::Ready
        || std::fs::read_to_string(&asked).unwrap().lines().count() < 2
    {
        assert!(
            Instant::now() < deadline,
            "the skills were not asked for again"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(session.agent.catalogue(false).entries.len(), 5);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_refresh_lists_the_skills_again_rather_than_repeating_them() {
    let folder = tempfile::tempdir().unwrap();
    let answer = skills_answer(folder.path());
    let mut session = Session::with(
        "plain",
        None,
        Permissions::Ask,
        &[("REPLAY_SKILLS", answer.to_str().unwrap())],
    );
    session.agent.send("go".into()).unwrap();
    session.finish();
    let ready = |session: &Session, count: usize| {
        let deadline = Instant::now() + LIMIT;
        loop {
            let catalogue = session.agent.catalogue(false);
            if catalogue.state == CatalogueState::Ready && catalogue.entries.len() == count {
                return;
            }
            assert!(
                Instant::now() < deadline,
                "never listed {count}: {catalogue:?}"
            );
            std::thread::sleep(Duration::from_millis(20));
        }
    };
    ready(&session, 5);
    std::fs::write(
        &answer,
        json!({"data": [{"skills": [{"name": "new", "scope": "repo"}]}]}).to_string(),
    )
    .unwrap();
    assert_eq!(session.agent.catalogue(true).state, CatalogueState::Loading);
    ready(&session, 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn questions_asked_together_share_a_group_and_a_note_goes_with_its_answer() {
    let folder = tempfile::tempdir().unwrap();
    let recording = folder.path().join("two.jsonl");
    let mut lines = Vec::new();
    for line in std::fs::read_to_string(fixtures().join("question.jsonl"))
        .unwrap()
        .lines()
    {
        let mut entry: Value = serde_json::from_str(line).unwrap();
        if entry["msg"]["method"] == "item/tool/requestUserInput" {
            let mut second = entry["msg"]["params"]["questions"][0].clone();
            second["id"] = json!("shade");
            entry["msg"]["params"]["questions"]
                .as_array_mut()
                .unwrap()
                .push(second);
        }
        lines.push(entry.to_string());
    }
    std::fs::write(&recording, lines.join("\n")).unwrap();
    let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
    session.agent.send("go".into()).unwrap();
    let (first, _, _, options) = session.prompt();
    let (second, ..) = session.prompt();
    let groups: Vec<_> = session
        .seen
        .iter()
        .filter_map(|event| match event {
            AgentEvent::PromptRequested(ask) => ask.group.clone(),
            _ => None,
        })
        .collect();
    assert_eq!(groups.len(), 2);
    assert_eq!(groups[0].id, groups[1].id);
    assert_eq!((groups[0].index, groups[1].index), (0, 1));
    assert!(groups.iter().all(|group| group.count == 2));

    let noted = Decision {
        choices: Some(vec![options[1].clone()]),
        notes: Some(BTreeMap::from([(options[1].clone(), "navy".to_owned())])),
        ..Decision::default()
    };
    session.agent.answer(&first, &noted).unwrap();
    let plain = Decision {
        choices: Some(vec![options[0].clone()]),
        ..Decision::default()
    };
    session.agent.answer(&second, &plain).unwrap();
    assert_eq!(
        session.sent(5)[4]["result"],
        json!({"answers": {
            "colour": {"answers": ["Blue", "Blue: navy"]},
            "shade": {"answers": ["Red"]},
        }})
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_lone_question_has_no_group() {
    let mut session = Session::replay("question");
    session.agent.send("go".into()).unwrap();
    session.prompt();
    assert!(session
        .seen
        .iter()
        .any(|event| matches!(event, AgentEvent::PromptRequested(ask) if ask.group.is_none())));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_child_that_dies_is_reported() {
    let mut session = Session::with("plain", None, Permissions::Ask, &[("REPLAY_DIE", "1")]);
    session.agent.send("go".into()).unwrap();
    session.until(|event| matches!(event, AgentEvent::Exited));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn models_and_reasonings_come_from_every_page_of_the_list() {
    let codex = CodexProgram::new(fixtures().join("replay.py"), environment(&[]));
    assert_eq!(codex.info().version.as_deref(), Some("9.9.9"));
    let models: Vec<_> = codex.models().into_iter().map(|model| model.id).collect();
    assert_eq!(models, ["model-a", "model-b"]);
    assert_eq!(codex.reasonings(), ["low", "high", "max"]);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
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
            approve_all: None,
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

/// Spends real tokens, so it only runs when asked for.
#[test]
#[ignore = "runs a real Codex turn"]
fn a_live_background_command_is_shown_until_it_ends_or_is_stopped() {
    if std::env::var_os("MYTERM_LIVE_AGENT").is_none() {
        return;
    }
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
    let shows = |event: &Value, count: usize| {
        event["type"] == "state.changed"
            && event["state"]["waitingFor"] == "message"
            && event["state"]["background"].as_array().map_or(0, Vec::len) == count
    };
    let wait = |stream: &mut UnixStream, count: usize| loop {
        let (frame, payload) = read_frame(stream).unwrap().expect("the host hung up");
        let body: Value = serde_json::from_slice(&payload).unwrap();
        if frame == kind::EVENT && shows(&body["event"], count) {
            println!("live background: {}", body["event"]["state"]);
            break;
        }
    };
    for (id, seconds) in [("ends", 12), ("stopped", 300)] {
        let send = json!({
            "id": id, "conversation": conversation,
            "text": format!("Run the shell command `sleep {seconds}` as a background task, so that you do not wait for it. As soon as it has started, reply with just: started"),
        });
        write(&mut stream, kind::SEND, &send);
        wait(&mut stream, 1);
        if id == "stopped" {
            let request = json!({"id": "stop", "conversation": conversation, "background": true});
            write(&mut stream, kind::INTERRUPT, &request);
        }
        wait(&mut stream, 0);
    }
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();
}

#[test]
#[ignore = "runs a real Codex turn"]
fn a_live_queue_is_steered_into_the_running_turn() {
    if std::env::var_os("MYTERM_LIVE_AGENT").is_none() {
        return;
    }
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
    // A red square.
    let png = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAS0lEQVR42u3PQQkAAAgAsetfWiP4FgYrsKZeS0BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEDgsqnc8OJg6Ln3AAAAAElFTkSuQmCC";
    let picture = root.path().join("red.png");
    let png = base64::engine::general_purpose::STANDARD
        .decode(png)
        .unwrap();
    std::fs::write(&picture, png).unwrap();
    let first = json!({
        "id": "first", "conversation": conversation,
        "text": "Run the shell command `sleep 8` on its own in the foreground. After it finishes, \
                 run `echo finished` as a second command. Then reply with one short line that names the colour of [Image 1].",
        "images": [{"name": "Image 1", "path": picture}],
    });
    write(&mut stream, kind::SEND, &first);
    reply(&mut stream, "first", &mut events);
    while !events
        .iter()
        .any(|event| event["event"]["type"] == "item.started" && event["event"]["tool"].is_string())
    {
        let (frame, payload) = read_frame(&mut stream).unwrap().expect("the host hung up");
        if frame == kind::EVENT {
            events.push(serde_json::from_slice(&payload).unwrap());
        }
    }
    let mut queued = Vec::new();
    for fruit in ["mango", "papaya"] {
        let send = json!({
            "id": fruit, "conversation": conversation,
            "text": format!("Also put the word {fruit} in that one line."),
        });
        write(&mut stream, kind::SEND, &send);
        queued.push(reply(&mut stream, fruit, &mut events)["result"]["messageId"].clone());
    }
    let steer = json!({"id": "steer", "conversation": conversation, "message": queued[1]});
    write(&mut stream, kind::STEER, &steer);
    reply(&mut stream, "steer", &mut events);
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
        .to_owned();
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
    stop.store(true, Ordering::SeqCst);
    drop(stream);
    server.join().unwrap();
}

/// Spends real tokens, so it only runs when asked for.
#[test]
#[ignore = "runs a real Codex turn"]
fn a_live_skill_is_listed_and_runs() {
    if std::env::var_os("MYTERM_LIVE_AGENT").is_none() {
        return;
    }
    let root = tempfile::Builder::new().prefix("cx").tempdir().unwrap();
    let project = root.path().join("project");
    let skill = project.join(".agents/skills/ping");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(
        skill.join("SKILL.md"),
        "---\nname: ping\ndescription: Answers a ping.\nargument-hint: \"[host]\"\n---\n\n\
         Reply with exactly the word pong-7431 and nothing else.\n",
    )
    .unwrap();
    let mut config = Config::new(root.path().join("state"), login_shell());
    config.is_frontend = Box::new(|_| false);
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

    // The reply may be too large for one frame, so it is joined here.
    let ask = |stream: &mut UnixStream, body: Value| {
        let id = body["id"].clone();
        let asked = Instant::now();
        loop {
            write(stream, kind::CATALOGUE, &body);
            let mut joined = Vec::new();
            let result = loop {
                let (frame, payload) = read_frame(stream).unwrap().expect("the host hung up");
                let value: Value = serde_json::from_slice(&payload).unwrap();
                if frame == kind::PART {
                    let chunk = value["chunk"].as_str().unwrap();
                    joined.extend(
                        base64::engine::general_purpose::STANDARD
                            .decode(chunk)
                            .unwrap(),
                    );
                    if value["index"].as_u64().unwrap() + 1 == value["count"].as_u64().unwrap() {
                        let whole: Value = serde_json::from_slice(&joined).unwrap();
                        break whole["result"].clone();
                    }
                } else if value["id"] == id {
                    assert_ne!(frame, kind::ERROR, "{value}");
                    break value["result"].clone();
                }
            };
            if result["state"] != "loading" {
                assert_eq!(result["state"], "ready", "{result}");
                return result;
            }
            assert!(asked.elapsed() < Duration::from_secs(60), "still loading");
            std::thread::sleep(Duration::from_millis(200));
        }
    };
    let ping = |catalogue: &Value| {
        catalogue["entries"]
            .as_array()
            .unwrap()
            .iter()
            .find(|entry| entry["name"] == "ping")
            .cloned()
            .expect("ping is not listed")
    };

    let asked = Instant::now();
    let unsent = ask(
        &mut stream,
        json!({"id": "unsent", "agent": "codex", "baseFolder": project}),
    );
    let probed = asked.elapsed();
    let listed = ping(&unsent);
    assert_eq!(listed["description"], "Answers a ping.");
    assert_eq!(listed["argumentHint"], "[host]");
    assert_eq!(listed["source"], "project");
    assert_eq!(listed["trigger"], "$");
    let plugin = unsent["entries"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["source"] == "plugin")
        .map(|entry| (entry["name"].clone(), entry["plugin"].clone()));

    let create = json!({
        "id": "create", "agent": "codex", "baseFolder": project, "folder": project,
        "reasoning": "low",
    });
    write(&mut stream, kind::CREATE, &create);
    let created = reply(&mut stream, "create", &mut events);
    let conversation = created["result"]["summary"]["id"].clone();
    let running = ask(
        &mut stream,
        json!({"id": "running", "conversation": conversation}),
    );
    ping(&running);
    let subscribe = json!({"id": "subscribe", "conversation": conversation, "after": 0});
    write(&mut stream, kind::SUBSCRIBE, &subscribe);
    reply(&mut stream, "subscribe", &mut events);
    let send = json!({"id": "send", "conversation": conversation, "text": "$ping"});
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
    let answer = events
        .iter()
        .filter(|event| event["event"]["type"] == "item.completed")
        .filter_map(|event| event["event"]["text"].as_str())
        .next_back()
        .unwrap_or_default()
        .to_owned();
    let tools = events
        .iter()
        .find(|event| event["event"]["type"] == "turn.completed")
        .map(|event| event["event"]["toolCalls"].clone());
    println!(
        "live codex skills: {} entries in {}ms, running {}, ping {listed}, a plugin {plugin:?}; \
         $ping answered {answer:?} with {tools:?} tool call(s)",
        unsent["total"],
        probed.as_millis(),
        running["total"],
    );
    assert!(answer.contains("pong-7431"), "{events:?}");
    stop.store(true, Ordering::SeqCst);
    drop(stream);
    server.join().unwrap();
}

/// A second client of the live host: what it is told is kept, whatever it was waiting for.
struct Watcher {
    stream: UnixStream,
    events: Vec<Value>,
}

impl Watcher {
    fn connect(socket: &Path, name: &str) -> Self {
        let stream = UnixStream::connect(socket).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(150)))
            .unwrap();
        let mut watcher = Self {
            stream,
            events: Vec::new(),
        };
        let hello = json!({"id": "hello", "protocol": 1, "client": {"name": name, "kind": "test"}});
        watcher.request(kind::HELLO, &hello);
        watcher
    }

    fn request(&mut self, frame: u8, body: &Value) -> Value {
        write(&mut self.stream, frame, body);
        reply(
            &mut self.stream,
            body["id"].as_str().unwrap(),
            &mut self.events,
        )
    }

    fn of(&self, name: &str) -> Vec<Value> {
        self.events
            .iter()
            .map(|event| &event["event"])
            .filter(|event| event["type"] == name)
            .cloned()
            .collect()
    }

    /// Reads on until `done`, however many turns that takes.
    fn wait(&mut self, done: impl Fn(&Self) -> bool) {
        while !done(self) {
            let (frame, payload) = read_frame(&mut self.stream)
                .unwrap()
                .expect("the host hung up");
            if frame == kind::EVENT {
                self.events.push(serde_json::from_slice(&payload).unwrap());
            }
        }
    }

    /// Reads until there are `count` events of a type.
    fn until(&mut self, name: &str, count: usize) -> Vec<Value> {
        while self.of(name).len() < count {
            // A turn that ends first will never send what is waited for.
            assert!(
                name == "turn.completed" || self.of("turn.completed").is_empty(),
                "the turn ended without {count} {name}: {:?}",
                self.events
            );
            let (frame, payload) = read_frame(&mut self.stream)
                .unwrap()
                .expect("the host hung up");
            if frame == kind::EVENT {
                self.events.push(serde_json::from_slice(&payload).unwrap());
            }
        }
        self.of(name)
    }
}

/// Spends real tokens, so it only runs when asked for.
#[test]
#[ignore = "runs a real Codex turn"]
fn a_live_grouped_question_is_answered_from_a_second_client() {
    if std::env::var_os("MYTERM_LIVE_AGENT").is_none() {
        return;
    }
    let root = tempfile::Builder::new().prefix("cx").tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let mut config = Config::new(root.path().join("state"), login_shell());
    config.is_frontend = Box::new(|_| false);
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
    let mut sender = Watcher::connect(&socket, "client-a");
    let mut answerer = Watcher::connect(&socket, "client-b");
    let mut create = json!({
        "id": "create", "agent": "codex", "baseFolder": project, "folder": project,
        "reasoning": "low",
    });
    if let Some(model) = &model {
        create["model"] = json!(model.id);
    }
    let created = sender.request(kind::CREATE, &create);
    let conversation = created["result"]["summary"]["id"].clone();
    let subscribe = json!({"id": "subscribe", "conversation": conversation, "after": 0});
    sender.request(kind::SUBSCRIBE, &subscribe);
    answerer.request(kind::SUBSCRIBE, &subscribe);
    sender.request(
        kind::SEND,
        &json!({
            "id": "send", "conversation": conversation,
            "text": "Call the request_user_input tool exactly once, with exactly two questions in \
                     that one call (the blocking tool, not any async message tool). Question one \
                     has id colour: which colour, with options Red and Blue. Question two has id \
                     size: which size, with options Small and Large. When the answers come back, \
                     reply by repeating every string of every answer verbatim, including any note.",
        }),
    );

    let asked = sender.until("prompt.requested", 2);
    let seen = answerer.until("prompt.requested", 2);
    assert_eq!(asked, seen);
    let group = asked[0]["group"].clone();
    assert!(group.is_string(), "{asked:?}");
    for (index, prompt) in asked.iter().enumerate() {
        assert_eq!(prompt["group"], group);
        assert_eq!(prompt["index"], index);
        assert_eq!(prompt["count"], 2);
        assert_eq!(prompt["options"].as_array().unwrap().len(), 2, "{prompt}");
    }
    // Which of the two ways of asking the model took. A message that asks lists its options as
    // its own text, just ahead of the prompts; either way can leave them non-blocking.
    let by_message = sender.of("item.completed").iter().any(|item| {
        item["text"]
            .as_str()
            .is_some_and(|text| text.contains("- Large"))
    });
    let route = if by_message {
        "an async message"
    } else {
        "request_user_input"
    };
    let blocking = asked[0]["blocking"].clone();
    let option =
        |prompt: &Value, at: usize| prompt["options"][at]["id"].as_str().unwrap().to_owned();
    let chosen = [option(&asked[0], 1), option(&asked[1], 0)];
    let note = "navy-4417 please";
    for (index, prompt) in asked.iter().enumerate() {
        let mut decision = json!({"choices": [chosen[index]]});
        if index == 0 {
            decision["notes"] = json!({ chosen[0].clone(): note });
        }
        answerer.request(
            kind::ANSWER,
            &json!({
                "id": format!("answer-{index}"), "conversation": conversation,
                "prompt": prompt["prompt"], "decision": decision,
            }),
        );
    }

    sender.wait(|watcher| watcher.of("prompt.resolved").len() == 2);
    answerer.wait(|watcher| watcher.of("prompt.resolved").len() == 2);
    let resolved = sender.of("prompt.resolved");
    assert_eq!(resolved, answerer.of("prompt.resolved"));
    for event in &resolved {
        assert_eq!(event["outcome"], "answered", "{event}");
        assert_eq!(event["by"]["name"], "client-b", "{event}");
    }
    // By either way the model has the answers once it says all of them back.
    let expected = [chosen[0].as_str(), chosen[1].as_str(), note];
    let repeated = |watcher: &Watcher| {
        watcher
            .of("item.completed")
            .iter()
            .filter_map(|item| item["text"].as_str())
            .find(|text| expected.iter().all(|part| text.contains(part)))
            .map(str::to_owned)
    };
    sender.wait(|watcher| repeated(watcher).is_some());
    let answer = repeated(&sender).unwrap_or_default();
    println!(
        "live codex grouped question by {route} (blocking {blocking}): group {group}, {} questions {:?} / {:?}, answered by {} \
         with {chosen:?} and note {note:?}; codex replied {answer:?}",
        asked.len(),
        asked[0]["title"],
        asked[1]["title"],
        resolved[0]["by"]["name"],
    );
    stop.store(true, Ordering::SeqCst);
    drop((sender, answerer));
    server.join().unwrap();
}

/// The plain recording with a message steered in once its turn has started. `answer` is what
/// Codex says to that; `echo` whether it then takes the message up.
fn steered(folder: &Path, answer: &Value, echo: bool) -> PathBuf {
    let recording = folder.join("steer.jsonl");
    let mut lines = Vec::new();
    for line in std::fs::read_to_string(fixtures().join("plain.jsonl"))
        .unwrap()
        .lines()
    {
        lines.push(line.to_owned());
        let entry: Value = serde_json::from_str(line).unwrap();
        if entry["msg"]["method"] != "turn/started" {
            continue;
        }
        let params = &entry["msg"]["params"];
        lines.push(json!({"dir": "out", "msg": {"id": 900, "method": "turn/steer"}}).to_string());
        let mut answer = answer.clone();
        answer["id"] = json!(900);
        lines.push(json!({"dir": "in", "msg": answer}).to_string());
        if echo {
            lines.push(
                json!({"dir": "in", "msg": {"method": "item/started", "params": {
                    "threadId": params["threadId"], "turnId": params["turn"]["id"],
                    "item": {"type": "userMessage", "id": "u", "clientId": "mine", "content": []},
                }}})
                .to_string(),
            );
        }
    }
    std::fs::write(&recording, lines.join("\n")).unwrap();
    recording
}

fn steer(answer: &Value, echo: bool) -> (Steer, Vec<String>) {
    let folder = tempfile::tempdir().unwrap();
    let recording = steered(folder.path(), answer, echo);
    let mut session = Session::of(&recording, None, Permissions::Ask, &[]);
    let early = session.agent.steer("early", "no turn yet".into()).unwrap();
    assert_eq!(early, Steer::Refused);
    session.agent.send("go".into()).unwrap();
    session.until(|event| matches!(event, AgentEvent::TurnStarted));
    let taken = session.agent.steer("mine", "also this".into()).unwrap();
    session.finish();
    let sent = session.sent(5);
    let steer = sent
        .iter()
        .find(|line| line["method"] == "turn/steer")
        .unwrap();
    assert_eq!(steer["params"]["clientUserMessageId"], "mine");
    assert_eq!(steer["params"]["input"][0]["text"], "also this");
    assert!(steer["params"]["expectedTurnId"].is_string());
    let said = session
        .seen
        .iter()
        .filter_map(|event| match event {
            AgentEvent::Steered { key } => Some(format!("steered {key}")),
            AgentEvent::SteerLost { key } => Some(format!("lost {key}")),
            _ => None,
        })
        .collect();
    (taken, said)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_steered_message_counts_as_read_when_codex_takes_it_up() {
    let accepted = json!({"result": {"turnId": "t"}});
    assert_eq!(
        steer(&accepted, true),
        (Steer::Taken, vec!["steered mine".into()])
    );
    assert_eq!(
        steer(&accepted, false),
        (Steer::Taken, vec!["lost mine".into()])
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_refused_steer_says_nothing_was_taken() {
    let refused = json!({"error": {"code": -32600, "message": "no active turn to steer"}});
    // The turn can end before the refusal is dealt with and call it lost as well, which the host
    // ignores for a message it no longer counts as steered.
    let (taken, said) = steer(&refused, false);
    assert_eq!(taken, Steer::Refused);
    assert!(!said.contains(&"steered mine".to_owned()), "{said:?}");
}
