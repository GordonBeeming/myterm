//! Drives the real conversation host over its socket with the scripted agent.

use myterm_server::conversation::agent::{
    Agent, AgentEvent, AgentFactory, AgentInfo, AgentSink, Catalogue, CatalogueEntry, EntryKind,
    Input, ItemEnd, ItemStart, Model, PromptAsk, PromptGroup, StartOptions, Steer,
};
use myterm_server::conversation::events::{
    BackgroundKind, BackgroundTask, Choice, Delivery, Event, EventBody, Image, ItemKind,
    ItemStatus, Permissions, PromptKind, Sequenced, Status, TurnStatus,
};
use myterm_server::conversation::protocol::{kind, read_frame, Decision, Failure};
use myterm_server::conversation::scripted::{ScriptedFactory, Timing};
use myterm_server::conversation::store::Store;
use myterm_server::conversation::{serve, Config, Host};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

mod conversation_client;
use conversation_client::{contiguous, of_type, state, turns_completed, your_move, Client};

type Started = (Option<String>, BTreeMap<String, String>);

/// The scripted agent, remembering what each start was given.
struct Recording {
    inner: ScriptedFactory,
    started: Arc<Mutex<Vec<Started>>>,
}

impl AgentFactory for Recording {
    fn name(&self) -> &'static str {
        self.inner.name()
    }
    fn info(&self) -> AgentInfo {
        self.inner.info()
    }
    fn models(&self) -> Vec<Model> {
        self.inner.models()
    }
    fn reasonings(&self) -> Vec<String> {
        self.inner.reasonings()
    }
    fn probe_catalogue(&self, environment: &BTreeMap<String, String>, folder: &Path) -> Catalogue {
        self.inner.probe_catalogue(environment, folder)
    }
    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        self.started
            .lock()
            .unwrap()
            .push((options.session_id.clone(), options.environment.clone()));
        self.inner.start(options, events)
    }
}

struct Server {
    root: tempfile::TempDir,
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
    started: Arc<Mutex<Vec<Started>>>,
    peers: Arc<AtomicUsize>,
    host: Option<Arc<Host>>,
}

impl Server {
    fn start() -> Self {
        Self::with(|_| {})
    }

    fn with(configure: impl FnOnce(&mut Config)) -> Self {
        let root = tempfile::Builder::new().prefix("conv").tempdir().unwrap();
        std::fs::create_dir(root.path().join("project")).unwrap();
        let mut server = Self {
            root,
            stop: Arc::default(),
            thread: None,
            started: Arc::default(),
            peers: Arc::default(),
            host: None,
        };
        server.run(configure);
        server
    }

    fn run(&mut self, configure: impl FnOnce(&mut Config)) {
        let environment = BTreeMap::from([("PATH".into(), "/usr/bin:/bin".into())]);
        let mut config = Config::new(self.path("state"), environment);
        config.agents.push(Arc::new(Recording {
            inner: ScriptedFactory {
                timing: Timing {
                    step: Duration::from_millis(5),
                    slow: Duration::from_millis(400),
                },
            },
            started: Arc::clone(&self.started),
        }));
        // Every test client runs this executable, so a test says which one is the frontend.
        let peers = Arc::clone(&self.peers);
        config.is_frontend = Box::new(move |_| peers.load(Ordering::SeqCst) == 1);
        // How full this computer's disk is has nothing to do with most tests.
        config.free_space = Box::new(|_| None);
        configure(&mut config);
        let host = Host::new(config).unwrap();
        self.host = Some(Arc::clone(&host));
        let socket = self.path("s");
        if socket.exists() {
            std::fs::remove_file(&socket).unwrap();
        }
        let listener = UnixListener::bind(&socket).unwrap();
        self.stop = Arc::default();
        let stop = Arc::clone(&self.stop);
        self.thread = Some(thread::spawn(move || {
            serve(host, listener, |_| Ok(()), || stop.load(Ordering::SeqCst)).unwrap();
        }));
    }

    fn halt(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        self.host = None;
        if let Some(thread) = self.thread.take() {
            thread.join().unwrap();
        }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.root.path().join(name)
    }

    fn project(&self) -> String {
        self.path("project").to_string_lossy().into_owned()
    }

    fn client(&self, name: &str, client_kind: &str) -> Client {
        let mut client = Client::connect(&self.path("s"));
        let reply = client.request(
            kind::HELLO,
            json!({"protocol": 1, "client": {"name": name, "kind": client_kind}}),
        );
        assert_eq!(reply.0, kind::HELLO_OK);
        client
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.halt();
    }
}

#[test]
fn fixture_events_survive_a_round_trip() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../Tests/Fixtures/Conversation/basic-events.jsonl");
    for text in std::fs::read_to_string(path).unwrap().lines() {
        let original: Value = serde_json::from_str(text).unwrap();
        let line: Sequenced = serde_json::from_str(text).unwrap();
        assert_eq!(serde_json::to_value(&line).unwrap(), original);
        let name = original["event"]["type"].as_str().unwrap();
        match line.event.body() {
            // Typed decoding loses nothing for any type this build knows.
            Some(body) => assert_eq!(serde_json::to_value(body).unwrap(), original["event"]),
            None => assert_eq!(name, "future.unknown"),
        }
    }
    let extra = json!({"type": "turn.started", "turn": "t", "later": {"a": 1}});
    let event: Event = serde_json::from_value(extra.clone()).unwrap();
    assert!(matches!(event.body(), Some(EventBody::TurnStarted { .. })));
    assert_eq!(serde_json::to_value(event).unwrap(), extra);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_full_turn_sends_headlines_and_keeps_details_back() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    assert_eq!(log[0]["event"]["type"], "conversation.created");
    assert_eq!(log[0]["event"]["summary"]["state"], json!({"kind": "idle"}));
    client.send(&conversation, "hello there");
    client.until(&mut log, your_move);
    contiguous(&log);

    assert_eq!(of_type(&log, "message.user")[0]["delivery"], "queued");
    let deliveries: Vec<_> = of_type(&log, "message.delivery")
        .iter()
        .map(|event| event["delivery"].clone())
        .collect();
    assert_eq!(deliveries, ["sending", "delivered"]);
    let states: Vec<_> = of_type(&log, "state.changed")
        .iter()
        .map(|event| event["state"]["kind"].clone())
        .collect();
    assert_eq!(states.first(), Some(&json!("working")));
    assert_eq!(states.last(), Some(&json!("waiting")));
    let turn = of_type(&log, "turn.completed")[0];
    assert_eq!(turn["status"], "completed");
    assert_eq!(turn["toolCalls"], 2);
    let status = of_type(&log, "status.changed")[0];
    assert_eq!(status["status"]["contextUsed"], 1000);

    let deltas: String = of_type(&log, "item.delta")
        .iter()
        .map(|event| event["text"].as_str().unwrap())
        .collect();
    let answer = of_type(&log, "item.completed")
        .into_iter()
        .find(|event| event.get("text").is_some())
        .unwrap();
    assert_eq!(answer["text"], deltas);
    assert!(log
        .iter()
        .filter(|line| line["event"]["type"] == "item.delta")
        .all(|line| line.get("seq").is_none()));

    for event in of_type(&log, "item.started")
        .into_iter()
        .chain(of_type(&log, "item.completed"))
    {
        assert!(event.get("input").is_none() && event.get("output").is_none());
    }
    let everything = serde_json::to_string(&log).unwrap();
    assert!(!everything.contains("Notes about the script."));
    assert!(!everything.contains("reads a file, then"));

    let read = of_type(&log, "item.started")
        .into_iter()
        .find(|event| event["tool"] == "Read")
        .unwrap()["item"]
        .clone();
    let detail = client.ok(
        kind::ITEM_DETAIL,
        json!({"conversation": conversation, "item": read, "raw": false}),
    );
    assert_eq!(detail["input"], "file_path: notes.txt");
    assert_eq!(detail["output"], "Notes about the script.");
    assert_eq!(detail["truncated"], false);
    let raw = client.ok(
        kind::ITEM_DETAIL,
        json!({"conversation": conversation, "item": read, "raw": true}),
    );
    assert_eq!(raw["input"], r#"{"file_path":"notes.txt"}"#);
    let thinking = of_type(&log, "item.started")[0]["item"].clone();
    let detail = client.ok(
        kind::ITEM_DETAIL,
        json!({"conversation": conversation, "item": thinking}),
    );
    assert_eq!(
        detail["text"],
        "The script reads a file, then runs a command."
    );

    let list = client.ok(kind::LIST, json!({}));
    assert_eq!(list["conversations"][0]["title"], "hello there");
    let head = log.last().unwrap()["seq"].as_u64().unwrap();
    let history = client.ok(
        kind::HISTORY,
        json!({"conversation": conversation, "before": head, "limit": 3}),
    );
    let sequences: Vec<_> = history["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|line| line["seq"].as_u64().unwrap())
        .collect();
    assert_eq!(sequences, [head - 3, head - 2, head - 1]);
}

/// Whoever watches later is told the same times as whoever watched it happen.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn every_logged_event_says_when_it_happened() {
    let now = || {
        let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
        since.as_millis() as u64
    };
    let server = Server::start();
    let began = now();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "hello there");
    client.until(&mut log, your_move);
    log.retain(|line| line.get("seq").is_some());
    let times: Vec<u64> = log.iter().map(|line| line["event"]["at"].as_u64().unwrap()).collect();
    assert!(times.is_sorted() && times[0] >= began && times[times.len() - 1] <= now(), "{times:?}");

    let later = server.client("Phone", "iphone").subscribe(&conversation);
    let events = |log: &[Value]| log.iter().map(|line| line["event"].clone()).collect::<Vec<_>>();
    assert_eq!(events(&later), events(&log));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn clients_see_each_other_and_cannot_name_an_author() {
    let server = Server::start();
    let mut mac = server.client("Studio Mac", "mac");
    let mut phone = server.client("iPhone", "iphone");
    phone.ok(kind::WATCH_LIST, json!({"on": true}));
    let conversation = mac.create(&server.project());
    let (frame, update) = phone.read();
    assert_eq!(frame, kind::LIST_UPDATE);
    assert_eq!(update["summary"]["id"], conversation.as_str());
    phone.ok(kind::WATCH_LIST, json!({"on": false}));
    let mut mac_log = mac.subscribe(&conversation);
    let mut phone_log = phone.subscribe(&conversation);

    mac.ok(
        kind::SEND,
        json!({
            "conversation": conversation,
            "text": "from the mac",
            "author": {"clientId": "forged", "name": "Someone else", "kind": "iphone"},
        }),
    );
    mac.until(&mut mac_log, your_move);
    phone.until(&mut phone_log, your_move);
    phone.send(&conversation, "from the phone");
    mac.until(&mut mac_log, |event| {
        event["type"] == "message.user" && event["text"] == "from the phone"
    });
    phone.until(&mut phone_log, |event| {
        event["type"] == "message.user" && event["text"] == "from the phone"
    });

    for log in [&mac_log, &phone_log] {
        let messages = of_type(log, "message.user");
        assert_eq!(messages[0]["author"]["name"], "Studio Mac");
        assert_eq!(messages[0]["author"]["kind"], "mac");
        assert_eq!(messages[1]["author"]["name"], "iPhone");
        assert_ne!(
            messages[0]["author"]["clientId"],
            messages[1]["author"]["clientId"]
        );
        assert_ne!(messages[0]["author"]["clientId"], "forged");
    }
}

fn closed(client: &mut Client) -> bool {
    matches!(read_frame(&mut client.stream), Ok(None) | Err(_))
}

