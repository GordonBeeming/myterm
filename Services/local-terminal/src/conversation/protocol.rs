//! Protocol version 1: framing, request bodies and the multi-part rule for large replies.

use base64::Engine;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{self, Read};

use super::events::{Image, Permissions};

pub const VERSION: u32 = 1;
/// What a host answers when it has done nothing with a request because its successor will. Released
/// hosts say exactly this, and a newer one that passed the request on then asks again.
pub const LEAVING: &str = "The server is restarting after an update. Try again shortly.";
pub const MAX_PAYLOAD: usize = 65_536;
/// A reply whose JSON is longer than this is sent as parts.
pub const PART_THRESHOLD: usize = 60_000;
/// Bytes of the original payload in each part; base64 and the wrapper stay inside a frame.
const PART_SLICE: usize = 45_000;
pub const MAX_JOINED: usize = 1024 * 1024;

pub mod kind {
    pub const HELLO: u8 = 24;
    pub const LIST: u8 = 25;
    pub const WATCH_LIST: u8 = 26;
    pub const CREATE: u8 = 27;
    pub const SUBSCRIBE: u8 = 28;
    pub const HISTORY: u8 = 29;
    pub const ITEM_DETAIL: u8 = 30;
    pub const SEND: u8 = 31;
    pub const ANSWER: u8 = 32;
    pub const INTERRUPT: u8 = 33;
    pub const SET_MODEL: u8 = 34;
    pub const SET_REASONING: u8 = 35;
    pub const ARCHIVE: u8 = 36;
    pub const OPTIONS: u8 = 37;
    pub const FOLDERS: u8 = 38;
    pub const UNSUBSCRIBE: u8 = 39;
    pub const SET_PERMISSIONS: u8 = 40;
    pub const CATALOGUE: u8 = 41;
    pub const STEER: u8 = 42;
    /// Takes conversations from the host of an earlier release now rather than once they are quiet.
    pub const MOVE: u8 = 43;
    /// Only a frontend sends this, as its first frame, to say which client it is forwarding.
    pub const VOUCH: u8 = 64;
    /// Only a newer host sends this, to be given a conversation that has nothing running.
    pub const RELEASE: u8 = 65;

    pub const HELLO_OK: u8 = 0xA0;
    pub const OK: u8 = 0xA1;
    pub const ERROR: u8 = 0xA2;
    pub const EVENT: u8 = 0xA3;
    pub const PART: u8 = 0xA4;
    pub const LIST_UPDATE: u8 = 0xA5;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ErrorCode {
    Unsupported,
    NotFound,
    Invalid,
    Disabled,
    AgentUnavailable,
    Resolved,
    TooLarge,
    Busy,
    Internal,
}

/// A refusal. `message` is plain words for a person.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    pub code: ErrorCode,
    pub message: String,
}

