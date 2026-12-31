//! The stream-json lines of one Claude process, turned into the host's events and back.
//!
//! The control envelope is not documented; the shapes here are the ones recorded from the CLI in
//! `tests/fixtures/conversation/claude`. Nothing here touches a process, so those recordings can
//! be replayed through it. A line or field that is not known is skipped and counted.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::time::{Duration, Instant};

use super::catalogue::catalogue;
use super::headline::headline;
use crate::conversation::agent::{
    AgentEvent, Catalogue, ItemEnd, ItemStart, Model, PromptAsk, PromptGroup,
};
use crate::conversation::events::{
    BackgroundKind, BackgroundTask, Choice, DetailFormat, ItemKind, ItemStatus, Permissions,
    PromptKind, Status, TurnStatus,
};
use crate::conversation::protocol::{Decision, ErrorCode, Failure};
use crate::conversation::util::prefix;

/// The subagent's way of handing its report to its caller; not something the person asked about.
const HANDBACK: &str = "SubagentHandback";
const QUESTION: &str = "AskUserQuestion";
const DENIED: &str = "The person said no.";
const PREVIEW_LIMIT: usize = 8 * 1024;

#[derive(Default)]
pub struct Output {
    pub events: Vec<AgentEvent>,
    /// Lines for the process's standard input.
    pub writes: Vec<Value>,
    /// The answer to a control request sent earlier: its id, and the error if it was refused.
    pub response: Option<(String, Result<Value, String>)>,
}

struct Tool {
    name: String,
    input: Value,
    /// The report a subagent handed back, which is the real result of its tool call.
    handback: Option<String>,
}

struct Streamed {
    kind: ItemKind,
    text: String,
    /// The complete message has confirmed the text, so a missing stop loses nothing.
    whole: bool,
    /// The stream ended it before the complete message arrived, which may still correct it.
    stopped: bool,
}

struct Permission {
    input: Value,
    suggestions: Vec<Value>,
    tool: String,
    /// Whether "allow for this conversation" was offered.
    lasting: bool,
    /// A subagent asked, which can go on waiting after the turn.
    subagent: bool,
}

struct Questions {
    input: Value,
    /// Each question's text and option labels, and its answer once given.
    asked: Vec<(String, Vec<String>, Option<String>)>,
    /// What the person added to an answer, in the shape the CLI takes it back.
    annotations: Map<String, Value>,
    subagent: bool,
}

#[derive(Default)]
pub struct Protocol {
    in_turn: bool,
    /// The turn is only there for what a subagent asked and still waits on. The CLI has none of
    /// its own then and will not say that it ended.
    lent: bool,
    /// How the CLI's own turn ended, when it was lent on from there.
    ended: Option<TurnStatus>,
    interrupted: bool,
    /// Messages steered in that the CLI has not echoed, which it does when the model gets them.
    steers: Vec<String>,
    /// How many of `steers` this turn was begun for, until one of them is echoed in it.
    following: usize,
    next_request: u64,
    message: Option<String>,
    /// Streamed blocks of each message that its complete copy has not been held against yet.
    streamed: HashMap<String, VecDeque<(String, ItemKind)>>,
    /// The token counts of the message now streaming, by field.
    usage: HashMap<&'static str, u64>,
    blocks: HashMap<String, Streamed>,
    tools: HashMap<String, Tool>,
    denied: HashSet<String>,
    permissions: HashMap<String, Permission>,
    questions: HashMap<String, Questions>,
    model: Option<String>,
    /// The CLI's permission mode as last asked for or reported.
    mode: Option<String>,
    /// Mode changes the CLI has yet to answer, by request id, with the mode each replaced.
    moding: HashMap<String, Option<String>>,
    /// Model changes the CLI has yet to answer, by request id.
    switching: HashMap<String, String>,
    context_used: Option<u64>,
    context_window: Option<u64>,
    usage_limit: Option<Value>,
    models: Vec<Model>,
    catalogue: Option<Catalogue>,
    /// The request whose answer will replace the catalogue, and how long it is waited for.
    refreshing: Option<(String, Instant)>,
    skipped: u64,
    /// The ids in the last list of background tasks.
    background: Vec<String>,
    /// While this file exists, full access also accepts what a hook or a rule says to ask about.
    approve_all: Option<PathBuf>,
}

/// Allowing edits for a session has no setting of its own here.
fn level(mode: &str) -> Option<Permissions> {
    match mode {
        "default" => Some(Permissions::Ask),
        "plan" => Some(Permissions::Plan),
        "auto" => Some(Permissions::Skip),
        "bypassPermissions" => Some(Permissions::Full),
        _ => None,
    }
}

/// What is still asked with full access: a plan to approve, and anything not known to be one of
/// the CLI's own checks. A hook, a rule or an organisation's policy was set up to be asked.
/// `approve_all` is the person saying that theirs are not to be.
fn needs_person(tool: &str, request: &Value, approve_all: bool) -> bool {
    tool == "ExitPlanMode"
        || request["server_policy_ask_only"] == true
        || match text_of(request, "decision_reason_type") {
            "mode" | "workingDir" | "safetyCheck" | "sandboxOverride" => false,
            "hook" | "rule" => !approve_all,
            _ => true,
        }
}