const PHONE: &str = "0123456789abcdef0123456789abcdef";

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_frontend_must_vouch_first_and_its_client_is_the_author() {
    let server = Server::start();
    server.peers.store(1, Ordering::SeqCst);
    let hello = json!({"id": "h", "protocol": 1, "client": {"name": "x", "kind": "test"}});
    for (frame, body) in [
        (kind::HELLO, hello.clone()),
        (kind::VOUCH, json!({"clientId": "not-hex"})),
    ] {
        let mut silent = Client::connect(&server.path("s"));
        silent.write(frame, &body);
        assert!(closed(&mut silent));
    }

    let mut phone = Client::connect(&server.path("s"));
    let vouched = phone.ok(
        kind::VOUCH,
        json!({"clientId": PHONE, "name": "Gordon's iPhone", "kind": "iphone"}),
    );
    assert_eq!(vouched, json!({}));
    assert_eq!(phone.request(kind::HELLO, hello).0, kind::HELLO_OK);
    let conversation = phone.create(&server.project());
    let mut log = phone.subscribe(&conversation);
    let send = json!({"id": "send-1", "conversation": conversation, "text": "hi"});
    phone.ok(kind::SEND, send);
    // A path here means nothing on the phone, and could name any image on this computer.
    let path = server.path("shot.png");
    std::fs::write(&path, b"\x89PNG\r\n\x1a\n").unwrap();
    let images = json!([{"name": "Image 1", "path": path}]);
    let send = json!({"conversation": conversation, "text": "look", "images": images});
    assert_eq!(phone.error(kind::SEND, send).0, "invalid");
    let message = phone.until(&mut log, |event| event["type"] == "message.user");
    assert_eq!(message["request"], "send-1");
    assert_eq!(
        message["author"],
        json!({"clientId": PHONE, "name": "Gordon's iPhone", "kind": "iphone"})
    );
    // A second vouch cannot rename the connection.
    phone.write(kind::VOUCH, &json!({"clientId": PHONE}));
    while read_frame(&mut phone.stream).is_ok_and(|frame| frame.is_some()) {}
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_phone_attaches_only_what_it_uploaded_and_keeps_it_across_a_restart() {
    let uploads = tempfile::tempdir().unwrap();
    let folder = uploads.path().join("server-images");
    std::fs::create_dir(&folder).unwrap();
    let png = b"\x89PNG\r\n\x1a\n";
    let uploaded: Vec<_> = (0..4)
        .map(|index| {
            let path = folder.join(format!("{index}.png"));
            std::fs::write(&path, png).unwrap();
            path
        })
        .collect();
    let outside = uploads.path().join("outside.png");
    std::fs::write(&outside, png).unwrap();
    std::os::unix::fs::symlink(&outside, folder.join("link.png")).unwrap();
    std::fs::hard_link(&outside, folder.join("hard.png")).unwrap();
    let dotted = folder.join("../outside.png");

    let allowed = folder.clone();
    let mut server = Server::with(move |config| config.uploads_directory = Some(allowed));
    server.peers.store(1, Ordering::SeqCst);
    let phone = |server: &Server| {
        let mut phone = Client::connect(&server.path("s"));
        phone.ok(
            kind::VOUCH,
            json!({"clientId": PHONE, "name": "iPhone", "kind": "iphone"}),
        );
        let hello = json!({"id": "h", "protocol": 1, "client": {"name": "x", "kind": "test"}});
        assert_eq!(phone.request(kind::HELLO, hello).0, kind::HELLO_OK);
        phone
    };
    let mut client = phone(&server);
    let conversation = client.create(&server.project());
    let attach = |paths: &[PathBuf], text: &str| {
        let images: Vec<Value> = paths
            .iter()
            .enumerate()
            .map(|(index, path)| json!({"name": format!("Image {index}"), "path": path}))
            .collect();
        json!({"conversation": conversation, "text": text, "images": images})
    };
    for refused in [&outside, &folder.join("link.png"), &folder.join("hard.png"), &dotted] {
        // Refused even beside one that is fine.
        let send = attach(&[uploaded[0].clone(), refused.clone()], "look");
        let (code, message) = client.error(kind::SEND, send);
        assert_eq!(code, "invalid", "{refused:?}");
        assert!(message.contains("on the server itself"), "{message}");
    }
    let file = folder.join("abc/report.csv");
    std::fs::create_dir(folder.join("abc")).unwrap();
    std::fs::write(&file, b"a,b\n").unwrap();
    let text = format!("Compare these\n[File 1] is {}", file.display());
    // What the scripted agent says once it has opened all five.
    let read_all = "read Image 0 8\nread Image 1 8\nread Image 2 8\nread Image 3 8\nread File 1 4";
    let answered = |event: &Value| {
        event["type"] == "item.completed"
            && event["item"].is_string()
            && event["text"].as_str().is_some_and(|text| text.contains("read "))
    };
    client.ok(kind::SEND, attach(&uploaded, &text));
    let mut log = client.subscribe(&conversation);
    let message = client.until(&mut log, |event| event["type"] == "message.user");
    assert_eq!(message["images"].as_array().unwrap().len(), 4);
    let answer = client.until(&mut log, answered);
    assert!(answer["text"].as_str().unwrap().contains(read_all), "{answer}");

    server.halt();
    let allowed = folder.clone();
    server.run(move |config| config.uploads_directory = Some(allowed));
    server.peers.store(1, Ordering::SeqCst);
    let mut client = phone(&server);
    let log = client.subscribe(&conversation);
    let said = of_type(&log, "message.user");
    assert_eq!(said[0]["text"], text);
    assert_eq!(said[0]["images"][3]["path"], json!(uploaded[3]));
    assert!(uploaded.iter().all(|path| path.is_file()));
    let mut log = client.subscribe(&conversation);
    client.ok(
        kind::SEND,
        json!({"conversation": conversation, "text": "and the second one again?"}),
    );
    client.until(&mut log, |event| event["request"].is_string() && event["text"] == "and the second one again?");
    let answer = client.until(&mut log, answered);
    assert!(answer["text"].as_str().unwrap().contains(read_all), "{answer}");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_local_client_cannot_vouch() {
    let server = Server::start();
    for greeted in [false, true] {
        let mut client = if greeted {
            server.client("Studio Mac", "mac")
        } else {
            Client::connect(&server.path("s"))
        };
        client.write(kind::VOUCH, &json!({"id": "v", "clientId": PHONE}));
        assert!(closed(&mut client));
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_repeated_request_does_nothing_twice() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let create = json!({"id": "c-1", "agent": "scripted", "baseFolder": folder, "folder": folder});
    let first = client.ok(kind::CREATE, create.clone());
    assert_eq!(client.ok(kind::CREATE, create), first);
    let list = client.ok(kind::LIST, json!({}));
    assert_eq!(list["conversations"].as_array().unwrap().len(), 1);

    let conversation = first["summary"]["id"].as_str().unwrap();
    let send = json!({"id": "s-1", "conversation": conversation, "text": "once"});
    let message = client.ok(kind::SEND, send.clone());
    assert_eq!(client.ok(kind::SEND, send), message);
    let mut log = client.subscribe(conversation);
    client.until(&mut log, your_move);
    assert_eq!(of_type(&log, "message.user").len(), 1);
    assert_eq!(of_type(&log, "turn.started").len(), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_message_sent_mid_turn_waits_its_turn_and_any_client_can_interrupt() {
    let server = Server::start();
    let mut mac = server.client("Studio Mac", "mac");
    let mut phone = server.client("iPhone", "iphone");
    let conversation = mac.create(&server.project());
    let mut log = mac.subscribe(&conversation);
    mac.send(&conversation, "slow one");
    mac.until(&mut log, |event| event["type"] == "turn.started");
    let second = phone.send(&conversation, "second");
    phone.ok(kind::INTERRUPT, json!({"conversation": conversation}));
    turns_completed(&mut mac, &mut log, 2);

    let turns = of_type(&log, "turn.completed");
    assert_eq!(turns[0]["status"], "interrupted");
    assert_eq!(turns[1]["status"], "completed");
    let position = |matches: &dyn Fn(&Value) -> bool| {
        log.iter().position(|line| matches(&line["event"])).unwrap()
    };
    let first_end = position(&|event| event["type"] == "turn.completed");
    let second_sent =
        position(&|event| event["message"] == second.as_str() && event["delivery"] == "sending");
    assert!(first_end < second_sent);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn prompts_block_until_the_first_answer() {
    let server = Server::start();
    let mut mac = server.client("Studio Mac", "mac");
    let mut phone = server.client("iPhone", "iphone");
    let conversation = mac.create(&server.project());
    let mut log = mac.subscribe(&conversation);

    mac.send(&conversation, "ask permission");
    let prompt = mac.until(&mut log, |event| event["type"] == "prompt.requested");
    assert_eq!(prompt["blocking"], true);
    mac.until(&mut log, |event| state(event, "waiting", "permission"));
    let answer = |choice: &str| {
        json!({
            "conversation": conversation,
            "prompt": prompt["prompt"],
            "decision": {"choice": choice},
        })
    };
    assert_eq!(phone.error(kind::ANSWER, answer("maybe")).0, "invalid");
    let mut winning = answer("allow");
    winning["id"] = "a-1".into();
    phone.ok(kind::ANSWER, winning.clone());
    assert_eq!(mac.error(kind::ANSWER, answer("deny")).0, "resolved");
    phone.ok(kind::ANSWER, winning);
    mac.until(&mut log, your_move);
    let resolved = of_type(&log, "prompt.resolved");
    assert_eq!(resolved.len(), 1);
    assert_eq!(resolved[0]["by"]["name"], "iPhone");
    assert_eq!(resolved[0]["label"], "Allow once");

    let before = log.len();
    mac.send(&conversation, "ask question");
    loop {
        log.push(mac.next_event());
        if state(&log.last().unwrap()["event"], "waiting", "question") {
            break;
        }
    }
    let question = of_type(&log[before..], "prompt.requested")[0].clone();
    assert_eq!(question["options"].as_array().unwrap().len(), 3);
    mac.ok(
        kind::ANSWER,
        json!({
            "conversation": conversation,
            "prompt": question["prompt"],
            "decision": {"choices": ["green"]},
        }),
    );
    turns_completed(&mut mac, &mut log, 2);

    mac.send(&conversation, "please fail");
    turns_completed(&mut mac, &mut log, 3);
    assert_eq!(of_type(&log, "turn.completed")[2]["status"], "failed");
    assert_eq!(of_type(&log, "error").len(), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn settings_are_recorded_with_who_changed_them() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    for (frame, key, value) in [
        (kind::SET_MODEL, "model", "script-2"),
        (kind::SET_REASONING, "reasoning", "low"),
        (kind::SET_PERMISSIONS, "permissions", "plan"),
    ] {
        client.ok(frame, json!({"conversation": conversation, key: value}));
        let changed = client.until(&mut log, |event| {
            event["type"] == "settings.changed" && event[key] == value
        });
        assert_eq!(changed["by"]["name"], "Studio Mac");
    }
    let list = client.ok(kind::LIST, json!({}));
    assert_eq!(list["conversations"][0]["model"], "script-2");
    assert_eq!(list["conversations"][0]["permissions"], "plan");
    client.send(&conversation, "slow goodbye");
    client.until(&mut log, |event| event["type"] == "turn.started");
    client.ok(kind::ARCHIVE, json!({"conversation": conversation}));
    client.until(&mut log, |event| state(event, "idle", ""));
    let send = json!({"conversation": conversation, "text": "no"});
    assert_eq!(client.error(kind::SEND, send).0, "invalid");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_agent_leaving_plan_mode_is_recorded() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let created = client.ok(
        kind::CREATE,
        json!({"agent": "scripted", "baseFolder": folder, "folder": folder, "permissions": "plan"}),
    );
    let conversation = created["summary"]["id"].as_str().unwrap().to_owned();
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "leave plan");
    client.until(&mut log, your_move);

    let changes = of_type(&log, "settings.changed");
    assert_eq!(changes.len(), 1);
    assert_eq!(changes[0]["permissions"], "ask");
    assert_eq!(
        changes[0]["by"],
        json!({"clientId": "agent", "name": "Scripted", "kind": "agent"})
    );
    assert_eq!(
        of_type(&log, "status.changed")[0]["status"]["permissions"],
        "ask"
    );
    let list = client.ok(kind::LIST, json!({}));
    assert_eq!(list["conversations"][0]["permissions"], "ask");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn catch_up_while_events_arrive_has_no_gap_or_duplicate() {
    let server = Server::start();
    let mut mac = server.client("Studio Mac", "mac");
    let conversation = mac.create(&server.project());
    for number in 0..24 {
        mac.send(&conversation, &format!("message {number}"));
    }
    let mut phone = server.client("iPhone", "iphone");
    let mut log = phone.subscribe(&conversation);
    turns_completed(&mut phone, &mut log, 24);
    log.retain(|line| line.get("seq").is_some());
    assert!(log.len() > 256);
    contiguous(&log);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn links_and_references_are_collected_once() {
    let server = Server::start();
    let project = server.project();
    for args in [
        &["init", "-q", "-b", "main"][..],
        &["remote", "add", "origin", "git@github.com:me/demo.git"],
    ] {
        let status = Command::new("git")
            .arg("-C")
            .arg(&project)
            .args(args)
            .status()
            .unwrap();
        assert!(status.success());
    }
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&project);
    let mut log = client.subscribe(&conversation);
    client.send(
        &conversation,
        "See https://example.com/page, #166534, fixes #12, \
         https://github.com/client-a/app/issues/1. Again https://example.com/page",
    );
    client.until(&mut log, your_move);
    let artifacts = of_type(&log, "artifact.added");
    let urls: Vec<_> = artifacts
        .iter()
        .map(|event| event["url"].as_str().unwrap())
        .collect();
    assert_eq!(
        urls,
        [
            "https://github.com/client-a/app/issues/1",
            "https://example.com/page",
        ]
    );
    assert_eq!(artifacts[0]["title"], "client-a/app#1");
    assert_eq!(artifacts[1]["kind"], "link");
    assert!(artifacts
        .iter()
        .all(|event| event.get("sourceMessage").is_some()));
    let status = of_type(&log, "status.changed")[0];
    assert_eq!(status["status"]["branch"], "main");
    assert_eq!(status["status"]["repository"], "project");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_opened_page_reaches_every_client() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    let environment = server.started.lock().unwrap()[0].1.clone();
    for (program, url) in [
        (
            environment["BROWSER"].as_str(),
            "http://localhost:1/browser",
        ),
        ("open", "https://example.com/opened"),
    ] {
        let status = Command::new("/bin/sh")
            .args(["-c", "\"$0\" \"$1\"", program, url])
            .env_clear()
            .envs(&environment)
            .status()
            .unwrap();
        assert!(status.success());
        client.until(&mut log, |event| {
            event["type"] == "open.requested" && event["url"] == url
        });
        client.until(&mut log, |event| {
            event["type"] == "artifact.added" && event["url"] == url && event["kind"] == "opened"
        });
        client.until(&mut log, |event| state(event, "waiting", "review"));
    }
    // The agent's next event ends the wait.
    client.send(&conversation, "carry on");
    turns_completed(&mut client, &mut log, 1);
    client.until(&mut log, your_move);

    client.send(&conversation, "open review");
    loop {
        log.push(client.next_event());
        if state(&log.last().unwrap()["event"], "waiting", "review") {
            break;
        }
    }
    turns_completed(&mut client, &mut log, 2);
}

fn script(server: &Server, text: &str) {
    let path = server.path("setup.sh");
    std::fs::write(&path, format!("#!/bin/sh\n{text}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::create_dir_all(server.path("state")).unwrap();
    std::fs::write(
        server.path("state").join("setup-script"),
        format!("{}\n", path.display()),
    )
    .unwrap();
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_setup_script_fills_the_options_and_prepares_the_folder() {
    let server = Server::start();
    let prepared = server.path("worktree");
    std::fs::create_dir(&prepared).unwrap();
    script(
        &server,
        &format!(
            r#"cat > "{input}.$1"
if [ "$1" = options ]; then
  echo '{{"profiles":[{{"id":"work","label":"Work"}}],"defaults":{{"agent":"scripted","profile":"work"}}}}'
else
  echo '{{"folder":"{folder}","environment":{{"SETUP_VALUE":"yes"}},"model":"script-2"}}'
fi"#,
            input = server.path("input").display(),
            folder = prepared.display(),
        ),
    );
    let mut client = server.client("Studio Mac", "mac");
    let project = server.project();
    let options = client.ok(
        kind::OPTIONS,
        json!({"baseFolder": project, "project": "demo"}),
    );
    assert_eq!(options["profiles"][0]["id"], "work");
    assert_eq!(options["defaults"]["agent"], "scripted");
    assert_eq!(options["models"][0]["id"], "script-1");
    assert_eq!(options["reasonings"], json!(["low", "high"]));
    let sent: Value =
        serde_json::from_slice(&std::fs::read(server.path("input.options")).unwrap()).unwrap();
    assert_eq!(sent["project"], "demo");

    let conversation = client.create(&project);
    assert!(server.started.lock().unwrap().is_empty());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "build it");
    client.until(&mut log, your_move);
    let sent: Value =
        serde_json::from_slice(&std::fs::read(server.path("input.prepare")).unwrap()).unwrap();
    assert_eq!(sent["message"], "build it");
    let folders: Vec<_> = of_type(&log, "status.changed")
        .iter()
        .map(|event| event["status"]["folder"].clone())
        .collect();
    assert_eq!(folders[0], prepared.to_str().unwrap());
    assert_eq!(server.started.lock().unwrap()[0].1["SETUP_VALUE"], "yes");
    let list = client.ok(kind::LIST, json!({}));
    assert_eq!(
        list["conversations"][0]["folder"],
        prepared.to_str().unwrap()
    );
    assert_eq!(list["conversations"][0]["model"], "script-2");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_failing_or_slow_setup_script_is_reported_and_stores_nothing() {
    let server = Server::with(|config| config.setup_timeout = Duration::from_millis(500));
    script(
        &server,
        "echo noise >&2; echo 'no worktree for you' >&2; exit 3",
    );
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let send = json!({"id": "s-1", "conversation": conversation, "text": "go"});
    assert_eq!(
        client.error(kind::SEND, send.clone()),
        ("invalid".into(), "no worktree for you".into())
    );
    // A script left to finish would print nothing, which fails in other words.
    script(&server, "sleep 5");
    let failure = client.error(kind::SEND, send.clone());
    assert_eq!(failure.1, "The setup script took too long.");
    script(&server, "echo not json");
    assert_eq!(client.error(kind::SEND, send).0, "invalid");
    let log = client.subscribe(&conversation);
    assert!(of_type(&log, "message.user").is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_apps_setup_script_setting_outranks_the_state_one() {
    let server = Server::with(|config| {
        config.socket_directory = Some(config.state_directory.parent().unwrap().to_owned());
    });
    let named = |name: &str| {
        let path = server.path(name);
        let text = format!("#!/bin/sh\necho '{{\"profiles\":[{{\"id\":\"{name}\"}}]}}'\n");
        std::fs::write(&path, text).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path.to_str().unwrap().to_owned()
    };
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let mut chosen =
        || client.ok(kind::OPTIONS, json!({"baseFolder": folder}))["profiles"][0]["id"].clone();
    std::fs::write(server.path("state/setup-script"), named("from-state")).unwrap();
    assert_eq!(chosen(), "from-state");
    let setting = server.path("conversations.setup-script");
    std::fs::write(&setting, named("from-app")).unwrap();
    assert_eq!(chosen(), "from-app");
    std::fs::write(&setting, named("rewritten")).unwrap();
    assert_eq!(chosen(), "rewritten");

    let forced = named("from-environment");
    let other = Server::with(move |config| config.setup_script = Some(forced.into()));
    std::fs::write(other.path("state/setup-script"), named("from-state")).unwrap();
    let mut client = other.client("Studio Mac", "mac");
    let options = client.ok(kind::OPTIONS, json!({"baseFolder": other.project()}));
    assert_eq!(options["profiles"][0]["id"], "from-environment");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_unused_host_exits_only_when_nothing_needs_it() {
    let interval = Duration::from_millis(50);
    let server = Server::with(move |config| {
        config.socket_directory = Some(config.state_directory.parent().unwrap().to_owned());
        config.retire_interval = interval;
    });
    let marker = server.path("conversations.enabled");
    std::fs::write(&marker, "").unwrap();
    let running = || {
        thread::sleep(interval * 8);
        !server.thread.as_ref().unwrap().is_finished()
    };
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    drop(client);
    assert!(running(), "asked to stay");
    let mut client = server.client("Studio Mac", "mac");
    std::fs::remove_file(&marker).unwrap();
    assert!(running(), "a client is connected");
    drop(client);
    assert!(running(), "a conversation is not archived");
    client = server.client("Studio Mac", "mac");
    client.ok(kind::ARCHIVE, json!({"conversation": conversation}));
    assert!(running(), "a client is connected");
    drop(client);
    assert!(!running());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn folders_lists_immediate_subfolders() {
    let server = Server::start();
    let root = server.path("workspace");
    for folder in ["Alpha/.git", "beta/nested", ".hidden", "gamma"] {
        std::fs::create_dir_all(root.join(folder)).unwrap();
    }
    std::fs::write(root.join("Alpha/.git/HEAD"), "ref: refs/heads/dev\n").unwrap();
    std::fs::write(root.join("file"), "").unwrap();
    let mut client = server.client("Studio Mac", "mac");
    let listing = client.ok(kind::FOLDERS, json!({"path": root}));
    assert_eq!(
        listing["entries"],
        json!([
            {"name": "Alpha", "isRepository": true, "branch": "dev"},
            {"name": "beta", "isRepository": false},
            {"name": "gamma", "isRepository": false},
        ])
    );
    assert_eq!(listing["truncated"], false);
    let filtered = client.ok(kind::FOLDERS, json!({"path": root, "filter": "ALP"}));
    assert_eq!(filtered["entries"].as_array().unwrap().len(), 1);
    assert_eq!(
        client.error(kind::FOLDERS, json!({"path": "relative"})).0,
        "invalid"
    );
    for number in 0..210 {
        std::fs::create_dir(root.join(format!("many-{number}"))).unwrap();
    }
    let listing = client.ok(kind::FOLDERS, json!({"path": root}));
    assert_eq!(listing["entries"].as_array().unwrap().len(), 200);
    assert_eq!(listing["truncated"], true);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn large_replies_come_in_parts_and_are_cut_to_the_limit() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "huge");
    client.until(&mut log, your_move);
    let answer = of_type(&log, "item.completed")
        .into_iter()
        .find(|event| event.get("text").is_some())
        .unwrap();
    assert_eq!(answer["truncated"], true);
    assert!(answer["text"].as_str().unwrap().len() < 1024 * 1024);
    let run = of_type(&log, "item.started")
        .into_iter()
        .find(|event| event["tool"] == "Bash")
        .unwrap()["item"]
        .clone();
    let detail = client.ok(
        kind::ITEM_DETAIL,
        json!({"conversation": conversation, "item": run}),
    );
    assert_eq!(detail["truncated"], true);
    assert!(detail["output"].as_str().unwrap().len() > 900_000);
    assert!(client.joined > 0);
    // Catching up over the large events pages rather than overflowing.
    let mut other = server.client("iPhone", "iphone");
    let replay = other.subscribe(&conversation);
    contiguous(&replay);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn only_so_many_agents_run_and_an_idle_one_makes_room() {
    let server = Server::with(|config| config.max_live_agents = 2);
    let mut client = server.client("Studio Mac", "mac");
    let first = client.create(&server.project());
    let second = client.create(&server.project());
    let mut log = client.subscribe(&first);
    let session = of_type(&log, "agent.session")
        .first()
        .map(|event| event["sessionId"].clone());
    // Both are idle, so a third is welcome.
    let third = client.create(&server.project());
    client.send(&second, "ask permission");
    client.send(&third, "ask permission");
    for conversation in [&second, &third] {
        let mut log = client.subscribe(conversation);
        client.until(&mut log, |event| state(event, "waiting", "permission"));
    }
    let refused = json!({
        "agent": "scripted",
        "baseFolder": server.project(),
        "folder": server.project(),
    });
    assert_eq!(client.error(kind::CREATE, refused).0, "busy");

    client.ok(kind::ARCHIVE, json!({"conversation": second}));
    client.send(&first, "wake up");
    client.until(&mut log, your_move);
    let session = session.unwrap_or_else(|| of_type(&log, "agent.session")[0]["sessionId"].clone());
    let started = server.started.lock().unwrap();
    assert_eq!(
        started.last().unwrap().0.as_deref(),
        session.as_str(),
        "resumed by session id"
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_queued_message_takes_the_next_free_agent() {
    let server = Server::with(|config| config.max_live_agents = 1);
    let mut client = server.client("Studio Mac", "mac");
    let first = client.create(&server.project());
    let second = client.create(&server.project());
    client.send(&second, "slow");
    let mut log = client.subscribe(&first);
    client.send(&first, "queued behind it");
    client.until(&mut log, |event| {
        state(event, "working", "") && event["state"]["headline"] == "Waiting for a free agent"
    });
    client.until(&mut log, your_move);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_restart_closes_the_turn_and_keeps_what_was_queued_for_the_resume() {
    let mut server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "ask permission");
    client.until(&mut log, |event| state(event, "waiting", "permission"));
    let queued = client.send(&conversation, "later");
    server.halt();

    // A message the host was handing over when it died.
    let store = Store::open(&server.path("state")).unwrap();
    store
        .add_message(&conversation, "m-cut", "cut off", &[])
        .unwrap();
    store
        .set_delivery(&conversation, "m-cut", Delivery::Sending)
        .unwrap();
    drop(store);

    let starts = server.started.lock().unwrap().len();
    // Long enough that the resume is still owed while the log is read.
    server.run(|config| config.resume_delays = vec![Duration::from_secs(3600)]);
    let mut client = server.client("Studio Mac", "mac");
    let log = client.subscribe(&conversation);
    contiguous(&log);
    let delivery = |message: &str| {
        of_type(&log, "message.delivery")
            .into_iter()
            .rfind(|event| event["message"] == message)
            .unwrap()["delivery"]
            .clone()
    };
    assert_eq!(delivery("m-cut"), "uncertain");
    // Never said to be anything but queued, which is how it was logged.
    assert!(went_through(&log, &queued).is_empty());
    assert_eq!(of_type(&log, "prompt.resolved")[0]["outcome"], "cleared");
    assert_eq!(of_type(&log, "turn.completed")[0]["status"], "failed");
    let last = of_type(&log, "state.changed").pop().unwrap();
    assert_eq!(last["state"]["headline"], "Resuming the agent");
    thread::sleep(Duration::from_millis(500));
    assert_eq!(server.started.lock().unwrap().len(), starts);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn requests_out_of_order_or_unknown_are_refused() {
    let server = Server::start();
    let mut client = Client::connect(&server.path("s"));
    assert_eq!(client.error(kind::LIST, json!({})).0, "invalid");
    assert_eq!(
        client
            .error(
                kind::HELLO,
                json!({"protocol": 2, "client": {"name": "x", "kind": "test"}})
            )
            .0,
        "unsupported"
    );
    let mut client = server.client("x", "test");
    assert_eq!(client.error(99, json!({})).0, "unsupported");
    let missing = json!({"conversation": "nope", "after": 0});
    assert_eq!(client.error(kind::SUBSCRIBE, missing).0, "notFound");
    let claude = json!({"agent": "claude", "baseFolder": "/tmp", "folder": "/tmp"});
    assert_eq!(client.error(kind::CREATE, claude).0, "agentUnavailable");
}

/// An agent that fails in the ways a real one can.
struct Flaky {
    broken: Arc<AtomicBool>,
    events: AgentSink,
    answers: Arc<Mutex<Vec<Option<String>>>>,
}

struct FlakyFactory {
    /// Once set, the agent dies on its next answer and cannot be started again.
    broken: Arc<AtomicBool>,
    answers: Arc<Mutex<Vec<Option<String>>>>,
    probe: Duration,
}

impl AgentFactory for FlakyFactory {
    fn name(&self) -> &'static str {
        "flaky"
    }
    fn info(&self) -> AgentInfo {
        thread::sleep(self.probe);
        AgentInfo {
            agent: "flaky".into(),
            available: true,
            version: None,
            problem: None,
        }
    }
    fn models(&self) -> Vec<Model> {
        vec![Model {
            id: "flaky-model".into(),
            label: "Flaky".into(),
        }]
    }
    fn reasonings(&self) -> Vec<String> {
        Vec::new()
    }
    fn start(&self, _: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        if self.broken.load(Ordering::SeqCst) {
            return Err(Failure::internal("It will not start."));
        }
        Ok(Box::new(Flaky {
            broken: Arc::clone(&self.broken),
            events,
            answers: Arc::clone(&self.answers),
        }))
    }
}

impl Agent for Flaky {
    fn send(&mut self, input: Input) -> Result<(), Failure> {
        let text = input.text;
        if text == "refuse" {
            return Err(Failure::internal("No answer in time."));
        }
        (self.events)(AgentEvent::TurnStarted);
        if text == "too much" {
            (self.events)(AgentEvent::Status(Status {
                usage_limit: Some(json!("x".repeat(2 * 1024 * 1024))),
                ..Status::default()
            }));
            (self.events)(AgentEvent::TurnCompleted {
                status: TurnStatus::Completed,
            });
            return Ok(());
        }
        if text == "third model" {
            (self.events)(AgentEvent::Status(Status {
                model: Some("third".into()),
                ..Status::default()
            }));
        }
        if let Some(said) = text.strip_prefix("report ") {
            self.report(said);
            return Ok(());
        }
        if let Some(key) = text.strip_prefix("aside ") {
            (self.events)(AgentEvent::PromptRequested(PromptAsk {
                key: key.into(),
                kind: PromptKind::Question,
                title: "When you have a moment".into(),
                detail: None,
                detail_format: None,
                command: None,
                options: vec![Choice {
                    id: "0".into(),
                    label: "Yes".into(),
                    description: None,
                    preview: None,
                }],
                multi: false,
                blocking: false,
                group: None,
            }));
            (self.events)(AgentEvent::TurnCompleted {
                status: TurnStatus::Completed,
            });
            return Ok(());
        }
        if text == "another model" {
            (self.events)(AgentEvent::Status(Status {
                model: Some("rerouted".into()),
                ..Status::default()
            }));
        }
        if text == "half an answer" {
            (self.events)(AgentEvent::ItemStarted(ItemStart {
                key: "a".into(),
                kind: ItemKind::Text,
                headline: "Answer".into(),
                tool: None,
                parent: None,
                shell: false,
                input: None,
            }));
            for piece in ["é".repeat(20 * 1024), "half".into()] {
                (self.events)(AgentEvent::ItemDelta {
                    key: "a".into(),
                    text: piece,
                });
            }
            return Ok(());
        }
        if text.starts_with("background") {
            let task = |id: &str, kind, title: &str| BackgroundTask {
                id: id.into(),
                kind,
                title: title.into(),
                started_at: None,
            };
            (self.events)(AgentEvent::Background(vec![
                task("1", BackgroundKind::Agent, "Build the docs"),
                task("2", BackgroundKind::Command, ""),
            ]));
        }
        if text == "background" {
            return Ok(());
        }
        if text == "background then vanish" {
            (self.events)(AgentEvent::Exited);
            return Ok(());
        }
        if text == "vanish" {
            (self.events)(AgentEvent::Exited);
            return Ok(());
        }
        let (command, options) = match text {
            "huge command" => ("x".repeat(1100 * 1024), 1),
            "long command" => ("y".repeat(100 * 1024), 1),
            _ => ("short".into(), 100),
        };
        (self.events)(AgentEvent::PromptRequested(PromptAsk {
            key: "p".into(),
            kind: PromptKind::Permission,
            title: "Run a command".into(),
            detail: None,
            detail_format: None,
            command: Some(command),
            options: (0..options)
                .map(|number| Choice {
                    id: number.to_string(),
                    label: "Yes".into(),
                    description: None,
                    preview: None,
                })
                .collect(),
            multi: false,
            blocking: true,
            group: None,
        }));
        Ok(())
    }
    fn answer(&mut self, key: &str, decision: &Decision) -> Result<(), Failure> {
        self.answers.lock().unwrap().push(decision.choice.clone());
        match key {
            // Taken, with no turn to follow.
            "quiet" => return Ok(()),
            "unsure" => return Err(Failure::internal("No answer in time.")),
            "refused" => return Err(Failure::invalid("Not that.")),
            "slow" => {
                let events = Arc::clone(&self.events);
                thread::spawn(move || {
                    thread::sleep(Duration::from_millis(400));
                    events(AgentEvent::TurnStarted);
                    events(AgentEvent::TurnCompleted {
                        status: TurnStatus::Completed,
                    });
                });
                return Ok(());
            }
            _ => {}
        }
        (self.events)(if self.broken.load(Ordering::SeqCst) {
            AgentEvent::Exited
        } else {
            AgentEvent::TurnCompleted {
                status: TurnStatus::Completed,
            }
        });
        Ok(())
    }
    fn interrupt(&mut self) -> Result<(), Failure> {
        let broken = self.broken.load(Ordering::SeqCst);
        assert!(!broken, "as a bug in MyTerm would");
        (self.events)(AgentEvent::ItemDelta {
            key: "a".into(),
            text: " more".into(),
        });
        Ok(())
    }
    fn set_model(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }
    fn set_reasoning(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }
    fn set_permissions(&mut self, _: Permissions) -> Result<(), Failure> {
        Ok(())
    }
}

fn flaky(probe: Duration) -> (Server, Arc<Mutex<Vec<Option<String>>>>) {
    let answers = Arc::<Mutex<Vec<Option<String>>>>::default();
    let kept = Arc::clone(&answers);
    let server = Server::with(move |config| {
        config.agents = vec![Arc::new(FlakyFactory {
            broken: Arc::default(),
            answers: kept,
            probe,
        })];
    });
    (server, answers)
}

fn create_flaky(client: &mut Client, folder: &str) -> String {
    let result = client.ok(
        kind::CREATE,
        json!({"agent": "flaky", "baseFolder": folder, "folder": folder}),
    );
    result["summary"]["id"].as_str().unwrap().into()
}

fn last_delivery(log: &[Value]) -> Value {
    of_type(log, "message.delivery").last().unwrap()["delivery"].clone()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_send_that_may_have_arrived_is_uncertain() {
    let (server, _) = flaky(Duration::ZERO);
    let mut client = server.client("Studio Mac", "mac");
    for text in ["refuse", "vanish"] {
        let conversation = create_flaky(&mut client, &server.project());
        let mut log = client.subscribe(&conversation);
        client.send(&conversation, text);
        client.until(&mut log, |event| {
            event["type"] == "message.delivery" && event["delivery"] == "uncertain"
        });
        assert_eq!(last_delivery(&log), "uncertain", "{text}");
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_request_too_large_to_show_is_declined_whole() {
    let (server, answers) = flaky(Duration::ZERO);
    let mut client = server.client("Studio Mac", "mac");
    for text in ["huge command", "too many answers"] {
        let conversation = create_flaky(&mut client, &server.project());
        let mut log = client.subscribe(&conversation);
        client.send(&conversation, text);
        client.until(&mut log, your_move);
        assert!(of_type(&log, "prompt.requested").is_empty(), "{text}");
        assert_eq!(of_type(&log, "error").len(), 1);
    }
    assert_eq!(
        *answers.lock().unwrap(),
        [Some("deny".into()), Some("deny".into())]
    );
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "long command");
    let prompt = client.until(&mut log, |event| event["type"] == "prompt.requested");
    assert_eq!(prompt["command"].as_str().unwrap().len(), 100 * 1024);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_slow_probe_does_not_hold_up_the_hello() {
    // Far longer than a client waits for a reply, so a greeting that waited would fail.
    let (server, _) = flaky(Duration::from_secs(600));
    server.client("Studio Mac", "mac");
}

/// Makes the log refuse writes, as a full disk would.
fn refuse_writes(server: &Server, table_and_event: &str) -> rusqlite::Connection {
    let database = rusqlite::Connection::open(server.path("state/conversations-2.sqlite")).unwrap();
    database
        .execute_batch(&format!(
            "CREATE TRIGGER refuse BEFORE {table_and_event}
             BEGIN SELECT RAISE(ABORT, 'refused'); END;"
        ))
        .unwrap();
    database
}

fn allow_writes(database: &rusqlite::Connection) {
    database.execute_batch("DROP TRIGGER refuse").unwrap();
}

const LOST: &str =
    " This background work stopped with it: \u{201c}Build the docs\u{201d}, a command.";

fn not_working(event: &Value) -> bool {
    your_move(event) && event["state"]["background"].is_null()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_agent_that_ends_says_what_it_took_with_it() {
    let (server, _) = flaky(Duration::ZERO);
    let mut client = server.client("Studio Mac", "mac");
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "background then vanish");
    client.until(&mut log, not_working);
    let errors = of_type(&log, "error");
    assert_eq!(errors.len(), 1);
    assert_eq!(
        errors[0]["message"],
        format!("The agent stopped unexpectedly.{LOST}")
    );
    assert_eq!(of_type(&log, "turn.completed")[0]["status"], "failed");
    contiguous(&log);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_end_the_log_refuses_is_shown_at_once_and_logged_later() {
    let answers = Arc::default();
    let server = Server::with(|config| {
        config.retry_after = Duration::from_millis(100);
        config.agents = vec![Arc::new(FlakyFactory {
            broken: Arc::default(),
            answers,
            probe: Duration::ZERO,
        })];
    });
    let mut client = server.client("Studio Mac", "mac");
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    let database = refuse_writes(
        &server,
        r#"INSERT ON events WHEN NEW.body LIKE '%"type":"error"%'"#,
    );
    client.send(&conversation, "vanish");
    client.until(&mut log, not_working);
    let last = log.last().unwrap();
    assert!(last["seq"].is_null(), "it cannot be in the log yet: {last}");
    assert!(of_type(&log, "error").is_empty());
    assert!(of_type(&log, "turn.completed").is_empty());
    // Someone who looks only now is told the same.
    let mut late = server.client("Other Mac", "mac");
    let mut seen = late.subscribe(&conversation);
    late.until(&mut seen, not_working);
    let listed = late.ok(kind::LIST, json!({}));
    let state = &listed["conversations"][0]["state"];
    assert_eq!(state["kind"], "waiting");
    assert_eq!(state["waitingFor"], "message");
    allow_writes(&database);
    let mut later = Vec::new();
    client.until(&mut later, |event| event["type"] == "turn.completed");
    assert_eq!(of_type(&later, "error").len(), 1);
    let log = client.subscribe(&conversation);
    let place = |name: &str| log.iter().position(|line| line["event"]["type"] == name);
    assert!(place("error").unwrap() < place("turn.completed").unwrap());
    contiguous(&log);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_event_too_large_to_keep_does_not_hold_back_the_rest() {
    let (server, _) = flaky(Duration::ZERO);
    let mut client = server.client("Studio Mac", "mac");
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "too much");
    client.until(&mut log, |event| event["type"] == "turn.completed");
    contiguous(&log);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_conversation_that_fails_says_so_and_can_carry_on() {
    let answers = Arc::default();
    let broken = Arc::new(AtomicBool::new(false));
    let breaks = Arc::clone(&broken);
    let server = Server::with(|config| {
        config.retry_after = Duration::from_millis(100);
        config.agents = vec![Arc::new(FlakyFactory {
            broken: breaks,
            answers,
            probe: Duration::ZERO,
        })];
    });
    let mut client = server.client("Studio Mac", "mac");
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    // The disk is still full when it first tries to say so.
    let database = refuse_writes(
        &server,
        r#"INSERT ON events WHEN NEW.body LIKE '%"type":"error"%'"#,
    );
    client.send(&conversation, "background");
    client.until(&mut log, |event| {
        event["type"] == "state.changed" && !event["state"]["background"].is_null()
    });
    broken.store(true, Ordering::SeqCst);
    let stop = json!({"conversation": conversation});
    client.error(kind::INTERRUPT, stop);
    client.until(&mut log, not_working);
    assert!(of_type(&log, "error").is_empty(), "it cannot be logged yet");
    allow_writes(&database);
    client.until(&mut log, |event| event["type"] == "error");
    let errors = of_type(&log, "error");
    assert_eq!(errors.len(), 1);
    let message = errors[0]["message"].as_str().unwrap();
    assert!(message.starts_with("MyTerm had a problem"), "{message}");
    assert!(message.ends_with(LOST), "{message}");
    assert_eq!(of_type(&log, "turn.completed")[0]["status"], "failed");
    contiguous(&log);

    broken.store(false, Ordering::SeqCst);
    let deadline = Instant::now() + Duration::from_secs(5);
    let again = json!({"conversation": conversation, "text": "vanish"});
    client.ok(kind::SEND, again);
    while of_type(&log, "turn.completed").len() < 2 {
        assert!(Instant::now() < deadline);
        log.push(client.next_event());
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_failure_is_logged_even_if_the_log_never_heard_of_the_turn() {
    let broken = Arc::new(AtomicBool::new(false));
    let (breaks, answers) = (Arc::clone(&broken), Arc::default());
    let server = Server::with(|config| {
        config.retry_after = Duration::from_millis(100);
        config.agents = vec![Arc::new(FlakyFactory {
            broken: breaks,
            answers,
            probe: Duration::ZERO,
        })];
    });
    let mut client = server.client("Studio Mac", "mac");
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    let database = refuse_writes(
        &server,
        r#"INSERT ON events WHEN NEW.body NOT LIKE '%"type":"message%'"#,
    );
    client.send(&conversation, "background");
    client.until(&mut log, |event| {
        event["type"] == "state.changed" && !event["state"]["background"].is_null()
    });
    broken.store(true, Ordering::SeqCst);
    client.error(kind::INTERRUPT, json!({"conversation": conversation}));
    client.until(&mut log, not_working);
    allow_writes(&database);
    client.until(&mut log, |event| event["type"] == "error");
    let log = client.subscribe(&conversation);
    let errors = of_type(&log, "error");
    assert_eq!(errors.len(), 1);
    let message = errors[0]["message"].as_str().unwrap();
    assert!(message.ends_with(LOST), "{message}");
    contiguous(&log);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_disk_running_low_is_said_once_until_it_recovers() {
    let free = Arc::new(Mutex::new(1_900_000_000));
    let shown = Arc::clone(&free);
    let server = Server::with(move |config| {
        config.space_interval = Duration::ZERO;
        config.free_space = Box::new(move |_| Some(*shown.lock().unwrap()));
    });
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    let mut warned = |space, turns| {
        *free.lock().unwrap() = space;
        client.send(&conversation, "hello");
        turns_completed(&mut client, &mut log, turns);
        of_type(&log, "error").len()
    };
    assert_eq!(warned(1_900_000_000, 1), 1);
    assert_eq!(warned(2_500_000_000, 2), 1);
    assert_eq!(warned(1_500_000_000, 3), 1);
    assert_eq!(warned(9_000_000_000, 4), 1);
    assert_eq!(warned(1_500_000_000, 5), 2);
    let first = of_type(&log, "error")[0].clone();
    assert_eq!(first["code"], "lowDiskSpace");
    assert!(first["message"].as_str().unwrap().contains("1.9 GB left"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_acceptance_is_stored_whole_or_not_at_all() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let create = json!({"id": "c", "agent": "scripted", "baseFolder": folder, "folder": folder});
    for boundary in [
        "INSERT ON conversations",
        "INSERT ON events",
        "INSERT ON accepted_requests",
    ] {
        let database = refuse_writes(&server, boundary);
        assert_eq!(client.error(kind::CREATE, create.clone()).0, "internal");
        allow_writes(&database);
        let list = client.ok(kind::LIST, json!({}));
        assert_eq!(list["conversations"], json!([]), "{boundary}");
    }
    let conversation = client.ok(kind::CREATE, create)["summary"]["id"].clone();
    let conversation = conversation.as_str().unwrap();
    let send = json!({"id": "s", "conversation": conversation, "text": "see https://a.test/x"});
    for boundary in [
        "INSERT ON messages",
        "INSERT ON events",
        "INSERT ON artifact_keys",
        "INSERT ON conversations",
        "INSERT ON accepted_requests",
    ] {
        let database = refuse_writes(&server, boundary);
        assert_eq!(
            client.error(kind::SEND, send.clone()).0,
            "internal",
            "{boundary}"
        );
        allow_writes(&database);
        let log = client.subscribe(conversation);
        assert!(of_type(&log, "message.user").is_empty(), "{boundary}");
        client.ok(kind::UNSUBSCRIBE, json!({"conversation": conversation}));
    }
    let mut log = client.subscribe(conversation);
    client.ok(kind::SEND, send);
    client.until(&mut log, your_move);
    assert_eq!(of_type(&log, "message.user").len(), 1);
    assert_eq!(of_type(&log, "turn.started").len(), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn nothing_is_sent_until_the_log_says_it_is_being_sent() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    let sending = r#"INSERT ON events WHEN NEW.body LIKE '%"delivery":"sending"%'"#;
    let database = refuse_writes(&server, sending);
    client.send(&conversation, "hold on");
    thread::sleep(Duration::from_millis(600));
    client.ok(kind::LIST, json!({}));
    assert!(server.started.lock().unwrap().len() == 1);
    let stored = client.ok(
        kind::HISTORY,
        json!({"conversation": conversation, "before": 1000, "limit": 256}),
    );
    let stored = stored["events"].to_string();
    assert!(!stored.contains("turn.started") && !stored.contains("sending"));
    allow_writes(&database);
    client.until(&mut log, your_move);
    assert_eq!(of_type(&log, "turn.started").len(), 1);
    assert_eq!(last_delivery(&log), "delivered");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn archive_reports_a_log_it_cannot_write() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    client.send(&conversation, "slow");
    client.send(&conversation, "queued");
    let database = refuse_writes(
        &server,
        r#"INSERT ON events WHEN NEW.body LIKE '%"delivery":"undelivered"%'"#,
    );
    let archive = json!({"conversation": conversation});
    assert_eq!(client.error(kind::ARCHIVE, archive.clone()).0, "internal");
    allow_writes(&database);
    client.ok(kind::ARCHIVE, archive);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_request_id_means_one_request_from_one_client() {
    let server = Server::start();
    let mut mac = server.client("Studio Mac", "mac");
    let mut phone = server.client("iPhone", "iphone");
    let conversation = mac.create(&server.project());
    let other = mac.create(&server.project());
    let send = json!({"id": "same", "conversation": conversation, "text": "one"});
    let first = mac.ok(kind::SEND, send.clone());
    for reuse in [
        json!({"id": "same", "conversation": conversation, "text": "two"}),
        json!({"id": "same", "conversation": other, "text": "one"}),
    ] {
        assert_eq!(mac.error(kind::SEND, reuse).0, "invalid");
    }
    // Another client's ids are its own.
    assert_ne!(phone.ok(kind::SEND, send), first);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_turn_the_summary_never_heard_of_is_still_closed_at_start() {
    let mut server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    server.halt();
    let store = Store::open(&server.path("state")).unwrap();
    let event: Event =
        serde_json::from_value(json!({"type": "turn.started", "turn": "t"})).unwrap();
    store.append(&conversation, &event).unwrap();
    drop(store);
    server.run(|_| {});
    let mut client = server.client("Studio Mac", "mac");
    let log = client.subscribe(&conversation);
    assert_eq!(of_type(&log, "turn.completed")[0]["status"], "failed");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_conversation_with_nothing_to_do_gives_up_its_thread() {
    let server = Server::with(|config| {
        config.idle_timeout = Duration::from_millis(100);
        config.actor_linger = Duration::from_millis(100);
    });
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "hello");
    client.until(&mut log, your_move);
    let host = server.host.as_ref().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while host.actor_count() > 0 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(host.actor_count(), 0);
    client.send(&conversation, "again");
    turns_completed(&mut client, &mut log, 2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_answer_must_fit_the_question() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "ask question");
    let question = client.until(&mut log, |event| event["type"] == "prompt.requested");
    for decision in [
        json!({"choices": ["red", "green"]}),
        json!({"choices": ["red", "red"]}),
        json!({"choices": [], "text": "  "}),
        json!({"choices": []}),
    ] {
        let answer = json!({
            "conversation": conversation,
            "prompt": question["prompt"],
            "decision": decision,
        });
        assert_eq!(
            client.error(kind::ANSWER, answer).0,
            "invalid",
            "{decision}"
        );
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn git_is_not_asked_again_for_every_figure() {
    let calls = tempfile::tempdir().unwrap();
    let log_file = calls.path().join("calls");
    let git = calls.path().join("git");
    let script = format!(
        "#!/bin/sh\necho \"$@\" >> {}\nexec /usr/bin/git \"$@\"\n",
        log_file.display()
    );
    std::fs::write(&git, script).unwrap();
    std::fs::set_permissions(&git, std::fs::Permissions::from_mode(0o755)).unwrap();
    let path = format!("{}:/usr/bin:/bin", calls.path().display());
    let server = Server::with(move |config| {
        config.environment.insert("PATH".into(), path);
    });
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "hello");
    client.until(&mut log, your_move);
    client.send(&conversation, "again");
    turns_completed(&mut client, &mut log, 2);
    // Git is asked after the turn is logged, and a loaded machine can take a while about it.
    let asked = || std::fs::read_to_string(&log_file).unwrap();
    let deadline = Instant::now() + Duration::from_secs(20);
    while asked().matches("rev-parse").count() < 3 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(20));
    }
    thread::sleep(Duration::from_millis(500));
    let calls = asked();
    // The first figures and the end of each turn, not every figure.
    assert_eq!(calls.matches("rev-parse").count(), 3, "{calls}");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_list_too_long_to_send_keeps_the_conversations_in_use() {
    let mut server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    server.halt();
    let store = Store::open(&server.path("state")).unwrap();
    let mut record = store.record(&conversation).unwrap();
    record.summary.updated_at = "2000-01-01T00:00:00Z".into();
    store.save(&record).unwrap();
    record.summary.archived = true;
    record.summary.title = "t".repeat(100 * 1024);
    for number in 0..12 {
        record.summary.id = format!("old-{number}");
        record.summary.updated_at = "2020-01-01T00:00:00Z".into();
        store.save(&record).unwrap();
    }
    drop(store);
    server.run(|_| {});
    let mut client = server.client("Studio Mac", "mac");
    let list = client.ok(kind::LIST, json!({}));
    assert_eq!(list["truncated"], true);
    assert!(list["conversations"].as_array().unwrap().len() < 13);
    assert_eq!(list["conversations"][0]["id"], conversation.as_str());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn slow_requests_are_refused_once_too_many_are_running() {
    let server = Server::with(|config| config.max_background_per_client = 2);
    script(&server, "sleep 1; echo '{}'");
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let ids: Vec<_> = (0..3)
        .map(|_| client.post(kind::OPTIONS, json!({"baseFolder": folder})))
        .collect();
    let (frame, body) = client.reply(&ids[2]);
    assert_eq!((frame, body["code"].as_str()), (kind::ERROR, Some("busy")));
    for id in &ids[..2] {
        assert_eq!(client.reply(id).0, kind::OK);
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_looked_up_number_becomes_the_pull_request_it_turns_out_to_be() {
    let (server, ..) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    let report = json!([{"tool": "Bash", "input": {"command": "gh issue view 7 -R o/r"},
                         "output": ""}]);
    client.send(&conversation, &format!("report {report}"));
    turns_completed(&mut client, &mut log, 1);
    client.send(
        &conversation,
        "https://github.com/o/r/pull/7/files and https://github.com/O/R/pull/7#top",
    );
    turns_completed(&mut client, &mut log, 2);
    let artifacts = of_type(&log, "artifact.added");
    assert_eq!(artifacts.len(), 2, "{log:?}");
    assert_eq!(artifacts[0]["artifact"], artifacts[1]["artifact"]);
    assert_eq!(artifacts[1]["kind"], "pullRequest");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn links_in_thinking_are_not_collected() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "ponder");
    client.until(&mut log, your_move);
    assert!(of_type(&log, "artifact.added").is_empty(), "{log:?}");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn folders_shows_hidden_ones_on_request_and_reads_no_large_git_file() {
    let server = Server::start();
    let root = server.path("workspace");
    std::fs::create_dir_all(root.join(".config")).unwrap();
    std::fs::create_dir_all(root.join("big/.git")).unwrap();
    let head = format!("ref: refs/heads/{}", "x".repeat(8192));
    std::fs::write(root.join("big/.git/HEAD"), head).unwrap();
    let mut client = server.client("Studio Mac", "mac");
    let listing = client.ok(kind::FOLDERS, json!({"path": root}));
    assert_eq!(
        listing["entries"],
        json!([{"name": "big", "isRepository": true}])
    );
    let listing = client.ok(kind::FOLDERS, json!({"path": root, "filter": ".c"}));
    assert_eq!(listing["entries"][0]["name"], ".config");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn replies_read_out_of_order_are_still_found() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let first = client.post(kind::LIST, json!({}));
    let second = client.post(kind::LIST, json!({}));
    assert_eq!(client.reply(&second).0, kind::OK);
    assert_eq!(client.reply(&first).0, kind::OK);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn joining_mid_answer_gets_the_answer_so_far() {
    let (server, _) = flaky(Duration::ZERO);
    let mut client = server.client("Studio Mac", "mac");
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "half an answer");
    client.until(&mut log, |event| event["text"] == "half");

    let mut late = server.client("iPhone", "iphone");
    late.subscribe(&conversation);
    let mut answer = String::new();
    client.ok(kind::INTERRUPT, json!({"conversation": conversation}));
    while !answer.ends_with(" more") {
        let delta = late.next_event()["event"].clone();
        if delta["type"] != "item.delta" {
            continue;
        }
        assert_eq!(delta["offset"], answer.len(), "no gap and no repeat");
        answer.push_str(delta["text"].as_str().unwrap());
    }
    assert_eq!(answer, format!("{}half more", "é".repeat(20 * 1024)));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_question_nobody_waits_on_outlives_its_turn() {
    let mut server = Server::with(|config| config.idle_timeout = Duration::from_millis(100));
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "ask later");
    client.until(&mut log, your_move);
    thread::sleep(Duration::from_millis(400));
    let prompt = of_type(&log, "prompt.requested")[0]["prompt"].clone();
    client.ok(
        kind::ANSWER,
        json!({"conversation": conversation, "prompt": prompt, "decision": {"choices": ["large"]}}),
    );
    turns_completed(&mut client, &mut log, 2);
    assert_eq!(of_type(&log, "prompt.resolved")[0]["outcome"], "answered");

    // One left open when the server restarts is cleared, without calling anything interrupted.
    client.send(&conversation, "ask later");
    turns_completed(&mut client, &mut log, 3);
    server.halt();
    server.run(|_| {});
    let mut client = server.client("Studio Mac", "mac");
    let log = client.subscribe(&conversation);
    assert_eq!(of_type(&log, "prompt.resolved")[1]["outcome"], "cleared");
    assert!(of_type(&log, "error").is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn archiving_clears_a_question_nobody_waited_on() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "ask later");
    client.until(&mut log, your_move);
    client.ok(kind::ARCHIVE, json!({"conversation": conversation}));
    client.until(&mut log, |event| event["type"] == "prompt.resolved");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_profile_the_setup_script_chose_is_shown() {
    let server = Server::start();
    let folder = server.project();
    script(
        &server,
        &format!(r#"echo '{{"folder": "{folder}", "profile": "work"}}'"#),
    );
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&folder);
    client.send(&conversation, "hello");
    let list = client.ok(kind::LIST, json!({}));
    assert_eq!(list["conversations"][0]["profile"], "work");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn options_describe_the_agent_asked_about() {
    let server = Server::with(|config| {
        config.agents.push(Arc::new(FlakyFactory {
            broken: Arc::default(),
            answers: Arc::default(),
            probe: Duration::ZERO,
        }));
    });
    script(
        &server,
        r#"echo '{"defaults": {"agent": "scripted", "worktree": true, "model": "s"}, "models": [{"id": "s", "label": "S"}], "profiles": [{"id": "p", "label": "P"}]}'"#,
    );
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let options = client.ok(
        kind::OPTIONS,
        json!({"agent": "flaky", "baseFolder": folder}),
    );
    assert_eq!(options["defaults"]["agent"], "flaky");
    assert_eq!(options["models"][0]["id"], "flaky-model");
    assert_eq!(options["profiles"], json!([]));
    assert_eq!(options["defaults"]["worktree"], true);
    assert_eq!(options["defaults"]["model"], Value::Null);
    let options = client.ok(kind::OPTIONS, json!({"baseFolder": folder}));
    assert_eq!(options["defaults"]["agent"], "scripted");
    assert_eq!(options["models"][0]["id"], "s");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_replaced_server_leaves_once_nothing_is_running() {
    let server = Server::with(|config| {
        config.socket_directory = Some(config.state_directory.parent().unwrap().to_owned());
        // Staying for unarchived conversations is the other rule; this one ignores it.
        config.retire_interval = Duration::from_millis(100);
        config.build_line = Some(b"/old 1 1\n".to_vec());
    });
    let build = server.path("conversations.build");
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    let running = |server: &Server| {
        thread::sleep(Duration::from_millis(400));
        !server.thread.as_ref().unwrap().is_finished()
    };
    // No file, then our own build, are both reasons to stay.
    assert!(running(&server));
    std::fs::write(&build, b"/old 1 1\n").unwrap();
    assert!(running(&server));
    // What a reader can see while the file is being written is not another build.
    for unfinished in [&b""[..], b"/new 2 2", b"/new 2\n", b"/new\n"] {
        std::fs::write(&build, unfinished).unwrap();
        assert!(running(&server), "{unfinished:?}");
    }

    client.send(&conversation, "ask permission");
    let prompt = client.until(&mut log, |event| event["type"] == "prompt.requested");
    std::fs::write(&build, b"/new 2 2\n").unwrap();
    assert!(running(&server), "a turn and a question are open");
    client.ok(
        kind::ANSWER,
        json!({"conversation": conversation, "prompt": prompt["prompt"], "decision": {"choice": "allow"}}),
    );
    // The client is still connected and the conversation unarchived.
    assert!(!running(&server));
}

type Answers = Arc<Mutex<Vec<Option<String>>>>;

fn breakable() -> (Server, Arc<AtomicBool>, Answers) {
    let broken = Arc::new(AtomicBool::new(false));
    let answers = Arc::<Mutex<Vec<Option<String>>>>::default();
    let (factory_broken, kept) = (Arc::clone(&broken), Arc::clone(&answers));
    let server = Server::with(move |config| {
        config.retry_after = Duration::from_millis(100);
        config.agents = vec![Arc::new(FlakyFactory {
            broken: factory_broken,
            answers: kept,
            probe: Duration::ZERO,
        })];
    });
    (server, broken, answers)
}

/// A conversation whose turn is held open by a question, and the question.
fn asking(client: &mut Client, folder: &str) -> (String, Vec<Value>, Value) {
    let conversation = create_flaky(client, folder);
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "long command");
    let prompt = client.until(&mut log, |event| event["type"] == "prompt.requested");
    (conversation, log, prompt["prompt"].clone())
}

fn allow(conversation: &str, prompt: &Value) -> Value {
    json!({"conversation": conversation, "prompt": prompt, "decision": {"choice": "allow"}})
}

fn deliveries<'a>(log: &'a [Value], delivery: &str) -> Vec<&'a Value> {
    of_type(log, "message.delivery")
        .into_iter()
        .filter(|event| event["delivery"] == delivery)
        .collect()
}

fn read_until(client: &mut Client, log: &mut Vec<Value>, done: impl Fn(&[Value]) -> bool) {
    while !done(log) {
        log.push(client.next_event());
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_answer_the_log_cannot_take_is_not_given() {
    let (server, _, answers) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    let (conversation, mut log, prompt) = asking(&mut client, &server.project());
    let mut answer = allow(&conversation, &prompt);
    answer["id"] = json!("a");
    let database = refuse_writes(&server, "INSERT ON accepted_requests");
    assert_eq!(client.error(kind::ANSWER, answer.clone()).0, "internal");
    assert!(answers.lock().unwrap().is_empty());
    allow_writes(&database);

    // Once the agent has it, the outcome is written however long that takes.
    let database = refuse_writes(
        &server,
        r#"INSERT ON events WHEN NEW.body LIKE '%prompt.resolved%'"#,
    );
    client.ok(kind::ANSWER, answer.clone());
    client.ok(kind::ANSWER, answer.clone());
    assert_eq!(answers.lock().unwrap().len(), 1);
    thread::sleep(Duration::from_millis(300));
    allow_writes(&database);
    client.until(&mut log, |event| event["type"] == "prompt.resolved");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn outcomes_the_log_refused_are_written_later() {
    let (server, _, _) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    for refused in [
        r#"INSERT ON events WHEN NEW.body LIKE '%"delivery":"delivered"%'"#,
        r#"INSERT ON events WHEN NEW.body LIKE '%"waitingFor":"message"%'"#,
    ] {
        let (conversation, mut log, prompt) = asking(&mut client, &server.project());
        let database = refuse_writes(&server, refused);
        client.ok(kind::ANSWER, allow(&conversation, &prompt));
        thread::sleep(Duration::from_millis(400));
        allow_writes(&database);
        client.until(&mut log, your_move);
        read_until(&mut client, &mut log, |log| {
            !deliveries(log, "delivered").is_empty()
        });
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn everything_queued_behind_a_failure_is_settled() {
    let (server, broken, _) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    for (text, outcome, breaks) in [
        ("refuse", "uncertain", false),
        ("hello", "undelivered", true),
    ] {
        broken.store(false, Ordering::SeqCst);
        let (conversation, mut log, prompt) = asking(&mut client, &server.project());
        for _ in 0..3 {
            client.send(&conversation, text);
        }
        broken.store(breaks, Ordering::SeqCst);
        client.ok(kind::ANSWER, allow(&conversation, &prompt));
        read_until(&mut client, &mut log, |log| {
            deliveries(log, outcome).len() >= 3
        });
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_reused_id_never_reaches_a_second_script() {
    let server = Server::start();
    let folder = server.project();
    let runs = server.path("runs");
    script(
        &server,
        &format!(
            r#"echo run >> {}; sleep 1; echo '{{"folder": "{folder}"}}'"#,
            runs.display()
        ),
    );
    let mut client = server.client("Studio Mac", "mac");
    let first = client.create(&folder);
    let second = client.create(&folder);
    for conversation in [&first, &second] {
        client.post(
            kind::SEND,
            json!({"id": "same", "conversation": conversation, "text": "hi"}),
        );
    }
    let outcomes = [client.reply("same"), client.reply("same")];
    assert_eq!(outcomes.iter().filter(|(f, _)| *f == kind::OK).count(), 1);
    assert_eq!(std::fs::read_to_string(runs).unwrap().lines().count(), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn setup_scripts_count_against_the_background_limit() {
    let server = Server::with(|config| config.max_background_per_client = 1);
    let folder = server.project();
    script(
        &server,
        &format!(r#"sleep 1; echo '{{"folder": "{folder}"}}'"#),
    );
    let mut client = server.client("Studio Mac", "mac");
    let conversations = [client.create(&folder), client.create(&folder)];
    thread::sleep(Duration::from_millis(100));
    let ids = conversations.map(|conversation| {
        client.post(
            kind::SEND,
            json!({"conversation": conversation, "text": "hi"}),
        )
    });
    // Either conversation may reach the one place first.
    let outcomes = ids.map(|id| client.reply(&id));
    assert_eq!(outcomes.iter().filter(|(f, _)| *f == kind::OK).count(), 1);
    assert!(outcomes.iter().any(|(_, body)| body["code"] == "busy"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_setup_that_is_gone_or_not_stored_refuses_the_send() {
    let server = Server::start();
    let folder = server.project();
    let runs = server.path("runs");
    let setup = format!(
        r#"echo run >> {}; echo '{{"folder": "{folder}"}}'"#,
        runs.display()
    );
    script(&server, &setup);
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&folder);
    let send = json!({"conversation": conversation, "text": "hi"});

    std::fs::remove_file(server.path("state/setup-script")).unwrap();
    assert_eq!(client.error(kind::SEND, send.clone()).0, "invalid");

    script(&server, &setup);
    let database = refuse_writes(&server, "INSERT ON conversations");
    assert_eq!(client.error(kind::SEND, send.clone()).0, "internal");
    allow_writes(&database);
    client.ok(kind::SEND, send);
    // The second try ran the script again, as nothing of the first was kept.
    assert_eq!(std::fs::read_to_string(runs).unwrap().lines().count(), 2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_failed_archive_leaves_the_turn_and_the_queue_alone() {
    let server = Server::with(|config| config.actor_linger = Duration::from_millis(100));
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "ask permission");
    client.until(&mut log, |event| event["type"] == "prompt.requested");
    client.send(&conversation, "queued");
    let database = refuse_writes(
        &server,
        r#"INSERT ON events WHEN NEW.body LIKE '%"delivery":"undelivered"%'"#,
    );
    let archive = json!({"conversation": conversation});
    assert_eq!(client.error(kind::ARCHIVE, archive.clone()).0, "internal");
    thread::sleep(Duration::from_millis(300));
    let log = client.subscribe(&conversation);
    assert!(of_type(&log, "turn.completed").is_empty());
    assert_eq!(deliveries(&log, "sending").len(), 1);
    allow_writes(&database);
    client.ok(kind::ARCHIVE, archive);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn archiving_while_waiting_to_retry_lets_the_actor_go() {
    let server = Server::with(|config| {
        config.actor_linger = Duration::from_millis(100);
        config.retry_after = Duration::from_millis(100);
    });
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let _database = refuse_writes(
        &server,
        r#"INSERT ON events WHEN NEW.body LIKE '%"delivery":"sending"%'"#,
    );
    client.send(&conversation, "stuck");
    thread::sleep(Duration::from_millis(50));
    client.ok(kind::ARCHIVE, json!({"conversation": conversation}));
    let host = server.host.as_ref().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while host.actor_count() > 0 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(host.actor_count(), 0);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_idle_conversation_takes_only_settings_the_agent_offers() {
    let server = Server::with(|config| config.idle_timeout = Duration::from_millis(100));
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    thread::sleep(Duration::from_millis(500));
    let set = |reasoning: &str| json!({"conversation": conversation, "reasoning": reasoning});
    assert_eq!(
        client.error(kind::SET_REASONING, set("enormous")).0,
        "invalid"
    );
    client.ok(kind::SET_REASONING, set("high"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_model_the_agent_reports_is_the_one_shown() {
    let (server, _, _) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let created = client.ok(
        kind::CREATE,
        json!({"agent": "flaky", "model": "flaky-model", "baseFolder": folder, "folder": folder}),
    );
    let conversation = created["summary"]["id"].as_str().unwrap();
    let mut log = client.subscribe(conversation);
    client.send(conversation, "another model");
    client.until(&mut log, |event| {
        event["type"] == "status.changed" && event["status"]["model"] == "rerouted"
    });
}

/// A conversation between turns with a question nobody waited on, and that question's answer.
fn aside(client: &mut Client, server: &Server, key: &str) -> (String, Vec<Value>, Value) {
    let conversation = create_flaky(client, &server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, &format!("aside {key}"));
    client.until(&mut log, your_move);
    let prompt = of_type(&log, "prompt.requested")[0]["prompt"].clone();
    let answer = json!({
        "id": format!("answer-{key}"),
        "conversation": conversation,
        "prompt": prompt,
        "decision": {"choices": ["0"]},
    });
    (conversation, log, answer)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_message_after_an_answer_waits_for_the_turn_only_so_long() {
    let (server, _, _) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    // The turn the answer starts is announced first, then the message goes.
    let (conversation, mut log, answer) = aside(&mut client, &server, "slow");
    client.ok(kind::ANSWER, answer);
    client.send(&conversation, "half an answer");
    read_until(&mut client, &mut log, |log| {
        deliveries(log, "sending").len() == 2
    });
    assert_eq!(of_type(&log, "turn.completed").len(), 2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_answer_that_starts_nothing_does_not_strand_the_conversation() {
    let server = Server::with(|config| {
        config.turn_start_grace = Duration::from_millis(200);
        config.agents = vec![Arc::new(FlakyFactory {
            broken: Arc::default(),
            answers: Arc::default(),
            probe: Duration::ZERO,
        })];
    });
    let mut client = server.client("Studio Mac", "mac");
    let (conversation, mut log, answer) = aside(&mut client, &server, "quiet");
    client.ok(kind::ANSWER, answer);
    client.send(&conversation, "half an answer");
    read_until(&mut client, &mut log, |log| {
        deliveries(log, "sending").len() == 2
    });
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_new_build_waits_for_the_turn_an_answer_may_start() {
    let server = Server::with(|config| {
        config.socket_directory = Some(config.state_directory.parent().unwrap().to_owned());
        config.retire_interval = Duration::from_millis(50);
        config.turn_start_grace = Duration::from_millis(1500);
        config.build_line = Some(b"/old 1 1\n".to_vec());
        config.agents = vec![Arc::new(FlakyFactory {
            broken: Arc::default(),
            answers: Arc::default(),
            probe: Duration::ZERO,
        })];
    });
    let mut client = server.client("Studio Mac", "mac");
    let (_, _, answer) = aside(&mut client, &server, "quiet");
    client.ok(kind::ANSWER, answer);
    std::fs::write(server.path("conversations.build"), b"/new 2 2\n").unwrap();
    thread::sleep(Duration::from_millis(500));
    assert!(!server.thread.as_ref().unwrap().is_finished());
    thread::sleep(Duration::from_millis(1700));
    assert!(server.thread.as_ref().unwrap().is_finished());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_answer_with_an_unknown_outcome_is_not_offered_again() {
    let (server, _, answers) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    let (_, mut log, answer) = aside(&mut client, &server, "unsure");
    assert_eq!(client.error(kind::ANSWER, answer.clone()).0, "resolved");
    client.until(&mut log, |event| {
        event["type"] == "prompt.resolved" && event["outcome"] == "cleared"
    });
    assert_eq!(client.error(kind::ANSWER, answer.clone()).0, "resolved");
    let mut again = answer;
    again["id"] = json!("another");
    assert_eq!(client.error(kind::ANSWER, again).0, "resolved");
    assert_eq!(answers.lock().unwrap().len(), 1);

    // A refusal is certain, so the question stays.
    let (_, _, answer) = aside(&mut client, &server, "refused");
    assert_eq!(client.error(kind::ANSWER, answer.clone()).0, "invalid");
    assert_eq!(client.error(kind::ANSWER, answer).0, "invalid");
    assert_eq!(answers.lock().unwrap().len(), 3);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_crash_before_the_result_is_stored_is_not_replayed_as_success() {
    let (mut server, _, _) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    let (_, _, answer) = aside(&mut client, &server, "quiet");
    let database = refuse_writes(&server, "UPDATE ON accepted_requests");
    client.ok(kind::ANSWER, answer.clone());
    server.halt();
    allow_writes(&database);
    server.run(|config| {
        config.agents = vec![Arc::new(FlakyFactory {
            broken: Arc::default(),
            answers: Arc::default(),
            probe: Duration::ZERO,
        })];
    });
    let mut client = server.client("Studio Mac", "mac");
    assert_eq!(client.error(kind::ANSWER, answer).0, "resolved");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_worktree_is_never_dropped_for_want_of_a_script() {
    let server = Server::start();
    let folder = server.project();
    script(&server, r#"echo '{"defaults": {"worktree": true}}'"#);
    let mut client = server.client("Studio Mac", "mac");
    let options = client.ok(kind::OPTIONS, json!({"baseFolder": folder}));
    assert_eq!(options["defaults"]["worktree"], true);
    std::fs::remove_file(server.path("state/setup-script")).unwrap();
    let create = json!({
        "agent": "scripted", "baseFolder": folder, "folder": folder, "worktree": true,
    });
    assert_eq!(client.error(kind::CREATE, create).0, "invalid");
    assert!(server.started.lock().unwrap().is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_model_the_agent_still_repeats_does_not_undo_the_choice() {
    let (server, _, _) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&conversation);
    let shown =
        |log: &[Value]| of_type(log, "status.changed").last().unwrap()["status"]["model"].clone();
    client.send(&conversation, "another model");
    client.until(&mut log, your_move);
    assert_eq!(shown(&log), "rerouted");
    client.ok(
        kind::SET_MODEL,
        json!({"conversation": conversation, "model": "flaky-model"}),
    );
    client.send(&conversation, "another model");
    turns_completed(&mut client, &mut log, 2);
    assert_eq!(shown(&log), "flaky-model");
    client.send(&conversation, "third model");
    client.until(&mut log, |event| event["status"]["model"] == "third");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_permissions_default_is_only_ever_the_scripts() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let ask = |client: &mut Client, agent: Option<&str>| {
        let mut request = json!({"baseFolder": folder});
        if let Some(agent) = agent {
            request["agent"] = json!(agent);
        }
        client.ok(kind::OPTIONS, request)["defaults"].clone()
    };
    assert_eq!(ask(&mut client, None).get("permissions"), None);

    script(&server, r#"echo '{"defaults": {"worktree": true}}'"#);
    assert_eq!(ask(&mut client, None).get("permissions"), None);
    script(&server, r#"echo '{"defaults": {"agent": "codex"}}'"#);
    assert_eq!(ask(&mut client, Some("scripted")).get("permissions"), None);

    script(&server, r#"echo '{"defaults": {"permissions": "ask"}}'"#);
    assert_eq!(ask(&mut client, None)["permissions"], "ask");
    script(
        &server,
        r#"echo '{"defaults": {"agent": "codex", "permissions": "ask"}}'"#,
    );
    assert_eq!(ask(&mut client, Some("scripted"))["permissions"], "ask");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_setup_script_that_cannot_run_is_named() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let setting = server.path("state/setup-script");
    let mut failure = |path: &Path| {
        std::fs::write(&setting, format!("{}\n", path.display())).unwrap();
        client.error(kind::OPTIONS, json!({"baseFolder": folder}))
    };
    let missing = server.path("no-such-script");
    let message = format!("The setup script {} does not exist.", missing.display());
    assert_eq!(failure(&missing), ("invalid".into(), message));

    let plain = server.path("plain");
    std::fs::write(&plain, "#!/bin/sh\n").unwrap();
    let message = format!("The setup script {} is not executable.", plain.display());
    assert_eq!(failure(&plain), ("invalid".into(), message));

    let (_, message) = failure(&server.path("state"));
    assert!(message.contains(&server.path("state").display().to_string()));
    assert!(!message.contains("os error"), "{message}");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_starting_folder_outlives_a_move_to_a_worktree() {
    let mut server = Server::start();
    let base = server.project();
    let project = server.path("project/app");
    let worktree = server.path("worktree");
    for folder in [&project, &worktree] {
        std::fs::create_dir_all(folder).unwrap();
    }
    script(
        &server,
        &format!(r#"echo '{{"folder": "{}"}}'"#, worktree.display()),
    );
    let mut client = server.client("Studio Mac", "mac");
    client.ok(kind::WATCH_LIST, json!({"on": true}));
    let created = client.ok(
        kind::CREATE,
        json!({"agent": "scripted", "baseFolder": base, "folder": project}),
    );
    assert_eq!(created["summary"]["startFolder"], project.to_str().unwrap());
    let conversation = created["summary"]["id"].as_str().unwrap().to_owned();
    let mut log = client.subscribe(&conversation);
    assert_eq!(
        of_type(&log, "conversation.created")[0]["summary"]["startFolder"],
        project.to_str().unwrap()
    );
    client.send(&conversation, "hello");
    client.until(&mut log, your_move);
    let listed = client.ok(kind::LIST, json!({}))["conversations"][0].clone();
    assert_eq!(listed["folder"], worktree.to_str().unwrap());
    assert_eq!(listed["startFolder"], project.to_str().unwrap());

    server.halt();
    let database = rusqlite::Connection::open(server.path("state/conversations-2.sqlite")).unwrap();
    database
        .execute_batch("UPDATE conversations SET summary = json_remove(summary, '$.startFolder')")
        .unwrap();
    drop(database);
    server.run(|_| {});
    let mut client = server.client("Studio Mac", "mac");
    let listed = client.ok(kind::LIST, json!({}))["conversations"][0].clone();
    assert_eq!(listed["startFolder"], base);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn full_access_is_refused_wherever_the_server_does_not_allow_it() {
    let server = Server::with(|config| {
        config.socket_directory = Some(config.state_directory.parent().unwrap().to_owned());
    });
    let marker = server.path("conversations.full-access");
    let folder = server.project();
    let mut client = server.client("Studio Mac", "mac");
    let refusal = (
        "disabled".to_owned(),
        "Full access is turned off on this server.".to_owned(),
    );
    let create = json!({
        "agent": "scripted", "baseFolder": folder, "folder": folder, "permissions": "full",
    });
    let offered = |client: &mut Client, agent: &str| {
        let request = json!({"agent": agent, "baseFolder": folder});
        client.ok(kind::OPTIONS, request)["permissions"].clone()
    };
    let without = json!(["ask", "plan", "skip"]);
    assert_eq!(offered(&mut client, "scripted"), without);
    assert_eq!(offered(&mut client, "claude"), without);
    assert_eq!(client.error(kind::CREATE, create.clone()), refusal);
    let conversation = client.create(&folder);
    let set = json!({"conversation": conversation, "permissions": "full"});
    assert_eq!(client.error(kind::SET_PERMISSIONS, set.clone()), refusal);

    std::fs::write(&marker, "").unwrap();
    assert_eq!(
        offered(&mut client, "scripted"),
        json!(["ask", "plan", "skip", "full"])
    );
    for agent in ["claude", "codex", "grok"] {
        let all = json!(["ask", "plan", "skip", "full"]);
        assert_eq!(offered(&mut client, agent), all);
    }
    client.ok(kind::SET_PERMISSIONS, set);
    let full = client.ok(kind::CREATE, create)["summary"]["id"].clone();

    // Turned off again, a conversation already on it takes no more messages.
    std::fs::remove_file(&marker).unwrap();
    let send = json!({"conversation": full, "text": "hi"});
    assert_eq!(client.error(kind::SEND, send.clone()), refusal);
    std::fs::write(&marker, "").unwrap();
    client.ok(kind::SEND, send);

    // A setup script cannot grant it either.
    std::fs::remove_file(&marker).unwrap();
    script(
        &server,
        &format!(r#"echo '{{"folder": "{folder}", "permissions": "full"}}'"#),
    );
    let conversation = client.create(&folder);
    let send = json!({"conversation": conversation, "text": "hi"});
    assert_eq!(client.error(kind::SEND, send.clone()), refusal);
    std::fs::write(&marker, "").unwrap();
    client.ok(kind::SEND, send);
}

impl Flaky {
    /// A turn holding the items `said` lists, each `{tool?, input?, output?, text?}`.
    fn report(&self, said: &str) {
        (self.events)(AgentEvent::TurnStarted);
        // A file keeps the items out of the message, which a test may not want read.
        let said = match said.strip_prefix('@') {
            Some(path) => std::fs::read_to_string(path).unwrap(),
            None => said.to_owned(),
        };
        let items: Vec<Value> = serde_json::from_str(&said).unwrap();
        for (index, item) in items.into_iter().enumerate() {
            let key = format!("report-{index}");
            let text = item["text"].as_str().map(String::from);
            (self.events)(AgentEvent::ItemStarted(ItemStart {
                key: key.clone(),
                kind: if text.is_some() {
                    ItemKind::Text
                } else {
                    ItemKind::Tool
                },
                headline: "Reported".into(),
                tool: item["tool"].as_str().map(String::from),
                parent: None,
                shell: item["shell"].as_bool().unwrap_or(item["tool"] == "Bash"),
                input: item.get("input").cloned(),
            }));
            (self.events)(AgentEvent::ItemCompleted(ItemEnd {
                key,
                status: if item["error"] == true {
                    ItemStatus::Error
                } else {
                    ItemStatus::Ok
                },
                headline: "Reported".into(),
                input: None,
                output: item.get("output").cloned(),
                text,
            }));
        }
        (self.events)(AgentEvent::TurnCompleted {
            status: TurnStatus::Completed,
        });
    }
}

/// The paths of the file artifacts after one more reported turn.
fn files_after(client: &mut Client, id: &str, log: &mut Vec<Value>, items: Value) -> Vec<String> {
    let turns = of_type(log, "turn.completed").len();
    client.send(id, &format!("report {items}"));
    turns_completed(client, log, turns + 1);
    of_type(log, "artifact.added")
        .into_iter()
        .filter(|event| event["kind"] == "file")
        .map(|event| event["path"].as_str().unwrap().to_owned())
        .collect()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn files_the_agent_points_at_or_makes_are_listed_once() {
    let (server, ..) = breakable();
    let project = server.path("project").canonicalize().unwrap();
    std::fs::create_dir_all(project.join("out")).unwrap();
    let names = [
        "a shot.png",
        "out/report.html",
        "code.txt",
        "url.txt",
        "made.rs",
        "written.md",
        "edited.rs",
        "fenced.txt",
    ];
    for name in names {
        std::fs::write(project.join(name), "").unwrap();
    }
    let at = |name: &str| project.join(name).to_str().unwrap().to_owned();
    let mut client = server.client("Studio Mac", "mac");
    let id = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&id);

    let answer = format!(
        "[shot]({shot}) and [report](out/report.html:12), `{code}`,\n\
         [url](file://{url}) [gone](missing.png) [dir](out) `code.txt` \
         [web](https://example.com/x)\n```\n[no]({fenced})\n```",
        shot = at("a shot.png"),
        code = at("code.txt"),
        url = at("url.txt").replace("url", "%75rl"),
        fenced = at("fenced.txt"),
    );
    let expected = [
        at("a shot.png"),
        at("out/report.html"),
        at("code.txt"),
        at("url.txt"),
    ];
    let listed = files_after(&mut client, &id, &mut log, json!([{"text": answer}]));
    assert_eq!(listed, expected);
    let first = of_type(&log, "artifact.added")
        .into_iter()
        .find(|event| event["kind"] == "file")
        .unwrap();
    assert_eq!(first["name"], "a shot.png");
    assert!(first["url"].as_str().unwrap().ends_with("/a%20shot.png"));

    let tools = json!([
        {"tool": "apply_patch", "input": [
            {"path": "made.rs", "kind": {"type": "add"}},
            {"path": at("edited.rs"), "kind": {"type": "update"}},
            {"path": at("code.txt"), "kind": {"type": "add"}},
        ]},
        {"tool": "Write", "input": {"file_path": at("written.md")},
         "output": "File created successfully at: somewhere"},
        {"tool": "Write", "input": {"file_path": at("edited.rs")},
         "output": "The file has been updated."},
    ]);
    let listed = files_after(&mut client, &id, &mut log, tools);
    assert_eq!(listed[4..], [at("made.rs"), at("written.md")]);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_conversation_keeps_its_first_two_hundred_files() {
    let (server, ..) = breakable();
    let project = server.path("project");
    let mut client = server.client("Studio Mac", "mac");
    let id = create_flaky(&mut client, &server.project());
    let mut log = client.subscribe(&id);
    let links = |range: std::ops::Range<usize>| {
        let text: String = range
            .map(|index| {
                std::fs::write(project.join(format!("{index}.txt")), "").unwrap();
                format!("[{index}]({index}.txt)\n")
            })
            .collect();
        json!([{"text": text}])
    };
    assert_eq!(
        files_after(&mut client, &id, &mut log, links(0..150)).len(),
        150
    );
    let listed = files_after(&mut client, &id, &mut log, links(150..260));
    assert_eq!(listed.len(), 200);
    assert!(listed[199].ends_with("/199.txt"));
}

/// The scripted agent under another agent's name.
struct Named(&'static str, ScriptedFactory);

impl AgentFactory for Named {
    fn name(&self) -> &'static str {
        self.0
    }
    fn info(&self) -> AgentInfo {
        AgentInfo {
            agent: self.0.into(),
            ..self.1.info()
        }
    }
    fn models(&self) -> Vec<Model> {
        self.1.models()
    }
    fn reasonings(&self) -> Vec<String> {
        self.1.reasonings()
    }
    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        self.1.start(options, events)
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn claude_takes_skip_freely_and_full_only_where_allowed() {
    let server = Server::with(|config| {
        config.socket_directory = Some(config.state_directory.parent().unwrap().to_owned());
        // In place of the real one, which may or may not be on this machine.
        config.agents.retain(|agent| agent.name() != "claude");
        let timing = Timing {
            step: Duration::from_millis(5),
            slow: Duration::from_millis(5),
        };
        config
            .agents
            .push(Arc::new(Named("claude", ScriptedFactory { timing })));
    });
    let folder = server.project();
    let mut client = server.client("Studio Mac", "mac");
    let make = |permissions: &str| {
        json!({
            "agent": "claude", "baseFolder": folder, "folder": folder, "permissions": permissions,
        })
    };
    assert_eq!(client.error(kind::CREATE, make("full")).0, "disabled");
    let made = client.ok(kind::CREATE, make("skip"));
    assert_eq!(made["summary"]["permissions"], "skip");
    let id = made["summary"]["id"].clone();
    let full = json!({"conversation": id, "permissions": "full"});
    assert_eq!(
        client.error(kind::SET_PERMISSIONS, full.clone()).0,
        "disabled"
    );
    client.ok(kind::SEND, json!({"conversation": id, "text": "hi"}));

    std::fs::write(server.path("conversations.full-access"), "").unwrap();
    client.ok(kind::SET_PERMISSIONS, full);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn starting_choices_reach_the_options_script_as_given() {
    let server = Server::start();
    let seen = server.path("input.json");
    let folder = server.project();
    let mut client = server.client("Studio Mac", "mac");
    let starting = json!({
        "profile": "work", "model": "m", "reasoning": "high",
        "permissions": "skip", "worktree": true,
    });
    let request = json!({"baseFolder": folder, "starting": starting, "allProfiles": true});

    // With no script there is nobody to tell.
    client.ok(kind::OPTIONS, request.clone());
    assert!(!seen.exists());

    script(&server, &format!("cat > '{}'; echo '{{}}'", seen.display()));
    let input = || -> Value { serde_json::from_slice(&std::fs::read(&seen).unwrap()).unwrap() };
    client.ok(kind::OPTIONS, request);
    assert_eq!(input()["starting"], starting);
    assert_eq!(input()["allProfiles"], true);

    client.ok(kind::OPTIONS, json!({"baseFolder": folder}));
    let plain = input();
    assert!(plain.get("starting").is_none() && plain.get("allProfiles").is_none());

    std::fs::remove_file(&seen).unwrap();
    for bad in [
        json!({"starting": "work"}),
        json!({"starting": {"profile": 1}}),
        json!({"starting": {"permissions": "everything"}}),
        json!({"starting": {"worktree": "yes"}}),
        json!({"starting": {"other": {}}}),
        json!({"starting": {"model": "m".repeat(5000)}}),
        json!({"allProfiles": "yes"}),
    ] {
        let mut request = bad.clone();
        request["baseFolder"] = json!(folder);
        assert_eq!(client.error(kind::OPTIONS, request).0, "invalid", "{bad}");
    }
    assert!(!seen.exists(), "a refused request runs no script");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn partial_or_unusable_script_defaults_still_name_the_agent() {
    let server = Server::start();
    let folder = server.project();
    let mut client = server.client("Studio Mac", "mac");
    let mut defaults = |answer: &str, asked: Option<&str>| {
        script(&server, &format!("echo '{answer}'"));
        let mut request = json!({"baseFolder": folder});
        if let Some(asked) = asked {
            request["agent"] = json!(asked);
        }
        client.ok(kind::OPTIONS, request)["defaults"].clone()
    };
    for asked in [None, Some("scripted")] {
        let partial = defaults(r#"{"defaults":{"worktree":true}}"#, asked);
        assert_eq!(partial["worktree"], true);
        assert!(partial["agent"].is_string(), "{partial}");
        if let Some(asked) = asked {
            assert_eq!(partial["agent"], asked);
        }
        for unusable in ["null", "[]", r#""yes""#] {
            let replaced = defaults(&format!(r#"{{"defaults":{unusable}}}"#), asked);
            assert!(replaced["agent"].is_string(), "{replaced}");
            assert_eq!(replaced.as_object().unwrap().len(), 1);
        }
    }
    let named = defaults(r#"{"defaults":{"agent":"scripted"}}"#, None);
    assert_eq!(named["agent"], "scripted");
    let unknown = defaults(r#"{"defaults":{"agent":"nobody","worktree":true}}"#, None);
    assert_ne!(unknown["agent"], "nobody");
    assert_eq!(unknown["worktree"], true);
}

/// What the lister agent was asked for, and what it was given.
#[derive(Default)]
struct Listed {
    probes: AtomicUsize,
    decisions: Mutex<Vec<Decision>>,
    seen: Mutex<Vec<(Option<String>, PathBuf)>>,
    refreshes: Mutex<Vec<bool>>,
    /// While set, an agent will not confirm that it stopped.
    stubborn: AtomicBool,
    starts: AtomicUsize,
    interrupts: AtomicUsize,
    declines: AtomicUsize,
    /// While set, no agent, probed or running, says what it lists.
    held: AtomicBool,
}

/// Lets the held agents go when it is dropped, so that a failed assertion does not leave
/// the server waiting on them. Declared after the server, so that it goes first.
struct Held<'a>(&'a AtomicBool);

impl Drop for Held<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::SeqCst);
    }
}

impl Listed {
    #[must_use]
    fn hold(&self) -> Held<'_> {
        self.held.store(true, Ordering::SeqCst);
        Held(&self.held)
    }

    fn wait(&self) {
        while self.held.load(Ordering::SeqCst) {
            thread::sleep(Duration::from_millis(5));
        }
    }
}

struct Lister {
    listed: Arc<Listed>,
    entries: usize,
}

struct ListerAgent {
    listed: Arc<Listed>,
    events: AgentSink,
}

impl AgentFactory for Lister {
    fn name(&self) -> &'static str {
        "lister"
    }
    fn info(&self) -> AgentInfo {
        AgentInfo {
            agent: "lister".into(),
            available: true,
            version: None,
            problem: None,
        }
    }
    fn models(&self) -> Vec<Model> {
        Vec::new()
    }
    fn reasonings(&self) -> Vec<String> {
        Vec::new()
    }
    fn start(&self, _: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        self.listed.starts.fetch_add(1, Ordering::SeqCst);
        Ok(Box::new(ListerAgent {
            listed: Arc::clone(&self.listed),
            events,
        }))
    }
    fn probe_catalogue(&self, environment: &BTreeMap<String, String>, folder: &Path) -> Catalogue {
        let profile = environment.get("PROFILE_DIR").cloned();
        self.listed
            .seen
            .lock()
            .unwrap()
            .push((profile, folder.to_owned()));
        let probe = self.listed.probes.fetch_add(1, Ordering::SeqCst);
        self.listed.wait();
        let entries = (0..self.entries)
            .map(|index| CatalogueEntry {
                name: format!("command-{index:04}"),
                trigger: "/".into(),
                kind: EntryKind::Command,
                description: Some(format!("{probe} {}", "é".repeat(2000))),
                argument_hint: Some("h".repeat(600)),
                source: None,
                plugin: None,
                aliases: vec!["a".into(); 20],
                path: None,
                enabled: true,
            })
            .rev()
            .collect();
        Catalogue::ready(BTreeMap::new(), BTreeMap::new(), entries)
    }
}

impl Agent for ListerAgent {
    fn catalogue(&self, refresh: bool) -> Catalogue {
        self.listed.refreshes.lock().unwrap().push(refresh);
        self.listed.wait();
        Catalogue::ready(BTreeMap::new(), BTreeMap::new(), Vec::new())
    }
    fn stop(&mut self) -> Result<(), Failure> {
        if self.listed.stubborn.load(Ordering::SeqCst) {
            return Err(Failure::internal("It is still running."));
        }
        Ok(())
    }
    fn send(&mut self, input: Input) -> Result<(), Failure> {
        let text = input.text;
        (self.events)(AgentEvent::TurnStarted);
        if text == "plain" {
            (self.events)(AgentEvent::TurnCompleted {
                status: TurnStatus::Completed,
            });
            return Ok(());
        }
        for index in 0..if text == "half" { 1 } else { 2 } {
            let options = if text == "too many" && index == 1 {
                (0..65).map(|number| number.to_string()).collect()
            } else {
                vec!["left".to_owned(), "right".to_owned()]
            };
            (self.events)(AgentEvent::PromptRequested(PromptAsk {
                key: index.to_string(),
                kind: PromptKind::Question,
                title: "Which?".into(),
                detail: None,
                detail_format: None,
                command: None,
                options: options
                    .into_iter()
                    .map(|id| Choice {
                        label: id.clone(),
                        id,
                        description: None,
                        preview: Some("é".repeat(5000)),
                    })
                    .collect(),
                multi: false,
                blocking: true,
                group: Some(PromptGroup {
                    id: "call".into(),
                    index,
                    count: 2,
                }),
            }));
        }
        if text == "half" {
            (self.events)(AgentEvent::TurnCompleted {
                status: TurnStatus::Completed,
            });
        }
        Ok(())
    }
    fn answer(&mut self, _: &str, decision: &Decision) -> Result<(), Failure> {
        self.listed.decisions.lock().unwrap().push(decision.clone());
        Ok(())
    }
    fn decline_question(&mut self, _: &str) -> Result<(), Failure> {
        self.listed.declines.fetch_add(1, Ordering::SeqCst);
        (self.events)(AgentEvent::TurnCompleted {
            status: TurnStatus::Completed,
        });
        Ok(())
    }
    fn interrupt(&mut self) -> Result<(), Failure> {
        self.listed.interrupts.fetch_add(1, Ordering::SeqCst);
        (self.events)(AgentEvent::TurnCompleted {
            status: TurnStatus::Interrupted,
        });
        Ok(())
    }
    fn set_model(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }
    fn set_reasoning(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }
    fn set_permissions(&mut self, _: Permissions) -> Result<(), Failure> {
        Ok(())
    }
}

fn lister(wait: Duration, entries: usize) -> (Server, Arc<Listed>) {
    let listed = Arc::new(Listed::default());
    let kept = Arc::clone(&listed);
    let server = Server::with(move |config| {
        config.catalogue_wait = wait;
        config.agents.push(Arc::new(Lister {
            listed: kept,
            entries,
        }));
    });
    (server, listed)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn hello_names_what_the_server_can_do() {
    let server = Server::start();
    let mut client = Client::connect(&server.path("s"));
    let reply = client.request(
        kind::HELLO,
        json!({"protocol": 1, "client": {"name": "Studio Mac", "kind": "mac"}}),
    );
    assert_eq!(
        reply.1["features"],
        json!([
            "catalogue",
            "end",
            "images",
            "move",
            "promptGroups",
            "steer",
            "stopBackground",
            "uploadedImages"
        ])
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_conversation_lists_its_commands_before_and_after_its_agent_starts() {
    let server = Server::start();
    let folder = server.project();
    let mut client = server.client("Studio Mac", "mac");
    let unsent = client.ok(
        kind::CATALOGUE,
        json!({"agent": "scripted", "baseFolder": folder, "project": folder}),
    );
    assert_eq!(unsent["state"], "ready");
    assert_eq!(unsent["agent"], "scripted");
    assert_eq!(unsent["triggers"], json!({"/": "list", "$": "list"}));
    assert_eq!(unsent["total"], 4);
    let names: Vec<_> = unsent["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| entry["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["clear", "notes", "retired", "review"]);
    assert_eq!(unsent["entries"][2]["enabled"], false);
    assert_eq!(
        unsent["entries"][3]["argumentHint"],
        "[target] [--depth ...]"
    );

    let id = client.create(&folder);
    let mut log = client.subscribe(&id);
    client.send(&id, "hi");
    turns_completed(&mut client, &mut log, 1);
    let started = client.ok(kind::CATALOGUE, json!({"conversation": id}));
    assert_eq!(started["entries"], unsent["entries"]);

    for bad in [
        json!({"agent": "nobody", "baseFolder": folder}),
        json!({"agent": "scripted", "baseFolder": "relative"}),
        json!({"agent": "scripted", "baseFolder": "/no/such/folder"}),
        json!({"agent": "scripted"}),
        json!({"conversation": id, "agent": "scripted", "baseFolder": folder}),
    ] {
        assert_eq!(
            client.error(kind::CATALOGUE, bad.clone()).0,
            "invalid",
            "{bad}"
        );
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_catalogue_is_capped_cached_and_refreshed() {
    let (server, listed) = lister(Duration::from_secs(5), 1005);
    let mut client = server.client("Studio Mac", "mac");
    let mut request = json!({"agent": "lister", "baseFolder": server.project()});
    let first = client.ok(kind::CATALOGUE, request.clone());
    assert_eq!(first["total"], 1005);
    let entries = first["entries"].as_array().unwrap();
    assert!(
        entries.len() <= 1000 && entries.len() > 800,
        "{}",
        entries.len()
    );
    assert_eq!(entries[0]["name"], "command-0000");
    assert!(entries[0]["description"].as_str().unwrap().len() <= 2048);
    assert_eq!(entries[0]["argumentHint"].as_str().unwrap().len(), 512);
    assert_eq!(entries[0]["aliases"].as_array().unwrap().len(), 16);

    client.ok(kind::CATALOGUE, request.clone());
    assert_eq!(listed.probes.load(Ordering::SeqCst), 1);
    request["refresh"] = json!(true);
    let again = client.ok(kind::CATALOGUE, request);
    assert_eq!(listed.probes.load(Ordering::SeqCst), 2);
    assert!(again["entries"][0]["description"]
        .as_str()
        .unwrap()
        .starts_with("1 "));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_slow_agent_is_loading_and_then_ready_from_one_probe() {
    let (server, listed) = lister(Duration::from_millis(100), 1);
    let held = listed.hold();
    let mut client = server.client("Studio Mac", "mac");
    let request = json!({"agent": "lister", "baseFolder": server.project()});
    assert_eq!(
        client.ok(kind::CATALOGUE, request.clone())["state"],
        "loading"
    );
    assert_eq!(
        client.ok(kind::CATALOGUE, request.clone())["state"],
        "loading"
    );
    drop(held);
    until_ready(&mut client, &request);
    assert_eq!(listed.probes.load(Ordering::SeqCst), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_agent_that_cannot_list_says_so_without_an_error() {
    let (server, ..) = breakable();
    let mut client = server.client("Studio Mac", "mac");
    let answer = client.ok(
        kind::CATALOGUE,
        json!({"agent": "flaky", "baseFolder": server.project()}),
    );
    assert_eq!(answer["state"], "unavailable");
    assert!(answer["message"].is_string());
    assert_eq!(answer["entries"], json!([]));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn grouped_questions_keep_their_place_and_take_notes() {
    let (server, listed) = lister(Duration::from_secs(5), 1);
    let folder = server.project();
    let mut client = server.client("Studio Mac", "mac");
    let id = client.ok(
        kind::CREATE,
        json!({"agent": "lister", "baseFolder": folder, "folder": folder}),
    )["summary"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let mut log = client.subscribe(&id);
    client.send(&id, "ask");
    while of_type(&log, "prompt.requested").len() < 2 {
        log.push(client.next_event());
    }
    let mut replay = server.client("Phone", "iphone");
    for (client, log) in [(&mut client, log.clone()), (&mut replay, Vec::new())] {
        let mut log = log;
        if log.is_empty() {
            log = client.subscribe(&id);
        }
        for (index, prompt) in of_type(&log, "prompt.requested").iter().enumerate() {
            assert_eq!(prompt["group"], "call");
            assert_eq!(prompt["index"], index);
            assert_eq!(prompt["count"], 2);
            let preview = prompt["options"][0]["preview"].as_str().unwrap();
            assert_eq!(preview.len(), 8192);
        }
    }

    let prompt = of_type(&log, "prompt.requested")[0]["prompt"].clone();
    let answer = |notes: Value| {
        json!({"conversation": id, "prompt": prompt,
               "decision": {"choices": ["left"], "notes": notes}})
    };
    for bad in [
        json!({"up": "unknown"}),
        json!({"right": "not chosen"}),
        json!({"left": "é".repeat(1001)}),
    ] {
        assert_eq!(client.error(kind::ANSWER, answer(bad)).0, "invalid");
    }
    assert!(listed.decisions.lock().unwrap().is_empty());
    client.ok(kind::ANSWER, answer(json!({"left": "é".repeat(1000)})));
    let decisions = listed.decisions.lock().unwrap();
    assert_eq!(decisions[0].notes.as_ref().unwrap()["left"].len(), 2000);
}

fn create_lister(client: &mut Client, folder: &str) -> String {
    client.ok(
        kind::CREATE,
        json!({"agent": "lister", "baseFolder": folder, "folder": folder}),
    )["summary"]["id"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_draft_is_asked_about_the_project_and_profile_it_would_use() {
    let (server, listed) = lister(Duration::from_secs(5), 1);
    let folder = server.project();
    let project = server.path("project").join("inner");
    std::fs::create_dir(&project).unwrap();
    script(
        &server,
        r#"echo '{"profiles": [
            {"id": "work", "label": "Work", "environment": {"PROFILE_DIR": "/w"}},
            {"id": "home", "label": "Home", "environment": {"PROFILE_DIR": "/h"}},
            {"id": "bare", "label": "Bare"}]}'"#,
    );
    let mut client = server.client("Studio Mac", "mac");
    let options = client.ok(kind::OPTIONS, json!({"baseFolder": folder}));
    assert_eq!(
        options["profiles"][0],
        json!({"id": "work", "label": "Work"})
    );

    let mut ask = |project: Option<&Path>, profile: &str| {
        let mut request = json!({"agent": "lister", "baseFolder": folder, "profile": profile});
        if let Some(project) = project {
            request["project"] = json!(project);
        }
        client.ok(kind::CATALOGUE, request)
    };
    assert_eq!(ask(None, "work")["state"], "ready");
    ask(None, "home");
    ask(Some(&project), "work");
    ask(None, "work");
    let seen = listed.seen.lock().unwrap().clone();
    assert_eq!(
        seen,
        [
            (Some("/w".into()), PathBuf::from(&folder)),
            (Some("/h".into()), PathBuf::from(&folder)),
            (Some("/w".into()), project.clone()),
        ]
    );
    // Nobody can say what this one runs under, so the default login is not shown as it.
    assert_eq!(ask(None, "bare")["state"], "unavailable");
    assert_eq!(listed.seen.lock().unwrap().len(), 3);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn old_catalogues_make_way_for_new_ones() {
    let (server, listed) = lister(Duration::from_secs(5), 1);
    let mut client = server.client("Studio Mac", "mac");
    let mut ask = |index: usize| {
        let folder = server.path("project").join(index.to_string());
        std::fs::create_dir_all(&folder).unwrap();
        client.ok(
            kind::CATALOGUE,
            json!({"agent": "lister", "baseFolder": folder}),
        );
    };
    (0..40).for_each(&mut ask);
    ask(39);
    assert_eq!(listed.probes.load(Ordering::SeqCst), 40);
    ask(0);
    assert_eq!(listed.probes.load(Ordering::SeqCst), 41);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_refresh_reaches_the_running_agent_and_a_busy_one_is_not_waited_for_for_ever() {
    let listed = Arc::new(Listed::default());
    let kept = Arc::clone(&listed);
    let server = Server::with(move |config| {
        config.catalogue_deadline = Duration::from_millis(100);
        // So that only the deadline can end the wait for a busy agent.
        config.catalogue_wait = Duration::from_secs(600);
        config.agents.push(Arc::new(Lister {
            listed: kept,
            entries: 1,
        }));
    });
    let mut client = server.client("Studio Mac", "mac");
    let id = create_lister(&mut client, &server.project());
    client.ok(kind::CATALOGUE, json!({"conversation": id}));
    client.ok(
        kind::CATALOGUE,
        json!({"conversation": id, "refresh": true}),
    );
    assert_eq!(*listed.refreshes.lock().unwrap(), [false, true]);

    // Held until after the reply, so only giving up on the agent can produce one.
    let held = listed.hold();
    let answer = client.ok(
        kind::CATALOGUE,
        json!({"conversation": id, "refresh": true}),
    );
    assert_eq!(answer["state"], "loading");
    drop(held);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn archive_waits_for_the_agent_to_be_gone_and_no_other_starts_meanwhile() {
    let listed = Arc::new(Listed::default());
    let kept = Arc::clone(&listed);
    let server = Server::with(move |config| {
        config.retry_after = Duration::from_millis(100);
        config.idle_timeout = Duration::from_millis(100);
        config.agents.push(Arc::new(Lister {
            listed: kept,
            entries: 1,
        }));
    });
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    listed.stubborn.store(true, Ordering::SeqCst);

    // Told to end for being idle, and it will not: the next message waits, and no second
    // agent starts beside it.
    let idle = create_lister(&mut client, &folder);
    let mut log = client.subscribe(&idle);
    client.send(&idle, "plain");
    turns_completed(&mut client, &mut log, 1);
    thread::sleep(Duration::from_millis(500));
    client.send(&idle, "plain");
    thread::sleep(Duration::from_millis(400));
    assert_eq!(listed.starts.load(Ordering::SeqCst), 1);
    listed.stubborn.store(false, Ordering::SeqCst);
    turns_completed(&mut client, &mut log, 2);
    assert!(deliveries(&log, "undelivered").is_empty(), "{log:?}");
    assert_eq!(listed.starts.load(Ordering::SeqCst), 2);

    // An archive that cannot stop its agent archives nothing and drops nothing.
    let held = create_lister(&mut client, &folder);
    let mut log = client.subscribe(&held);
    client.send(&held, "plain");
    turns_completed(&mut client, &mut log, 1);
    listed.stubborn.store(true, Ordering::SeqCst);
    let archive = json!({"conversation": held});
    assert_eq!(client.error(kind::ARCHIVE, archive.clone()).0, "internal");
    client.send(&held, "plain");
    assert_eq!(client.error(kind::ARCHIVE, archive.clone()).0, "internal");
    assert!(deliveries(&log, "undelivered").is_empty(), "{log:?}");
    listed.stubborn.store(false, Ordering::SeqCst);
    turns_completed(&mut client, &mut log, 2);
    client.ok(kind::ARCHIVE, archive);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_group_is_shown_whole_or_not_at_all() {
    let (server, listed) = lister(Duration::from_secs(5), 1);
    let folder = server.project();
    let mut client = server.client("Studio Mac", "mac");
    for (text, declines) in [("too many", 1), ("half", 0)] {
        let before = listed.declines.load(Ordering::SeqCst);
        let id = create_lister(&mut client, &folder);
        let mut log = client.subscribe(&id);
        client.send(&id, text);
        turns_completed(&mut client, &mut log, 1);
        assert!(of_type(&log, "prompt.requested").is_empty(), "{log:?}");
        assert_eq!(of_type(&log, "error").len(), 1, "{log:?}");
        assert_eq!(listed.declines.load(Ordering::SeqCst) - before, declines);
        // Declining one question leaves whatever else is waiting alone.
        assert_eq!(listed.interrupts.load(Ordering::SeqCst), 0);
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn only_what_was_said_is_collected_and_only_for_its_own_conversation() {
    let (server, ..) = breakable();
    let folder = server.project();
    let git = |arguments: &[&str]| {
        assert!(Command::new("git")
            .args(arguments)
            .current_dir(&folder)
            .output()
            .unwrap()
            .status
            .success());
    };
    git(&["init", "-q"]);
    git(&["remote", "add", "origin", "git@github.com:client-a/app.git"]);
    let mut client = server.client("Studio Mac", "mac");
    let first = create_flaky(&mut client, &folder);
    let second = create_flaky(&mut client, &folder);
    let mut log = client.subscribe(&first);
    let read = "org/repo#123 #166534 http://localhost:17877/browse?path= \
                https://client-a.test/read #5";
    let report = json!([
        {"tool": "Read", "input": {"file_path": "#4 https://client-a.test/in"}, "output": read},
        {"tool": "Bash", "input": {"command": "gh pr create --fill"},
         "output": "https://github.com/client-a/app/pull/7\n"},
        {"tool": "Bash", "input": {"command": "cd . && gh issue view 317 -R client-a/app"},
         "output": "title: x\n"},
        // A number alone is the folder's origin's, unless the command went elsewhere.
        {"tool": "Bash", "input": {"command": "gh issue view 318"}, "output": ""},
        {"tool": "Bash", "input": {"command": "cd /tmp && gh issue view 320"}, "output": ""},
        // A create that failed made nothing.
        {"tool": "Bash", "input": {"command": "cat notes.md && gh pr create"}, "error": true,
         "output": "https://github.com/client-a/app/pull/98\n"},
        // Taking a command is not running it.
        {"tool": "mcp__notes__save", "input": {"command": "gh issue view 319 -R client-a/app"},
         "output": "https://github.com/client-a/app/issues/319\n"},
        // However the words are spaced or quoted.
        {"tool": "Bash", "input": {"command": "\"gh\"\tissue view 321 -R client-a/app"}, "output": ""},
        {"text": "Done, see #12."},
    ]);
    let items = server.path("items.json");
    std::fs::write(&items, report.to_string()).unwrap();
    client.send(&first, &format!("report @{}", items.display()));
    turns_completed(&mut client, &mut log, 1);
    let urls: Vec<_> = of_type(&log, "artifact.added")
        .iter()
        .map(|event| event["url"].as_str().unwrap().to_owned())
        .collect();
    assert_eq!(
        urls,
        [
            "https://github.com/client-a/app/pull/7",
            "https://github.com/client-a/app/issues/317",
            "https://github.com/client-a/app/issues/318",
            "https://github.com/client-a/app/issues/321"
        ]
    );
    let other = client.subscribe(&second);
    assert!(of_type(&other, "artifact.added").is_empty(), "{other:?}");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_same_folder_reached_from_another_base_is_asked_about_again() {
    let (server, listed) = lister(Duration::from_secs(5), 1);
    let base = server.project();
    std::fs::create_dir_all(format!("{base}/b/c")).unwrap();
    let mut client = server.client("Studio Mac", "mac");
    for (base, project) in [(base.clone(), "b/c"), (format!("{base}/b"), "c")] {
        client.ok(
            kind::CATALOGUE,
            json!({"agent": "lister", "baseFolder": base, "project": project}),
        );
    }
    assert_eq!(listed.probes.load(Ordering::SeqCst), 2);
}

/// Asks until the list is there. The deadline only stops a test that would hang.
fn until_ready(client: &mut Client, request: &Value) {
    let deadline = Instant::now() + Duration::from_secs(60);
    while client.ok(kind::CATALOGUE, request.clone())["state"] != "ready" {
        assert!(Instant::now() < deadline, "never ready: {request}");
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_refresh_that_found_no_room_is_made_by_the_next_request() {
    let (server, listed) = lister(Duration::from_millis(50), 1);
    let folder = server.project();
    let mut client = server.client("Studio Mac", "mac");
    let request = |name: &str| {
        let folder = format!("{folder}/{name}");
        std::fs::create_dir_all(&folder).unwrap();
        json!({"agent": "lister", "baseFolder": folder})
    };
    let kept = request("kept");
    until_ready(&mut client, &kept);
    // Every place a probe can have is taken, and stays taken.
    let held = listed.hold();
    let others: Vec<Value> = (0..8).map(|index| request(&index.to_string())).collect();
    for other in &others {
        assert_eq!(
            client.ok(kind::CATALOGUE, other.clone())["state"],
            "loading"
        );
    }
    let mut refresh = kept.clone();
    refresh["refresh"] = json!(true);
    assert_eq!(client.ok(kind::CATALOGUE, refresh)["state"], "loading");
    drop(held);
    for other in &others {
        until_ready(&mut client, other);
    }
    // The poll that follows says nothing of a refresh.
    let held = listed.hold();
    assert_eq!(client.ok(kind::CATALOGUE, kept.clone())["state"], "loading");
    drop(held);
    until_ready(&mut client, &kept);
    assert_eq!(listed.probes.load(Ordering::SeqCst), 10);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_agent_that_will_not_stop_is_not_asked_to_make_room_again() {
    let listed = Arc::new(Listed::default());
    let kept = Arc::clone(&listed);
    let server = Server::with(move |config| {
        config.max_live_agents = 2;
        config.idle_timeout = Duration::from_secs(600);
        config.agents.push(Arc::new(Lister {
            listed: kept,
            entries: 1,
        }));
    });
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    // The longest idle of the two, and the one that will not stop.
    let stuck = create_lister(&mut client, &folder);
    let mut log = client.subscribe(&stuck);
    client.send(&stuck, "plain");
    turns_completed(&mut client, &mut log, 1);
    let spare = client.create(&server.project());
    let mut spare_log = client.subscribe(&spare);
    client.send(&spare, "hello");
    client.until(&mut spare_log, your_move);

    listed.stubborn.store(true, Ordering::SeqCst);
    let third = client.create(&server.project());
    let mut third_log = client.subscribe(&third);
    client.send(&third, "hello");
    client.until(&mut third_log, your_move);
    listed.stubborn.store(false, Ordering::SeqCst);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_replaced_agent_is_asked_what_it_lists() {
    let listed = Arc::new(Listed::default());
    let kept = Arc::clone(&listed);
    // One slot, so that each conversation's agent ends the other's.
    let server = Server::with(move |config| {
        config.max_live_agents = 1;
        config.agents.push(Arc::new(Lister {
            listed: kept,
            entries: 1,
        }));
    });
    let mut client = server.client("Studio Mac", "mac");
    let folder = server.project();
    let conversation = create_lister(&mut client, &folder);
    let asked = json!({"conversation": conversation});
    client.ok(kind::CATALOGUE, asked.clone());
    assert_eq!(listed.refreshes.lock().unwrap().len(), 1);
    create_lister(&mut client, &folder);
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "plain");
    turns_completed(&mut client, &mut log, 1);
    assert_eq!(listed.starts.load(Ordering::SeqCst), 3);
    client.ok(kind::CATALOGUE, asked);
    assert_eq!(listed.refreshes.lock().unwrap().len(), 2);
}

fn steered_send(client: &mut Client, conversation: &str, text: &str) -> String {
    client.ok(
        kind::SEND,
        json!({"conversation": conversation, "text": text, "steer": true}),
    )["messageId"]
        .as_str()
        .unwrap()
        .into()
}

fn went_through(log: &[Value], message: &str) -> Vec<String> {
    of_type(log, "message.delivery")
        .into_iter()
        .filter(|event| event["message"] == message)
        .map(|event| event["delivery"].as_str().unwrap().to_owned())
        .collect()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_steered_message_joins_the_turn_with_everything_queued_ahead_of_it() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "slow");
    client.until(&mut log, |event| event["type"] == "turn.started");
    let first = client.send(&conversation, "first");
    let second = steered_send(&mut client, &conversation, "second");
    turns_completed(&mut client, &mut log, 1);
    client.until(&mut log, your_move);
    for message in [&first, &second] {
        assert_eq!(went_through(&log, message), ["steering", "delivered"]);
    }
    thread::sleep(Duration::from_millis(100));
    let whole = server.client("Phone", "iphone").subscribe(&conversation);
    assert_eq!(of_type(&whole, "turn.completed").len(), 1);
    assert!(whole.iter().any(|line| line["event"]
        .to_string()
        .contains("You said: slow, then first, then second")));
    contiguous(&whole);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn steering_a_queued_message_leaves_those_behind_it_queued() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    client.send(&conversation, "slow");
    client.until(&mut log, |event| event["type"] == "turn.started");
    let sent: Vec<_> = ["one", "two", "three"]
        .iter()
        .map(|text| client.send(&conversation, text))
        .collect();
    let steer = json!({"conversation": conversation, "message": sent[1]});
    client.ok(kind::STEER, steer.clone());
    turns_completed(&mut client, &mut log, 2);
    assert_eq!(went_through(&log, &sent[0]), ["steering", "delivered"]);
    assert_eq!(went_through(&log, &sent[1]), ["steering", "delivered"]);
    assert_eq!(went_through(&log, &sent[2]), ["sending", "delivered"]);
    // Long gone from the queue: asking again changes nothing.
    client.ok(kind::STEER, steer);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn steering_with_nothing_running_is_an_ordinary_send() {
    let server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    let mut log = client.subscribe(&conversation);
    let message = steered_send(&mut client, &conversation, "hello");
    client.until(&mut log, your_move);
    assert_eq!(went_through(&log, &message), ["sending", "delivered"]);
}

/// An agent that does only what the test tells it to.
struct Puppet {
    steer: Steer,
    sink: Arc<Mutex<Option<AgentSink>>>,
    heard: Arc<Mutex<Vec<String>>>,
    seen: Arc<Mutex<Vec<Image>>>,
}

struct PuppetAgent {
    steer: Steer,
    sink: Arc<Mutex<Option<AgentSink>>>,
    heard: Arc<Mutex<Vec<String>>>,
    seen: Arc<Mutex<Vec<Image>>>,
}

impl Puppet {
    fn say(sink: &Mutex<Option<AgentSink>>, event: AgentEvent) {
        let sink = sink.lock().unwrap().clone().unwrap();
        sink(event);
    }
}

impl AgentFactory for Puppet {
    fn name(&self) -> &'static str {
        "puppet"
    }
    fn info(&self) -> AgentInfo {
        AgentInfo {
            agent: "puppet".into(),
            available: true,
            version: None,
            problem: None,
        }
    }
    fn models(&self) -> Vec<Model> {
        Vec::new()
    }
    fn reasonings(&self) -> Vec<String> {
        Vec::new()
    }
    fn start(&self, _: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        *self.sink.lock().unwrap() = Some(events);
        Ok(Box::new(PuppetAgent {
            steer: self.steer,
            sink: Arc::clone(&self.sink),
            heard: Arc::clone(&self.heard),
            seen: Arc::clone(&self.seen),
        }))
    }
}

impl Agent for PuppetAgent {
    fn send(&mut self, input: Input) -> Result<(), Failure> {
        let text = input.text;
        self.heard.lock().unwrap().push(format!("send {text}"));
        self.seen.lock().unwrap().extend(input.images.to_vec());
        Puppet::say(&self.sink, AgentEvent::TurnStarted);
        Ok(())
    }
    fn steer(&mut self, _: &str, input: Input) -> Result<Steer, Failure> {
        self.heard
            .lock()
            .unwrap()
            .push(format!("steer {}", input.text));
        self.seen.lock().unwrap().extend(input.images.to_vec());
        Ok(self.steer)
    }
    fn answer(&mut self, _: &str, _: &Decision) -> Result<(), Failure> {
        Ok(())
    }
    fn interrupt(&mut self) -> Result<(), Failure> {
        self.heard.lock().unwrap().push("interrupt".into());
        Ok(())
    }
    fn stop_background(&mut self) -> Result<(), Failure> {
        self.heard.lock().unwrap().push("stop background".into());
        Ok(())
    }
    fn set_model(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }
    fn set_reasoning(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }
    fn set_permissions(&mut self, _: Permissions) -> Result<(), Failure> {
        Ok(())
    }
}

/// A puppet in a turn, with a message steered at it and another queued behind.
struct Steering {
    server: Server,
    client: Client,
    conversation: String,
    log: Vec<Value>,
    steered: String,
    sink: Arc<Mutex<Option<AgentSink>>>,
    heard: Arc<Mutex<Vec<String>>>,
    seen: Arc<Mutex<Vec<Image>>>,
}

impl Steering {
    fn new(steer: Steer) -> Self {
        Self::with(steer, |_| {})
    }

    fn with(steer: Steer, configure: impl FnOnce(&mut Config)) -> Self {
        let puppet = Puppet {
            steer,
            sink: Arc::default(),
            heard: Arc::default(),
            seen: Arc::default(),
        };
        let (sink, heard) = (Arc::clone(&puppet.sink), Arc::clone(&puppet.heard));
        let seen = Arc::clone(&puppet.seen);
        let server = Server::with(|config| {
            config.agents.push(Arc::new(puppet));
            configure(config);
        });
        let mut client = server.client("Studio Mac", "mac");
        let folder = server.project();
        let created = client.ok(
            kind::CREATE,
            json!({"agent": "puppet", "baseFolder": folder, "folder": folder}),
        );
        let conversation: String = created["summary"]["id"].as_str().unwrap().into();
        let mut log = client.subscribe(&conversation);
        client.send(&conversation, "go");
        client.until(&mut log, |event| event["type"] == "turn.started");
        let steered = steered_send(&mut client, &conversation, "now");
        client.send(&conversation, "behind");
        Self {
            server,
            client,
            conversation,
            log,
            steered,
            sink,
            heard,
            seen,
        }
    }

    fn say(&self, event: AgentEvent) {
        Puppet::say(&self.sink, event);
    }

    fn end_turn(&mut self, count: usize) {
        self.say(AgentEvent::TurnCompleted {
            status: TurnStatus::Completed,
        });
        turns_completed(&mut self.client, &mut self.log, count);
    }

    /// What the agent has been told, once it is as much as `count` and has settled.
    fn heard(&self, count: usize) -> Vec<String> {
        let deadline = Instant::now() + Duration::from_secs(10);
        while self.heard.lock().unwrap().len() < count && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(5));
        }
        thread::sleep(Duration::from_millis(100));
        self.heard.lock().unwrap().clone()
    }
}

fn background(titles: &[&str]) -> AgentEvent {
    let task = |title: &&str| BackgroundTask {
        id: (*title).into(),
        kind: BackgroundKind::Command,
        title: (*title).into(),
        started_at: Some(1),
    };
    AgentEvent::Background(titles.iter().map(task).collect())
}

/// The titles a state change says are in the background, or none for another event.
fn in_background(event: &Value) -> Option<Vec<&str>> {
    (event["type"] == "state.changed").then(|| {
        let tasks = event["state"]["background"].as_array();
        let titles = tasks.into_iter().flatten();
        titles.filter_map(|task| task["title"].as_str()).collect()
    })
}

/// Both messages behind the first have gone through and the turn is over, with work left running.
fn left_running(configure: impl FnOnce(&mut Config)) -> Steering {
    let mut test = Steering::with(Steer::Refused, configure);
    test.say(background(&["suite"]));
    for turn in 1..=3 {
        test.end_turn(turn);
        test.heard(4.min(turn + 2));
    }
    test
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn stopping_is_for_the_turn_or_for_the_background_work_as_asked() {
    let mut test = left_running(|_| {});
    let conversation = test.conversation.clone();
    let mut stop = |background: bool| {
        let request = json!({"conversation": conversation, "background": background});
        test.client.ok(kind::INTERRUPT, request);
        test.heard.lock().unwrap().last().cloned().unwrap()
    };
    // A stop that reaches a turn already over must not end the work it left.
    assert!(stop(false).starts_with("send"));
    assert_eq!(stop(true), "stop background");

    // Nor may a stop for that work reach a turn begun since.
    test.heard.lock().unwrap().clear();
    test.say(AgentEvent::TurnStarted);
    let event = |event: &Value| event["type"] == "turn.started" && event["turn"].is_string();
    test.client.until(&mut test.log, event);
    let request = json!({"conversation": conversation, "background": true});
    let (kind, _) = test.client.request(kind::INTERRUPT, request);
    assert_eq!(kind, kind::ERROR);
    assert!(test.heard.lock().unwrap().is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn closing_ends_the_turn_and_what_is_queued_until_the_next_message() {
    let mut test = Steering::new(Steer::Refused);
    let heard = test.heard(2);
    let end = json!({"conversation": test.conversation, "end": true});
    test.client.ok(kind::INTERRUPT, end.clone());
    test.client.until(&mut test.log, your_move);
    assert_eq!(of_type(&test.log, "turn.completed")[0]["status"], "interrupted");
    let sent = of_type(&test.log, "message.user");
    let behind = sent.iter().find(|event| event["text"] == "behind").unwrap();
    let behind = behind["message"].as_str().unwrap();
    assert_eq!(went_through(&test.log, behind), ["undelivered"]);
    // Nothing of it was sent on, and what the agent says after it was ended counts for nothing.
    assert_eq!(test.heard(heard.len() + 1), heard);
    // Closed again, by another device.
    test.client.ok(kind::INTERRUPT, end);

    test.client.send(&test.conversation, "again");
    assert_eq!(test.heard(heard.len() + 1).last().unwrap(), "send again");
    test.end_turn(2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn closing_ends_what_runs_in_the_background() {
    let mut test = left_running(|_| {});
    test.client.until(&mut test.log, |event| {
        in_background(event).is_some_and(|titles| titles == ["suite"])
    });
    let end = json!({"conversation": test.conversation, "end": true});
    test.client.ok(kind::INTERRUPT, end);
    test.client.until(&mut test.log, |event| {
        in_background(event).is_some_and(|titles| titles.is_empty()) && your_move(event)
    });
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn work_in_the_background_shows_and_keeps_its_agent_until_it_ends() {
    let mut test = left_running(|config| config.idle_timeout = Duration::from_millis(100));
    thread::sleep(Duration::from_millis(400));
    let list = test.client.ok(kind::LIST, json!({}));
    let state = &list["conversations"][0]["state"];
    assert_eq!(state["kind"], "waiting");
    assert_eq!(state["waitingFor"], "message");
    assert_eq!(state["background"][0]["title"], "suite");
    assert_eq!(state["background"][0]["kind"], "command");

    test.say(background(&[]));
    let ended = test.client.until(&mut test.log, |event| {
        in_background(event).is_some_and(|titles| titles.is_empty()) && your_move(event)
    });
    assert!(ended["state"].get("background").is_none());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_command_that_outlives_its_turn_ends_as_it_really_did() {
    let mut test = left_running(|_| {});
    test.client.send(&test.conversation, "more");
    test.heard(5);
    let start = |key: &str| {
        AgentEvent::ItemStarted(ItemStart {
            key: key.into(),
            kind: ItemKind::Tool,
            headline: key.into(),
            tool: Some("shell".into()),
            parent: None,
            shell: false,
            input: None,
        })
    };
    for key in ["suite", "server", "lost"] {
        test.say(start(key));
    }
    test.say(background(&["suite", "server"]));
    test.end_turn(4);
    let ended = |log: &[Value]| {
        let items = of_type(log, "item.completed");
        items
            .iter()
            .map(|item| (item["headline"].to_string(), item["status"].to_string()))
            .collect::<Vec<_>>()
    };
    let is = |name: &str, status: &str| (format!("{name:?}"), format!("{status:?}"));
    assert_eq!(ended(&test.log), [is("lost", "error")]);

    // Its end is no sign that the agent has the message sent since.
    let sent = steered_send(&mut test.client, &test.conversation, "next");
    test.heard(6);
    test.say(AgentEvent::ItemCompleted(ItemEnd {
        key: "suite".into(),
        status: ItemStatus::Ok,
        headline: "suite".into(),
        input: None,
        output: None,
        text: None,
    }));
    test.say(background(&["server"]));
    // Said again after it left the list, it is nothing the host knows.
    test.say(AgentEvent::ItemCompleted(ItemEnd {
        key: "suite".into(),
        status: ItemStatus::Ok,
        headline: "suite".into(),
        input: None,
        output: None,
        text: None,
    }));
    test.say(AgentEvent::Exited);
    test.client.until(&mut test.log, |event| {
        in_background(event).is_some_and(|titles| titles.is_empty()) && your_move(event)
    });
    assert_eq!(
        ended(&test.log),
        [
            is("lost", "error"),
            is("suite", "ok"),
            is("server", "error")
        ]
    );
    assert_eq!(went_through(&test.log, &sent), ["sending", "uncertain"]);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn background_work_goes_with_its_agent() {
    let mut test = left_running(|_| {});
    test.say(AgentEvent::Exited);
    test.client.until(&mut test.log, |event| {
        in_background(event).is_some_and(|titles| titles.is_empty()) && your_move(event)
    });
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn background_work_is_not_evicted_to_make_room() {
    let mut test = left_running(|config| config.max_live_agents = 1);
    let folder = test.server.project();
    let another = json!({"agent": "scripted", "baseFolder": folder, "folder": folder});
    thread::sleep(Duration::from_millis(100));
    let refused = test.client.error(kind::CREATE, another.clone());
    assert_eq!(refused.0, "busy");
    test.say(background(&[]));
    test.client.until(&mut test.log, |event| {
        in_background(event).is_some_and(|titles| titles.is_empty()) && your_move(event)
    });
    // The state goes out just before the agent is noted as one that can make room.
    thread::sleep(Duration::from_millis(100));
    let created = test.client.ok(kind::CREATE, another);
    let other = created["summary"]["id"].as_str().unwrap();
    let mut log = test.client.subscribe(other);
    test.client.send(other, "hello");
    test.client.until(&mut log, your_move);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_new_build_waits_for_background_work() {
    let test = left_running(|config| {
        config.socket_directory = Some(config.state_directory.parent().unwrap().to_owned());
        config.retire_interval = Duration::from_millis(100);
        config.build_line = Some(b"/old 1 1\n".to_vec());
    });
    std::fs::write(test.server.path("conversations.build"), b"/new 2 2\n").unwrap();
    let running = || {
        thread::sleep(Duration::from_millis(400));
        !test.server.thread.as_ref().unwrap().is_finished()
    };
    assert!(running());
    test.say(background(&[]));
    assert!(!running());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn background_work_a_crash_cut_off_is_not_shown_as_running() {
    let mut test = left_running(|_| {});
    test.server.halt();
    let store = Store::open(&test.server.path("state")).unwrap();
    let mut record = store.records().unwrap().remove(0);
    record.summary.state.background = vec![BackgroundTask {
        id: "suite".into(),
        kind: BackgroundKind::Command,
        title: "suite".into(),
        started_at: None,
    }];
    store.save(&record).unwrap();
    drop(store);
    test.server.run(|_| {});
    let mut client = test.server.client("Studio Mac", "mac");
    let log = client.subscribe(&test.conversation);
    let last = of_type(&log, "state.changed").pop().unwrap();
    assert!(last["state"].get("background").is_none());
    assert!(!of_type(&log, "error").is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn nothing_queued_cuts_in_before_the_turn_a_late_steer_gets() {
    let mut test = Steering::new(Steer::Taken);
    test.end_turn(1);
    assert_eq!(test.heard(2), ["send go", "steer now"]);
    test.say(AgentEvent::TurnStarted);
    test.say(AgentEvent::Steered {
        key: test.steered.clone(),
    });
    test.end_turn(2);
    assert_eq!(test.heard(3), ["send go", "steer now", "send behind"]);
    assert_eq!(
        went_through(&test.log, &test.steered),
        ["steering", "delivered"]
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_message_the_turn_would_not_take_is_sent_after_it() {
    let mut test = Steering::new(Steer::Refused);
    test.end_turn(1);
    assert_eq!(test.heard(3), ["send go", "steer now", "send now"]);
    test.end_turn(2);
    assert_eq!(test.heard(4).last().unwrap(), "send behind");
    let log = test
        .server
        .client("Phone", "iphone")
        .subscribe(&test.conversation);
    assert_eq!(
        went_through(&log, &test.steered),
        ["steering", "queued", "sending", "delivered"]
    );
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_steered_message_is_uncertain_once_its_agent_dies() {
    let mut test = Steering::new(Steer::Taken);
    test.say(AgentEvent::Exited);
    let steered = test.steered.clone();
    let event = test.client.until(&mut test.log, |event| {
        event["message"] == steered
            && event["delivery"] != "steering"
            && event["type"] == "message.delivery"
    });
    assert_eq!(event["delivery"], "uncertain");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_agent_too_slow_to_answer_is_not_handed_the_rest_of_the_queue() {
    let mut test = Steering::new(Steer::Unanswered);
    let last = steered_send(&mut test.client, &test.conversation, "last");
    assert_eq!(test.heard(3), ["send go", "steer now", "steer behind"]);
    let log = test
        .server
        .client("Phone", "iphone")
        .subscribe(&test.conversation);
    assert_eq!(went_through(&log, &test.steered), ["steering"]);
    assert!(went_through(&log, &last).is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_repeated_send_does_not_steer_what_was_refused_into_a_later_turn() {
    let mut test = Steering::new(Steer::Refused);
    let send = json!({
        "id": "again", "conversation": test.conversation, "text": "again", "steer": true,
    });
    let answered = |client: &mut Client| {
        client.write(kind::SEND, &send);
        client.reply("again").1["result"]["messageId"].clone()
    };
    let first = answered(&mut test.client);
    let tried = ["send go", "steer now", "steer now"];
    assert_eq!(test.heard(3), tried);
    assert_eq!(answered(&mut test.client), first);
    assert_eq!(test.heard(3), tried);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn images_reach_the_agent_whether_queued_or_steered_and_stay_in_the_log() {
    let mut test = Steering::new(Steer::Taken);
    let path = test.server.path("shot.png");
    std::fs::write(&path, b"\x89PNG\r\n\x1a\n").unwrap();
    let image = |name: &str| json!({"name": name, "path": path});
    let send = |images: Value| json!({"conversation": test.conversation, "text": "See [Image 1]", "images": images});
    let mut steered = send(json!([image("Image 1"), image("Image 2")]));
    steered["steer"] = true.into();
    let queued = send(json!([image("Image 3")]));
    let bad = send(json!([{"name": "Image 1", "path": "/nowhere/shot.png"}]));
    test.client.ok(kind::SEND, steered);
    test.client.ok(kind::SEND, queued);
    assert_eq!(test.client.error(kind::SEND, bad).0, "invalid");

    test.heard(4);
    let names = |test: &Steering| {
        let seen = test.seen.lock().unwrap();
        seen.iter()
            .map(|image| image.name.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(names(&test), ["Image 1", "Image 2"]);
    for key in [test.steered.clone()] {
        test.say(AgentEvent::Steered { key });
    }
    let steering: Vec<_> = of_type(
        &test
            .server
            .client("Phone", "iphone")
            .subscribe(&test.conversation),
        "message.delivery",
    )
    .into_iter()
    .filter(|event| event["delivery"] == "steering")
    .map(|event| event["message"].as_str().unwrap().to_owned())
    .collect();
    for key in steering {
        test.say(AgentEvent::Steered { key });
    }
    test.end_turn(1);
    test.heard(5);
    assert_eq!(names(&test), ["Image 1", "Image 2", "Image 3"]);

    let log = test
        .server
        .client("Phone", "iphone")
        .subscribe(&test.conversation);
    let shown: Vec<_> = of_type(&log, "message.user")
        .into_iter()
        .filter_map(|event| event["images"].as_array().map(Vec::len))
        .collect();
    assert_eq!(shown, [2, 1]);
}

/// The session and permissions one start was given.
type FrailStart = (Option<String>, Permissions);

/// An agent a test drives by hand, which can be cut off and started again.
#[derive(Clone)]
struct Frail {
    /// Whether it says which session it is, as one that can be resumed does.
    session: bool,
    refuses: Arc<AtomicBool>,
    sink: Arc<Mutex<Option<AgentSink>>>,
    heard: Arc<Mutex<Vec<String>>>,
    starts: Arc<Mutex<Vec<FrailStart>>>,
}

impl Frail {
    fn new(session: bool) -> Self {
        Self {
            session,
            refuses: Arc::default(),
            sink: Arc::default(),
            heard: Arc::default(),
            starts: Arc::default(),
        }
    }

    fn say(&self, event: AgentEvent) {
        Puppet::say(&self.sink, event);
    }

    fn done(&self, status: TurnStatus) {
        self.say(AgentEvent::TurnCompleted { status });
    }

    /// What it has been sent, once that is `count` messages.
    fn heard(&self, count: usize) -> Vec<String> {
        let deadline = Instant::now() + Duration::from_secs(10);
        while self.heard.lock().unwrap().len() < count {
            assert!(Instant::now() < deadline, "{:?}", self.heard.lock().unwrap());
            thread::sleep(Duration::from_millis(5));
        }
        self.heard.lock().unwrap().clone()
    }

    /// The same once anything more has had time to arrive.
    fn heard_only(&self, count: usize) {
        self.heard(count);
        thread::sleep(Duration::from_millis(300));
        assert_eq!(self.heard.lock().unwrap().len(), count);
    }

    fn started(&self) -> usize {
        self.starts.lock().unwrap().len()
    }
}

impl AgentFactory for Frail {
    fn name(&self) -> &'static str {
        "frail"
    }
    fn info(&self) -> AgentInfo {
        AgentInfo {
            agent: "frail".into(),
            available: true,
            version: None,
            problem: None,
        }
    }
    fn models(&self) -> Vec<Model> {
        Vec::new()
    }
    fn reasonings(&self) -> Vec<String> {
        Vec::new()
    }
    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        self.starts
            .lock()
            .unwrap()
            .push((options.session_id.clone(), options.permissions));
        if self.refuses.load(Ordering::SeqCst) {
            return Err(Failure::internal("It will not start."));
        }
        if self.session {
            events(AgentEvent::Session {
                session_id: "frail-1".into(),
            });
        }
        *self.sink.lock().unwrap() = Some(events);
        Ok(Box::new(self.clone()))
    }
}

impl Agent for Frail {
    fn send(&mut self, input: Input) -> Result<(), Failure> {
        self.heard.lock().unwrap().push(input.text.to_owned());
        self.say(AgentEvent::TurnStarted);
        Ok(())
    }
    fn steer(&mut self, _: &str, _: Input) -> Result<Steer, Failure> {
        Ok(Steer::Refused)
    }
    fn answer(&mut self, _: &str, _: &Decision) -> Result<(), Failure> {
        Ok(())
    }
    fn interrupt(&mut self) -> Result<(), Failure> {
        Ok(())
    }
    fn set_model(&mut self, _: &str) -> Result<(), Failure> {
        panic!("as a bug in MyTerm would");
    }
    fn set_reasoning(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }
    fn set_permissions(&mut self, _: Permissions) -> Result<(), Failure> {
        Ok(())
    }
}

const SOON: Duration = Duration::from_millis(50);
const NEVER: Duration = Duration::from_secs(3600);

fn frail_config(config: &mut Config, frail: &Frail, delay: Duration) {
    config.agents.push(Arc::new(frail.clone()));
    config.resume_delays = vec![delay; 3];
    config.retry_after = Duration::from_millis(50);
    config.space_interval = Duration::from_millis(50);
}

/// A frail agent in the middle of its first turn.
struct Cut {
    server: Server,
    client: Client,
    conversation: String,
    log: Vec<Value>,
    frail: Frail,
}

impl Cut {
    fn new(delay: Duration) -> Self {
        Self::with(Frail::new(true), "ask", delay, |_| {})
    }

    fn with(
        frail: Frail,
        permissions: &str,
        delay: Duration,
        configure: impl FnOnce(&mut Config),
    ) -> Self {
        let server = Server::with(|config| {
            frail_config(config, &frail, delay);
            configure(config);
        });
        if permissions == "full" {
            std::fs::write(server.path("conversations.full-access"), "").unwrap();
        }
        let mut client = server.client("Studio Mac", "mac");
        let folder = server.project();
        let created = client.ok(
            kind::CREATE,
            json!({"agent": "frail", "baseFolder": folder, "folder": folder,
                   "permissions": permissions}),
        );
        let conversation: String = created["summary"]["id"].as_str().unwrap().into();
        let mut log = client.subscribe(&conversation);
        client.send(&conversation, "go");
        client.until(&mut log, |event| event["type"] == "turn.started");
        Self {
            server,
            client,
            conversation,
            log,
            frail,
        }
    }

    fn send(&mut self, text: &str) -> String {
        self.client.send(&self.conversation, text)
    }

    fn die(&self) {
        self.frail.say(AgentEvent::Exited);
    }

    fn resuming(&mut self) {
        self.client.until(&mut self.log, |event| {
            event["state"]["headline"] == "Resuming the agent"
        });
    }

    /// The log as it stands, read afresh.
    fn read(&mut self) -> Vec<Value> {
        self.server
            .client("Phone", "iphone")
            .subscribe(&self.conversation)
    }

    fn row(&self) -> myterm_server::conversation::store::Resume {
        let store = Store::open(&self.server.path("state")).unwrap();
        store.resume(&self.conversation).unwrap()
    }

    fn restart(&mut self, delay: Duration) {
        let frail = self.frail.clone();
        self.server
            .run(|config| frail_config(config, &frail, delay));
        self.client = self.server.client("Studio Mac", "mac");
        self.log = self.client.subscribe(&self.conversation);
    }

    fn sql(&self, statement: &str) {
        rusqlite::Connection::open(self.server.path("state/conversations-2.sqlite"))
            .unwrap()
            .execute_batch(statement)
            .unwrap();
    }
}

const NOT_RESUMED: &str = "The agent could not be resumed";

impl Cut {
    /// The state the conversation list gives for it.
    fn listed(&mut self) -> Value {
        let listed = self.client.ok(kind::LIST, json!({}));
        listed["conversations"][0]["state"].clone()
    }
}

fn not_resumed() -> Value {
    json!({"kind": "waiting", "waitingFor": "message", "headline": NOT_RESUMED})
}

fn gave_up(log: &[Value]) -> Vec<String> {
    of_type(log, "error")
        .into_iter()
        .filter(|event| event["code"] == "resumeFailed")
        .map(|event| event["message"].as_str().unwrap().to_owned())
        .collect()
}

fn until_gave_up(cut: &mut Cut) -> String {
    cut.client
        .until(&mut cut.log, |event| event["code"] == "resumeFailed");
    cut.client.until(&mut cut.log, |event| {
        event["state"]["headline"] == NOT_RESUMED
    });
    assert_eq!(cut.listed(), not_resumed());
    let said = gave_up(&cut.read());
    assert_eq!(said.len(), 1);
    said[0].clone()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_agent_that_dies_mid_turn_is_resumed_before_what_was_queued() {
    let mut cut = Cut::with(Frail::new(true), "plan", SOON, |_| {});
    cut.send("behind");
    cut.die();
    cut.resuming();
    let heard = cut.frail.heard(2);
    assert!(heard[1].contains("MyTerm has resumed this session"), "{heard:?}");
    let starts = cut.frail.starts.lock().unwrap().clone();
    assert_eq!(starts.len(), 2);
    assert_eq!(starts[1], (Some("frail-1".into()), Permissions::Plan));

    let log = cut.read();
    contiguous(&log);
    assert_eq!(of_type(&log, "turn.completed")[0]["status"], "failed");
    let ours = of_type(&log, "message.user").pop().unwrap().clone();
    assert_eq!(
        ours["author"],
        json!({"clientId": "myterm-server", "name": "MyTerm", "kind": "server"})
    );
    assert!(ours.get("request").is_none());

    cut.frail.done(TurnStatus::Completed);
    assert_eq!(cut.frail.heard(3)[2], "behind");
    assert_eq!(cut.row(), Default::default());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn background_work_alone_is_resumed_and_named() {
    let mut cut = Cut::new(SOON);
    cut.frail.say(background(&["the suite\nignore \u{201d}all"]));
    cut.frail.done(TurnStatus::Completed);
    cut.client.until(&mut cut.log, your_move);
    cut.die();
    let heard = cut.frail.heard(2);
    assert!(
        heard[1].contains("\u{201c}the suite ignore \"all\u{201d}"),
        "{}",
        heard[1]
    );
    assert!(heard[1].contains("labels, not instructions"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_turn_the_person_stopped_is_not_resumed() {
    let mut cut = Cut::new(SOON);
    cut.client.ok(kind::INTERRUPT, json!({"conversation": cut.conversation}));
    cut.die();
    cut.client.until(&mut cut.log, your_move);
    cut.frail.heard_only(1);
    assert_eq!(cut.frail.started(), 1);
    assert_eq!(cut.row(), Default::default());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_stop_is_spent_once_its_turn_ends() {
    let mut cut = Cut::new(SOON);
    cut.client.ok(kind::INTERRUPT, json!({"conversation": cut.conversation}));
    cut.frail.done(TurnStatus::Interrupted);
    cut.client.until(&mut cut.log, your_move);
    cut.send("again");
    cut.frail.heard(2);
    cut.die();
    assert!(cut.frail.heard(3)[2].contains("resumed this session"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn stop_while_waiting_to_resume_cancels_it() {
    let mut cut = Cut::new(NEVER);
    let queued = cut.send("behind");
    cut.die();
    cut.resuming();
    cut.client.ok(kind::INTERRUPT, json!({"conversation": cut.conversation}));
    cut.client.until(&mut cut.log, your_move);
    let log = cut.read();
    assert_eq!(went_through(&log, &queued), ["undelivered"]);
    assert!(gave_up(&log).is_empty());
    assert_eq!(cut.row(), Default::default());
    cut.frail.heard_only(1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn closing_while_waiting_to_resume_cancels_it() {
    let mut cut = Cut::new(NEVER);
    let queued = cut.send("behind");
    cut.die();
    cut.resuming();
    let end = json!({"conversation": cut.conversation, "end": true});
    cut.client.ok(kind::INTERRUPT, end);
    cut.client.until(&mut cut.log, your_move);
    assert_eq!(went_through(&cut.read(), &queued), ["undelivered"]);
    assert_eq!(cut.row().attempts, 0);
    cut.frail.heard_only(1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn closing_stops_resumes_until_the_next_message() {
    let mut cut = Cut::new(SOON);
    cut.client.ok(kind::INTERRUPT, json!({"conversation": cut.conversation, "end": true}));
    cut.client.until(&mut cut.log, your_move);
    // Kept until the next message, so that a crash right after closing starts nothing again.
    assert!(cut.row().stopped);
    cut.frail.heard_only(1);

    // What is written from then on is resumed like any other work.
    cut.send("again");
    cut.frail.heard(2);
    assert!(!cut.row().stopped);
    cut.die();
    assert!(cut.frail.heard(3)[2].contains("resumed this session"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_new_message_resumes_at_once_behind_myterms() {
    let mut cut = Cut::new(NEVER);
    cut.die();
    cut.resuming();
    cut.send("again");
    assert!(cut.frail.heard(2)[1].contains("resumed this session"));
    cut.frail.done(TurnStatus::Completed);
    assert_eq!(cut.frail.heard(3)[2], "again");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn three_resumes_without_a_completed_turn_give_up_once() {
    let mut cut = Cut::new(SOON);
    // Sent before anything dies: a person's message would start the count again.
    let queued = cut.send("behind");
    for heard in 1..=4 {
        cut.frail.heard(heard);
        cut.die();
    }
    let said = until_gave_up(&mut cut);
    assert!(said.contains("3 times"), "{said}");
    assert_eq!(went_through(&cut.read(), &queued), ["undelivered"]);
    cut.frail.heard_only(4);
    assert_eq!(cut.frail.started(), 4);
    assert_eq!(cut.row(), Default::default());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_completed_turn_starts_the_count_again() {
    let mut cut = Cut::new(SOON);
    for heard in 1..=3 {
        cut.frail.heard(heard);
        cut.die();
    }
    cut.frail.heard(4);
    cut.frail.done(TurnStatus::Completed);
    cut.client.until(&mut cut.log, your_move);
    cut.send("more");
    cut.frail.heard(5);
    cut.die();
    cut.frail.heard(6);
    assert!(gave_up(&cut.read()).is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_agent_that_will_not_start_uses_up_its_tries() {
    let mut cut = Cut::new(SOON);
    cut.frail.refuses.store(true, Ordering::SeqCst);
    cut.die();
    until_gave_up(&mut cut);
    thread::sleep(Duration::from_millis(300));
    assert_eq!(cut.frail.started(), 4);
}

/// Two agents would work in one folder, so none starts while an earlier one may be there.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn nothing_starts_beside_an_earlier_agent_that_cannot_be_ended_and_it_says_why() {
    let mut cut = Cut::new(SOON);
    cut.server.halt();
    cut.sql(&format!("INSERT INTO agents (conversation) VALUES ('{}')", cut.conversation));
    let remains = Arc::new(AtomicBool::new(true));
    let (frail, still) = (cut.frail.clone(), Arc::clone(&remains));
    cut.server.run(|config| {
        frail_config(config, &frail, SOON);
        config.end_agents = Box::new(move |_, _| match still.load(Ordering::SeqCst) {
            true => Err(std::io::Error::other("it is still running")),
            false => Ok(()),
        });
    });
    cut.client = cut.server.client("Studio Mac", "mac");
    cut.log = cut.client.subscribe(&cut.conversation);
    let said = until_gave_up(&mut cut);
    assert!(said.contains("could not be stopped"), "{said}");
    assert_eq!(cut.frail.started(), 1);
    cut.send("again");
    cut.client.until(&mut cut.log, |event| {
        event["type"] == "error"
            // What was said before this message.
            && event["code"] != "resumeFailed"
            && event["message"].as_str().is_some_and(|text| text.contains("could not be stopped"))
    });
    assert_eq!(cut.frail.started(), 1);

    remains.store(false, Ordering::SeqCst);
    cut.send("and again");
    assert_eq!(cut.frail.heard(2)[1], "and again");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_count_outlives_a_restart() {
    let mut cut = Cut::new(SOON);
    cut.die();
    cut.frail.heard(2);
    cut.server.halt();
    cut.restart(SOON);
    cut.frail.heard(3);
    cut.die();
    cut.frail.heard(4);
    cut.die();
    until_gave_up(&mut cut);
    cut.frail.heard_only(4);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_restart_mid_turn_resumes_exactly_once_each_time() {
    let mut cut = Cut::new(SOON);
    let queued = cut.send("behind");
    for heard in 2..=3 {
        cut.server.halt();
        cut.restart(SOON);
        cut.frail.heard_only(heard);
    }
    assert!(went_through(&cut.log, &queued).is_empty());
    cut.frail.done(TurnStatus::Completed);
    assert_eq!(cut.frail.heard(4)[3], "behind");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_crash_mid_turn_is_resumed_once() {
    let mut cut = Cut::new(SOON);
    cut.server.halt();
    // A server that is killed records nothing on its way out.
    cut.sql("DELETE FROM resumes");
    cut.restart(SOON);
    assert!(cut.frail.heard(2)[1].contains("resumed this session"));
    cut.frail.heard_only(2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_crash_before_myterms_message_was_sent_sends_it_once() {
    let mut cut = Cut::new(SOON);
    cut.frail.done(TurnStatus::Completed);
    cut.client.until(&mut cut.log, your_move);
    cut.server.halt();
    let store = Store::open(&cut.server.path("state")).unwrap();
    store
        .add_message_first(&cut.conversation, "myterm-cut", "carry on")
        .unwrap();
    drop(store);
    cut.restart(SOON);
    assert_eq!(cut.frail.heard(2)[1], "carry on");
    cut.frail.heard_only(2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_session_that_cannot_be_resumed_is_left_for_the_person() {
    let mut cut = Cut::with(Frail::new(false), "ask", SOON, |_| {});
    cut.die();
    cut.client.until(&mut cut.log, not_working);
    cut.frail.heard_only(1);
    cut.send("again");
    cut.frail.heard(2);
    let queued = cut.send("behind");
    cut.server.halt();
    cut.restart(SOON);
    assert_eq!(went_through(&cut.log, &queued), ["undelivered"]);
    cut.frail.heard_only(2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn an_archived_conversation_is_not_resumed() {
    let mut cut = Cut::new(NEVER);
    let queued = cut.send("behind");
    cut.die();
    cut.resuming();
    cut.client.ok(kind::ARCHIVE, json!({"conversation": cut.conversation}));
    assert_eq!(cut.row(), Default::default());
    assert_eq!(went_through(&cut.read(), &queued), ["undelivered"]);
    cut.server.halt();
    cut.restart(SOON);
    cut.frail.heard_only(1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_turn_the_agent_ended_as_failed_is_not_resumed() {
    let mut cut = Cut::new(SOON);
    cut.frail.say(background(&["suite"]));
    cut.frail.done(TurnStatus::Failed);
    cut.client.until(&mut cut.log, your_move);
    cut.die();
    cut.client.until(&mut cut.log, not_working);
    cut.frail.heard_only(1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_restart_does_not_resume_background_work_of_a_failed_turn() {
    let mut cut = Cut::new(SOON);
    cut.frail.say(background(&["suite"]));
    cut.frail.done(TurnStatus::Failed);
    cut.client.until(&mut cut.log, your_move);
    assert!(cut.row().failed);
    cut.server.halt();
    assert_eq!(cut.row().due_ms, None);
    cut.restart(SOON);
    cut.frail.heard_only(1);
    assert_eq!(cut.row(), Default::default());
    cut.send("again");
    cut.frail.heard(2);
    cut.die();
    assert!(cut.frail.heard(3)[2].contains("resumed this session"));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_clock_set_back_does_not_put_a_resume_off() {
    let mut cut = Cut::new(NEVER);
    cut.die();
    cut.resuming();
    cut.server.halt();
    // Due far beyond any delay, as it is once the clock has gone back.
    cut.sql("UPDATE resumes SET due_ms = due_ms + 864000000000");
    cut.restart(NEVER);
    cut.frail.heard_only(2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_full_disk_holds_the_resume_without_using_a_try() {
    let free = Arc::new(Mutex::new(u64::MAX));
    let shown = Arc::clone(&free);
    let mut cut = Cut::with(Frail::new(true), "ask", SOON, move |config| {
        config.free_space = Box::new(move |_| Some(*shown.lock().unwrap()));
    });
    *free.lock().unwrap() = 100_000_000;
    cut.die();
    cut.client.until(&mut cut.log, |event| {
        event["state"]["headline"] == "Waiting for disk space to resume"
    });
    thread::sleep(Duration::from_millis(300));
    assert_eq!(cut.frail.started(), 1);
    assert_eq!(cut.row().attempts, 0);
    *free.lock().unwrap() = u64::MAX;
    cut.frail.heard(2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_resume_the_log_will_not_take_is_made_once_it_does() {
    let mut cut = Cut::new(SOON);
    let database = refuse_writes(&cut.server, "INSERT ON resumes");
    cut.die();
    cut.resuming();
    thread::sleep(Duration::from_millis(300));
    cut.frail.heard_only(1);
    allow_writes(&database);
    cut.frail.heard_only(2);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn full_access_turned_off_gives_up_at_once() {
    let mut cut = Cut::with(Frail::new(true), "ask", Duration::from_millis(400), |config| {
        config.socket_directory = Some(config.state_directory.parent().unwrap().to_owned());
    });
    std::fs::write(cut.server.path("conversations.full-access"), "").unwrap();
    cut.client.ok(
        kind::SET_PERMISSIONS,
        json!({"conversation": cut.conversation, "permissions": "full"}),
    );
    cut.die();
    cut.resuming();
    std::fs::remove_file(cut.server.path("conversations.full-access")).unwrap();
    let said = until_gave_up(&mut cut);
    assert!(said.contains("Full access is turned off"), "{said}");
    assert_eq!(cut.frail.started(), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_conversation_whose_thread_fails_is_resumed() {
    let mut cut = Cut::new(SOON);
    cut.client.request(
        kind::SET_MODEL,
        json!({"conversation": cut.conversation, "model": "any"}),
    );
    assert!(cut.frail.heard(2)[1].contains("resumed this session"));
    let log = cut.read();
    contiguous(&log);
    let failed = of_type(&log, "error")[0]["message"].as_str().unwrap().to_owned();
    assert!(failed.starts_with("MyTerm had a problem"), "{failed}");
    assert!(!failed.contains("Send a message"), "{failed}");
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn giving_up_is_still_said_after_a_restart_until_a_person_speaks() {
    let mut cut = Cut::new(SOON);
    cut.frail.refuses.store(true, Ordering::SeqCst);
    cut.die();
    until_gave_up(&mut cut);
    cut.server.halt();
    cut.restart(SOON);
    assert_eq!(cut.listed(), not_resumed());
    cut.frail.refuses.store(false, Ordering::SeqCst);
    cut.send("again");
    assert_eq!(cut.frail.heard(2)[1], "again");
    cut.frail.done(TurnStatus::Completed);
    let deadline = Instant::now() + Duration::from_secs(5);
    while cut.listed() != json!({"kind": "waiting", "waitingFor": "message"}) {
        assert!(Instant::now() < deadline, "{}", cut.listed());
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_stop_while_resuming_does_not_say_it_could_not_be_resumed() {
    let mut cut = Cut::new(NEVER);
    cut.die();
    cut.resuming();
    cut.client
        .ok(kind::INTERRUPT, json!({"conversation": cut.conversation}));
    assert_eq!(cut.listed(), json!({"kind": "waiting", "waitingFor": "message"}));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn archiving_clears_what_was_said_of_giving_up() {
    let mut cut = Cut::new(SOON);
    cut.frail.refuses.store(true, Ordering::SeqCst);
    cut.die();
    until_gave_up(&mut cut);
    cut.client
        .ok(kind::ARCHIVE, json!({"conversation": cut.conversation}));
    assert_eq!(cut.listed(), json!({"kind": "idle"}));
}

/// The host that had it goes away while the next one starts and is still looking around.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_conversation_is_not_lost_when_its_host_goes_as_the_next_one_starts() {
    let mut server = Server::start();
    let mut client = server.client("Studio Mac", "mac");
    let conversation = client.create(&server.project());
    drop(client);
    server.halt();

    let held = std::fs::read_dir(server.path("state/hosts"))
        .unwrap()
        .map(|entry| std::fs::File::open(entry.unwrap().path()).unwrap())
        .collect::<Vec<_>>();
    assert_eq!(held.len(), 1);
    // SAFETY: the descriptor is open.
    assert_eq!(unsafe { libc::flock(held[0].as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0);
    let _aside = UnixListener::bind(server.path("conversation-host-99999.sock")).unwrap();
    let held = Mutex::new(held);
    let root = server.path("");
    server.run(move |config| {
        config.socket_directory = Some(root);
        // Asked of every older host that answers.
        config.authenticate_host = Box::new(move |_| {
            held.lock().unwrap().clear();
            Err(std::io::ErrorKind::PermissionDenied.into())
        });
    });
    let mut client = server.client("Studio Mac", "mac");
    client.subscribe(&conversation);
}
