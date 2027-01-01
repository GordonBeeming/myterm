//! What Codex says, turned into what the host understands. No input or output of its own.

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

use super::skills;

use crate::conversation::agent::{
    AgentEvent, Catalogue, CatalogueState, ItemEnd, ItemStart, PromptAsk, PromptGroup,
};
use crate::conversation::events::{
    BackgroundKind, BackgroundTask, Choice, ItemKind, ItemStatus, PromptKind, Status, TurnStatus,
};
use crate::conversation::protocol::{Decision, Failure};
use crate::conversation::util::{now_ms, prefix};

const SKILLS: &str = "skills-";
const TERMINALS: &str = "terminals-";
const TERMINAL_ASKS: usize = 3;
pub const RETRY: Duration = Duration::from_secs(30);
const OPTION_LIMIT: usize = 64;
const OPTION_BYTES: usize = 32 * 1024;
const COMMAND_HEADLINE: usize = 80;

#[derive(Default)]
pub struct Output {
    pub events: Vec<AgentEvent>,
    /// Written back to Codex.
    pub replies: Vec<Value>,
    /// A skill list still to have its files read, away from this thread.
    pub skills: Option<(u64, Catalogue)>,
    /// To be written after `RETRY`.
    pub later: Option<Value>,
}

pub struct Answered {
    pub reply: Option<Value>,
    /// Words for the model that no reply can carry.
    pub message: Option<String>,
}

enum Waiting {
    /// A command or a file change.
    Approval {
        request: Value,
    },
    Grant {
        request: Value,
        permissions: Value,
    },
    Elicitation {
        request: Value,
    },
    /// One of the questions of a request that is answered once all of them are.
    Question {
        request: Value,
        question: String,
        blocking: bool,
    },
    /// A question the model did not stop for, answered with an ordinary message.
    Aside {
        title: String,
        /// The message it came in, when that asked several at once, and its place there.
        group: Option<(String, usize)>,
    },
}

/// The lines gathered for a message that asked several questions, by their place in it.
type Aside = Vec<Option<String>>;

struct Batch {
    remaining: usize,
    answers: serde_json::Map<String, Value>,
}

pub struct Translator {
    thread: Option<String>,
    turn: Option<String>,
    model: Option<String>,
    effort: Option<String>,
    /// Whether the person chose them, so that they are sent with the next turn.
    chosen_model: Option<String>,
    chosen_effort: Option<String>,
    context_used: Option<u64>,
    context_window: Option<u64>,
    usage_limit: Option<Value>,
    waiting: HashMap<String, Waiting>,
    batches: HashMap<String, Batch>,
    asides: HashMap<String, Aside>,
    /// The files of each change still open, to say what an approval is about.
    changes: HashMap<String, Vec<String>>,
    plans: u64,
    error_reported: bool,
    /// The reasoning levels each model offers, by id. A model that is not listed is not checked.
    efforts: HashMap<String, Vec<String>>,
    /// Progress notes still open, whose words are not part of the answer.
    notes: HashSet<String>,
    /// Messages steered into the turn that it has not taken up yet.
    steers: Vec<String>,
    /// Commands that have not finished, oldest first.
    commands: Vec<BackgroundTask>,
    /// Those of `commands` that have outlived the turn that started them.
    outlived: HashSet<String>,
    /// The commands each question about what is still running was asked for, and how many times.
    asked: HashMap<String, (HashSet<String>, usize)>,
    asks: u64,
    /// The other threads that are working. Only those in `helpers` are this conversation's.
    threads: Vec<BackgroundTask>,
    helpers: HashMap<String, String>,
    /// The turn each other thread is in.
    turns: HashMap<String, String>,
    background: Vec<BackgroundTask>,
    /// Where the conversation works, once its skills have been asked for.
    folder: PathBuf,
    catalogue: Catalogue,
    /// Which `skills/list` is the latest, so that an older answer is dropped.
    listing: u64,
}

impl Translator {
    pub fn new(
        model: Option<String>,
        effort: Option<String>,
        efforts: HashMap<String, Vec<String>>,
    ) -> Self {
        Self {
            thread: None,
            turn: None,
            model: model.clone(),
            effort: effort.clone(),
            chosen_model: model,
            chosen_effort: effort,
            context_used: None,
            context_window: None,
            usage_limit: None,
            waiting: HashMap::new(),
            batches: HashMap::new(),
            asides: HashMap::new(),
            changes: HashMap::new(),
            plans: 0,
            error_reported: false,
            efforts,
            notes: HashSet::new(),
            steers: Vec::new(),
            commands: Vec::new(),
            outlived: HashSet::new(),
            asked: HashMap::new(),
            asks: 0,
            threads: Vec::new(),
            helpers: HashMap::new(),
            turns: HashMap::new(),
            background: Vec::new(),
            folder: PathBuf::new(),
            catalogue: Catalogue::loading(),
            listing: 0,
        }
    }

    pub fn opened(&mut self, thread: &str, answer: &Value) -> AgentEvent {
        self.thread = Some(thread.to_owned());
        if self.chosen_model.is_none() {
            self.model = text(&answer["model"]);
        }
        if self.chosen_effort.is_none() {
            self.effort = text(&answer["reasoningEffort"]);
        }
        self.status()
    }

    /// The turn a message can be steered into, which from here on is expected to take it up.
    pub fn steering(&mut self, key: &str) -> Option<String> {
        let turn = self.turn.clone()?;
        self.steers.push(key.to_owned());
        Some(turn)
    }

    pub fn not_steered(&mut self, key: &str) {
        self.steers.retain(|steer| steer != key);
    }

    /// The request for this folder's skills. Its answer is told apart by its id.
    pub fn list_skills(&mut self, folder: &Path) -> Value {
        folder.clone_into(&mut self.folder);
        self.skills_request()
    }

    fn skills_request(&mut self) -> Value {
        self.listing += 1;
        json!({
            "id": format!("{SKILLS}{}", self.listing),
            "method": "skills/list",
            "params": skills::params(&self.folder),
        })
    }

    /// The catalogue of a listing whose files have been read.
    pub fn listed(&mut self, listing: u64, catalogue: Catalogue) {
        if listing == self.listing {
            self.catalogue = catalogue;
        }
    }

    /// What is known, and the request to write. A refresh is "loading" until Codex answers; a
    /// failed listing is asked for again while its failure is reported.
    pub fn catalogue(&mut self, refresh: bool) -> (Catalogue, Option<Value>) {
        if refresh {
            self.catalogue = Catalogue::loading();
            let ask = self.skills_request();
            return (self.catalogue.clone(), Some(ask));
        }
        let failed = self.catalogue.state == CatalogueState::Unavailable;
        let again = failed.then(|| self.skills_request());
        (self.catalogue.clone(), again)
    }