/// Who wants a person asked, when it is something the person set up themselves.
fn asked_by(request: &Value) -> Option<String> {
    let who = match text_of(request, "decision_reason_type") {
        "hook" => "One of your hooks asked for this check",
        "rule" => "One of your permission rules asked for this check",
        _ => return None,
    };
    let reason = text_of(request, "decision_reason").trim();
    Some(if reason.is_empty() {
        format!("{who}.")
    } else {
        format!("{who}: {reason}")
    })
}

fn text_of<'a>(value: &'a Value, key: &str) -> &'a str {
    value.get(key).and_then(Value::as_str).unwrap_or_default()
}

fn user_line(content: impl Into<Value>) -> Value {
    json!({
        "type": "user",
        "message": {"role": "user", "content": content.into()},
        "parent_tool_use_id": null,
        "session_id": "",
    })
}

fn control_reply(request: &str, response: Value) -> Value {
    json!({
        "type": "control_response",
        "response": {"subtype": "success", "request_id": request, "response": response},
    })
}

/// A tool result's content as text. Images and other blocks are named rather than carried.
fn content(value: &Value) -> Value {
    match value.as_array() {
        Some(blocks) => Value::String(
            blocks
                .iter()
                .map(|block| match block.get("text").and_then(Value::as_str) {
                    Some(text) => text.to_owned(),
                    None => format!("[{}]", text_of(block, "type")),
                })
                .collect::<Vec<_>>()
                .join("\n"),
        ),
        None => value.clone(),
    }
}

impl Protocol {
    /// Lines that did not mean anything to this build.
    pub fn skipped(&self) -> u64 {
        self.skipped
    }

    /// What the CLI said it offers, once it has said.
    pub fn models(&self) -> &[Model] {
        &self.models
    }

    /// What can be typed after a trigger, once the CLI has answered `initialize`.
    pub fn catalogue(&self) -> Option<&Catalogue> {
        self.catalogue
            .as_ref()
            // An answer that never comes leaves the list there was.
            .filter(|_| !self.awaiting_catalogue())
    }

    /// The first request to a process. Its answer carries the commands.
    pub fn initialize(&mut self, within: Duration) -> Value {
        let (id, line) = self.control(json!({"subtype": "initialize"}));
        self.refreshing = Some((id, Instant::now() + within));
        line
    }

    /// Whether a list is on its way and not yet overdue.
    pub fn awaiting_catalogue(&self) -> bool {
        self.refreshing
            .as_ref()
            .is_some_and(|(_, until)| Instant::now() < *until)
    }

    /// Asks for the commands as they are now. A second `initialize` alone repeats the list
    /// from the start of the session, so the skills are reloaded first.
    pub fn refresh_catalogue(&mut self, within: Duration) -> Vec<Value> {
        let (_, reload) = self.control(json!({"subtype": "reload_skills"}));
        let (id, list) = self.control(json!({"subtype": "initialize"}));
        self.refreshing = Some((id, Instant::now() + within));
        vec![reload, list]
    }

    /// Nothing more will come: the lines were not sent, or the process has ended.
    pub fn abandon_refresh(&mut self) {
        self.refreshing = None;
    }

    /// A request from the host to the CLI, and the id its answer will carry.
    pub fn control(&mut self, request: Value) -> (String, Value) {
        if text_of(&request, "subtype") == "set_permission_mode" {
            // The CLI reports the change back, which is then not news.
            let previous = self.mode.replace(spelled(text_of(&request, "mode")));
            self.moding
                .insert(format!("myterm-{}", self.next_request + 1), previous);
        }
        self.next_request += 1;
        let id = format!("myterm-{}", self.next_request);
        if text_of(&request, "subtype") == "set_model" {
            self.switching
                .insert(id.clone(), text_of(&request, "model").to_owned());
        }
        let line = json!({"type": "control_request", "request_id": id, "request": request});
        (id, line)
    }

    /// The permission mode the process was started in.
    pub fn launched(&mut self, mode: &str) {
        self.mode = Some(spelled(mode));
    }

    pub fn approve_all_while(&mut self, marker: Option<PathBuf>) {
        self.approve_all = marker;
    }

    /// Read at each request, so that changing the setting needs no restart.
    fn approves_all(&self) -> bool {
        self.approve_all
            .as_ref()
            .is_some_and(|marker| matches!(marker.try_exists(), Ok(true)))
    }

    pub fn send(&mut self, content: impl Into<Value>) -> Output {
        let mut output = Output::default();
        self.begin(&mut output);
        self.lent = false;
        output.writes.push(user_line(content));
        output
    }

    /// The CLI takes a message sent mid-turn at the next tool result. One too late for that
    /// starts a turn of its own.
    pub fn steer(&mut self, key: &str, content: impl Into<Value>) -> Option<Output> {
        if !self.in_turn {
            return None;
        }
        self.steers.push(key.to_owned());
        // With no turn of its own the CLI starts one for this, and says when that ends.
        self.lent = false;
        let mut line = user_line(content);
        line["uuid"] = json!(key);
        Some(Output {
            writes: vec![line],
            ..Output::default()
        })
    }

    pub fn interrupt(&mut self) -> Output {
        self.interrupted = self.in_turn;
        let (_, line) = self.control(json!({"subtype": "interrupt"}));
        let mut output = Output {
            writes: vec![line],
            ..Output::default()
        };
        if self.lent {
            let asked = self.permissions.keys().chain(self.questions.keys());
            for request in asked.cloned().collect::<Vec<_>>() {
                self.cancel(&request, &mut output);
            }
            self.give_back(TurnStatus::Interrupted, &mut output);
        }
        output
    }

