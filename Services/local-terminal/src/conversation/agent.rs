//! What the host asks of an agent, and what an agent tells the host.
//!
//! An adapter names items and prompts with the agent's own keys. The host assigns sequence
//! numbers, ids and state.

use serde_json::Value;
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;

use super::events::{Choice, ItemKind, ItemStatus, Permissions, PromptKind, Status, TurnStatus};
use super::protocol::{Decision, Failure};

pub struct StartOptions {
    pub folder: PathBuf,
    /// The complete environment for the agent. It can hold secrets: never log it.
    pub environment: BTreeMap<String, String>,
    pub model: Option<String>,
    pub reasoning: Option<String>,
    pub permissions: Permissions,
    pub profile: Option<String>,
    /// The agent's own session to resume, if it has had one.
    pub session_id: Option<String>,
}

pub struct ItemStart {
    pub key: String,
    pub kind: ItemKind,
    pub headline: String,
    pub tool: Option<String>,
    pub parent: Option<String>,
    /// A tool's input, unprocessed.
    pub input: Option<Value>,
}

pub struct ItemEnd {
    pub key: String,
    pub status: ItemStatus,
    pub headline: String,
    /// Replaces the input given at the start, for agents that only know it at the end.
    pub input: Option<Value>,
    pub output: Option<Value>,
    /// The answer for a text item, or the thinking for a thinking item.
    pub text: Option<String>,
}

pub struct PromptAsk {
    pub key: String,
    pub kind: PromptKind,
    pub title: String,
    pub detail: Option<String>,
    pub command: Option<String>,
    pub options: Vec<Choice>,
    pub multi: bool,
    pub blocking: bool,
}

pub enum AgentEvent {
    Session {
        session_id: String,
    },
    TurnStarted,
    TurnCompleted {
        status: TurnStatus,
    },
    ItemStarted(ItemStart),
    /// The next piece of a text item's answer.
    ItemDelta {
        key: String,
        text: String,
    },
    ItemHeadline {
        key: String,
        headline: String,
    },
    ItemCompleted(ItemEnd),
    PromptRequested(PromptAsk),
    /// The agent no longer wants an answer.
    PromptCleared {
        key: String,
    },
    /// Only the figures the agent knows; the host fills in the folder's.
    Status(Status),
    /// The agent changed permission mode itself, such as by leaving plan mode.
    Permissions(Permissions),
    OpenUrl {
        url: String,
    },
    Error {
        message: String,
        code: Option<String>,
    },
    Exited,
}

pub type AgentSink = Arc<dyn Fn(AgentEvent) + Send + Sync>;

/// One running agent session. Dropping it stops the agent.
pub trait Agent: Send {
    fn send(&mut self, text: &str) -> Result<(), Failure>;
    fn answer(&mut self, prompt_key: &str, decision: &Decision) -> Result<(), Failure>;
    fn interrupt(&mut self) -> Result<(), Failure>;
    fn set_model(&mut self, model: &str) -> Result<(), Failure>;
    fn set_reasoning(&mut self, reasoning: &str) -> Result<(), Failure>;
    fn set_permissions(&mut self, permissions: Permissions) -> Result<(), Failure>;
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct AgentInfo {
    pub agent: String,
    pub available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub problem: Option<String>,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct Model {
    pub id: String,
    pub label: String,
}

/// One kind of agent: whether it can run here, what it offers, and how to start it.
pub trait AgentFactory: Send + Sync {
    /// The agent's name on the wire.
    fn name(&self) -> &'static str;
    /// Whether it can run here. Asked on every hello, so an adapter that probes must cache.
    fn info(&self) -> AgentInfo;
    fn models(&self) -> Vec<Model>;
    fn reasonings(&self) -> Vec<String>;
    /// Starts a session, or resumes `options.session_id`. Events may arrive before this returns.
    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure>;
}