impl Failure {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::Invalid, message)
    }

    pub fn internal(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::Internal, message)
    }

    pub fn not_found(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::NotFound, message)
    }

    pub fn body(&self, id: &str) -> Value {
        json!({"id": id, "code": self.code, "message": self.message})
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct HelloClient {
    pub name: String,
    pub kind: String,
}

#[derive(Debug, Deserialize)]
pub struct Hello {
    pub protocol: u32,
    pub client: HelloClient,
}

#[derive(Debug, Deserialize)]
pub struct Watch {
    pub on: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Create {
    pub agent: String,
    pub base_folder: String,
    pub folder: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoning: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permissions: Option<Permissions>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct Target {
    pub conversation: String,
}

/// One conversation, or all of them.
#[derive(Debug, Deserialize)]
pub struct Move {
    pub conversation: Option<String>,
    #[serde(default)]
    pub all: bool,
}

#[derive(Debug, Deserialize)]
pub struct Release {
    pub conversation: String,
    /// The host that is to have it, by its number in the shared log.
    pub to: i64,
}

#[derive(Debug, Deserialize)]
pub struct Interrupt {
    pub conversation: String,
    /// Stops what runs in the background instead of the turn. Said outright, so that a stop meant
    /// for a turn that has just ended does not end that work.
    #[serde(default)]
    pub background: bool,
    /// Ends the agent and all it runs, because the person closed the conversation. Their next
    /// message starts it again. A server that does not know this only interrupts the turn.
    #[serde(default)]
    pub end: bool,
}

#[derive(Debug, Deserialize)]
pub struct Subscribe {
    pub conversation: String,
    pub after: u64,
    /// At most this many of the newest events, in place of everything after `after`. The reply then
    /// has a `context`, which a server that does not know this leaves out.
    #[serde(default)]
    pub latest: Option<u64>,
}

#[derive(Debug, Deserialize)]
pub struct History {
    pub conversation: String,
    pub before: u64,
    pub limit: u64,
}

#[derive(Debug, Deserialize)]
pub struct ItemDetail {
    pub conversation: String,
    pub item: String,
    #[serde(default)]
    pub raw: bool,
}

#[derive(Debug, Deserialize)]
pub struct Send {
    pub conversation: String,
    pub text: String,
    /// Into the turn that is running, with everything queued ahead of it.
    #[serde(default)]
    pub steer: bool,
    #[serde(default)]
    pub images: Vec<Image>,
}

/// Steers a queued message, and everything queued ahead of it.
#[derive(Debug, Deserialize)]
pub struct Steer {
    pub conversation: String,
    pub message: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Decision {
    pub choice: Option<String>,
    pub choices: Option<Vec<String>>,
    pub message: Option<String>,
    pub text: Option<String>,
    /// What the person added to a chosen option, by its id.
    pub notes: Option<BTreeMap<String, String>>,
}

#[derive(Debug, Deserialize)]
pub struct Answer {
    pub conversation: String,
    pub prompt: String,
    pub decision: Decision,
}

#[derive(Debug, Deserialize)]
pub struct SetModel {
    pub conversation: String,
    pub model: String,
}

#[derive(Debug, Deserialize)]
pub struct SetReasoning {
    pub conversation: String,
    pub reasoning: String,
}

#[derive(Debug, Deserialize)]
pub struct SetPermissions {
    pub conversation: String,
    pub permissions: Permissions,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Options {
    pub agent: Option<String>,
    pub base_folder: String,
    pub project: Option<String>,
    /// What the client's settings resolve to, for the setup script to start from.
    pub starting: Option<Value>,
    /// Asks the setup script for every profile it knows, whatever the folder.
    pub all_profiles: Option<bool>,
}

/// Either a conversation, or an agent and a folder for one not yet sent.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogueRequest {
    pub conversation: Option<String>,
    pub agent: Option<String>,
    pub base_folder: Option<String>,
    /// The folder picked under the base folder, which is where the conversation would work.
    pub project: Option<String>,
    pub profile: Option<String>,
    #[serde(default)]
    pub refresh: bool,
}

#[derive(Debug, Deserialize)]
pub struct Folders {
    pub path: String,
    pub filter: Option<String>,
}

/// Summaries, some with what else this host knows about where they are.
#[derive(Debug, Serialize)]
pub struct ListResult {
    pub conversations: Vec<Value>,
}

/// One frame: kind, big-endian length, payload.
pub fn frame(kind: u8, payload: &[u8]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(payload.len() + 5);
    bytes.push(kind);
    bytes.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    bytes.extend_from_slice(payload);
    bytes
}

/// The frames that carry `body`, as parts when it does not fit one.
pub fn encode(kind: u8, body: &Value) -> Result<Vec<u8>, Failure> {
    let payload = serde_json::to_vec(body)
        .map_err(|_| Failure::internal("The reply could not be encoded."))?;
    if payload.len() <= PART_THRESHOLD {
        return Ok(frame(kind, &payload));
    }
    if payload.len() > MAX_JOINED {
        return Err(Failure::new(
            ErrorCode::TooLarge,
            "The reply is too large to send.",
        ));
    }
    let key = super::util::uuid();
    let count = payload.len().div_ceil(PART_SLICE);
    let mut bytes = Vec::new();
    for (index, slice) in payload.chunks(PART_SLICE).enumerate() {
        let part = json!({
            "key": key,
            "index": index,
            "count": count,
            "kind": kind,
            "chunk": base64::engine::general_purpose::STANDARD.encode(slice),
        });
        let part = serde_json::to_vec(&part)
            .map_err(|_| Failure::internal("The reply could not be encoded."))?;
        bytes.extend_from_slice(&frame(self::kind::PART, &part));
    }
    Ok(bytes)
}

/// The next frame, or `None` when the peer closed between frames.
pub fn read_frame(reader: &mut impl Read) -> io::Result<Option<(u8, Vec<u8>)>> {
    let mut header = [0u8; 5];
    let mut received = 0;
    while received < header.len() {
        match reader.read(&mut header[received..]) {
            Ok(0) if received == 0 => return Ok(None),
            Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(count) => received += count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    let [kind, a, b, c, d] = header;
    let length = u32::from_be_bytes([a, b, c, d]) as usize;
    if length > MAX_PAYLOAD {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "The frame is longer than the protocol allows",
        ));
    }
    let mut payload = vec![0; length];
    reader.read_exact(&mut payload)?;
    Ok(Some((kind, payload)))
}
