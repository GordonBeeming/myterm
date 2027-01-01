use super::*;
use crate::conversation::events::{
    BackgroundKind, BackgroundTask, Choice, DetailFormat, ItemKind, ItemStatus, PromptKind, Status,
    TurnStatus,
};

fn string(v: &Value) -> Option<String> {
    v.as_str().map(String::from)
}
pub(super) fn catalogue(rows: &Value) -> Catalogue {
    let entries = array(rows)
        .iter()
        .filter_map(|r| {
            let name = r["name"].as_str()?.trim_start_matches('/');
            if name.is_empty() || permission_command(name) {
                return None;
            }
            Some(CatalogueEntry {
                name: name.into(),
                trigger: "/".into(),
                kind: if r["_meta"]["path"].is_string() {
                    EntryKind::Skill
                } else {
                    EntryKind::Command
                },
                description: string(&r["description"]),
                argument_hint: string(&r["input"]["hint"]),
                source: match r["_meta"]["scope"].as_str() {
                    Some("bundled") => Some(EntrySource::Builtin),
                    Some("project") => Some(EntrySource::Project),
                    Some("user") => Some(EntrySource::User),
                    Some("plugin") => Some(EntrySource::Plugin),
                    _ => None,
                },
                plugin: string(&r["_meta"]["plugin"]),
                aliases: vec![],
                path: string(&r["_meta"]["path"]),
                enabled: true,
            })
        })
        .collect();
    Catalogue::ready(
        BTreeMap::from([("/".into(), Listing::List)]),
        BTreeMap::new(),
        entries,
    )
}

struct Pending {
    id: Value,
    question: Option<String>,
    labels: BTreeMap<String, String>,
}
pub(super) struct State {
    emit: AgentSink,
    next: i64,
    turn: Option<i64>,
    text: Option<(ItemKind, String, String)>,
    tools: BTreeMap<String, String>,
    prompts: BTreeMap<String, Pending>,
    answers: BTreeMap<String, Value>,
    tasks: BTreeMap<String, BackgroundTask>,
    permissions: Permissions,
    after_plan: Permissions,
    pub approve_all: Option<PathBuf>,
    pub loading: Option<Instant>,
    pub status: Status,
    windows: BTreeMap<String, u64>,
    pub ready: bool,
    pub commands: Option<Catalogue>,
}
impl State {
    pub fn new(emit: AgentSink) -> Self {
        Self {
            emit,
            next: 0,
            turn: None,
            text: None,
            tools: BTreeMap::new(),
            prompts: BTreeMap::new(),
            answers: BTreeMap::new(),
            tasks: BTreeMap::new(),
            permissions: Permissions::Ask,
            after_plan: Permissions::Ask,
            approve_all: None,
            loading: None,
            status: Status::default(),
            windows: BTreeMap::new(),
            ready: false,
            commands: None,
        }
    }
    pub fn configure_models(&mut self, models: &Value) {
        for model in array(&models["availableModels"]) {
            if let (Some(id), Some(window)) = (
                string(&model["modelId"]),
                model["_meta"]["totalContextTokens"].as_u64(),
            ) {
                self.windows.insert(id, window);
            }
        }
        if let Some(id) = self
            .status
            .model
            .clone()
            .or_else(|| string(&models["currentModelId"]))
        {
            self.model(id)
        }
    }

    fn model(&mut self, id: String) {
        if self.status.model.as_ref() != Some(&id) || self.status.context_window.is_none() {
            self.status.context_window = self.windows.get(&id).copied()
        }
        self.status.model = Some(id)
    }

    // An explicit host choice replaces both approval flags. Grok's own plan
    // transitions only change the mode, leaving those flags in effect.
    pub fn applied_policy(&mut self, permissions: Permissions) {
        self.permissions = permissions;
        self.after_plan = match permissions {
            Permissions::Plan => Permissions::Ask,
            other => other,
        };
    }

    pub fn busy(&self) -> bool {
        self.turn.is_some() || !self.tasks.is_empty()
    }

    // A task completion or queued interjection can start a turn without a client request.
    fn unsolicited(&mut self) {
        if self.ready && self.turn.is_none() {
            self.turn = Some(0);
            (self.emit)(AgentEvent::TurnStarted);
        }
    }