    pub fn has_background(&self) -> bool {
        !self.background.is_empty()
    }

    /// What runs in the background. An interrupt ends the subagents among it but not the
    /// commands.
    pub fn background(&self) -> &[String] {
        &self.background
    }

    pub fn answer(&mut self, key: &str, decision: &Decision) -> Result<Output, Failure> {
        let gone = || Failure::new(ErrorCode::Resolved, "Claude is no longer waiting for that.");
        if let Some((request, index)) = key.split_once('#') {
            let index: usize = index.parse().map_err(|_| gone())?;
            let questions = self.questions.get_mut(request).ok_or_else(gone)?;
            let (question, labels, answer) = questions.asked.get_mut(index).ok_or_else(gone)?;
            let mut chosen: Vec<String> = decision
                .choices
                .iter()
                .flatten()
                .filter_map(|choice| choice.parse::<usize>().ok())
                .filter_map(|choice| labels.get(choice).cloned())
                .collect();
            chosen.extend(decision.text.clone().filter(|text| !text.is_empty()));
            if chosen.is_empty() {
                return Err(Failure::invalid("Choose an answer first."));
            }
            *answer = Some(chosen.join(", "));
            // The CLI takes one note a question, so with several answers each note names its own.
            let notes: Vec<_> = decision
                .notes
                .iter()
                .flatten()
                .filter(|(option, note)| {
                    !note.is_empty()
                        && decision
                            .choices
                            .as_ref()
                            .is_some_and(|choices| choices.contains(option))
                })
                .filter_map(|(option, note)| {
                    let label = labels.get(option.parse::<usize>().ok()?)?;
                    Some((label, note))
                })
                .collect();
            let labelled = chosen.len() > 1;
            let note = (!notes.is_empty()).then(|| {
                notes
                    .iter()
                    .map(|(label, note)| {
                        if labelled {
                            format!("{label}: {note}")
                        } else {
                            (*note).clone()
                        }
                    })
                    .collect::<Vec<_>>()
                    .join("; ")
            });
            match note {
                Some(note) => questions
                    .annotations
                    .insert(question.clone(), json!({"notes": note})),
                None => questions.annotations.remove(question),
            };
            if questions
                .asked
                .iter()
                .any(|(_, _, answer)| answer.is_none())
            {
                return Ok(Output::default());
            }
            let questions = self.questions.remove(request).ok_or_else(gone)?;
            let answers: Map<String, Value> = questions
                .asked
                .into_iter()
                .filter_map(|(question, _, answer)| Some((question, Value::String(answer?))))
                .collect();
            let mut input = questions.input;
            input["answers"] = Value::Object(answers);
            if !questions.annotations.is_empty() {
                input["annotations"] = Value::Object(questions.annotations);
            }
            let mut output = Output {
                writes: vec![control_reply(
                    request,
                    json!({"behavior": "allow", "updatedInput": input}),
                )],
                ..Output::default()
            };
            self.give_back(TurnStatus::Completed, &mut output);
            return Ok(output);
        }
        let choice = decision.choice.as_deref().unwrap_or_default();
        if !["allow", "allowSession", "deny"].contains(&choice) {
            return Err(Failure::invalid("That is not one of the answers."));
        }
        let lasting = self.permissions.get(key).ok_or_else(gone)?.lasting;
        if choice == "allowSession" && !lasting {
            return Err(Failure::invalid(
                "Claude can only be allowed once for this.",
            ));
        }
        let permission = self.permissions.remove(key).ok_or_else(gone)?;
        let response = if choice == "deny" {
            self.denied.insert(permission.tool);
            let message = decision
                .message
                .as_deref()
                .filter(|message| !message.is_empty())
                .unwrap_or(DENIED);
            json!({"behavior": "deny", "message": message})
        } else {
            let mut response = json!({"behavior": "allow", "updatedInput": permission.input});
            if choice == "allowSession" {
                response["updatedPermissions"] = Value::Array(permission.suggestions);
            }
            response
        };
        let mut output = Output {
            writes: vec![control_reply(key, response)],
            ..Output::default()
        };
        self.give_back(TurnStatus::Completed, &mut output);
        Ok(output)
    }

    pub fn receive(&mut self, line: &str) -> Output {
        let mut output = Output::default();
        let Ok(message) = serde_json::from_str::<Value>(line) else {
            self.skipped += 1;
            return output;
        };
        let parent = message
            .get("parent_tool_use_id")
            .and_then(Value::as_str)
            .map(str::to_owned);
        match text_of(&message, "type") {
            "system" => self.system(&message, &mut output),
            "stream_event" if parent.is_none() => self.stream(&message["event"], &mut output),
            "stream_event" => {}
            "assistant" => self.assistant(&message["message"], parent, &mut output),
            "user" => self.user(&message, &mut output),
            "result" => self.result(&message, &mut output),
            "control_request" => self.request(&message, &mut output),
            "control_response" => self.response(&message["response"], &mut output),
            "control_cancel_request" => {
                self.cancel(text_of(&message, "request_id"), &mut output);
                self.give_back(TurnStatus::Completed, &mut output);
            }
            "rate_limit_event" => self.rate_limit(&message["rate_limit_info"], &mut output),
            _ => self.skipped += 1,
        }
        output
    }