    pub fn settings(&self) -> (Option<String>, Option<String>) {
        (self.chosen_model.clone(), self.chosen_effort.clone())
    }

    pub fn turn(&self) -> Option<String> {
        self.turn.clone()
    }

    pub fn set_model(&mut self, model: &str) -> Result<(), Failure> {
        self.offers(Some(model), self.chosen_effort.as_deref())?;
        self.model = Some(model.to_owned());
        self.chosen_model = self.model.clone();
        Ok(())
    }

    pub fn set_effort(&mut self, effort: &str) -> Result<(), Failure> {
        self.offers(self.model.as_deref(), Some(effort))?;
        self.effort = Some(effort.to_owned());
        self.chosen_effort = self.effort.clone();
        Ok(())
    }

    /// Whether what the conversation was opened with can be sent.
    pub fn check_settings(&self) -> Result<(), Failure> {
        self.offers(self.model.as_deref(), self.chosen_effort.as_deref())
    }

    fn offers(&self, model: Option<&str>, effort: Option<&str>) -> Result<(), Failure> {
        let (Some(model), Some(effort)) = (model, effort) else {
            return Ok(());
        };
        match self.efforts.get(model) {
            Some(offered) if !offered.iter().any(|known| known == effort) => {
                Err(Failure::invalid(format!(
                    "{model} does not offer {effort} reasoning. It offers {}.",
                    offered.join(", ")
                )))
            }
            _ => Ok(()),
        }
    }

    fn status(&self) -> AgentEvent {
        AgentEvent::Status(Status {
            context_used: self.context_used,
            context_window: self.context_window,
            model: self.model.clone(),
            reasoning: self.effort.clone(),
            usage_limit: self.usage_limit.clone(),
            ..Status::default()
        })
    }

    pub fn message(&mut self, message: &Value) -> Output {
        let mut output = Output::default();
        let params = &message["params"];
        match (message["method"].as_str(), message.get("id")) {
            (Some(method), Some(id)) => self.request(method, id.clone(), params, &mut output),
            (Some(method), None) => self.notification(method, params, &mut output),
            (None, Some(Value::String(id))) if id.starts_with(SKILLS) => {
                if *id == format!("{SKILLS}{}", self.listing) {
                    let catalogue = skills::catalogue(&message["result"]);
                    // Not ready until the hints are in, or the host would keep it without them.
                    if catalogue.entries.is_empty() {
                        self.catalogue = catalogue;
                    } else {
                        output.skills = Some((self.listing, catalogue));
                    }
                }
            }
            (None, Some(Value::String(id))) if id.starts_with(TERMINALS) => {
                self.terminals(id, message, &mut output);
            }
            (None, _) => self.response(&message["result"], &mut output),
        }
        output
    }

    fn response(&mut self, result: &Value, output: &mut Output) {
        // Only a started turn has this shape. The session is reported now rather than when the
        // thread opens, because Codex cannot resume a thread that never had a turn.
        if let (Some(turn), Some(thread)) = (text(&result["turn"]["id"]), self.thread.clone()) {
            self.turn = Some(turn);
            output
                .events
                .push(AgentEvent::Session { session_id: thread });
        }
    }

    fn notification(&mut self, method: &str, params: &Value, output: &mut Output) {
        // Subagents have threads of their own, whose turns are not this conversation's.
        if let (Some(ours), Some(theirs)) = (&self.thread, params["threadId"].as_str()) {
            if ours != theirs {
                let theirs = theirs.to_owned();
                self.other_thread(&theirs, method, params, &mut output.events);
                return;
            }
        }
        if method == "skills/changed" {
            output.replies.push(self.skills_request());
            return;
        }
        let events = &mut output.events;
        match method {
            "turn/started" => {
                self.turn = text(&params["turn"]["id"]);
                self.error_reported = false;
                events.push(AgentEvent::TurnStarted);
            }
            "turn/completed" => {
                let ask = self.outlive(events);
                self.completed(&params["turn"], events);
                output.replies.extend(ask);
            }
            "item/started" if params["item"]["type"] == "userMessage" => {
                let client = params["item"]["clientId"].as_str();
                if let Some(index) = self.steers.iter().position(|key| Some(&**key) == client) {
                    let key = self.steers.remove(index);
                    events.push(AgentEvent::Steered { key });
                }
            }
            "item/started" => self.item_started(&params["item"], events),
            "item/completed" => self.item_completed(&params["item"], events),
            "item/agentMessage/delta" => {
                if let (Some(key), Some(piece)) = (text(&params["itemId"]), text(&params["delta"]))
                {
                    if !self.notes.contains(&key) {
                        events.push(AgentEvent::ItemDelta { key, text: piece });
                    }
                }
            }
            "turn/plan/updated" => self.plan(params, events),
            "thread/tokenUsage/updated" => {
                let usage = &params["tokenUsage"];
                // The last request's total is what now fills the context.
                self.context_used = usage["last"]["totalTokens"].as_u64();
                self.context_window = usage["modelContextWindow"].as_u64();
                events.push(self.status());
            }
            "account/rateLimits/updated" => {
                let limit = &params["rateLimits"]["primary"];
                if limit.is_object() {
                    self.usage_limit = Some(limit.clone());
                    events.push(self.status());
                }
            }
            "model/rerouted" => {
                if let Some(model) = text(&params["toModel"]) {
                    self.model = Some(model);
                    events.push(self.status());
                }
            }
            "serverRequest/resolved" => {
                let request = &params["requestId"];
                let keys: Vec<_> = self
                    .waiting
                    .iter()
                    .filter(|(_, waiting)| waiting.request() == Some(request))
                    .map(|(key, _)| key.clone())
                    .collect();
                self.clear(keys, events);
                self.batches.remove(&request.to_string());
            }
            "error" => {
                if params["willRetry"].as_bool() != Some(true) {
                    self.error(&params["error"], events);
                }
            }
            // Made by our own connection for a request nobody was waiting on.
            "warning/refused" => {
                if let Some(message) = text(&params["message"]) {
                    events.push(AgentEvent::Error {
                        message,
                        code: None,
                    });
                }
            }
            _ => {}
        }
    }

    /// A command still going when its turn ends counts as running until Codex says otherwise, so
    /// that nothing takes the agent for idle in between.
    fn outlive(&mut self, events: &mut Vec<AgentEvent>) -> Option<Value> {
        if self.commands.is_empty() {
            return None;
        }
        self.outlived = self.commands.iter().map(|task| task.id.clone()).collect();
        self.tell_background(events);
        Some(self.ask_terminals(self.outlived.clone(), 1))
    }