    pub fn start(&mut self) -> Result<i64, Failure> {
        if self.turn.is_some() {
            return Err(Failure::new(ErrorCode::Busy, "Grok is already working."));
        }
        // Negative request ids cannot collide with configuration calls on the same connection.
        self.next -= 1;
        self.turn = Some(self.next);
        (self.emit)(AgentEvent::TurnStarted);
        Ok(self.next)
    }
    pub fn receive(&mut self, incoming: Incoming) -> Replies {
        let mut replies = Replies::default();
        let Incoming::Message(m) = incoming else {
            (self.emit)(AgentEvent::Exited);
            return replies;
        };
        let p = &m["params"];
        match m["method"].as_str() {
            None if m["id"] == 0 => {
                self.loading = None;
                self.commands = Some(if m["result"]["commands"].is_array() {
                    catalogue(&m["result"]["commands"])
                } else {
                    Catalogue::unavailable("Grok could not list its commands.")
                });
            }
            None if self.turn.is_some() && m["id"].as_i64() == self.turn => {
                replies.now = self.cancel_prompts();
                self.finish(&m);
            }
            Some("session/update" | "_x.ai/session_notification" | "_x.ai/session/update") => {
                let u = &p["update"];
                if self.turn == Some(0) && u["sessionUpdate"] == "turn_completed" {
                    replies.now = self.cancel_prompts();
                    self.finish(&json!({"result":{"stopReason":u["stop_reason"]}}))
                } else {
                    self.update(u)
                }
            }
            Some("_x.ai/session/steer_settled") => {
                if let Some(key) = string(&p["interjectionId"]) {
                    match p["state"].as_str() {
                        Some("delivered" | "started") => (self.emit)(AgentEvent::Steered { key }),
                        Some("cancelled" | "failed") => (self.emit)(AgentEvent::SteerLost { key }),
                        _ => {}
                    }
                }
            }
            Some("session/request_permission") => {
                self.unsolicited();
                if let Some(response) = self.auto_approval(&m) {
                    replies.now.push(response)
                } else {
                    self.permission(&m)
                }
            }
            Some("_x.ai/exit_plan_mode") => {
                self.unsolicited();
                self.plan_approval(&m)
            }
            Some("_x.ai/ask_user_question") if !array(&p["questions"]).is_empty() => {
                self.unsolicited();
                self.questions(&m)
            }
            Some("_x.ai/task_completed") => self.task(p, false),
            Some("_x.ai/task_backgrounded") => self.task(p, true),
            Some(_) if m.get("id").is_some() => {
                replies.now.push(json!({
                    "jsonrpc": "2.0", "id": m["id"],
                    "error": {"code": -32601, "message": "Unsupported client method"}
                }));
            }
            _ => {}
        }
        replies
    }
    fn auto_approval(&self, m: &Value) -> Option<Value> {
        if self.permissions != Permissions::Full
            || !self.approve_all.as_ref().is_some_and(|path| path.is_file())
        {
            return None;
        }
        let option = array(&m["params"]["options"])
            .iter()
            .find(|row| row["kind"] == "allow_once")?;
        let id = option["optionId"].as_str()?;
        Some(
            json!({"jsonrpc":"2.0","id":m["id"],"result":{"outcome":{"outcome":"selected","optionId":id}}}),
        )
    }

    pub fn cancel_prompts(&mut self) -> Vec<Value> {
        let mut replies = Vec::new();
        for (key, p) in std::mem::take(&mut self.prompts) {
            (self.emit)(AgentEvent::PromptCleared { key: key.clone() });
            if replies.iter().any(|v: &Value| v["id"] == p.id) {
                continue;
            }
            let result = if p.question.is_some() {
                json!({"outcome":"cancelled"})
            } else if key.starts_with("plan:") {
                json!({"outcome":"denied"})
            } else {
                json!({"outcome":{"outcome":"cancelled"}})
            };
            replies.push(json!({"jsonrpc":"2.0","id":p.id,"result":result}));
        }
        self.answers.clear();
        replies
    }