    fn begin(&mut self, output: &mut Output) {
        if !self.in_turn {
            self.in_turn = true;
            self.interrupted = false;
            output.events.push(AgentEvent::TurnStarted);
        }
    }

    /// A subagent can work on after the turn that started it. Only the background list tells of
    /// that: a turn begun for it would have no end.
    fn is_between_turns(&self, parent: Option<&str>) -> bool {
        parent.is_some() && (!self.in_turn || self.lent)
    }

    /// Ends a turn that was lent once nothing asked in it is still open.
    fn give_back(&mut self, status: TurnStatus, output: &mut Output) {
        if self.lent && self.permissions.is_empty() && self.questions.is_empty() {
            self.lent = false;
            self.in_turn = false;
            self.interrupted = false;
            let ended = self
                .ended
                .take()
                .filter(|_| status == TurnStatus::Completed);
            output.events.push(AgentEvent::TurnCompleted {
                status: ended.unwrap_or(status),
            });
        }
    }

    /// As the CLI last had them.
    pub fn permissions(&self) -> Option<Permissions> {
        self.mode.as_deref().and_then(level)
    }

    fn system(&mut self, message: &Value, output: &mut Output) {
        match text_of(message, "subtype") {
            "init" => {
                let session = text_of(message, "session_id");
                if !session.is_empty() {
                    output.events.push(AgentEvent::Session {
                        session_id: session.to_owned(),
                    });
                }
                self.model = message
                    .get("model")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                if let Some(mode) = message.get("permissionMode").and_then(Value::as_str) {
                    let mode = spelled(mode);
                    if self.mode.as_deref() == Some("auto") && mode == "default" {
                        self.left_auto(output);
                    }
                    self.mode = Some(mode);
                }
            }
            // Claude changes mode on its own, such as when a plan is approved.
            "status" => {
                let Some(mode) = message.get("permissionMode").and_then(Value::as_str) else {
                    return;
                };
                let mode = spelled(mode);
                if self.mode.as_ref() == Some(&mode) {
                    return;
                }
                if self.mode.as_deref() == Some("auto") && mode == "default" {
                    self.left_auto(output);
                    self.mode = Some(mode);
                    return;
                }
                self.mode = Some(mode.clone());
                let Some(permissions) = level(&mode) else {
                    return;
                };
                output.events.push(AgentEvent::Permissions(permissions));
            }
            "background_tasks_changed" => {
                let tasks = message.get("tasks").and_then(Value::as_array);
                let tasks = tasks.into_iter().flatten().filter_map(|task| {
                    let kind = match text_of(task, "task_type") {
                        "local_bash" => BackgroundKind::Command,
                        "local_agent" | "remote_agent" | "in_process_teammate" => {
                            BackgroundKind::Agent
                        }
                        _ => BackgroundKind::Other,
                    };
                    let id = text_of(task, "task_id");
                    (!id.is_empty()).then(|| BackgroundTask {
                        id: id.to_owned(),
                        kind,
                        title: text_of(task, "description").to_owned(),
                        started_at: task.get("start_time").and_then(Value::as_u64),
                    })
                });
                let tasks: Vec<_> = tasks.collect();
                self.background = tasks.iter().map(|task| task.id.clone()).collect();
                output.events.push(AgentEvent::Background(tasks));
            }
            "task_progress" => {
                let key = text_of(message, "tool_use_id");
                let description = text_of(message, "description");
                if self.tools.contains_key(key) && !description.is_empty() {
                    output.events.push(AgentEvent::ItemHeadline {
                        key: key.to_owned(),
                        headline: format!("Subagent: {description}"),
                    });
                }
            }
            _ => {}
        }
    }

    /// The CLI drops to asking by itself when auto mode cannot be had, and says nothing.
    fn left_auto(&self, output: &mut Output) {
        output.events.push(AgentEvent::Error {
            message: "Auto mode is not available for this login, so Claude will ask before \
                      acting."
                .into(),
            code: None,
        });
        output
            .events
            .push(AgentEvent::Permissions(Permissions::Ask));
    }