    /// The requests that end what runs in the background, and then ask what is left: a command
    /// that is stopped may end without a word.
    pub fn stop_background(&mut self) -> Vec<Value> {
        let mut requests = Vec::new();
        let mut ask = |method: &str, params: Value| {
            requests.push(json!({"method": method, "params": params}));
        };
        for task in &self.background {
            if let Some(turn) = self.turns.get(&task.id) {
                ask(
                    "turn/interrupt",
                    json!({"threadId": task.id, "turnId": turn}),
                );
            }
            if self.helpers.contains_key(&task.id) {
                ask(
                    "thread/backgroundTerminals/clean",
                    json!({"threadId": task.id}),
                );
            }
        }
        if !self.outlived.is_empty() {
            ask(
                "thread/backgroundTerminals/clean",
                json!({"threadId": self.thread}),
            );
            requests.push(self.ask_terminals(self.outlived.clone(), 1));
        }
        requests
    }

    fn ask_terminals(&mut self, commands: HashSet<String>, tries: usize) -> Value {
        self.asks += 1;
        let id = format!("{TERMINALS}{}", self.asks);
        self.asked.insert(id.clone(), (commands, tries));
        json!({
            "id": id,
            "method": "thread/backgroundTerminals/list",
            "params": {"threadId": self.thread},
        })
    }

    /// Anything asked about and not listed has gone, as after a stop. A Codex that cannot list
    /// them has none. One that only failed to is asked again, and until it answers they stay.
    fn terminals(&mut self, id: &str, answer: &Value, output: &mut Output) {
        let Some((asked, tries)) = self.asked.remove(id) else {
            return;
        };
        let error = &answer["error"];
        // The method is not there, or not in this shape.
        let is_unsupported = matches!(error["code"].as_i64(), Some(-32602..=-32600));
        if error.is_object() && !is_unsupported {
            // Nothing need ever be said of a command that was stopped, so this has to go on until
            // there is an answer or no command left to ask about.
            if asked.is_disjoint(&self.outlived) {
                return;
            }
            let ask = self.ask_terminals(asked, tries + 1);
            if tries < TERMINAL_ASKS {
                output.replies.push(ask);
            } else {
                output.later = Some(ask);
            }
            return;
        }
        let listed: HashSet<_> = answer["result"]["data"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|terminal| terminal["itemId"].as_str())
            .collect();
        let gone = |id: &String| asked.contains(id) && !listed.contains(id.as_str());
        self.commands.retain(|command| !gone(&command.id));
        self.outlived.retain(|id| !gone(id));
        self.tell_background(&mut output.events);
        // A command that is stopped later may end without a word too. A newer question covers
        // everything this one did.
        let is_newest = id == format!("{TERMINALS}{}", self.asks);
        if is_newest && !self.outlived.is_empty() {
            output.later = Some(self.ask_terminals(self.outlived.clone(), 1));
        }
    }

    /// Learns which threads are this conversation's helpers, and what to call them.
    fn helper(&mut self, item: &Value, events: &mut Vec<AgentEvent>) {
        match item["type"].as_str() {
            Some("subAgentActivity") => {
                if let Some(thread) = text(&item["agentThreadId"]) {
                    let path = item["agentPath"].as_str().unwrap_or_default();
                    self.helpers.insert(thread, file_name(path).to_owned());
                }
            }
            Some("collabAgentToolCall") => {
                let prompt = item["prompt"].as_str().unwrap_or_default();
                let title = prompt.lines().next().unwrap_or_default();
                for thread in item["receiverThreadIds"].as_array().into_iter().flatten() {
                    if let Some(thread) = text(thread) {
                        self.helpers.entry(thread).or_insert_with(|| title.into());
                    }
                }
            }
            _ => return,
        }
        self.tell_background(events);
    }

    fn other_thread(
        &mut self,
        thread: &str,
        method: &str,
        params: &Value,
        events: &mut Vec<AgentEvent>,
    ) {
        let works = match method {
            "turn/started" => true,
            "turn/completed" | "thread/closed" => false,
            "thread/status/changed" => params["status"]["type"] == "active",
            _ => return,
        };
        if let (true, Some(turn)) = (works, text(&params["turn"]["id"])) {
            self.turns.insert(thread.to_owned(), turn);
        } else if !works {
            self.turns.remove(thread);
        }
        let known = self.threads.iter().any(|task| task.id == thread);
        if works && !known {
            self.threads
                .push(task(thread, BackgroundKind::Agent, String::new()));
        } else if !works {
            self.threads.retain(|task| task.id != thread);
        }
        self.tell_background(events);
    }

    fn tell_background(&mut self, events: &mut Vec<AgentEvent>) {
        let helpers = self.threads.iter().filter_map(|task| {
            let title = self.helpers.get(&task.id)?.clone();
            Some(BackgroundTask {
                title,
                ..task.clone()
            })
        });
        let commands = self.commands.iter();
        let commands = commands.filter(|command| self.outlived.contains(&command.id));
        let background: Vec<_> = commands.cloned().chain(helpers).collect();
        if background != self.background {
            self.background.clone_from(&background);
            events.push(AgentEvent::Background(background));
        }
    }

    fn error(&mut self, error: &Value, events: &mut Vec<AgentEvent>) {
        let code = text(&error["codexErrorInfo"]);
        let message = if code.as_deref() == Some("unauthorized") {
            "Codex is not signed in on the server. Run `codex login` in a terminal there.".into()
        } else {
            text(&error["message"]).unwrap_or_else(|| "Codex reported an error.".into())
        };
        self.error_reported = true;
        events.push(AgentEvent::Error { message, code });
    }

    fn completed(&mut self, turn: &Value, events: &mut Vec<AgentEvent>) {
        let status = match turn["status"].as_str() {
            Some("interrupted") => TurnStatus::Interrupted,
            Some("failed") => TurnStatus::Failed,
            _ => TurnStatus::Completed,
        };
        if status == TurnStatus::Failed && !self.error_reported {
            self.error(&turn["error"], events);
        }
        // A question the model did not stop for can still be answered after its turn.
        let keys = self
            .waiting
            .iter()
            .filter(|(_, waiting)| waiting.ends_with_turn())
            .map(|(key, _)| key.clone())
            .collect();
        self.clear(keys, events);
        self.notes.clear();
        let open: HashSet<_> = self
            .waiting
            .values()
            .filter_map(|waiting| waiting.request().map(Value::to_string))
            .collect();
        self.batches.retain(|request, _| open.contains(request));
        self.changes.clear();
        self.turn = None;
        let lost = self.steers.drain(..);
        events.extend(lost.map(|key| AgentEvent::SteerLost { key }));
        events.push(AgentEvent::TurnCompleted { status });
    }

