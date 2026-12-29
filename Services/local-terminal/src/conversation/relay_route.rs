//! The way from one relay client to the conversation host.
//!
//! A phone has a single stream to this server, which it shares between a terminal and its
//! conversations. The frontend keeps the terminal on its session owner connection and hands
//! conversation requests to a [`HostRoute`], which owns a second connection, to the host. Nothing
//! that goes wrong here reaches the terminal: a request that cannot be served gets an error reply.

use base64::Engine;
use myterm_server::conversation::protocol::{frame, kind, ErrorCode, Failure, MAX_PAYLOAD};
use serde::de::{IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

const HEADER: usize = 5;
const READ_SIZE: usize = 16 * 1024;
/// How long the host gets to accept the client this route speaks for.
/// Under test it is longer than any test waits, so a test only passes by not needing it.
pub const VOUCH_TIMEOUT: Duration = Duration::from_secs(if cfg!(test) { 60 } else { 5 });
/// Requests waiting for the host. More than this and the host is not keeping up.
const MAX_REQUEST_BYTES: usize = 256 * 1024;
/// The host is not read while this much is waiting for the client.
const REPLY_PAUSE: usize = 64 * 1024;
/// Error replies are made here, not by the host, so pausing the host cannot bound them.
const MAX_REPLY_BYTES: usize = 512 * 1024;
const MAX_UNANSWERED: usize = 256;
const MAX_ID: usize = 200;
const VOUCH_ID: &str = "vouch";

/// How to reach the host, shared by every relay client of a frontend.
#[derive(Clone)]
pub struct HostEndpoint {
    pub socket: PathBuf,
    /// Checks that whoever listens on the socket is this server's own program.
    pub authenticate: Rc<dyn Fn(&UnixStream) -> io::Result<()>>,
}

/// Whether a client frame of this kind is for the conversation host. Kind 64, which names the
/// client, is not among them: only the frontend may say who a client is.
pub fn is_request(kind: u8) -> bool {
    (kind::HELLO..=kind::CATALOGUE).contains(&kind)
}

pub struct HostRoute {
    /// Absent when this server has no descriptors to spare for it.
    endpoint: Option<HostEndpoint>,
    /// The id the relay vouched for, as the host expects it.
    client: String,
    leg: Option<Leg>,
    /// Whole frames on their way to the client.
    replies: VecDeque<Vec<u8>>,
    reply_bytes: usize,
    /// Whether the host ever accepted this client.
    accepted: bool,
    /// The client let its replies pile up. It gets the ones that are queued, then hears that it
    /// lost the host, and what it asks before that goes nowhere.
    fenced: bool,
}

struct Leg {
    stream: UnixStream,
    /// Set until the host has accepted the client.
    vouching: Option<Instant>,
    outgoing: VecDeque<u8>,
    /// Requests that wait for the host to accept the client.
    held: VecDeque<u8>,
    incoming: Vec<u8>,
    unanswered: VecDeque<String>,
    /// Which request each reply that is arriving in parts answers.
    joining: HashMap<String, String>,
}

#[derive(Deserialize)]
struct Identified {
    #[serde(default)]
    id: String,
}

#[derive(Deserialize)]
struct Part {
    key: String,
    index: usize,
    count: usize,
    chunk: String,
}

/// Finds the id in the first part of a reply, which stops in the middle of its JSON.
struct LeadingId<'a>(&'a mut Option<String>);

impl<'de> Visitor<'de> for LeadingId<'_> {
    type Value = ();

    fn expecting(&self, formatter: &mut fmt::Formatter) -> fmt::Result {
        formatter.write_str("a reply")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        while let Some(key) = map.next_key::<String>()? {
            if key == "id" {
                *self.0 = Some(map.next_value()?);
                return Ok(());
            }
            map.next_value::<IgnoredAny>()?;
        }
        Ok(())
    }
}

fn leading_id(part: &Part) -> Option<String> {
    let start = base64::engine::general_purpose::STANDARD
        .decode(&part.chunk)
        .ok()?;
    let mut id = None;
    // The JSON is cut off, so this ends in an error even when it found the id.
    let _ = serde_json::Deserializer::from_slice(&start).deserialize_map(LeadingId(&mut id));
    id
}

impl HostRoute {
    pub fn new(endpoint: Option<HostEndpoint>, client: &[u8; 16]) -> Self {
        Self {
            endpoint,
            client: client.iter().map(|byte| format!("{byte:02x}")).collect(),
            leg: None,
            replies: VecDeque::new(),
            reply_bytes: 0,
            accepted: false,
            fenced: false,
        }
    }

    /// Whether the client uses its connection for conversations. It still does once the host has
    /// gone, because it waits on the same connection for the next one.
    pub fn is_in_use(&self) -> bool {
        self.accepted || self.leg.is_some()
    }