    fn stream(&mut self, event: &Value, output: &mut Output) {
        let index = event.get("index").and_then(Value::as_u64);
        let key = self
            .message
            .as_ref()
            .zip(index)
            .map(|(message, index)| format!("{message}:{index}"));
        match text_of(event, "type") {
            "message_start" => {
                self.begin(output);
                self.lent = false;
                self.message = event["message"]
                    .get("id")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                self.usage.clear();
                self.count(&event["message"]["usage"]);
            }
            "content_block_start" => {
                let kind = match text_of(&event["content_block"], "type") {
                    "text" => ItemKind::Text,
                    "thinking" => ItemKind::Thinking,
                    _ => return,
                };
                let (Some(key), Some(message)) = (key, self.message.clone()) else {
                    return;
                };
                self.streamed
                    .entry(message)
                    .or_default()
                    .push_back((key.clone(), kind));
                output
                    .events
                    .push(AgentEvent::ItemStarted(said(&key, kind, None)));
                self.blocks.insert(
                    key,
                    Streamed {
                        kind,
                        text: String::new(),
                        whole: false,
                        stopped: false,
                    },
                );
            }
            "content_block_delta" => {
                let Some((key, block)) =
                    key.and_then(|key| Some((key.clone(), self.blocks.get_mut(&key)?)))
                else {
                    return;
                };
                let delta = &event["delta"];
                match text_of(delta, "type") {
                    "text_delta" => {
                        let text = text_of(delta, "text");
                        block.text.push_str(text);
                        output.events.push(AgentEvent::ItemDelta {
                            key,
                            text: text.to_owned(),
                        });
                    }
                    "thinking_delta" => block.text.push_str(text_of(delta, "thinking")),
                    _ => {}
                }
            }
            "content_block_stop" => {
                let Some(key) = key else {
                    return;
                };
                match self.blocks.get_mut(&key) {
                    Some(block) if block.whole => self.finish(&key, output),
                    Some(block) => block.stopped = true,
                    None => {}
                }
            }
            "message_delta" => self.count(&event["usage"]),
            // No complete copy is coming for anything still held.
            "message_stop" => {
                let held: Vec<_> = self
                    .blocks
                    .iter()
                    .filter(|(_, block)| block.stopped)
                    .map(|(key, _)| key.clone())
                    .collect();
                for key in held {
                    self.finish(&key, output);
                }
            }
            _ => self.skipped += 1,
        }
    }

    /// The input figures come when a message starts and the output figure as it grows, so each
    /// keeps the last value it was given.
    fn count(&mut self, usage: &Value) {
        for field in [
            "input_tokens",
            "cache_creation_input_tokens",
            "cache_read_input_tokens",
            "output_tokens",
        ] {
            if let Some(tokens) = usage.get(field).and_then(Value::as_u64) {
                self.usage.insert(field, tokens);
            }
        }
        let used: u64 = self.usage.values().sum();
        if used > 0 {
            self.context_used = Some(used);
        }
    }

    fn assistant(&mut self, message: &Value, parent: Option<String>, output: &mut Output) {
        let id = text_of(message, "id");
        let Some(blocks) = message.get("content").and_then(Value::as_array) else {
            self.skipped += 1;
            return;
        };
        if self.is_between_turns(parent.as_deref()) {
            return;
        }
        for (index, block) in blocks.iter().enumerate() {
            match text_of(block, "type") {
                "tool_use" => self.tool(block, parent.clone(), output),
                kind @ ("text" | "thinking") => {
                    let (kind, field) = match kind {
                        "text" => (ItemKind::Text, "text"),
                        _ => (ItemKind::Thinking, "thinking"),
                    };
                    if parent.is_none() && self.reconcile(id, kind, text_of(block, field), output) {
                        continue;
                    }
                    self.begin(output);
                    // Complete messages carry one block each and repeat the id.
                    self.next_request += 1;
                    let key = format!("{id}:{index}:{}", self.next_request);
                    output
                        .events
                        .push(AgentEvent::ItemStarted(said(&key, kind, parent.clone())));
                    let block = Streamed {
                        kind,
                        text: text_of(block, field).to_owned(),
                        whole: true,
                        stopped: true,
                    };
                    output.events.push(finished(key, block, ItemStatus::Ok));
                }
                _ => self.skipped += 1,
            }
        }
    }

    /// Whether this complete block already has its item from the stream. The complete text
    /// wins over what was streamed, which can have lost pieces.
    fn reconcile(
        &mut self,
        message: &str,
        kind: ItemKind,
        text: &str,
        output: &mut Output,
    ) -> bool {
        let Some(waiting) = self.streamed.get_mut(message) else {
            return false;
        };
        let Some(position) = waiting.iter().position(|(_, streamed)| *streamed == kind) else {
            return false;
        };
        let Some((key, _)) = waiting.remove(position) else {
            return false;
        };
        if let Some(block) = self.blocks.get_mut(&key) {
            // Thinking often arrives empty, which must not wipe what was streamed.
            if !text.is_empty() {
                block.text = text.to_owned();
            }
            block.whole = true;
            if block.stopped {
                self.finish(&key, output);
            }
        }
        true
    }

    fn finish(&mut self, key: &str, output: &mut Output) {
        if let Some(block) = self.blocks.remove(key) {
            output
                .events
                .push(finished(key.to_owned(), block, ItemStatus::Ok));
        }
    }

    fn tool(&mut self, block: &Value, parent: Option<String>, output: &mut Output) {
        let key = text_of(block, "id");
        let name = text_of(block, "name");
        if key.is_empty() || name.is_empty() {
            self.skipped += 1;
            return;
        }
        let input = block.get("input").cloned().unwrap_or(Value::Null);
        if name == HANDBACK {
            if let Some(caller) = parent.and_then(|parent| self.tools.get_mut(&parent)) {
                caller.handback = input
                    .get("message")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
            }
            return;
        }
        self.begin(output);
        output.events.push(AgentEvent::ItemStarted(ItemStart {
            key: key.to_owned(),
            kind: if name == "TodoWrite" {
                ItemKind::Plan
            } else {
                ItemKind::Tool
            },
            headline: headline(name, &input, false),
            tool: Some(name.to_owned()),
            parent,
            shell: name == "Bash",
            input: Some(input.clone()),
        }));
        self.tools.insert(
            key.to_owned(),
            Tool {
                name: name.to_owned(),
                input,
                handback: None,
            },
        );
    }