    /// Sends no answer to the questions that would otherwise go on waiting after a stop.
    pub fn decline_unblocking(&mut self) -> Output {
        let mut output = Output::default();
        let keys: Vec<_> = self
            .waiting
            .iter()
            .filter(|(_, waiting)| {
                matches!(
                    waiting,
                    Waiting::Question {
                        blocking: false,
                        ..
                    }
                )
            })
            .map(|(key, _)| key.clone())
            .collect();
        let requests: Vec<_> = keys
            .iter()
            .filter_map(|key| self.waiting.get(key).and_then(Waiting::request).cloned())
            .collect();
        for request in requests {
            self.decline_request(&request, &mut output);
        }
        output
    }

    /// Gives up on the request this question came in, and only that one.
    pub fn decline(&mut self, key: &str) -> Output {
        let mut output = Output::default();
        match self.waiting.get(key) {
            Some(Waiting::Aside {
                group: Some((id, _)),
                ..
            }) => {
                let id = id.clone();
                self.asides.remove(&id);
                let keys = self
                    .waiting
                    .iter()
                    .filter(|(_, waiting)| {
                        matches!(waiting, Waiting::Aside { group: Some((of, _)), .. } if *of == id)
                    })
                    .map(|(key, _)| key.clone())
                    .collect();
                self.clear(keys, &mut output.events);
            }
            waiting => {
                if let Some(request) = waiting.and_then(Waiting::request).cloned() {
                    self.decline_request(&request, &mut output);
                }
            }
        }
        output
    }

    /// Answers with whatever of the request was answered already. Nothing to do the second time.
    fn decline_request(&mut self, request: &Value, output: &mut Output) {
        let Some(batch) = self.batches.remove(&request.to_string()) else {
            return;
        };
        output
            .replies
            .push(json!({"id": request, "result": {"answers": batch.answers}}));
        let keys = self
            .waiting
            .iter()
            .filter(|(_, waiting)| waiting.request() == Some(request))
            .map(|(key, _)| key.clone())
            .collect();
        self.clear(keys, &mut output.events);
    }

    fn clear(&mut self, keys: Vec<String>, events: &mut Vec<AgentEvent>) {
        for key in keys {
            self.waiting.remove(&key);
            events.push(AgentEvent::PromptCleared { key });
        }
    }

    fn plan(&mut self, params: &Value, events: &mut Vec<AgentEvent>) {
        let Some(steps) = params["plan"].as_array() else {
            return;
        };
        let lines: Vec<_> = steps
            .iter()
            .filter_map(|step| {
                let mark = match step["status"].as_str() {
                    Some("completed") => "[x]",
                    Some("inProgress") => "[~]",
                    _ => "[ ]",
                };
                Some(format!("{mark} {}", step["step"].as_str()?))
            })
            .collect();
        self.plans += 1;
        let key = format!("plan-update-{}", self.plans);
        let headline = "Updated the plan".to_owned();
        events.push(AgentEvent::ItemStarted(ItemStart {
            key: key.clone(),
            kind: ItemKind::Plan,
            headline: headline.clone(),
            tool: None,
            parent: None,
            shell: false,
            input: None,
        }));
        events.push(AgentEvent::ItemCompleted(ItemEnd {
            key,
            status: ItemStatus::Ok,
            headline,
            input: None,
            output: Some(json!(lines.join("\n"))),
            text: None,
        }));
    }

    fn item_started(&mut self, item: &Value, events: &mut Vec<AgentEvent>) {
        let Some(key) = text(&item["id"]) else {
            return;
        };
        self.helper(item, events);
        if item["type"] == "commandExecution" {
            let command = unwrap_shell(item["command"].as_str().unwrap_or_default());
            let title = command.lines().next().unwrap_or_default().to_owned();
            self.commands
                .push(task(&key, BackgroundKind::Command, title));
        }
        let Some(described) = describe(item, false) else {
            return;
        };
        if is_note(item) {
            self.notes.insert(key.clone());
        }
        if item["type"] == "fileChange" {
            self.changes.insert(key.clone(), paths(item));
        }
        events.push(AgentEvent::ItemStarted(ItemStart {
            key,
            kind: described.kind,
            headline: described.headline,
            tool: described.tool,
            parent: None,
            shell: item["type"] == "commandExecution",
            input: described.input,
        }));
    }

    fn item_completed(&mut self, item: &Value, events: &mut Vec<AgentEvent>) {
        let Some(key) = text(&item["id"]) else {
            return;
        };
        self.helper(item, events);
        self.commands.retain(|command| command.id != key);
        let outlived = self.outlived.remove(&key);
        let Some(described) = describe(item, true) else {
            return;
        };
        self.changes.remove(&key);
        self.notes.remove(&key);
        events.push(AgentEvent::ItemCompleted(ItemEnd {
            key: key.clone(),
            status: described.status,
            headline: described.headline,
            input: described.input,
            output: described.output,
            text: described.text,
        }));
        self.asides(&key, item, events);
        // After how it ended, which the host would otherwise take as never coming.
        if outlived {
            self.tell_background(events);
        }
    }

    /// The questions a message asks without stopping for the answers. Several make one card.
    fn asides(&mut self, item_id: &str, item: &Value, events: &mut Vec<AgentEvent>) {
        let asked: Vec<_> = item["questions"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|question| Some((text(&question["title"])?, question)))
            .collect();
        if !asked
            .iter()
            .all(|(title, question)| shows_aside(title, question))
        {
            events.push(AgentEvent::Error {
                message: "Codex asked a question that cannot be shown here.".into(),
                code: None,
            });
            return;
        }
        let count = u32::try_from(asked.len()).unwrap_or(u32::MAX);
        if count > 1 {
            self.asides
                .insert(item_id.to_owned(), vec![None; asked.len()]);
        }
        for (index, (title, question)) in (0..).zip(asked) {
            let prompt = format!("{item_id}:{index}");
            let options = question["options"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|option| option.as_str())
                .map(|label| choice(label, label, None))
                .collect();
            let group = (count > 1).then(|| PromptGroup {
                id: item_id.to_owned(),
                index,
                count,
            });
            self.waiting.insert(
                prompt.clone(),
                Waiting::Aside {
                    title: title.clone(),
                    group: group
                        .as_ref()
                        .map(|group| (item_id.to_owned(), group.index as usize)),
                },
            );
            events.push(AgentEvent::PromptRequested(PromptAsk {
                key: prompt,
                kind: PromptKind::Question,
                title,
                detail: None,
                detail_format: None,
                command: None,
                options,
                multi: false,
                blocking: false,
                group,
            }));
        }
    }

