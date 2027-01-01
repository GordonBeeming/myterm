//! The events of a conversation and the shapes inside them.
//!
//! An event keeps the JSON it was read from, so a type or a field this build does not know is
//! stored and forwarded unchanged.

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Permissions {
    #[default]
    Ask,
    Plan,
    Skip,
    /// No sandbox and no prompts. Only where the server allows it.
    Full,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StateKind {
    Working,
    Waiting,
    Idle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WaitingFor {
    Permission,
    Question,
    Review,
    Message,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct State {
    pub kind: StateKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waiting_for: Option<WaitingFor>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub headline: Option<String>,
    /// What the agent has running beside the turn, or after it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub background: Vec<BackgroundTask>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum BackgroundKind {
    Command,
    Agent,
    #[serde(other)]
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BackgroundTask {
    pub id: String,
    pub kind: BackgroundKind,
    pub title: String,
    /// Milliseconds since 1970.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub started_at: Option<u64>,
}

/// Names the work that ended because its agent did, to follow what is said of the agent.
pub fn lost_work(tasks: &[BackgroundTask]) -> String {
    const NAMED: usize = 5;
    if tasks.is_empty() {
        return String::new();
    }
    let mut names: Vec<_> = tasks
        .iter()
        .take(NAMED)
        // A title is whatever the agent wrote, and is told back to it: it must stay a name
        // inside its quotes, on one line.
        .map(|task| (quotable(&task.title), task.kind))
        .map(|(title, kind)| match (title.trim(), kind) {
            ("", BackgroundKind::Command) => "a command".to_owned(),
            ("", BackgroundKind::Agent) => "a subagent".to_owned(),
            ("", BackgroundKind::Other) => "a background task".to_owned(),
            (title, _) => format!("\u{201c}{title}\u{201d}"),
        })
        .collect();
    if tasks.len() > NAMED {
        names.push(format!("{} more", tasks.len() - NAMED));
    }
    format!(
        " This background work stopped with it: {}.",
        names.join(", ")
    )
}

fn quotable(title: &str) -> String {
    title
        .chars()
        .map(|character| match character {
            '\u{201c}' | '\u{201d}' => '"',
            other if other.is_control() => ' ',
            other => other,
        })
        .collect()
}

impl State {
    pub fn idle() -> Self {
        Self {
            kind: StateKind::Idle,
            waiting_for: None,
            headline: None,
            background: Vec::new(),
        }
    }

    pub fn working(headline: Option<String>) -> Self {
        Self {
            kind: StateKind::Working,
            waiting_for: None,
            headline,
            background: Vec::new(),
        }
    }

    pub fn waiting(waiting_for: WaitingFor, headline: Option<String>) -> Self {
        Self {
            kind: StateKind::Waiting,
            waiting_for: Some(waiting_for),
            headline,
            background: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Summary {
    pub id: String,
    pub title: String,
    pub agent: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoning: Option<String>,
    pub permissions: Permissions,
    pub base_folder: String,
    /// The folder the conversation was made for. `folder` can move to a worktree; this stays.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub start_folder: String,
    pub folder: String,
    pub state: State,
    pub updated_at: String,
    pub archived: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Author {
    pub client_id: String,
    pub name: String,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Delivery {
    Queued,
    /// With the agent, which reads it at the next point its turn allows.
    Steering,
    Sending,
    Delivered,
    Undelivered,
    Uncertain,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TurnStatus {
    Completed,
    Interrupted,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ItemKind {
    Text,
    Thinking,
    Tool,
    Plan,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ItemStatus {
    Ok,
    Error,
    Denied,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PromptKind {
    Permission,
    Question,
}

/// How a prompt's detail is written, when it is not plain text to show as it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DetailFormat {
    Markdown,
    #[serde(other)]
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PromptOutcome {
    Answered,
    Cleared,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ArtifactKind {
    PullRequest,
    Issue,
    Link,
    Opened,
    File,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Choice {
    pub id: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// What picking it would look like.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_used: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    /// The folder the conversation works in now.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub folder: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repository: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoning: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permissions: Option<Permissions>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage_limit: Option<Value>,
}

/// An image that goes with a message, which its text refers to as `[name]`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Image {
    pub name: String,
    /// Absolute, on this server.
    pub path: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all_fields = "camelCase")]
pub enum EventBody {
    #[serde(rename = "conversation.created")]
    ConversationCreated { summary: Summary },
    #[serde(rename = "agent.session")]
    AgentSession { session_id: String },
    #[serde(rename = "message.user")]
    MessageUser {
        message: String,
        /// The send request that made it, so a client can find its own after a lost reply.
        #[serde(skip_serializing_if = "Option::is_none")]
        request: Option<String>,
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        images: Vec<Image>,
        author: Author,
        delivery: Delivery,
    },
    #[serde(rename = "message.delivery")]
    MessageDelivery { message: String, delivery: Delivery },
    #[serde(rename = "turn.started")]
    TurnStarted { turn: String },
    #[serde(rename = "turn.completed")]
    TurnCompleted {
        turn: String,
        status: TurnStatus,
        duration_ms: u64,
        tool_calls: u64,
    },
    #[serde(rename = "item.started")]
    ItemStarted {
        item: String,
        turn: String,
        kind: ItemKind,
        headline: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        tool: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        parent: Option<String>,
    },
    #[serde(rename = "item.completed")]
    ItemCompleted {
        item: String,
        status: ItemStatus,
        headline: String,
        duration_ms: u64,
        #[serde(skip_serializing_if = "Option::is_none")]
        text: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        truncated: Option<bool>,
    },
    #[serde(rename = "prompt.requested")]
    PromptRequested {
        prompt: String,
        turn: String,
        kind: PromptKind,
        title: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        detail_format: Option<DetailFormat>,
        #[serde(skip_serializing_if = "Option::is_none")]
        command: Option<String>,
        options: Vec<Choice>,
        #[serde(skip_serializing_if = "Option::is_none")]
        multi: Option<bool>,
        blocking: bool,
        /// The same for every question asked together, with where this one stands.
        #[serde(skip_serializing_if = "Option::is_none")]
        group: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        index: Option<u32>,
        #[serde(skip_serializing_if = "Option::is_none")]
        count: Option<u32>,
    },
    #[serde(rename = "prompt.resolved")]
    PromptResolved {
        prompt: String,
        outcome: PromptOutcome,
        #[serde(skip_serializing_if = "Option::is_none")]
        by: Option<Author>,
        #[serde(skip_serializing_if = "Option::is_none")]
        choices: Option<Vec<String>>,
        #[serde(skip_serializing_if = "Option::is_none")]
        label: Option<String>,
    },
    #[serde(rename = "artifact.added")]
    ArtifactAdded {
        artifact: String,
        kind: ArtifactKind,
        url: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        source_item: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        source_message: Option<String>,
        /// The absolute path, for a file.
        #[serde(skip_serializing_if = "Option::is_none")]
        path: Option<String>,
        /// The path's last component.
        #[serde(skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
    #[serde(rename = "open.requested")]
    OpenRequested {
        open: String,
        url: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        turn: Option<String>,
    },
    #[serde(rename = "status.changed")]
    StatusChanged { status: Status },
    #[serde(rename = "state.changed")]
    StateChanged { state: State },
    #[serde(rename = "settings.changed")]
    SettingsChanged {
        #[serde(skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        reasoning: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        permissions: Option<Permissions>,
        by: Author,
    },
    #[serde(rename = "error")]
    Error {
        message: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        code: Option<String>,
    },
    /// Live only: never stored.
    #[serde(rename = "item.delta")]
    ItemDelta {
        item: String,
        /// UTF-8 bytes of the answer before this piece.
        offset: u64,
        text: String,
    },
    /// Live only: never stored.
    #[serde(rename = "item.headline")]
    ItemHeadline { item: String, headline: String },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Event {
    raw: Value,
    body: Option<EventBody>,
}

impl Event {
    pub fn new(body: EventBody) -> serde_json::Result<Self> {
        Ok(Self {
            raw: serde_json::to_value(&body)?,
            body: Some(body),
        })
    }

    /// One that happens now, which is what goes into the log.
    pub fn now(body: EventBody) -> serde_json::Result<Self> {
        let mut event = Self::new(body)?;
        event.raw["at"] = super::util::now_ms().into();
        Ok(event)
    }

    pub fn from_value(raw: Value) -> Self {
        let body = EventBody::deserialize(&raw).ok();
        Self { raw, body }
    }

    /// `None` for a type, or a shape, this build does not know.
    pub fn body(&self) -> Option<&EventBody> {
        self.body.as_ref()
    }

    pub fn raw(&self) -> &Value {
        &self.raw
    }
}

impl Serialize for Event {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.raw.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for Event {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Value::deserialize(deserializer).map(Self::from_value)
    }
}

/// One line of the log.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Sequenced {
    pub seq: u64,
    pub event: Event,
}