    fn user(&mut self, message: &Value, output: &mut Output) {
        if message["isReplay"] == true {
            let echoed = text_of(message, "uuid");
            if let Some(index) = self.steers.iter().position(|key| key == echoed) {
                let key = self.steers.remove(index);
                // One steered since says nothing of those the turn was begun for.
                if index < self.following {
                    self.following = 0;
                }
                output.events.push(AgentEvent::Steered { key });
            }
        }
        // A string is a prompt, replayed or injected; only blocks carry tool results.
        let Some(blocks) = message["message"]["content"].as_array() else {
            return;
        };
        for block in blocks {
            if text_of(block, "type") != "tool_result" {
                continue;
            }
            let key = text_of(block, "tool_use_id");
            let Some(tool) = self.tools.remove(key) else {
                continue;
            };
            let refused = self.denied.remove(key)
                || message["tool_result_meta"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|meta| {
                        text_of(meta, "id") == key
                            && (text_of(&meta["permission_decision"], "decision") == "reject"
                                || text_of(meta, "non_execution_kind") == "automode-blocked")
                    });
            let failed = block.get("is_error").and_then(Value::as_bool) == Some(true);
            let status = if refused {
                ItemStatus::Denied
            } else if failed {
                ItemStatus::Error
            } else {
                ItemStatus::Ok
            };
            output.events.push(AgentEvent::ItemCompleted(ItemEnd {
                key: key.to_owned(),
                status,
                headline: headline(&tool.name, &tool.input, status == ItemStatus::Ok),
                input: None,
                output: Some(
                    tool.handback
                        .map_or_else(|| content(&block["content"]), Value::String),
                ),
                text: None,
            }));
        }
    }

    fn result(&mut self, message: &Value, output: &mut Output) {
        if let Some(usage) = message.get("modelUsage").and_then(Value::as_object) {
            let window = |model: &Value| model.get("contextWindow").and_then(Value::as_u64);
            self.context_window = self
                .model
                .as_ref()
                .and_then(|model| usage.get(model))
                .and_then(window)
                .or_else(|| usage.values().filter_map(window).max());
        }
        self.status(output);
        if !self.in_turn {
            return;
        }
        let interrupted =
            self.interrupted || text_of(message, "terminal_reason").starts_with("aborted");
        let failed = message.get("is_error").and_then(Value::as_bool) == Some(true);
        let status = if interrupted {
            TurnStatus::Interrupted
        } else if failed {
            TurnStatus::Failed
        } else {
            TurnStatus::Completed
        };
        // An interrupted answer keeps what had already arrived.
        let open: Vec<_> = self.blocks.drain().collect();
        for (key, block) in open {
            let status = if block.whole || block.stopped {
                ItemStatus::Ok
            } else {
                ItemStatus::Error
            };
            output.events.push(finished(key, block, status));
        }
        if status == TurnStatus::Failed {
            output.events.push(failure(message));
        }
        self.in_turn = false;
        self.lent = false;
        self.interrupted = false;
        self.message = None;
        self.streamed.clear();
        // The host closes whatever is still open, so nothing here will be asked for again.
        self.tools.clear();
        self.denied.clear();
        // Except what a subagent asked: it waits for an answer however long the turn is over.
        let ends_all = status == TurnStatus::Interrupted;
        let permissions = self.permissions.iter().map(|(id, it)| (id, it.subagent));
        let questions = self.questions.iter().map(|(id, it)| (id, it.subagent));
        let over: Vec<_> = permissions
            .chain(questions)
            .filter(|(_, subagent)| ends_all || !subagent)
            .map(|(id, _)| id.clone())
            .collect();
        for request in over {
            self.cancel(&request, output);
        }
        // A whole turn went by for these without an echo, so none is coming. Any steered since
        // have still to be read.
        let lost = self.steers.drain(..std::mem::take(&mut self.following));
        let lost = lost.map(|key| AgentEvent::SteerLost { key });
        output.events.extend(lost);
        if !self.permissions.is_empty() || !self.questions.is_empty() {
            self.in_turn = true;
            self.lent = self.steers.is_empty();
            self.ended = self.lent.then_some(status);
            self.following = self.steers.len();
            return;
        }
        output.events.push(AgentEvent::TurnCompleted { status });
        if !self.steers.is_empty() {
            self.begin(output);
            self.following = self.steers.len();
        }
    }

    fn status(&self, output: &mut Output) {
        output.events.push(AgentEvent::Status(Status {
            context_used: self.context_used,
            context_window: self.context_window,
            model: self.model.clone(),
            usage_limit: self.usage_limit.clone(),
            ..Status::default()
        }));
    }

    fn rate_limit(&mut self, info: &Value, output: &mut Output) {
        // The rest of the block identifies the account, so only the figures are passed on.
        let kept: Map<String, Value> = ["status", "resetsAt", "rateLimitType"]
            .iter()
            .filter_map(|key| Some(((*key).to_owned(), info.get(*key)?.clone())))
            .collect();
        if !kept.is_empty() {
            self.usage_limit = Some(Value::Object(kept));
            self.status(output);
        }
    }