    fn request(&mut self, method: &str, request: Value, params: &Value, output: &mut Output) {
        let key = format!("request-{request}");
        let reason = text(&params["reason"]);
        match method {
            "item/commandExecution/requestApproval" => {
                let command = params["command"].as_str().map(unwrap_shell);
                let network = params["networkApprovalContext"]["host"]
                    .as_str()
                    .map(|host| format!("Network access to {host}"));
                self.waiting
                    .insert(key.clone(), Waiting::Approval { request });
                output.events.push(permission(
                    key,
                    "Run a command?",
                    reason.or(network),
                    command,
                ));
            }
            "item/fileChange/requestApproval" => {
                let files = params["itemId"]
                    .as_str()
                    .and_then(|item| self.changes.get(item))
                    .map(|paths| paths.join("\n"));
                let root = params["grantRoot"]
                    .as_str()
                    .map(|root| format!("Write access to {root}"));
                let detail = join([reason, root, files]);
                self.waiting
                    .insert(key.clone(), Waiting::Approval { request });
                output
                    .events
                    .push(permission(key, "Change files?", detail, None));
            }
            "item/permissions/requestApproval" => {
                let permissions = params["permissions"].clone();
                let detail = join([reason, Some(permissions.to_string())]);
                self.waiting.insert(
                    key.clone(),
                    Waiting::Grant {
                        request,
                        permissions,
                    },
                );
                output
                    .events
                    .push(permission(key, "Give Codex more access?", detail, None));
            }
            "item/tool/requestUserInput" => self.questions(request, params, output),
            "mcpServer/elicitation/request" => {
                let asks_for_fields = params["requestedSchema"]["properties"]
                    .as_object()
                    .is_some_and(|fields| !fields.is_empty());
                let message = text(&params["message"]);
                let server = text(&params["serverName"]).unwrap_or_else(|| "A tool server".into());
                if asks_for_fields || params["mode"] == "url" {
                    output
                        .replies
                        .push(json!({"id": request, "result": {"action": "decline"}}));
                    output.events.push(AgentEvent::Error {
                        message: format!(
                            "{server} asked for something that can only be given in a terminal."
                        ),
                        code: None,
                    });
                } else {
                    self.waiting
                        .insert(key.clone(), Waiting::Elicitation { request });
                    output.events.push(permission(
                        key,
                        &format!("Let {server} continue?"),
                        message,
                        None,
                    ));
                }
            }
            _ => output.replies.push(json!({
                "id": request,
                "error": {"code": -32601, "message": "MyTerm does not support this request."},
            })),
        }
    }

    fn questions(&mut self, request: Value, params: &Value, output: &mut Output) {
        let questions: Vec<_> = params["questions"]
            .as_array()
            .into_iter()
            .flatten()
            .collect();
        // An answer is kept in the conversation's log, which is no place for a secret.
        let secret = questions.iter().any(|q| q["isSecret"] == true);
        // One that cannot be shown would leave the request waiting for ever, so all must be.
        let mut ids = HashSet::new();
        let shown = !questions.is_empty()
            && questions.iter().all(|question| {
                let filled = |name: &str| question[name].as_str().filter(|text| !text.is_empty());
                filled("question").is_some() && filled("id").is_some_and(|id| ids.insert(id))
            });
        // The host shows a group whole or not at all, so one question it would refuse refuses
        // them all.
        let fits = questions.iter().all(|question| shows(question));
        if secret || !shown || !fits {
            output
                .replies
                .push(json!({"id": request, "result": {"answers": {}}}));
            let message = if secret {
                "Codex asked for a secret, which can only be given in a terminal."
            } else {
                "Codex asked a question that cannot be shown here. It was sent no answer."
            };
            output.events.push(AgentEvent::Error {
                message: message.into(),
                code: None,
            });
            return;
        }
        let blocking = params["isBlocking"].as_bool() != Some(false);
        let mut remaining = 0;
        let count = u32::try_from(questions.len()).unwrap_or(u32::MAX);
        // The call's own id: request ids start again with every app server.
        let group = text(&params["itemId"]).unwrap_or_else(|| format!("request-{request}"));
        for (index, question) in (0..).zip(questions) {
            let (Some(id), Some(title)) = (text(&question["id"]), text(&question["question"]))
            else {
                continue;
            };
            let key = format!("request-{request}:{id}");
            let options = question["options"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|option| {
                    let label = option["label"].as_str()?;
                    Some(choice(label, label, text(&option["description"])))
                })
                .collect();
            remaining += 1;
            self.waiting.insert(
                key.clone(),
                Waiting::Question {
                    request: request.clone(),
                    question: id,
                    blocking,
                },
            );
            output.events.push(AgentEvent::PromptRequested(PromptAsk {
                key,
                kind: PromptKind::Question,
                title,
                detail: text(&question["header"]),
                detail_format: None,
                command: None,
                options,
                multi: false,
                blocking,
                group: (count > 1).then(|| PromptGroup {
                    id: group.clone(),
                    index,
                    count,
                }),
            }));
        }
        self.batches.insert(
            request.to_string(),
            Batch {
                remaining,
                answers: serde_json::Map::new(),
            },
        );
    }

    /// What to hand Codex for an answer. Nothing changes until `settle`.
    pub fn answer(&self, key: &str, decision: &Decision) -> Result<Answered, Failure> {
        let waiting = self
            .waiting
            .get(key)
            .ok_or_else(|| Failure::invalid("Codex is no longer waiting for that answer."))?;
        let choice = decision.choice.as_deref();
        let note = decision
            .message
            .clone()
            .filter(|message| !message.trim().is_empty());
        let words = words(decision);
        let answered = match waiting {
            Waiting::Approval { request } => {
                let decision = match choice {
                    Some("allow") => "accept",
                    Some("allowSession") => "acceptForSession",
                    _ => "decline",
                };
                Answered {
                    reply: Some(json!({"id": request, "result": {"decision": decision}})),
                    message: note,
                }
            }
            Waiting::Grant {
                request,
                permissions,
            } => {
                let (permissions, scope) = match choice {
                    Some("allow") => (permissions.clone(), "turn"),
                    Some("allowSession") => (permissions.clone(), "session"),
                    _ => (json!({}), "turn"),
                };
                Answered {
                    reply: Some(json!({
                        "id": request,
                        "result": {"permissions": permissions, "scope": scope},
                    })),
                    message: note,
                }
            }
            Waiting::Elicitation { request } => {
                let result = match choice {
                    Some("allow" | "allowSession") => json!({"action": "accept", "content": {}}),
                    _ => json!({"action": "decline"}),
                };
                Answered {
                    reply: Some(json!({"id": request, "result": result})),
                    message: note,
                }
            }
            Waiting::Question {
                request, question, ..
            } => {
                let reply = self
                    .batches
                    .get(&request.to_string())
                    .filter(|batch| batch.remaining <= 1)
                    .map(|batch| {
                        let mut answers = batch.answers.clone();
                        answers.insert(question.clone(), json!({"answers": words}));
                        json!({"id": request, "result": {"answers": answers}})
                    });
                Answered {
                    reply,
                    message: None,
                }
            }
            Waiting::Aside { title, group: None } => Answered {
                reply: None,
                message: Some(format!("{title}\n{}", words.join(", "))),
            },
            // Nothing is sent until the last of the card is answered.
            Waiting::Aside {
                title,
                group: Some((id, at)),
            } => Answered {
                reply: None,
                message: self.asides.get(id).and_then(|lines| {
                    let mut lines = lines.clone();
                    *lines.get_mut(*at)? = Some(line(title, decision));
                    lines
                        .into_iter()
                        .collect::<Option<Vec<_>>>()
                        .map(|lines| lines.join("\n"))
                }),
            },
        };
        Ok(answered)
    }