    pub fn has_unsent_requests(&self) -> bool {
        self.leg
            .as_ref()
            .is_some_and(|leg| !leg.outgoing.is_empty() || !leg.held.is_empty())
    }

    pub fn has_reply(&self) -> bool {
        !self.replies.is_empty() || self.fenced
    }

    /// The next whole frame for the client.
    pub fn next_reply(&mut self) -> Option<Vec<u8>> {
        if let Some(reply) = self.replies.pop_front() {
            self.reply_bytes -= reply.len();
            return Some(reply);
        }
        std::mem::take(&mut self.fenced).then(|| error_frame("", &lost()))
    }

    pub fn poll_entry(&self) -> libc::pollfd {
        let mut entry = libc::pollfd {
            fd: -1,
            events: 0,
            revents: 0,
        };
        if let Some(leg) = &self.leg {
            if self.reply_bytes < REPLY_PAUSE {
                entry.events |= libc::POLLIN;
            }
            if !leg.outgoing.is_empty() {
                entry.events |= libc::POLLOUT;
            }
            if entry.events != 0 {
                entry.fd = leg.stream.as_raw_fd();
            }
        }
        entry
    }

    /// Passes one request on, opening the way to the host when there is none.
    pub fn submit(&mut self, kind: u8, payload: &[u8], now: Instant) {
        if self.fenced {
            return;
        }
        // Bytes that are not a request would make the host hang up on the others.
        let id = match serde_json::from_slice::<Identified>(payload) {
            Ok(request) if (1..=MAX_ID).contains(&request.id.len()) => request.id,
            _ => {
                let failure = Failure::invalid("The request has no usable id.");
                self.refuse("", &failure);
                return;
            }
        };
        if self.leg.is_none() {
            match self.connect(now) {
                Ok(leg) => self.leg = Some(leg),
                Err(error) => {
                    if !absent(&error) {
                        eprintln!("Could not reach the conversation host: {error}");
                    }
                    let failure = Failure::new(
                        ErrorCode::Unsupported,
                        "Conversations are not available on this server.",
                    );
                    self.refuse(&id, &failure);
                    return;
                }
            }
        }
        let Some(leg) = &mut self.leg else {
            return;
        };
        // Every request that is passed on is remembered, or its client would not hear that it
        // failed when the host stops.
        if leg.unanswered.len() == MAX_UNANSWERED
            || leg.outgoing.len() + leg.held.len() + HEADER + payload.len() > MAX_REQUEST_BYTES
        {
            let failure = Failure::new(
                ErrorCode::Busy,
                "The server is too busy. Try again in a moment.",
            );
            self.refuse(&id, &failure);
            return;
        }
        let queue = if leg.vouching.is_some() {
            &mut leg.held
        } else {
            &mut leg.outgoing
        };
        queue.extend(frame(kind, payload));
        leg.unanswered.push_back(id);
        self.advance(0, now);
    }

    /// Moves what can be moved without waiting, given what poll said about the host's socket.
    pub fn advance(&mut self, events: i16, now: Instant) {
        let Some(leg) = &mut self.leg else {
            return;
        };
        let mut received = Vec::new();
        let result = leg.advance(events, now, &mut received);
        self.accepted |= leg.vouching.is_none();
        // What the host said in full before it left still counts.
        for reply in received {
            self.queue(reply);
        }
        let Err(error) = result else {
            return;
        };
        eprintln!("Lost a client's connection to the conversation host: {error}");
        let unanswered = self.leg.take().map(|leg| leg.unanswered);
        for id in unanswered.unwrap_or_default() {
            self.refuse(&id, &lost());
        }
        // Said last and every time. A failed request does not tell the client that the next host
        // knows neither it nor what it was watching.
        self.refuse("", &lost());
    }

    fn connect(&self, now: Instant) -> io::Result<Leg> {
        let endpoint = self.endpoint.as_ref().ok_or(io::ErrorKind::NotFound)?;
        // Never waits: Darwin refuses a local connection at once when the backlog is full.
        let stream = UnixStream::connect(&endpoint.socket)?;
        (endpoint.authenticate)(&stream)?;
        stream.set_nonblocking(true)?;
        let vouch = json!({"id": VOUCH_ID, "clientId": self.client}).to_string();
        Ok(Leg {
            stream,
            vouching: Some(now + VOUCH_TIMEOUT),
            outgoing: frame(kind::VOUCH, vouch.as_bytes()).into(),
            held: VecDeque::new(),
            incoming: Vec::new(),
            unanswered: VecDeque::new(),
            joining: HashMap::new(),
        })
    }

    fn refuse(&mut self, id: &str, failure: &Failure) {
        self.queue(error_frame(id, failure));
    }