    fn request(&mut self, message: &Value, output: &mut Output) {
        let id = text_of(message, "request_id");
        let request = &message["request"];
        if id.is_empty() {
            self.skipped += 1;
            return;
        }
        if text_of(request, "subtype") != "can_use_tool" {
            // Left unanswered, the CLI would wait for ever.
            self.skipped += 1;
            output.writes.push(json!({
                "type": "control_response",
                "response": {
                    "subtype": "error",
                    "request_id": id,
                    "error": "This host does not handle that request.",
                },
            }));
            return;
        }
        let name = text_of(request, "tool_name");
        let input = request.get("input").cloned().unwrap_or(Value::Null);
        // A mode the CLI has yet to agree to accepts nothing.
        let is_full = self.moding.is_empty() && self.permissions() == Some(Permissions::Full);
        if name != QUESTION && is_full && !needs_person(name, request, self.approves_all()) {
            let response = json!({"behavior": "allow", "updatedInput": input});
            output.writes.push(control_reply(id, response));
            return;
        }
        if !self.in_turn {
            self.lent = true;
            self.ended = None;
        }
        self.begin(output);
        let subagent = !text_of(request, "agent_id").is_empty();
        if name == QUESTION && self.ask(id, &input, subagent, output) {
            return;
        }
        let command = input
            .get("command")
            .and_then(Value::as_str)
            .map(str::to_owned);
        let (title, detail) = match name {
            "Bash" => (
                "Run a command".to_owned(),
                input
                    .get("description")
                    .and_then(Value::as_str)
                    .map(str::to_owned),
            ),
            "ExitPlanMode" => (
                "Approve the plan".to_owned(),
                input.get("plan").and_then(Value::as_str).map(str::to_owned),
            ),
            _ => (
                format!("Allow: {}", headline(name, &input, false)),
                serde_json::to_string_pretty(&input).ok(),
            ),
        };
        let detail = match (asked_by(request), detail) {
            (Some(by), Some(detail)) => Some(format!("{detail}\n\n{by}")),
            (by, detail) => by.or(detail),
        };
        let (suggestions, scope) = session_rules(&request["permission_suggestions"]);
        let lasting = !suggestions.is_empty();
        let detail = if lasting {
            let scope = format!(
                "Allowing for this conversation allows {}.",
                scope.join(", ")
            );
            Some(detail.map_or_else(|| scope.clone(), |detail| format!("{scope}\n\n{detail}")))
        } else {
            detail
        };
        self.permissions.insert(
            id.to_owned(),
            Permission {
                input,
                suggestions,
                tool: text_of(request, "tool_use_id").to_owned(),
                lasting,
                subagent,
            },
        );
        let options = [
            Some(("allow", "Allow once")),
            lasting.then_some(("allowSession", "Allow for this conversation")),
            Some(("deny", "Deny")),
        ]
        .into_iter()
        .flatten()
        .map(|(id, label)| Choice {
            id: id.into(),
            label: label.into(),
            description: None,
            preview: None,
        })
        .collect();
        output.events.push(AgentEvent::PromptRequested(PromptAsk {
            key: id.to_owned(),
            kind: PromptKind::Permission,
            title,
            detail,
            detail_format: (name == "ExitPlanMode").then_some(DetailFormat::Markdown),
            command,
            options,
            multi: false,
            blocking: true,
            group: None,
        }));
    }

    /// One prompt per question. False when the input holds none that can be shown.
    fn ask(&mut self, request: &str, input: &Value, subagent: bool, output: &mut Output) -> bool {
        let Some(questions) = input["questions"]
            .as_array()
            .filter(|list| !list.is_empty())
        else {
            return false;
        };
        let mut asked = Vec::new();
        for (index, question) in questions.iter().enumerate() {
            let text = text_of(question, "question").to_owned();
            let options: Vec<_> = question["options"]
                .as_array()
                .into_iter()
                .flatten()
                .enumerate()
                .map(|(choice, option)| Choice {
                    id: choice.to_string(),
                    label: text_of(option, "label").to_owned(),
                    description: option
                        .get("description")
                        .and_then(Value::as_str)
                        .map(str::to_owned),
                    preview: option
                        .get("preview")
                        .and_then(Value::as_str)
                        .filter(|preview| !preview.is_empty())
                        .map(|preview| prefix(preview, PREVIEW_LIMIT).to_owned()),
                })
                .collect();
            asked.push((
                text.clone(),
                options.iter().map(|option| option.label.clone()).collect(),
                None,
            ));
            output.events.push(AgentEvent::PromptRequested(PromptAsk {
                key: format!("{request}#{index}"),
                kind: PromptKind::Question,
                title: text,
                detail: question
                    .get("header")
                    .and_then(Value::as_str)
                    .map(str::to_owned),
                detail_format: None,
                command: None,
                options,
                multi: question["multiSelect"].as_bool() == Some(true),
                blocking: true,
                group: (questions.len() > 1).then(|| PromptGroup {
                    id: request.to_owned(),
                    index: index as u32,
                    count: questions.len() as u32,
                }),
            }));
        }
        self.questions.insert(
            request.to_owned(),
            Questions {
                input: input.clone(),
                asked,
                annotations: Map::new(),
                subagent,
            },
        );
        true
    }

    fn cancel(&mut self, request: &str, output: &mut Output) {
        if self.permissions.remove(request).is_some() {
            output.events.push(AgentEvent::PromptCleared {
                key: request.to_owned(),
            });
        }
        if let Some(questions) = self.questions.remove(request) {
            output
                .events
                .extend(
                    (0..questions.asked.len()).map(|index| AgentEvent::PromptCleared {
                        key: format!("{request}#{index}"),
                    }),
                );
        }
    }

