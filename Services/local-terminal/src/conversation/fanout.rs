//! Who is listening to what, and the bounded queue of bytes on its way to each connection.

use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Condvar, Mutex};

use super::protocol::{self, kind, ErrorCode, Failure};
use super::util::lock;

/// A subscriber further behind than this is dropped from the conversation.
const SUBSCRIBER_LIMIT: usize = 4 * 1024 * 1024;
/// A connection further behind than this is not reading at all.
const CONNECTION_LIMIT: usize = 32 * 1024 * 1024;

#[derive(Default)]
struct Queue {
    frames: VecDeque<Vec<u8>>,
    bytes: usize,
    closed: bool,
}

#[derive(Default)]
pub struct Outbox {
    queue: Mutex<Queue>,
    ready: Condvar,
}

impl Outbox {
    pub fn push(&self, frames: Vec<u8>) {
        let mut queue = lock(&self.queue);
        if queue.closed {
            return;
        }
        if queue.bytes + frames.len() > CONNECTION_LIMIT {
            queue.closed = true;
        } else {
            queue.bytes += frames.len();
            queue.frames.push_back(frames);
        }
        self.ready.notify_all();
    }

    pub fn reply(&self, id: &str, result: Result<Value, Failure>) {
        let encoded = result.and_then(|result| {
            protocol::encode(kind::OK, &serde_json::json!({"id": id, "result": result}))
        });
        match encoded.or_else(|failure| protocol::encode(kind::ERROR, &failure.body(id))) {
            Ok(frames) => self.push(frames),
            Err(failure) => log_error!(
                "Could not reply to a conversation client: {}",
                failure.message
            ),
        }
    }

    /// Blocks until there is something to write. `None` once the connection is closed.
    pub fn next(&self) -> Option<Vec<u8>> {
        let mut queue = lock(&self.queue);
        loop {
            if let Some(frames) = queue.frames.pop_front() {
                queue.bytes -= frames.len();
                return Some(frames);
            }
            if queue.closed {
                return None;
            }
            queue = self
                .ready
                .wait(queue)
                .unwrap_or_else(std::sync::PoisonError::into_inner);
        }
    }

    /// Sends what is queued, then ends.
    pub fn close(&self) {
        lock(&self.queue).closed = true;
        self.ready.notify_all();
    }

    fn backlog(&self) -> usize {
        lock(&self.queue).bytes
    }
}

struct Client {
    outbox: Arc<Outbox>,
    /// A newer host speaking for one of its clients, or for itself.
    is_host: bool,
    conversations: HashSet<String>,
    watches_list: bool,
}

#[derive(Default)]
pub struct Hub {
    clients: HashMap<u64, Client>,
    next: u64,
}

impl Hub {
    pub fn join(&mut self, outbox: Arc<Outbox>) -> u64 {
        self.next += 1;
        self.clients.insert(
            self.next,
            Client {
                outbox,
                is_host: false,
                conversations: HashSet::new(),
                watches_list: false,
            },
        );
        self.next
    }

    pub fn mark_host(&mut self, client: u64) {
        if let Some(client) = self.clients.get_mut(&client) {
            client.is_host = true;
        }
    }

    /// Hangs up on everyone but newer hosts.
    pub fn close_clients(&self) {
        for client in self.clients.values().filter(|client| !client.is_host) {
            client.outbox.close();
        }
    }

    pub fn send(&self, client: u64, frames: Vec<u8>) {
        if let Some(client) = self.clients.get(&client) {
            client.outbox.push(frames);
        }
    }

    /// Tells a client that it has to subscribe again to be up to date.
    pub fn fell_behind(&self, client: u64, conversation: &str) {
        let failure = Failure::new(
            ErrorCode::Busy,
            "This conversation fell behind. Subscribe again to catch up.",
        );
        let mut body = failure.body("");
        body["conversation"] = Value::from(conversation);
        match protocol::encode(kind::ERROR, &body) {
            Ok(notice) => self.send(client, notice),
            Err(failure) => log_error!("{}", failure.message),
        }
    }

    pub fn leave(&mut self, client: u64) {
        self.clients.remove(&client);
    }

    pub fn subscribe(&mut self, client: u64, conversation: &str, on: bool) {
        if let Some(client) = self.clients.get_mut(&client) {
            if on {
                client.conversations.insert(conversation.to_owned());
            } else {
                client.conversations.remove(conversation);
            }
        }
    }

    pub fn watch_list(&mut self, client: u64, on: bool) {
        if let Some(client) = self.clients.get_mut(&client) {
            client.watches_list = on;
        }
    }

    pub fn publish(&mut self, conversation: &str, frames: &[u8]) {
        let mut behind = Vec::new();
        for (id, client) in &mut self.clients {
            if !client.conversations.contains(conversation) {
                continue;
            }
            if client.outbox.backlog() + frames.len() <= SUBSCRIBER_LIMIT {
                client.outbox.push(frames.to_vec());
                continue;
            }
            client.conversations.remove(conversation);
            behind.push(*id);
        }
        for client in behind {
            self.fell_behind(client, conversation);
        }
    }

    pub fn publish_list(&self, frames: &[u8]) {
        for client in self.clients.values().filter(|client| client.watches_list) {
            client.outbox.push(frames.to_vec());
        }
    }
}