    /// The answer has been handed over.
    pub fn settle(&mut self, key: &str, decision: &Decision) {
        let (request, question) = match self.waiting.remove(key) {
            Some(Waiting::Question {
                request, question, ..
            }) => (request, question),
            Some(Waiting::Aside {
                title,
                group: Some((id, at)),
            }) => {
                if let Some(lines) = self.asides.get_mut(&id) {
                    if let Some(slot) = lines.get_mut(at) {
                        *slot = Some(line(&title, decision));
                    }
                    if lines.iter().all(Option::is_some) {
                        self.asides.remove(&id);
                    }
                }
                return;
            }
            _ => return,
        };
        let id = request.to_string();
        if let Some(batch) = self.batches.get_mut(&id) {
            batch
                .answers
                .insert(question, json!({"answers": words(decision)}));
            batch.remaining = batch.remaining.saturating_sub(1);
            if batch.remaining == 0 {
                self.batches.remove(&id);
            }
        }
    }
}

fn words(decision: &Decision) -> Vec<String> {
    decision
        .choices
        .iter()
        .flatten()
        .cloned()
        .chain(decision.text.clone().filter(|text| !text.is_empty()))
        // Codex has no field for a note, so each goes as an answer of its own. An option's id
        // is its label.
        .chain(decision.choices.iter().flatten().filter_map(|choice| {
            let note = decision.notes.as_ref()?.get(choice)?;
            Some(format!("{choice}: {note}"))
        }))
        .collect()
}

impl Waiting {
    /// Whether the turn's end leaves nothing to answer.
    fn ends_with_turn(&self) -> bool {
        match self {
            Self::Question { blocking, .. } => *blocking,
            Self::Aside { .. } => false,
            _ => true,
        }
    }

    fn request(&self) -> Option<&Value> {
        match self {
            Self::Approval { request }
            | Self::Grant { request, .. }
            | Self::Elicitation { request }
            | Self::Question { request, .. } => Some(request),
            Self::Aside { .. } => None,
        }
    }
}

fn text(value: &Value) -> Option<String> {
    value.as_str().map(str::to_owned)
}

fn join<const N: usize>(parts: [Option<String>; N]) -> Option<String> {
    let parts: Vec<_> = parts.into_iter().flatten().collect();
    (!parts.is_empty()).then(|| parts.join("\n"))
}

fn choice(id: &str, label: &str, description: Option<String>) -> Choice {
    Choice {
        id: id.into(),
        label: label.into(),
        description,
        preview: None,
    }
}

fn permission(
    key: String,
    title: &str,
    detail: Option<String>,
    command: Option<String>,
) -> AgentEvent {
    AgentEvent::PromptRequested(PromptAsk {
        key,
        kind: PromptKind::Permission,
        title: title.into(),
        detail,
        detail_format: None,
        command,
        options: vec![
            choice("allow", "Allow once", None),
            choice("allowSession", "Allow for this conversation", None),
            choice("deny", "Deny", None),
        ],
        multi: false,
        blocking: true,
        group: None,
    })
}

/// Codex runs commands through a login shell; a person wants the command itself.
fn unwrap_shell(command: &str) -> String {
    let Some((shell, script)) = command.split_once(" -lc ") else {
        return command.to_owned();
    };
    if !shell.ends_with("sh") || shell.contains(' ') {
        return command.to_owned();
    }
    let script = script.trim();
    let inside = |quote: char| {
        script
            .strip_prefix(quote)
            .and_then(|rest| rest.strip_suffix(quote))
    };
    if let Some(script) = inside('\'') {
        script.replace("'\\''", "'")
    } else if let Some(script) = inside('"') {
        script.replace("\\\"", "\"")
    } else {
        script.to_owned()
    }
}

fn file_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

fn paths(item: &Value) -> Vec<String> {
    item["changes"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|change| text(&change["path"]))
        .collect()
}

