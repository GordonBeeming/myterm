mod conversation_client;
use myterm_server::conversation::agent::{AgentEvent, AgentFactory, StartOptions};
use myterm_server::conversation::environment::login_shell;
use myterm_server::conversation::events::{Permissions, TurnStatus};
use myterm_server::conversation::grok::GrokFactory;
use std::sync::{mpsc, Arc};
use std::time::Duration;

#[test]
#[ignore = "uses an installed, signed-in Grok and sends two live prompts"]
fn live_grok_resumes_the_original_session() {
    if std::env::var_os("MYTERM_LIVE_AGENT").is_none() {
        return;
    }
    let factory = GrokFactory;
    let info = factory.info();
    assert!(info.available, "{:?}", info.problem);
    assert!(!factory.models().is_empty());
    assert!(factory.reasonings().iter().any(|level| level == "low"));
    let env = login_shell();
    let dir = tempfile::tempdir().unwrap();
    assert!(!factory.probe_catalogue(&env, dir.path()).entries.is_empty());
    let mut session = None;
    for prompt in [
        "Remember the test word marigold. Reply only marigold. No tools.",
        "Repeat the test word from my last message. No tools.",
    ] {
        let (send, recv) = mpsc::channel();
        let mut agent = factory
            .start(
                StartOptions {
                    folder: dir.path().to_owned(),
                    environment: env.clone(),
                    model: None,
                    reasoning: Some("low".into()),
                    permissions: Permissions::Ask,
                    approve_all: None,
                    profile: None,
                    session_id: session.clone(),
                },
                Arc::new(move |e| {
                    let _ = send.send(e);
                }),
            )
            .unwrap();
        let mut catalogue = agent.catalogue(true);
        while catalogue.state == myterm_server::conversation::agent::CatalogueState::Loading {
            std::thread::sleep(Duration::from_millis(50));
            catalogue = agent.catalogue(false);
        }
        assert!(!catalogue.entries.is_empty());
        agent.set_permissions(Permissions::Plan).unwrap();
        agent.set_permissions(Permissions::Ask).unwrap();
        agent.send(prompt.into()).unwrap();
        let mut text = String::new();
        loop {
            match recv.recv_timeout(Duration::from_secs(90)).unwrap() {
                AgentEvent::Session { session_id } => {
                    if let Some(id) = &session {
                        assert_eq!(id, &session_id)
                    }
                    session = Some(session_id)
                }
                AgentEvent::ItemDelta { text: delta, .. } => text.push_str(&delta),
                AgentEvent::Error { message, .. } => panic!("{message}"),
                AgentEvent::TurnCompleted { status } => {
                    assert_eq!(status, TurnStatus::Completed);
                    break;
                }
                AgentEvent::Exited => panic!("Grok exited"),
                _ => {}
            }
        }
        assert!(text.to_lowercase().contains("marigold"));
        assert!(session.is_some());
        agent.stop().unwrap();
    }
}

#[test]
#[ignore = "runs Grok through the host with MYTERM_LIVE_AGENT=1"]
fn live_question_round_trips_through_the_host() {
    use conversation_client::{of_type, Client};
    use myterm_server::conversation::{protocol::kind, serve, Config, Host};
    use serde_json::json;
    use std::os::unix::net::UnixListener;
    use std::sync::atomic::{AtomicBool, Ordering};
    if std::env::var_os("MYTERM_LIVE_AGENT").is_none() {
        return;
    }
    let root = tempfile::tempdir().unwrap();
    let folder = root.path().join("project");
    std::fs::create_dir(&folder).unwrap();
    let mut config = Config::new(root.path().join("state"), login_shell());
    config.is_frontend = Box::new(|_| false);
    let host = Host::new(config).unwrap();
    let socket = root.path().join("s");
    let listener = UnixListener::bind(&socket).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let done = stop.clone();
    let server = std::thread::spawn(move || {
        serve(host, listener, |_| Ok(()), || done.load(Ordering::SeqCst)).unwrap()
    });
    let mut client = Client::connect(&socket);
    client
        .stream
        .set_read_timeout(Some(Duration::from_secs(120)))
        .unwrap();
    let (frame, hello) = client.request(
        kind::HELLO,
        json!({"protocol":1,"client":{"name":"test","kind":"test"}}),
    );
    assert_eq!(frame, kind::HELLO_OK);
    assert!(hello["agents"]
        .as_array()
        .unwrap()
        .iter()
        .any(|row| row["agent"] == "grok"));
    let summary = client.ok(
        kind::CREATE,
        json!({"agent":"grok","baseFolder":folder,"folder":folder,"reasoning":"low"}),
    );
    let id = summary["summary"]["id"].as_str().unwrap();
    let mut log = client.subscribe(id);
    client.send(id,"Use the ask_user_question tool to ask me to choose between red and blue. Then reply only with my chosen colour. No other tools.");
    let prompt = client.until(&mut log, |e| {
        e["type"] == "prompt.requested" || e["type"] == "turn.completed"
    });
    assert_eq!(prompt["kind"], "question", "{prompt}");
    let option = prompt["options"]
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["label"].as_str().unwrap().to_lowercase() == "blue")
        .unwrap();
    client.ok(
        kind::ANSWER,
        json!({"conversation":id,"prompt":prompt["prompt"],"decision":{"choices":[option["id"]]}}),
    );
    let turn = client.until(&mut log, |e| e["type"] == "turn.completed");
    stop.store(true, Ordering::SeqCst);
    drop(client);
    server.join().unwrap();
    assert_eq!(turn["status"], "completed");
    assert!(of_type(&log, "item.completed")
        .iter()
        .filter_map(|i| i["text"].as_str())
        .next_back()
        .unwrap()
        .to_lowercase()
        .contains("blue"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_partial_permission_change_retires_the_process() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("grok");
    // The first three calls initialize a new session. Let the policy RPC succeed,
    // then fail the mode switch after Grok has already applied full access.
    std::fs::write(
        &exe,
        r#"#!/bin/sh
read -r init
echo '{"id":1,"result":{"protocolVersion":1}}'
read -r new
echo '{"id":2,"result":{"sessionId":"test"}}'
read -r mode
echo '{"id":3,"result":{}}'
read -r resume
case "$resume" in
  *'"yoloMode":true'*) echo '{"id":4,"result":{}}' ;;
  *) exit 1 ;;
esac
read -r mode
echo '{"id":5,"error":{"message":"mode refused"}}'
read -r unexpected
"#,
    )
    .unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
    let (tx, rx) = mpsc::channel();
    let mut agent = GrokFactory
        .start(
            StartOptions {
                folder: dir.path().into(),
                environment: std::collections::BTreeMap::from([(
                    "PATH".into(),
                    dir.path().to_str().unwrap().into(),
                )]),
                model: None,
                reasoning: None,
                permissions: Permissions::Ask,
                approve_all: None,
                profile: None,
                session_id: None,
            },
            Arc::new(move |e| {
                let _ = tx.send(e);
            }),
        )
        .unwrap();
    for command in ["/always-approve on", "/yolo", "  /YoLo on"] {
        assert!(agent.send(command.into()).is_err());
    }
    assert!(agent
        .set_permissions(Permissions::Full)
        .unwrap_err()
        .message
        .contains("mode refused"));
    loop {
        if matches!(
            rx.recv_timeout(Duration::from_secs(3)).unwrap(),
            AgentEvent::Exited
        ) {
            break;
        }
    }
}
