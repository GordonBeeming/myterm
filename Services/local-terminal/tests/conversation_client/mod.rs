//! A client of the conversation host, as the tests drive one.

// Each test program compiles this for itself and uses its own part of it.
#![allow(dead_code)]

use base64::Engine;
use myterm_server::conversation::protocol::{kind, read_frame};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::{Duration, Instant};

pub struct Client {
    pub stream: UnixStream,
    pub next: u64,
    pub parts: HashMap<String, Vec<Vec<u8>>>,
    /// Frames read while looking for something else.
    pub pending: VecDeque<(u8, Value)>,
    /// How many replies came in parts.
    pub joined: usize,
}

impl Client {
    pub fn connect(path: &Path) -> Self {
        let stream = UnixStream::connect(path).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(20)))
            .unwrap();
        Self {
            stream,
            next: 0,
            parts: HashMap::new(),
            pending: VecDeque::new(),
            joined: 0,
        }
    }

    pub fn write(&mut self, frame: u8, body: &Value) {
        let payload = serde_json::to_vec(body).unwrap();
        let mut bytes = vec![frame];
        bytes.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        bytes.extend(payload);
        self.stream.write_all(&bytes).unwrap();
    }

    pub fn read(&mut self) -> (u8, Value) {
        loop {
            let (frame, payload) = read_frame(&mut self.stream).unwrap().expect("closed");
            let body: Value = serde_json::from_slice(&payload).unwrap();
            if frame != kind::PART {
                return (frame, body);
            }
            let key = body["key"].as_str().unwrap().to_owned();
            let chunk = base64::engine::general_purpose::STANDARD
                .decode(body["chunk"].as_str().unwrap())
                .unwrap();
            let slices = self.parts.entry(key.clone()).or_default();
            assert_eq!(body["index"].as_u64().unwrap() as usize, slices.len());
            slices.push(chunk);
            if slices.len() as u64 == body["count"].as_u64().unwrap() {
                let whole = self.parts.remove(&key).unwrap().concat();
                assert!(whole.len() <= 1024 * 1024);
                self.joined += 1;
                let frame = body["kind"].as_u64().unwrap() as u8;
                return (frame, serde_json::from_slice(&whole).unwrap());
            }
        }
    }

    pub fn post(&mut self, frame: u8, mut body: Value) -> String {
        if body.get("id").is_none() {
            self.next += 1;
            body["id"] = format!("{:p}-{}", self, self.next).into();
        }
        let id = body["id"].as_str().unwrap().to_owned();
        self.write(frame, &body);
        id
    }

    pub fn reply(&mut self, id: &str) -> (u8, Value) {
        let parked = self.pending.iter().position(|(_, body)| body["id"] == id);
        if let Some(found) = parked.and_then(|at| self.pending.remove(at)) {
            return found;
        }
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            assert!(Instant::now() < deadline, "no reply to {id}");
            let (frame, body) = self.read();
            if body["id"] == id {
                return (frame, body);
            }
            self.pending.push_back((frame, body));
        }
    }

    pub fn request(&mut self, frame: u8, body: Value) -> (u8, Value) {
        let id = self.post(frame, body);
        self.reply(&id)
    }

    pub fn ok(&mut self, frame: u8, body: Value) -> Value {
        let (reply, mut body) = self.request(frame, body);
        assert_eq!(reply, kind::OK, "{body}");
        body["result"].take()
    }

    pub fn error(&mut self, frame: u8, body: Value) -> (String, String) {
        let (reply, body) = self.request(frame, body);
        assert_eq!(reply, kind::ERROR, "{body}");
        (
            body["code"].as_str().unwrap().into(),
            body["message"].as_str().unwrap().into(),
        )
    }

    pub fn create(&mut self, folder: &str) -> String {
        let result = self.ok(
            kind::CREATE,
            json!({"agent": "scripted", "baseFolder": folder, "folder": folder}),
        );
        result["summary"]["id"].as_str().unwrap().into()
    }

    pub fn send(&mut self, conversation: &str, text: &str) -> String {
        self.ok(
            kind::SEND,
            json!({"conversation": conversation, "text": text}),
        )["messageId"]
            .as_str()
            .unwrap()
            .into()
    }

    /// Catches up and leaves the client live. Returns the whole log so far.
    pub fn subscribe(&mut self, conversation: &str) -> Vec<Value> {
        let mut log: Vec<Value> = Vec::new();
        loop {
            let after = log.last().map_or(0, |line| line["seq"].as_u64().unwrap());
            let page = self.ok(
                kind::SUBSCRIBE,
                json!({"conversation": conversation, "after": after}),
            );
            let events = page["events"].as_array().unwrap();
            assert!(events.len() <= 256);
            log.extend(events.iter().cloned());
            if page["live"] == true {
                return log;
            }
        }
    }

    pub fn next_event(&mut self) -> Value {
        loop {
            let (frame, body) = match self.pending.pop_front() {
                Some(frame) => frame,
                None => self.read(),
            };
            if frame == kind::EVENT {
                return body;
            }
        }
    }

    /// Reads pushed events, adding them to `log`, until one matches.
    pub fn until(&mut self, log: &mut Vec<Value>, matches: impl Fn(&Value) -> bool) -> Value {
        if let Some(found) = log.iter().find(|line| matches(&line["event"])) {
            return found["event"].clone();
        }
        loop {
            let line = self.next_event();
            let event = line["event"].clone();
            log.push(line);
            if matches(&event) {
                return event;
            }
        }
    }
}

pub fn of_type<'a>(log: &'a [Value], name: &str) -> Vec<&'a Value> {
    log.iter()
        .map(|line| &line["event"])
        .filter(|event| event["type"] == name)
        .collect()
}

pub fn state(event: &Value, kind: &str, waiting_for: &str) -> bool {
    event["type"] == "state.changed"
        && event["state"]["kind"] == kind
        && (waiting_for.is_empty() || event["state"]["waitingFor"] == waiting_for)
}

pub fn your_move(event: &Value) -> bool {
    state(event, "waiting", "message")
}

pub fn turns_completed(client: &mut Client, log: &mut Vec<Value>, count: usize) {
    while of_type(log, "turn.completed").len() < count {
        log.push(client.next_event());
    }
}

pub fn contiguous(log: &[Value]) {
    let sequences: Vec<u64> = log.iter().filter_map(|line| line["seq"].as_u64()).collect();
    assert_eq!(sequences, (1..=sequences.len() as u64).collect::<Vec<_>>());
}