/// Within what the host will put on a card.
fn shows(question: &Value) -> bool {
    let length = |value: &Value| value.as_str().map_or(0, str::len);
    let options = question["options"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    let bytes: usize = options
        .iter()
        // A label is also the option's id.
        .map(|option| 2 * length(&option["label"]) + length(&option["description"]))
        .sum();
    options.len() <= OPTION_LIMIT
        && bytes <= OPTION_BYTES
        && length(&question["question"]) + length(&question["header"]) <= OPTION_BYTES
}

/// The same limits for a question a message asks, whose options are bare labels.
fn shows_aside(title: &str, question: &Value) -> bool {
    let options = question["options"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    let bytes: usize = options
        .iter()
        .map(|option| 2 * option.as_str().map_or(0, str::len))
        .sum();
    options.len() <= OPTION_LIMIT && bytes <= OPTION_BYTES && title.len() <= OPTION_BYTES
}

/// One answered question as a line of the message that answers a card.
fn line(title: &str, decision: &Decision) -> String {
    let chosen: Vec<_> = decision.choices.iter().flatten().cloned().collect();
    let answer: Vec<_> = chosen
        .iter()
        .cloned()
        .chain(decision.text.clone().filter(|text| !text.is_empty()))
        .collect();
    let mut notes: Vec<_> = chosen
        .iter()
        .filter_map(|choice| {
            let note = decision.notes.as_ref()?.get(choice)?;
            // Which answer a note is about only needs saying when there are several.
            Some(if chosen.len() > 1 {
                format!("{choice}: {note}")
            } else {
                note.clone()
            })
        })
        .collect();
    notes.extend(
        decision
            .message
            .clone()
            .filter(|message| !message.trim().is_empty()),
    );
    let mut line = format!("{title}: {}", answer.join(", "));
    if !notes.is_empty() {
        line.push_str(&format!(" (note: {})", notes.join("; ")));
    }
    line
}

/// What the model says along the way, as opposed to its answer.
fn is_note(item: &Value) -> bool {
    item["type"] == "agentMessage" && item["phase"] == "commentary"
}

struct Described {
    kind: ItemKind,
    headline: String,
    tool: Option<String>,
    status: ItemStatus,
    input: Option<Value>,
    output: Option<Value>,
    text: Option<String>,
}

/// `None` for items a conversation does not show, including kinds this build does not know.
fn describe(item: &Value, done: bool) -> Option<Described> {
    let tense = |doing: &str, did: &str| if done { did } else { doing }.to_owned();
    let mut described = Described {
        kind: ItemKind::Tool,
        headline: String::new(),
        tool: None,
        status: match item["status"].as_str() {
            Some("failed") => ItemStatus::Error,
            Some("declined") => ItemStatus::Denied,
            _ => ItemStatus::Ok,
        },
        input: None,
        output: None,
        text: None,
    };
    let field = |name: &str| item.get(name).filter(|value| !value.is_null()).cloned();
    let mut tool = |name: &str, headline: String| {
        described.tool = Some(name.to_owned());
        described.headline = headline;
    };
    match item["type"].as_str()? {
        "agentMessage" if is_note(item) => {
            described.kind = ItemKind::Thinking;
            described.text = done.then(|| text(&item["text"])).flatten();
            described.headline = described
                .text
                .as_deref()
                .and_then(|note| note.trim().lines().next())
                .map_or_else(
                    || "Progress note".into(),
                    |line| prefix(line, COMMAND_HEADLINE).to_owned(),
                );
        }
        "agentMessage" => {
            described.kind = ItemKind::Text;
            described.headline = "Answer".into();
            described.text = done.then(|| text(&item["text"])).flatten();
        }
        "reasoning" => {
            described.kind = ItemKind::Thinking;
            described.headline = tense("Thinking", "Thought for a moment");
            let thoughts: Vec<_> = ["summary", "content"]
                .iter()
                .flat_map(|name| item[*name].as_array().into_iter().flatten())
                .filter_map(Value::as_str)
                .collect();
            described.text = (!thoughts.is_empty()).then(|| thoughts.join("\n\n"));
        }
        "plan" => {
            described.kind = ItemKind::Plan;
            described.headline = tense("Planning", "Made a plan");
            described.output = done.then(|| field("text")).flatten();
        }
        "commandExecution" => {
            let command = unwrap_shell(item["command"].as_str().unwrap_or_default());
            let actions = item["commandActions"].as_array();
            let action = actions
                .filter(|actions| actions.len() == 1)
                .and_then(|actions| actions.first());
            let headline = match action.and_then(|action| action["type"].as_str()) {
                Some("read") => format!(
                    "{} {}",
                    tense("Reading", "Read"),
                    action
                        .and_then(|action| action["name"].as_str())
                        .unwrap_or("a file")
                ),
                Some("search") => match action.and_then(|action| action["query"].as_str()) {
                    Some(query) => format!("{} for {query}", tense("Searching", "Searched")),
                    None => tense("Searching", "Searched"),
                },
                Some("listFiles") => tense("Listing files", "Listed files"),
                _ => {
                    let line = command.lines().next().unwrap_or_default();
                    format!(
                        "{} {}",
                        tense("Running", "Ran"),
                        prefix(line, COMMAND_HEADLINE)
                    )
                }
            };
            tool("shell", headline);
            described.input = Some(json!({"command": command}));
            described.output = field("aggregatedOutput");
        }
        "fileChange" => {
            let paths = paths(item);
            let what = match paths.as_slice() {
                [path] => file_name(path).to_owned(),
                _ => format!("{} files", paths.len()),
            };
            let headline = if described.status == ItemStatus::Denied {
                format!("Did not edit {what}")
            } else {
                format!("{} {what}", tense("Editing", "Edited"))
            };
            described.tool = Some("apply_patch".into());
            described.headline = headline;
            described.input = field("changes");
        }
        "mcpToolCall" => {
            let server = item["server"].as_str().unwrap_or("a server");
            let name = item["tool"].as_str().unwrap_or("a tool");
            tool(name, format!("{} {server}: {name}", tense("Using", "Used")));
            described.input = field("arguments");
            described.output = field("error").or_else(|| field("result"));
        }
        "dynamicToolCall" => {
            let name = item["tool"].as_str().unwrap_or("a tool");
            tool(name, format!("{} {name}", tense("Using", "Used")));
            described.input = field("arguments");
            described.output = field("contentItems");
        }
        "webSearch" => {
            let query = item["query"].as_str().unwrap_or_default();
            let headline = tense("Searching the web", "Searched the web");
            tool(
                "web_search",
                if query.is_empty() {
                    headline
                } else {
                    format!("{headline} for {query}")
                },
            );
            described.output = field("results");
        }
        "imageView" => {
            let path = item["path"].as_str().unwrap_or_default();
            tool(
                "view_image",
                format!("{} {}", tense("Looking at", "Looked at"), file_name(path)),
            );
        }
        "imageGeneration" => {
            tool(
                "image_generation",
                tense("Making an image", "Made an image"),
            );
            described.output = field("savedPath");
        }
        "collabAgentToolCall" => {
            tool(
                "agent",
                tense("Working with a helper", "Worked with a helper"),
            );
            described.input = field("prompt");
        }
        "contextCompaction" => {
            tool(
                "compact",
                tense("Compacting the context", "Compacted the context"),
            );
        }
        "sleep" => tool("sleep", tense("Waiting", "Waited")),
        _ => return None,
    }
    Some(described)
}

fn task(id: &str, kind: BackgroundKind, title: String) -> BackgroundTask {
    BackgroundTask {
        id: id.to_owned(),
        kind,
        title,
        started_at: Some(now_ms()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn translator() -> Translator {
        let mut translator = Translator::new(None, None, HashMap::new());
        translator.opened("ours", &json!({}));
        translator
    }

    fn tell(translator: &mut Translator, method: &str, params: Value) -> Output {
        translator.message(&json!({"method": method, "params": params}))
    }

    /// The titles of each snapshot sent.
    fn background(output: &Output) -> Vec<Vec<&str>> {
        let snapshots = output.events.iter().filter_map(|event| match event {
            AgentEvent::Background(tasks) => Some(tasks),
            _ => None,
        });
        snapshots
            .map(|tasks| tasks.iter().map(|task| task.title.as_str()).collect())
            .collect()
    }

    fn command(translator: &mut Translator, what: &str, id: &str) -> Output {
        let item = json!({"type": "commandExecution", "id": id, "command": format!("sleep {id}")});
        let method = format!("item/{what}");
        tell(
            translator,
            &method,
            json!({"threadId": "ours", "item": item}),
        )
    }

    #[test]
    fn a_command_that_outlives_its_turn_is_in_the_background_until_it_ends() {
        let mut translator = translator();
        for id in ["1", "2", "3"] {
            assert!(background(&command(&mut translator, "started", id)).is_empty());
        }
        assert!(background(&command(&mut translator, "completed", "1")).is_empty());
        let end = json!({"threadId": "ours", "turn": {"status": "completed"}});
        let ended = tell(&mut translator, "turn/completed", end);
        assert_eq!(background(&ended), [["sleep 2", "sleep 3"]]); // not-a-wait: command text being compared
        // Said first, so that the host never sees the agent with nothing to do.
        assert!(matches!(ended.events[0], AgentEvent::Background(_)));
        let ask = &ended.replies[0];
        assert_eq!(ask["method"], "thread/backgroundTerminals/list");
        assert_eq!(ask["params"]["threadId"], "ours");

        // One started since was not asked about.
        command(&mut translator, "started", "4");
        let answer = json!({"id": ask["id"], "result": {"data": [{"itemId": "2"}]}});
        let listed = translator.message(&answer);
        assert_eq!(background(&listed), [["sleep 2"]]); // not-a-wait: command text being compared
        let none: [&str; 0] = [];
        let done = command(&mut translator, "completed", "2");
        assert_eq!(background(&done), [none]);
        let answer = json!({"id": listed.later.unwrap()["id"], "result": {"data": []}});
        assert!(translator.message(&answer).later.is_none());
    }

    #[test]
    fn stopping_the_background_reaches_commands_and_helpers() {
        let mut translator = translator();
        let begun = json!({"threadId": "helper", "turn": {"id": "t"}});
        tell(&mut translator, "turn/started", begun);
        // Another conversation's thread is not this one's to stop.
        let begun = json!({"threadId": "stranger", "turn": {"id": "s"}});
        tell(&mut translator, "turn/started", begun);
        let item = json!({"type": "subAgentActivity", "id": "i", "agentThreadId": "helper"});
        let started = json!({"threadId": "ours", "item": item});
        tell(&mut translator, "item/started", started);
        command(&mut translator, "started", "1");
        assert!(translator
            .stop_background()
            .iter()
            .all(|request| request["params"]["threadId"] == "helper"));

        let end = json!({"threadId": "ours", "turn": {"status": "completed"}});
        tell(&mut translator, "turn/completed", end);
        let requests = translator.stop_background();
        let sent: Vec<_> = requests
            .iter()
            .map(|request| {
                let thread = request["params"]["threadId"].as_str().unwrap();
                (request["method"].as_str().unwrap(), thread)
            })
            .collect();
        assert_eq!(
            sent,
            [
                ("turn/interrupt", "helper"),
                ("thread/backgroundTerminals/clean", "helper"),
                ("thread/backgroundTerminals/clean", "ours"),
                ("thread/backgroundTerminals/list", "ours"),
            ]
        );
        assert_eq!(requests[0]["params"]["turnId"], "t");
    }

    #[test]
    fn a_command_stopped_without_a_word_is_noticed_later() {
        let mut translator = translator();
        command(&mut translator, "started", "1");
        let end = json!({"threadId": "ours", "turn": {"status": "completed"}});
        let first = tell(&mut translator, "turn/completed", end.clone()).replies;
        let second = tell(&mut translator, "turn/completed", end).replies;
        let running = |ask: &Value| json!({"id": ask["id"], "result": {"data": [{"itemId": "1"}]}});
        // Only the newest question is followed up, so they do not pile up turn after turn.
        assert!(translator.message(&running(&first[0])).later.is_none());
        let later = translator.message(&running(&second[0])).later.unwrap();
        let gone = json!({"id": later["id"], "result": {"data": []}});
        let none: [&str; 0] = [];
        assert_eq!(background(&translator.message(&gone)), [none]);
    }

    #[test]
    fn a_codex_that_cannot_list_its_terminals_has_none() {
        let mut translator = translator();
        command(&mut translator, "started", "1");
        let end = json!({"threadId": "ours", "turn": {"status": "interrupted"}});
        let ended = tell(&mut translator, "turn/completed", end);
        let answer = json!({"id": ended.replies[0]["id"], "error": {"code": -32601}});
        let none: [&str; 0] = [];
        assert_eq!(background(&translator.message(&answer)), [none]);
    }

    #[test]
    fn a_failed_listing_is_asked_for_again_and_drops_nothing() {
        let mut translator = translator();
        command(&mut translator, "started", "1");
        let end = json!({"threadId": "ours", "turn": {"status": "completed"}});
        let mut ask = tell(&mut translator, "turn/completed", end).replies;
        let mut asks = 0;
        while let Some(request) = ask.pop() {
            asks += 1;
            let failed = json!({"id": request["id"], "error": {"code": -32603}});
            let output = translator.message(&failed);
            assert!(background(&output).is_empty());
            ask = output.replies;
        }
        assert_eq!(asks, TERMINAL_ASKS);
        // After those it is asked less often, for as long as the command may be running.
        let id = format!("{TERMINALS}{}", translator.asks);
        let failed = json!({"id": id, "error": {"code": -32603}});
        let later = translator.message(&failed).later.unwrap();
        let none: [&str; 0] = [];
        let done = command(&mut translator, "completed", "1");
        assert_eq!(background(&done), [none]);
        assert!(matches!(done.events[0], AgentEvent::ItemCompleted(_)));
        let failed = json!({"id": later["id"], "error": {"code": -32603}});
        assert!(translator.message(&failed).later.is_none());
    }

    #[test]
    fn a_helper_is_shown_by_name_while_its_thread_works() {
        let mut translator = translator();
        let started = json!({"threadId": "child", "turn": {"id": "t"}});
        // Another thread on the connection is nobody's until an item says so.
        assert!(background(&tell(&mut translator, "turn/started", started)).is_empty());
        let item = json!({
            "type": "subAgentActivity", "id": "a", "kind": "started",
            "agentThreadId": "child", "agentPath": "/root/reviewer",
        });
        let named = json!({"threadId": "ours", "item": item});
        let named = tell(&mut translator, "item/started", named);
        assert_eq!(background(&named), [["reviewer"]]);
        let still = json!({"threadId": "child", "status": {"type": "active"}});
        assert!(background(&tell(&mut translator, "thread/status/changed", still)).is_empty());
        let idle = json!({"threadId": "child", "status": {"type": "idle"}});
        let none: [&str; 0] = [];
        assert_eq!(
            background(&tell(&mut translator, "thread/status/changed", idle)),
            [none]
        );
    }

    #[test]
    fn a_login_shell_wrapper_is_removed() {
        assert_eq!(unwrap_shell("/bin/zsh -lc 'cargo test'"), "cargo test");
        assert_eq!(unwrap_shell(r"/bin/zsh -lc 'echo '\''a'\'''"), "echo 'a'");
        assert_eq!(unwrap_shell(r#"bash -lc "echo \"a\"""#), r#"echo "a""#);
        assert_eq!(unwrap_shell("ls -la"), "ls -la");
    }
}