    fn task(&mut self, p: &Value, running: bool) {
        let p = p
            .get("task_snapshot")
            .filter(|s| s.is_object())
            .unwrap_or(p);
        let Some(id) = string(&p["taskId"]).or_else(|| string(&p["task_id"])) else {
            return;
        };
        if running {
            let title = string(&p["description"])
                .or_else(|| string(&p["title"]))
                .unwrap_or_else(|| "Grok task".into());
            let kind = if p["task_type"] == "agent" {
                BackgroundKind::Agent
            } else {
                BackgroundKind::Command
            };
            self.tasks.insert(
                id.clone(),
                BackgroundTask {
                    id,
                    kind,
                    title,
                    started_at: None,
                },
            );
        } else {
            self.tasks.remove(&id);
        }
        self.background()
    }
    fn background(&self) {
        (self.emit)(AgentEvent::Background(
            self.tasks.values().cloned().collect(),
        ))
    }
    pub fn clear_background(&mut self) {
        self.tasks.clear();
        self.background()
    }
    fn finish(&mut self, m: &Value) {
        self.close_text();
        for (key, headline) in std::mem::take(&mut self.tools) {
            (self.emit)(AgentEvent::ItemCompleted(ItemEnd {
                key,
                headline,
                status: ItemStatus::Error,
                input: None,
                output: None,
                text: None,
            }))
        }
        self.turn = None;
        let meta = &m["result"]["_meta"];
        if let Some(used) = meta["totalTokens"].as_u64() {
            self.status.context_used = Some(used)
        }
        if let Some(model) = string(&meta["modelId"]) {
            self.model(model)
        }
        (self.emit)(AgentEvent::Status(self.status.clone()));
        let status = match m["result"]["stopReason"].as_str() {
            Some("end_turn" | "stop_sequence") => TurnStatus::Completed,
            Some("cancelled") => TurnStatus::Interrupted,
            _ => {
                (self.emit)(AgentEvent::Error {
                    message: string(&m["error"]["message"])
                        .unwrap_or_else(|| format!("Grok stopped ({})", m["result"]["stopReason"])),
                    code: None,
                });
                TurnStatus::Failed
            }
        };
        (self.emit)(AgentEvent::TurnCompleted { status })
    }
    fn update(&mut self, u: &Value) {
        if matches!(
            u["sessionUpdate"].as_str(),
            Some(
                "agent_message_chunk"
                    | "agent_thought_chunk"
                    | "tool_call"
                    | "plan"
                    | "turn_started"
            )
        ) {
            self.unsolicited()
        }
        match u["sessionUpdate"].as_str() {
            Some("available_commands_update") => {
                self.commands = Some(catalogue(&u["availableCommands"]))
            }
            Some("config_option_update") => {
                let current = |key: &str| {
                    array(&u["configOptions"])
                        .iter()
                        .find(|o| o["id"] == key)
                        .and_then(|o| string(&o["currentValue"]))
                };
                if let Some(model) = current("model") {
                    self.model(model)
                }
                self.status.reasoning = current("reasoning_effort");
                (self.emit)(AgentEvent::Status(self.status.clone()))
            }
            Some("usage_update") => {
                self.status.context_used = u["used"].as_u64().or(self.status.context_used);
                self.status.context_window = u["size"].as_u64().or(self.status.context_window);
                (self.emit)(AgentEvent::Status(self.status.clone()))
            }
            Some("task_backgrounded") => self.task(u, true),
            Some("task_completed") => self.task(u, false),
            _ if self.turn.is_none() => {}
            Some("current_mode_update")
                if u["currentModeId"] == "default" && self.permissions == Permissions::Plan =>
            {
                self.permissions = self.after_plan;
                (self.emit)(AgentEvent::Permissions(self.permissions))
            }
            Some("current_mode_update") if u["currentModeId"] == "plan" => {
                self.permissions = Permissions::Plan;
                (self.emit)(AgentEvent::Permissions(Permissions::Plan))
            }
            Some("agent_message_chunk" | "agent_thought_chunk") => {
                if let Some(delta) = u["content"]["text"].as_str() {
                    let kind = if u["sessionUpdate"] == "agent_message_chunk" {
                        ItemKind::Text
                    } else {
                        ItemKind::Thinking
                    };
                    if self.text.as_ref().is_some_and(|t| t.0 != kind) {
                        self.close_text()
                    }
                    if self.text.is_none() {
                        self.next -= 1;
                        let key = format!("text{}", self.next);
                        (self.emit)(AgentEvent::ItemStarted(ItemStart {
                            key: key.clone(),
                            kind,
                            headline: String::new(),
                            tool: None,
                            parent: None,
                            shell: false,
                            input: None,
                        }));
                        self.text = Some((kind, key, String::new()))
                    }
                    if let Some((_, key, text)) = &mut self.text {
                        text.push_str(delta);
                        (self.emit)(AgentEvent::ItemDelta {
                            key: key.clone(),
                            text: delta.into(),
                        })
                    }
                }
            }
            Some("tool_call" | "tool_call_update") => self.tool(u),
            Some("plan") => {
                self.close_text();
                self.next -= 1;
                let key = format!("plan{}", self.next);
                let lines = array(&u["entries"])
                    .iter()
                    .filter_map(|step| {
                        let mark = match step["status"].as_str() {
                            Some("completed") => "[x]",
                            Some("in_progress") => "[~]",
                            _ => "[ ]",
                        };
                        Some(format!("{mark} {}", step["content"].as_str()?))
                    })
                    .collect::<Vec<_>>()
                    .join("\n");
                (self.emit)(AgentEvent::ItemStarted(ItemStart {
                    key: key.clone(),
                    kind: ItemKind::Plan,
                    headline: "Plan".into(),
                    tool: None,
                    parent: None,
                    shell: false,
                    input: None,
                }));
                (self.emit)(AgentEvent::ItemCompleted(ItemEnd {
                    key,
                    status: ItemStatus::Ok,
                    headline: "Plan".into(),
                    input: None,
                    output: Some(json!(lines)),
                    text: None,
                }))
            }
            _ => {}
        }
    }
    fn close_text(&mut self) {
        if let Some((_, key, text)) = self.text.take() {
            (self.emit)(AgentEvent::ItemCompleted(ItemEnd {
                key,
                status: ItemStatus::Ok,
                headline: String::new(),
                input: None,
                output: None,
                text: Some(text),
            }))
        }
    }
    fn tool(&mut self, u: &Value) {
        let Some(key) = string(&u["toolCallId"]) else {
            return;
        };
        self.close_text();
        let headline = string(&u["title"])
            .or_else(|| self.tools.get(&key).cloned())
            .unwrap_or_else(|| "Tool".into());
        let input = u.get("rawInput").cloned();
        match self.tools.insert(key.clone(), headline.clone()) {
            None => {
                let tool = string(&u["_meta"]["x.ai/tool"]["name"]).or_else(|| string(&u["kind"]));
                (self.emit)(AgentEvent::ItemStarted(ItemStart {
                    key: key.clone(),
                    kind: ItemKind::Tool,
                    headline: headline.clone(),
                    shell: tool.as_deref() == Some("run_terminal_command")
                        || u["kind"] == "execute",
                    tool,
                    parent: None,
                    input: input.clone(),
                }))
            }
            Some(old) if old != headline => (self.emit)(AgentEvent::ItemHeadline {
                key: key.clone(),
                headline: headline.clone(),
            }),
            _ => {}
        }
        let status = match u["status"].as_str() {
            Some("completed") => ItemStatus::Ok,
            Some("failed") => ItemStatus::Error,
            _ => return,
        };
        self.tools.remove(&key);
        let output = u["rawOutput"]
            .get("output_for_prompt")
            .or_else(|| u.get("content"))
            .or_else(|| u.get("rawOutput"))
            .cloned();
        (self.emit)(AgentEvent::ItemCompleted(ItemEnd {
            key,
            status,
            headline,
            input,
            output,
            text: None,
        }))
    }
    fn plan_approval(&mut self, m: &Value) {
        let key = format!("plan:{}", m["id"]);
        self.prompts.insert(
            key.clone(),
            Pending {
                id: m["id"].clone(),
                question: None,
                labels: BTreeMap::new(),
            },
        );
        let options = [("allow", "Approve plan"), ("deny", "Revise plan")]
            .into_iter()
            .map(|(id, label)| Choice {
                id: id.into(),
                label: label.into(),
                description: None,
                preview: None,
            })
            .collect();
        (self.emit)(AgentEvent::PromptRequested(PromptAsk {
            key,
            kind: PromptKind::Permission,
            title: "Let Grok implement this plan?".into(),
            detail: string(&m["params"]["planContent"]),
            detail_format: Some(DetailFormat::Markdown),
            command: None,
            options,
            multi: false,
            blocking: true,
            group: None,
        }))
    }
    fn permission(&mut self, m: &Value) {
        let p = &m["params"];
        let tool = &p["toolCall"];
        let key = format!("permission:{}", m["id"]);
        let mut labels = BTreeMap::new();
        let mut options = vec![];
        for o in array(&p["options"]) {
            let id = match o["kind"].as_str() {
                Some("allow_once") => "allow",
                // A persistent rule would outlive MyTerm's conversation-only grant.
                Some("allow_always") if o["optionId"] == "allow_session" => "allowSession",
                Some("reject_once") => "deny",
                _ => continue,
            };
            let Some(value) = string(&o["optionId"]) else {
                continue;
            };
            labels.insert(id.to_owned(), value);
            options.push(Choice {
                id: id.into(),
                label: string(&o["name"]).unwrap_or_else(|| id.into()),
                description: None,
                preview: None,
            })
        }
        if !labels.contains_key("deny") {
            options.push(Choice {
                id: "deny".into(),
                label: "Deny".into(),
                description: None,
                preview: None,
            });
        }
        self.prompts.insert(
            key.clone(),
            Pending {
                id: m["id"].clone(),
                question: None,
                labels,
            },
        );
        (self.emit)(AgentEvent::PromptRequested(PromptAsk {
            key,
            kind: PromptKind::Permission,
            title: string(&tool["title"]).unwrap_or_else(|| "Allow Grok to use this tool?".into()),
            detail: tool.get("rawInput").map(Value::to_string),
            detail_format: None,
            command: string(&tool["rawInput"]["command"]),
            options,
            multi: false,
            blocking: true,
            group: None,
        }))
    }
    fn questions(&mut self, m: &Value) {
        let rows = array(&m["params"]["questions"]);
        let id = &m["id"];
        for (i, q) in rows.iter().enumerate() {
            let key = format!("question:{id}:{i}");
            let title = string(&q["question"]).unwrap_or_else(|| "Grok asks".into());
            let options: Vec<_> = array(&q["options"])
                .iter()
                .enumerate()
                .filter_map(|(n, o)| {
                    Some(Choice {
                        id: n.to_string(),
                        label: string(&o["label"])?,
                        description: string(&o["description"]),
                        preview: None,
                    })
                })
                .collect();
            let labels = options
                .iter()
                .map(|o| (o.id.clone(), o.label.clone()))
                .collect();
            self.prompts.insert(
                key.clone(),
                Pending {
                    id: id.clone(),
                    question: Some(title.clone()),
                    labels,
                },
            );
            let group = (rows.len() > 1).then(|| PromptGroup {
                id: id.to_string(),
                index: i as u32,
                count: rows.len() as u32,
            });
            (self.emit)(AgentEvent::PromptRequested(PromptAsk {
                key,
                kind: PromptKind::Question,
                title,
                detail: None,
                detail_format: None,
                command: None,
                options,
                multi: q["multiSelect"] == true,
                blocking: true,
                group,
            }))
        }
    }
    pub fn answer(&mut self, key: &str, d: &Decision) -> Result<Option<Value>, Failure> {
        let Pending {
            id,
            question,
            labels,
        } = self.prompts.remove(key).ok_or_else(|| {
            Failure::new(
                ErrorCode::Resolved,
                "Grok is no longer waiting for this answer.",
            )
        })?;
        let result = if key.starts_with("plan:") {
            if d.choice.as_deref() == Some("allow") {
                json!({"outcome":"approved"})
            } else {
                json!({"outcome":"denied","feedback":d.message})
            }
        } else if let Some(title) = question {
            let mut values = Vec::new();
            for choice in d.choices.iter().flatten() {
                if let Some(label) = labels.get(choice) {
                    let note = d.notes.as_ref().and_then(|n| n.get(choice));
                    values.push(note.map_or_else(|| label.clone(), |n| format!("{label}: {n}")))
                }
            }
            if let Some(text) = &d.text {
                values.push(text.clone())
            }
            let group = id.to_string();
            self.answers
                .entry(group.clone())
                .or_insert_with(|| json!({}))[title] = json!(values);
            if self.prompts.values().any(|p| p.id == id) {
                return Ok(None);
            }
            json!({"outcome":"accepted","answers":self.answers.remove(&group)})
        } else {
            let selected = d.choice.as_ref().and_then(|s| labels.get(s));
            let outcome = match selected {
                Some(value) => json!({"outcome":"selected","optionId":value}),
                None => json!({"outcome":"cancelled"}),
            };
            json!({"outcome":outcome})
        };
        Ok(Some(json!({"jsonrpc":"2.0","id":id,"result":result})))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::{self, Receiver};

    fn state() -> (State, Receiver<AgentEvent>) {
        let (tx, rx) = mpsc::channel();
        let mut state = State::new(Arc::new(move |e| tx.send(e).unwrap()));
        state.ready = true;
        (state, rx)
    }
    fn update(s: &mut State, update: Value) {
        s.receive(Incoming::Message(
            json!({"method":"session/update","params":{"update":update}}),
        ));
    }
    fn permission() -> Value {
        json!({"id":0,"method":"session/request_permission","params":{"toolCall":{"title":"Edit file"},"options":[
        {"kind":"allow_once","optionId":"once"},
        {"kind":"allow_always","optionId":"save_project"},
        {"kind":"allow_always","optionId":"yolo"},
        {"kind":"reject_once","optionId":"reject"}
        ]}})
    }

    #[test]
    fn permanent_grants_are_never_presented_as_session_grants() {
        let (mut s, events) = state();
        s.receive(Incoming::Message(permission()));
        let prompt = events
            .try_iter()
            .find_map(|e| {
                if let AgentEvent::PromptRequested(p) = e {
                    Some(p)
                } else {
                    None
                }
            })
            .unwrap();
        assert_eq!(
            prompt.options.iter().map(|c| &*c.id).collect::<Vec<_>>(),
            ["allow", "deny"]
        );
        let response = s
            .answer(
                &prompt.key,
                &Decision {
                    choice: Some("allow".into()),
                    ..Default::default()
                },
            )
            .unwrap()
            .unwrap();
        assert_eq!(
            response["result"]["outcome"],
            json!({"outcome":"selected","optionId":"once"})
        );
        assert_eq!(response["id"], 0);
    }

    #[test]
    fn full_access_also_requires_a_live_approve_all_marker() {
        let (mut s, _events) = state();
        let marker = tempfile::NamedTempFile::new().unwrap();
        s.approve_all = Some(marker.path().into());
        assert!(s.auto_approval(&permission()).is_none());
        s.permissions = Permissions::Full;
        let replies = s.receive(Incoming::Message(permission()));
        assert_eq!(replies.now[0]["result"]["outcome"]["optionId"], "once");
        drop(marker);
        assert!(s.auto_approval(&permission()).is_none());
    }

    #[test]
    fn cancelling_closes_each_open_request_once() {
        let (mut s, _events) = state();
        let turn = s.start().unwrap();
        s.receive(Incoming::Message(permission()));
        s.receive(Incoming::Message(json!({"id":1,"method":"_x.ai/ask_user_question","params":{"questions":[{"question":"A"},{"question":"B"}]}})));
        let replies = s.receive(Incoming::Message(
            json!({"id":turn,"result":{"stopReason":"cancelled"}}),
        ));
        assert_eq!(replies.now.len(), 2);
        assert_eq!(replies.now[0]["result"]["outcome"]["outcome"], "cancelled");
        assert!(s.cancel_prompts().is_empty());
        assert!(!s.busy());
    }

    #[test]
    fn grouped_questions_use_labels_and_free_text_in_one_reply() {
        let (mut s, _events) = state();
        s.receive(Incoming::Message(json!({"id":1,"method":"_x.ai/ask_user_question","params":{"questions":[{"question":"Colour?","options":[{"label":"Red"},{"label":"Blue"}]},{"question":"Why?"}]}})));
        let answer = Decision {
            choices: Some(vec!["1".into()]),
            ..Default::default()
        };
        assert!(s.answer("question:1:0", &answer).unwrap().is_none());
        let answer = Decision {
            text: Some("Sky".into()),
            ..Default::default()
        };
        let r = s.answer("question:1:1", &answer).unwrap().unwrap();
        assert_eq!(
            r["result"],
            json!({"outcome":"accepted","answers":{"Colour?":["Blue"],"Why?":["Sky"]}})
        );
    }

    #[test]
    fn leaving_agent_plan_mode_restores_the_underlying_approval_policy() {
        for policy in [Permissions::Full, Permissions::Skip, Permissions::Ask] {
            let (mut s, events) = state();
            s.applied_policy(policy);
            s.start().unwrap();
            for mode in ["plan", "plan", "default"] {
                update(
                    &mut s,
                    json!({"sessionUpdate":"current_mode_update","currentModeId":mode}),
                );
            }
            assert_eq!(s.permissions, policy);
            assert!(
                matches!(events.try_iter().last(), Some(AgentEvent::Permissions(p)) if p == policy)
            );
        }
    }

    #[test]
    fn plan_decision_and_mode_change_are_separate() {
        let (mut s, events) = state();
        s.applied_policy(Permissions::Plan);
        s.receive(Incoming::Message(
            json!({"id":8,"method":"_x.ai/exit_plan_mode","params":{"planContent":"Plan"}}),
        ));
        let response = s
            .answer(
                "plan:8",
                &Decision {
                    choice: Some("allow".into()),
                    ..Default::default()
                },
            )
            .unwrap()
            .unwrap();
        assert_eq!(response["result"]["outcome"], "approved");
        assert_eq!(s.permissions, Permissions::Plan);
        update(
            &mut s,
            json!({"sessionUpdate":"current_mode_update","currentModeId":"default"}),
        );
        assert!(events
            .try_iter()
            .any(|e| matches!(e, AgentEvent::Permissions(Permissions::Ask))));
    }

    #[test]
    fn streamed_items_close_once_and_status_survives_config_updates() {
        let (mut s, events) = state();
        let turn = s.start().unwrap();
        update(
            &mut s,
            json!({"sessionUpdate":"usage_update","size":12345,"used":30}),
        );
        update(
            &mut s,
            json!({"sessionUpdate":"config_option_update","configOptions":[{"id":"reasoning_effort","currentValue":"low"}]}),
        );
        for chunk in ["first", " second"] {
            update(
                &mut s,
                json!({"sessionUpdate":"agent_message_chunk","content":{"text":chunk}}),
            )
        }
        update(
            &mut s,
            json!({"sessionUpdate":"tool_call","toolCallId":"a","title":"read"}),
        );
        update(
            &mut s,
            json!({"sessionUpdate":"tool_call_update","toolCallId":"a","status":"completed","content":[]}),
        );
        s.receive(Incoming::Message(
            json!({"id":turn,"result":{"stopReason":"end_turn","_meta":{"totalTokens":54}}}),
        ));
        let done: Vec<_> = events
            .try_iter()
            .filter_map(|e| {
                if let AgentEvent::ItemCompleted(item) = e {
                    Some(item)
                } else {
                    None
                }
            })
            .collect();
        assert_eq!(done.len(), 2);
        assert_eq!(done[0].text.as_deref(), Some("first second"));
        assert_eq!(done[1].headline, "read");
        assert_eq!(s.status.context_window, Some(12345));
        assert_eq!(s.status.context_used, Some(54));
        assert_eq!(s.status.reasoning.as_deref(), Some("low"));
    }

    #[test]
    fn a_queued_steer_can_start_and_complete_a_turn_without_an_rpc() {
        let (mut s, events) = state();
        for status in ["queued_for_next_turn", "started"] {
            s.receive(Incoming::Message(json!({"method":"_x.ai/session/steer_settled","params":{"state":status,"interjectionId":"key"}})));
        }
        assert!(matches!(events.try_recv(),Ok(AgentEvent::Steered{key}) if key=="key"));
        update(
            &mut s,
            json!({"sessionUpdate":"agent_message_chunk","content":{"text":"hello"}}),
        );
        assert!(s.busy());
        update(
            &mut s,
            json!({"sessionUpdate":"turn_completed","stop_reason":"end_turn"}),
        );
        assert!(!s.busy());
        assert!(events.try_iter().any(|e| matches!(
            e,
            AgentEvent::TurnCompleted {
                status: TurnStatus::Completed
            }
        )));
    }

    #[test]
    fn tracks_background_tasks_until_their_snapshot_completes() {
        let (mut s, _events) = state();
        update(
            &mut s,
            json!({"sessionUpdate":"task_backgrounded","task_id":"b","description":"Build"}),
        );
        assert!(s.busy());
        update(
            &mut s,
            json!({"sessionUpdate":"task_completed","task_snapshot":{"task_id":"b"}}),
        );
        assert!(!s.busy());
    }

    #[test]
    fn commands_keep_the_native_slash_and_hide_permission_bypasses() {
        let c = catalogue(
            &json!([{"name":"compact"},{"name":"always-approve"},{"name":"yolo"},{"name":"review","_meta":{"scope":"user","path":"/skills/review/SKILL.md"}}]),
        );
        assert_eq!(c.total, 2);
        assert_eq!(c.entries[1].kind, EntryKind::Skill);
        assert_eq!(c.entries[1].trigger, "/");
        assert_eq!(c.entries[1].source, Some(EntrySource::User));
    }
}
