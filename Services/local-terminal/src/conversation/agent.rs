//! What the host asks of an agent, and what an agent tells the host.
//!
//! An adapter names items and prompts with the agent's own keys. The host assigns sequence
//! numbers, ids and state.

use serde_json::Value;
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;

use super::events::{
    BackgroundTask, Choice, DetailFormat, Image, ItemKind, ItemStatus, Permissions, PromptKind,
    Status, TurnStatus,
};
use super::protocol::{Decision, Failure};

pub struct StartOptions {
    pub folder: PathBuf,
    /// The complete environment for the agent. It can hold secrets: never log it.
    pub environment: BTreeMap<String, String>,
    pub model: Option<String>,
    pub reasoning: Option<String>,
    pub permissions: Permissions,
    /// While this file exists, full access also accepts what a hook or a rule says to ask about.
    pub approve_all: Option<PathBuf>,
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
    /// The adapter knows this runs its input's `command` in a shell. A tool that only takes
    /// such a field is not that.
    pub shell: bool,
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
    pub detail_format: Option<DetailFormat>,
    pub command: Option<String>,
    pub options: Vec<Choice>,
    pub multi: bool,
    pub blocking: bool,
    /// Set on every question of one call that asked several.
    pub group: Option<PromptGroup>,
}

/// Where a question stands among those asked together.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptGroup {
    pub id: String,
    /// From 0.
    pub index: u32,
    pub count: u32,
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
    /// All that is running in the background now, whenever that changes.
    Background(Vec<BackgroundTask>),
    OpenUrl {
        url: String,
    },
    Error {
        message: String,
        code: Option<String>,
    },
    /// The model has read a message that was steered in.
    Steered {
        key: String,
    },
    /// A message that was steered in will not be read, or not provably.
    SteerLost {
        key: String,
    },
    Exited,
}

pub type AgentSink = Arc<dyn Fn(AgentEvent) + Send + Sync>;

/// What a person sends an agent.
#[derive(Debug, Clone, Copy)]
pub struct Input<'a> {
    pub text: &'a str,
    pub images: &'a [Image],
}

impl<'a> From<&'a str> for Input<'a> {
    fn from(text: &'a str) -> Self {
        Self { text, images: &[] }
    }
}

/// What became of handing over a message to steer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Steer {
    Taken,
    /// The agent may have it, but is too slow to say so to be handed more.
    Unanswered,
    /// The agent certainly did not take it.
    Refused,
}

/// One running agent session. Dropping it stops the agent.
pub trait Agent: Send {
    /// The process it runs as now, which leads a group of its own. It may change with a message.
    fn process(&self) -> Option<libc::pid_t> {
        None
    }
    fn send(&mut self, input: Input) -> Result<(), Failure>;
    /// Puts a message into the turn that is running. Unless it was refused, the agent goes on to
    /// report `Steered` or `SteerLost` for `key`; if the turn ends with neither said, the agent
    /// starts the next turn with it by itself.
    fn steer(&mut self, _key: &str, _input: Input) -> Result<Steer, Failure> {
        Ok(Steer::Refused)
    }
    fn answer(&mut self, prompt_key: &str, decision: &Decision) -> Result<(), Failure>;
    fn interrupt(&mut self) -> Result<(), Failure>;
    /// Ends what the agent left running in the background, which `Background` then reports.
    fn stop_background(&mut self) -> Result<(), Failure> {
        Err(Failure::invalid(
            "This agent cannot stop its background work.",
        ))
    }
    /// Gives up on one question nobody can be shown. An adapter that cannot say no to a
    /// question has only stopping the turn.
    fn decline_question(&mut self, _key: &str) -> Result<(), Failure> {
        self.interrupt()
    }
    fn set_model(&mut self, model: &str) -> Result<(), Failure>;
    fn set_reasoning(&mut self, reasoning: &str) -> Result<(), Failure>;
    fn set_permissions(&mut self, permissions: Permissions) -> Result<(), Failure>;
    /// What can be typed at this session. Cheap: an adapter keeps what it has been told.
    /// With `refresh` it asks the agent again, answering "loading" until it has heard.
    fn catalogue(&self, _refresh: bool) -> Catalogue {
        Catalogue::unavailable(NO_CATALOGUE)
    }
    /// Ends the session and confirms that nothing of it is left running. After an error the
    /// host keeps the agent, starts no other in its place, and calls this again. Dropping an
    /// agent still has to stop it as well as it can.
    fn stop(&mut self) -> Result<(), Failure> {
        Ok(())
    }
}

const NO_CATALOGUE: &str = "This agent cannot list its commands.";

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub enum CatalogueState {
    Ready,
    Loading,
    Unavailable,
}

/// Whether typing a trigger character offers a list.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Listing {
    List,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub enum EntryKind {
    Command,
    Skill,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub enum EntrySource {
    Builtin,
    Project,
    User,
    Plugin,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogueEntry {
    /// Without the trigger character.
    pub name: String,
    /// `/` or `$`.
    pub trigger: String,
    pub kind: EntryKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub argument_hint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<EntrySource>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plugin: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub aliases: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct Catalogue {
    pub state: CatalogueState,
    /// Why, for a person, when unavailable.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// By trigger character.
    pub triggers: BTreeMap<String, Listing>,
    /// By trigger character: what to say where one offers no list.
    pub notes: BTreeMap<String, String>,
    /// How many there were before any were left out. The host sets it.
    pub total: usize,
    pub entries: Vec<CatalogueEntry>,
}

impl Catalogue {
    pub fn ready(
        triggers: BTreeMap<String, Listing>,
        notes: BTreeMap<String, String>,
        entries: Vec<CatalogueEntry>,
    ) -> Self {
        Self {
            state: CatalogueState::Ready,
            message: None,
            triggers,
            notes,
            total: entries.len(),
            entries,
        }
    }

    pub fn loading() -> Self {
        Self {
            state: CatalogueState::Loading,
            ..Self::ready(BTreeMap::new(), BTreeMap::new(), Vec::new())
        }
    }

    pub fn unavailable(message: impl Into<String>) -> Self {
        Self {
            state: CatalogueState::Unavailable,
            message: Some(message.into()),
            ..Self::loading()
        }
    }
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
    /// What can be typed at a conversation that has no agent yet. It may run a process, which
    /// it must bound.
    fn probe_catalogue(
        &self,
        _environment: &BTreeMap<String, String>,
        _folder: &std::path::Path,
    ) -> Catalogue {
        Catalogue::unavailable(NO_CATALOGUE)
    }
}