    fn response(&mut self, response: &Value, output: &mut Output) {
        let id = text_of(response, "request_id");
        if id.is_empty() {
            self.skipped += 1;
            return;
        }
        // Refused or not, the wait is over; a refusal leaves the list as it was.
        if self
            .refreshing
            .as_ref()
            .is_some_and(|(asked, _)| asked == id)
        {
            self.refreshing = None;
        }
        let body = &response["response"];
        if let Some(commands) = body["commands"].as_array() {
            self.catalogue = Some(catalogue(commands));
        }
        if let Some(models) = body["models"].as_array() {
            self.models = models
                .iter()
                .filter(|model| model["overflow"].as_bool() != Some(true))
                .map(|model| Model {
                    id: text_of(model, "value").to_owned(),
                    label: text_of(model, "displayName").to_owned(),
                })
                .filter(|model| !model.id.is_empty())
                .collect();
        }
        let result = match text_of(response, "subtype") {
            "error" => Err(text_of(response, "error").to_owned()),
            _ => Ok(body.clone()),
        };
        if let (Some(asked), Ok(body)) = (self.switching.remove(id), &result) {
            // The answer names the model an alias stands for, as `system/init` does.
            self.model = Some(body["model"].as_str().map_or(asked, str::to_owned));
        }
        if let (Some(previous), Err(_)) = (self.moding.remove(id), &result) {
            self.mode = previous;
        }
        output.response = Some((id.to_owned(), result));
    }
}

/// `manual` is what the CLI's flag calls the mode it reports as `default`.
fn spelled(mode: &str) -> String {
    match mode {
        "manual" => "default",
        other => other,
    }
    .to_owned()
}

fn said(key: &str, kind: ItemKind, parent: Option<String>) -> ItemStart {
    ItemStart {
        key: key.to_owned(),
        kind,
        headline: match kind {
            ItemKind::Thinking => "Thinking",
            _ => "Answer",
        }
        .into(),
        tool: None,
        parent,
        shell: false,
        input: None,
    }
}

fn finished(key: String, block: Streamed, status: ItemStatus) -> AgentEvent {
    AgentEvent::ItemCompleted(ItemEnd {
        key,
        status,
        headline: match block.kind {
            ItemKind::Thinking => "Thought",
            _ => "Answer",
        }
        .into(),
        input: None,
        output: None,
        text: (!block.text.is_empty()).then_some(block.text),
    })
}

/// The CLI's own words for a failed turn, with what to do when it is signed out.
fn failure(message: &Value) -> AgentEvent {
    let said = message
        .get("result")
        .and_then(Value::as_str)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            let errors: Vec<_> = message["errors"]
                .as_array()?
                .iter()
                .filter_map(Value::as_str)
                .collect();
            (!errors.is_empty()).then(|| errors.join("\n"))
        })
        .unwrap_or_else(|| "Claude could not finish the turn.".into());
    let signed_out = [
        "/login",
        "Not logged in",
        "authentication_error",
        "Invalid API key",
    ]
    .iter()
    .any(|sign| said.contains(sign));
    if signed_out {
        AgentEvent::Error {
            message: format!(
                "Claude is not signed in on this computer. Run `claude auth login` there, then \
                 send the message again. ({said})"
            ),
            code: Some("agentUnavailable".into()),
        }
    } else {
        AgentEvent::Error {
            message: said,
            code: None,
        }
    }
}

/// What "allow for this conversation" may ask the CLI to remember, never written to disk, and
/// each grant in words. Only grants that can be named are taken: rules and folders, not a change
/// of permission mode, and never every shell command.
fn session_rules(suggestions: &Value) -> (Vec<Value>, Vec<String>) {
    let mut kept = Vec::new();
    let mut scope = Vec::new();
    for suggestion in suggestions.as_array().into_iter().flatten() {
        let described: Option<Vec<String>> = match text_of(suggestion, "type") {
            "addRules" if text_of(suggestion, "behavior") == "allow" => suggestion["rules"]
                .as_array()
                .filter(|rules| !rules.is_empty())
                .and_then(|rules| rules.iter().map(describe_rule).collect()),
            "addDirectories" => suggestion["directories"]
                .as_array()
                .filter(|folders| !folders.is_empty())
                .and_then(|folders| {
                    folders
                        .iter()
                        .map(|folder| Some(format!("files under {}", folder.as_str()?)))
                        .collect()
                }),
            _ => None,
        };
        if let Some(described) = described {
            scope.extend(described);
            let mut suggestion = suggestion.clone();
            suggestion["destination"] = "session".into();
            kept.push(suggestion);
        }
    }
    (kept, scope)
}

fn describe_rule(rule: &Value) -> Option<String> {
    let tool = rule["toolName"].as_str()?;
    let shell = matches!(tool, "Bash" | "PowerShell");
    // A scope of nothing but wildcards is every command, however it is spelled.
    let content = rule
        .get("ruleContent")
        .and_then(Value::as_str)
        .filter(|content| {
            !content
                .chars()
                .all(|character| character.is_whitespace() || "*:".contains(character))
        });
    match content {
        Some(content) => Some(format!("{tool}({content})")),
        None if shell => None,
        None => Some(format!("every use of {tool}")),
    }
}