    fn queue(&mut self, reply: Vec<u8>) {
        if self.fenced {
            return;
        }
        if self.reply_bytes + reply.len() > MAX_REPLY_BYTES {
            eprintln!("A client does not read its conversation replies, so it lost the host");
            self.fenced = true;
            self.leg = None;
            return;
        }
        self.reply_bytes += reply.len();
        self.replies.push_back(reply);
    }
}

impl Leg {
    fn advance(
        &mut self,
        events: i16,
        now: Instant,
        received: &mut Vec<Vec<u8>>,
    ) -> io::Result<()> {
        if events & (libc::POLLIN | libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
            let mut bytes = [0; READ_SIZE];
            match self.stream.read(&mut bytes) {
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(count) => {
                    self.incoming.extend_from_slice(&bytes[..count]);
                    self.take_frames(received)?;
                }
                Err(error) if retryable(&error) => {}
                Err(error) => return Err(error),
            }
        }
        if self.vouching.is_some_and(|deadline| now >= deadline) {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "the host did not accept the client in time",
            ));
        }
        while !self.outgoing.is_empty() {
            match self.stream.write(self.outgoing.as_slices().0) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(count) => {
                    self.outgoing.drain(..count);
                }
                Err(error) if retryable(&error) => break,
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }

    fn take_frames(&mut self, received: &mut Vec<Vec<u8>>) -> io::Result<()> {
        let mut consumed = 0;
        while let Some(&[reply, a, b, c, d]) = self.incoming[consumed..].first_chunk::<HEADER>() {
            let length = u32::from_be_bytes([a, b, c, d]) as usize;
            // Any other kind would be read by the client as something its terminal said.
            if length > MAX_PAYLOAD || !(kind::HELLO_OK..=kind::LIST_UPDATE).contains(&reply) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "the host sent something that is not a conversation reply",
                ));
            }
            let end = consumed + HEADER + length;
            let Some(whole) = self.incoming.get(consumed..end) else {
                break;
            };
            if self.vouching.is_some() {
                self.accepted(reply, &whole[HEADER..])?;
                self.vouching = None;
                self.outgoing.append(&mut self.held);
            } else {
                let mut whole = whole.to_vec();
                self.settle(reply, &whole[HEADER..]);
                if reply == kind::HELLO_OK {
                    whole = stamped(whole);
                }
                received.push(whole);
            }
            consumed = end;
        }
        self.incoming.drain(..consumed);
        Ok(())
    }

    /// Forgets the request that a reply answers, once all of the reply is here.
    fn settle(&mut self, reply: u8, payload: &[u8]) {
        let answered = match reply {
            kind::HELLO_OK | kind::OK | kind::ERROR => {
                serde_json::from_slice::<Identified>(payload)
                    .ok()
                    .map(|answered| answered.id)
            }
            kind::PART => {
                let Ok(part) = serde_json::from_slice::<Part>(payload) else {
                    return;
                };
                if part.index == 0 {
                    // Pushed events come in parts too, and answer nothing.
                    if let Some(id) = leading_id(&part).filter(|id| self.unanswered.contains(id)) {
                        self.joining.insert(part.key.clone(), id);
                    }
                }
                (part.index + 1 == part.count)
                    .then(|| self.joining.remove(&part.key))
                    .flatten()
            }
            _ => None,
        };
        if let Some(answered) = answered {
            self.unanswered.retain(|id| *id != answered);
        }
    }

    fn accepted(&self, reply: u8, payload: &[u8]) -> io::Result<()> {
        let answered = serde_json::from_slice::<Identified>(payload).map_err(io::Error::other)?;
        if reply == kind::OK && answered.id == VOUCH_ID {
            return Ok(());
        }
        Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "the host did not accept the client",
        ))
    }
}

/// What this route carries beyond the first protocol. The host can outlive the frontend and be
/// newer than it, so its own list does not say what gets through: an older frontend closes the
/// stream, and its terminals, on a kind it does not know. Only the route itself can add this.
const ROUTE_FEATURES: [&str; 2] = ["catalogue", "promptGroups"];

/// The hello answer with the route's features on it, or as it came if it cannot take them: a
/// client then uses nothing new.
fn stamped(answer: Vec<u8>) -> Vec<u8> {
    let Ok(Value::Object(mut fields)) = serde_json::from_slice(&answer[HEADER..]) else {
        return answer;
    };
    fields.insert("routeFeatures".into(), json!(ROUTE_FEATURES));
    let payload = Value::Object(fields).to_string();
    if payload.len() > MAX_PAYLOAD {
        return answer;
    }
    frame(kind::HELLO_OK, payload.as_bytes())
}

fn lost() -> Failure {
    Failure::internal("The conversation service stopped. Connect to it again.")
}

fn error_frame(id: &str, failure: &Failure) -> Vec<u8> {
    frame(kind::ERROR, failure.body(id).to_string().as_bytes())
}

fn absent(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
    )
}

fn retryable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}
