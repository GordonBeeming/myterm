//! The Codex adapter. It drives `codex app-server`, which speaks JSON-RPC on stdio.
//!
//! The protocol is experimental and changes between versions, so unknown methods, items and
//! fields are ignored rather than treated as errors.

mod skills;
mod translate;

use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, LazyLock, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use super::agent::{
    Agent, AgentEvent, AgentFactory, AgentInfo, AgentSink, Catalogue as Commands, Input, Model,
    StartOptions, Steer,
};
use super::events::Permissions;
use super::images;
use super::protocol::{Decision, ErrorCode, Failure};
use super::rpc::{Client, Incoming, Protocol, Replies};
use super::util::lock;
use super::{environment, process};
use translate::{Output, Translator, RETRY};

const PROBE_TIMEOUT: Duration = Duration::from_secs(10);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
/// Shorter, as a turn is running that the person may want to stop or answer meanwhile.
const STEER_TIMEOUT: Duration = Duration::from_secs(5);
/// How long an availability answer is trusted, so that signing in is noticed without a restart.
const INFO_LIFETIME: Duration = Duration::from_secs(30);
/// Models and their reasoning levels change with the account and the installed version.
const CATALOGUE_LIFETIME: Duration = Duration::from_secs(10 * 60);
/// How long a failed model list is left alone, so that callers do not queue up to repeat it.
const CATALOGUE_RETRY: Duration = Duration::from_secs(60);
const PREFERRED_PROGRAM: &str = "/opt/homebrew/bin/codex";

const NOT_INSTALLED: &str =
    "Codex is not installed on the server. Install it with `brew install --cask codex`.";
const NOT_SIGNED_IN: &str =
    "Codex is not signed in on the server. Run `codex login` in a terminal there.";

pub struct CodexFactory;

static INSTALLED: LazyLock<CodexProgram> = LazyLock::new(|| CodexProgram::with(None, None));

impl AgentFactory for CodexFactory {
    fn name(&self) -> &'static str {
        INSTALLED.name()
    }

    fn info(&self) -> AgentInfo {
        INSTALLED.info()
    }

    fn models(&self) -> Vec<Model> {
        INSTALLED.models()
    }

    fn reasonings(&self) -> Vec<String> {
        INSTALLED.reasonings()
    }

    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        INSTALLED.start(options, events)
    }

    fn probe_catalogue(&self, environment: &BTreeMap<String, String>, folder: &Path) -> Commands {
        INSTALLED.probe_catalogue(environment, folder)
    }
}

#[derive(Clone, Default)]
struct Catalogue {
    models: Vec<Model>,
    /// What each model offers, by id.
    efforts: HashMap<String, Vec<String>>,
}

impl Catalogue {
    /// Every level some model offers: the protocol has one list, and each choice is checked
    /// against its model when it is made.
    fn reasonings(&self) -> Vec<String> {
        let mut all = Vec::<String>::new();
        for model in &self.models {
            for effort in self.efforts.get(&model.id).into_iter().flatten() {
                if !all.contains(effort) {
                    all.push(effort.clone());
                }
            }
        }
        all
    }
}

struct Fetched {
    /// When to ask again.
    until: Instant,
    version: Option<String>,
    catalogue: Catalogue,
}

/// Codex at a known place, or wherever it is installed when none is given.
pub struct CodexProgram {
    program: Option<PathBuf>,
    environment: Option<BTreeMap<String, String>>,
    login_environment: LazyLock<BTreeMap<String, String>>,
    info: Mutex<Option<(Instant, AgentInfo)>>,
    /// Held while `model/list` runs, so that only one app server is started to ask.
    catalogue: Mutex<Option<Fetched>>,
    catalogue_lifetime: Duration,
}

impl CodexProgram {
    pub fn new(program: PathBuf, environment: BTreeMap<String, String>) -> Self {
        Self::with(Some(program), Some(environment))
    }

    fn with(program: Option<PathBuf>, environment: Option<BTreeMap<String, String>>) -> Self {
        Self {
            program,
            environment,
            login_environment: LazyLock::new(environment::login_shell),
            info: Mutex::default(),
            catalogue: Mutex::default(),
            catalogue_lifetime: CATALOGUE_LIFETIME,
        }
    }

    pub fn with_catalogue_lifetime(mut self, lifetime: Duration) -> Self {
        self.catalogue_lifetime = lifetime;
        self
    }

    fn environment(&self) -> &BTreeMap<String, String> {
        self.environment
            .as_ref()
            .unwrap_or_else(|| &self.login_environment)
    }

    fn locate(&self, environment: &BTreeMap<String, String>) -> Option<PathBuf> {
        if let Some(program) = &self.program {
            return Some(program.clone());
        }
        let preferred = Path::new(PREFERRED_PROGRAM);
        if preferred.is_file() {
            return Some(preferred.into());
        }
        std::env::split_paths(environment.get("PATH")?)
            .map(|folder| folder.join("codex"))
            .find(|candidate| candidate.is_file())
    }

    fn run(&self, program: &Path, args: &[&str]) -> Option<process::Output> {
        let mut command = Command::new(program);
        command.args(args).env_clear().envs(self.environment());
        match process::run(&mut command, None, PROBE_TIMEOUT, 8 * 1024) {
            Ok(output) => Some(output),
            Err(error) => {
                log_error!("Could not ask Codex about itself: {error}.");
                None
            }
        }
    }

    fn probe(&self) -> AgentInfo {
        let mut info = AgentInfo {
            agent: "codex".into(),
            available: false,
            version: None,
            problem: None,
        };
        let Some(program) = self.locate(self.environment()) else {
            info.problem = Some(NOT_INSTALLED.into());
            return info;
        };
        info.version = self
            .run(&program, &["--version"])
            .filter(|output| output.status.success())
            .and_then(|output| String::from_utf8(output.stdout).ok())
            .and_then(|text| text.split_whitespace().last().map(str::to_owned));
        if info.version.is_none() {
            info.problem = Some(NOT_INSTALLED.into());
            return info;
        }
        match self.run(&program, &["login", "status"]) {
            Some(output) if output.status.success() => info.available = true,
            Some(_) => info.problem = Some(NOT_SIGNED_IN.into()),
            None => info.problem = Some("Codex did not say whether it is signed in.".into()),
        }
        info
    }

    fn catalogue(&self) -> Catalogue {
        let info = self.info();
        let mut kept = lock(&self.catalogue);
        if let Some(fetched) = kept.as_ref() {
            if fetched.version == info.version && Instant::now() < fetched.until {
                return fetched.catalogue.clone();
            }
        }
        if !info.available {
            return Catalogue::default();
        }
        let (catalogue, lifetime) = match self.list_models() {
            Ok(catalogue) => (catalogue, self.catalogue_lifetime),
            Err(failure) => {
                log_error!("Could not list Codex models: {}", failure.message);
                // An older list is better than none.
                let older = kept.take().map(|fetched| fetched.catalogue);
                (older.unwrap_or_default(), CATALOGUE_RETRY)
            }
        };
        *kept = Some(Fetched {
            until: Instant::now() + lifetime,
            version: info.version,
            catalogue: catalogue.clone(),
        });
        catalogue
    }

    fn list_models(&self) -> Result<Catalogue, Failure> {
        let program = self
            .locate(self.environment())
            .ok_or_else(|| unavailable(NOT_INSTALLED))?;
        let home = self.environment().get("HOME").map(PathBuf::from);
        let folder = home.unwrap_or_else(|| "/".into());
        let client = Client::spawn(Protocol::Codex, &program, &folder, self.environment(), |_| {
            Replies::default()
        })?;
        initialize(&client, REQUEST_TIMEOUT)?;
        let mut catalogue = Catalogue::default();
        let mut cursor = Value::Null;
        loop {
            let page = client.request("model/list", json!({"cursor": cursor}), REQUEST_TIMEOUT)?;
            for model in page["data"].as_array().into_iter().flatten() {
                if model["hidden"].as_bool() == Some(true) {
                    continue;
                }
                let Some(id) = model["model"].as_str().or_else(|| model["id"].as_str()) else {
                    continue;
                };
                catalogue.models.push(Model {
                    id: id.into(),
                    label: model["displayName"].as_str().unwrap_or(id).into(),
                });
                let efforts = model["supportedReasoningEfforts"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|option| option["reasoningEffort"].as_str())
                    .map(str::to_owned)
                    .collect();
                catalogue.efforts.insert(id.into(), efforts);
            }
            match page.get("nextCursor") {
                Some(next) if next.is_string() && *next != cursor => cursor = next.clone(),
                _ => return Ok(catalogue),
            }
        }
    }
}

impl CodexProgram {
    /// Asks a short-lived app server, within the time any other probe is given.
    fn list_skills(
        &self,
        environment: &BTreeMap<String, String>,
        folder: &Path,
    ) -> Result<Commands, Failure> {
        let program = self
            .locate(environment)
            .ok_or_else(|| unavailable(NOT_INSTALLED))?;
        let deadline = Instant::now() + PROBE_TIMEOUT;
        let left = || deadline.saturating_duration_since(Instant::now());
        let client = Client::spawn(Protocol::Codex, &program, folder, environment, |_| Replies::default())?;
        initialize(&client, left())?;
        let answer = client.request("skills/list", skills::params(folder), left())?;
        let mut catalogue = skills::catalogue(&answer);
        skills::add_hints(&mut catalogue, skills::HINT_DEADLINE);
        Ok(catalogue)
    }
}

impl AgentFactory for CodexProgram {
    fn name(&self) -> &'static str {
        "codex"
    }

    fn info(&self) -> AgentInfo {
        if let Some((asked, info)) = &*lock(&self.info) {
            if asked.elapsed() < INFO_LIFETIME {
                return info.clone();
            }
        }
        let info = self.probe();
        *lock(&self.info) = Some((Instant::now(), info.clone()));
        info
    }

    fn models(&self) -> Vec<Model> {
        self.catalogue().models
    }

    fn reasonings(&self) -> Vec<String> {
        self.catalogue().reasonings()
    }

    fn probe_catalogue(&self, environment: &BTreeMap<String, String>, folder: &Path) -> Commands {
        self.list_skills(environment, folder)
            .unwrap_or_else(|failure| Commands::unavailable(failure.message))
    }

    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        let info = self.info();
        if !info.available {
            return Err(unavailable(
                info.problem.as_deref().unwrap_or(NOT_INSTALLED),
            ));
        }
        let program = self
            .locate(&options.environment)
            .ok_or_else(|| unavailable(NOT_INSTALLED))?;
        let translator = Arc::new(Mutex::new(Translator::new(
            options.model.clone(),
            options.reasoning.clone(),
            self.catalogue().efforts,
        )));
        let incoming = {
            let translator = Arc::clone(&translator);
            let events = Arc::clone(&events);
            move |incoming: Incoming| {
                let output = match incoming {
                    Incoming::Message(message) => lock(&translator).message(&message),
                    Incoming::Closed => {
                        events(AgentEvent::Exited);
                        return Replies::default();
                    }
                };
                output.events.into_iter().for_each(|event| events(event));
                if let Some((listing, catalogue)) = output.skills {
                    read_hints(Arc::clone(&translator), listing, catalogue);
                }
                Replies {
                    now: output.replies,
                    later: output.later.map(|ask| (RETRY, ask)),
                }
            }
        };
        let client = Client::spawn(Protocol::Codex, &program, &options.folder, &options.environment, incoming)?;
        initialize(&client, REQUEST_TIMEOUT)?;
        let (approval, sandbox) = thread_policy(options.permissions);
        let mut params = json!({
            "cwd": options.folder,
            "approvalPolicy": approval,
            "sandbox": sandbox,
            // A configured automatic reviewer would answer in the person's place.
            "approvalsReviewer": "user",
        });
        if let Some(model) = &options.model {
            params["model"] = json!(model);
        }
        let method = match &options.session_id {
            Some(thread) => {
                params["threadId"] = json!(thread);
                params["excludeTurns"] = json!(true);
                "thread/resume"
            }
            None => "thread/start",
        };
        let answer = client.request(method, params, REQUEST_TIMEOUT)?;
        let thread = answer["thread"]["id"]
            .as_str()
            .ok_or_else(|| Failure::internal("Codex did not say which thread it opened."))?
            .to_owned();
        let status = {
            let mut translator = lock(&translator);
            let status = translator.opened(&thread, &answer);
            translator.check_settings()?;
            status
        };
        events(status);
        // Asked now, so that it is usually there by the time someone types.
        let ask = lock(&translator).list_skills(&options.folder);
        client.write(ask)?;
        Ok(Box::new(Codex {
            events,
            client,
            translator,
            thread,
            permissions: options.permissions,
        }))
    }
}

fn read_hints(translator: Arc<Mutex<Translator>>, listing: u64, mut catalogue: Commands) {
    let unread = catalogue.clone();
    let worker = Arc::clone(&translator);
    let started = thread::Builder::new()
        .name("codex-catalogue".into())
        .spawn(move || {
            skills::add_hints(&mut catalogue, skills::HINT_DEADLINE);
            lock(&worker).listed(listing, catalogue);
        });
    if let Err(error) = started {
        log_error!("Could not read the skills' argument hints: {error}.");
        lock(&translator).listed(listing, unread);
    }
}

fn unavailable(message: &str) -> Failure {
    Failure::new(ErrorCode::AgentUnavailable, message)
}

fn initialize(client: &Client, limit: Duration) -> Result<(), Failure> {
    client.request(
        "initialize",
        json!({
            "clientInfo": {"name": "myterm", "title": "MyTerm", "version": env!("CARGO_PKG_VERSION")},
            "capabilities": {"experimentalApi": true},
        }),
        limit,
    )?;
    client.notify("initialized")
}

/// The full-access sandbox is chosen only for `full`, which the server offers only when its
/// owner has allowed it, for work that has to write outside the conversation's folder.
fn thread_policy(permissions: Permissions) -> (&'static str, &'static str) {
    match permissions {
        Permissions::Ask => ("on-request", "workspace-write"),
        Permissions::Plan => ("never", "read-only"),
        Permissions::Skip => ("never", "workspace-write"),
        Permissions::Full => ("never", "danger-full-access"),
    }
}

fn turn_policy(permissions: Permissions) -> (&'static str, Value) {
    let (approval, _) = thread_policy(permissions);
    // A turn spells the sandbox differently from a thread.
    let sandbox = match permissions {
        Permissions::Ask | Permissions::Skip => "workspaceWrite",
        Permissions::Plan => "readOnly",
        Permissions::Full => "dangerFullAccess",
    };
    (approval, json!({"type": sandbox}))
}

struct Codex {
    client: Client,
    translator: Arc<Mutex<Translator>>,
    thread: String,
    permissions: Permissions,
    events: AgentSink,
}

impl Codex {
    /// Tells the host and Codex about questions that were given up on.
    fn close(&self, declined: Output) -> Result<(), Failure> {
        for event in declined.events {
            (self.events)(event);
        }
        for reply in declined.replies {
            self.client.write(reply)?;
        }
        Ok(())
    }

    /// Adds the words of an answer to the turn that is running.
    fn add(&self, turn: &str, text: &str) -> Result<(), Failure> {
        self.client.send(
            "turn/steer",
            json!({"threadId": self.thread, "expectedTurnId": turn, "input": images::for_codex(text.into())}),
        )
    }
}

impl Agent for Codex {
    fn process(&self) -> Option<libc::pid_t> {
        self.client.process()
    }

    fn send(&mut self, input: Input) -> Result<(), Failure> {
        let (model, effort) = lock(&self.translator).settings();
        let (approval, sandbox) = turn_policy(self.permissions);
        let mut params = json!({
            "threadId": self.thread,
            "input": images::for_codex(input),
            "approvalPolicy": approval,
            "sandboxPolicy": sandbox,
            "approvalsReviewer": "user",
            "summary": "auto",
        });
        if let Some(model) = model {
            params["model"] = json!(model);
        }
        if let Some(effort) = effort {
            params["effort"] = json!(effort);
        }
        self.client
            .request("turn/start", params, REQUEST_TIMEOUT)
            .map(|_| ())
    }

    fn steer(&mut self, key: &str, input: Input) -> Result<Steer, Failure> {
        let Some(turn) = lock(&self.translator).steering(key) else {
            return Ok(Steer::Refused);
        };
        let params = json!({
            "threadId": self.thread,
            "expectedTurnId": turn,
            "clientUserMessageId": key,
            "input": images::for_codex(input),
        });
        match self.client.ask("turn/steer", params, STEER_TIMEOUT) {
            Ok(Ok(_)) => Ok(Steer::Taken),
            Ok(Err(refusal)) => {
                log_error!("{refusal}");
                lock(&self.translator).not_steered(key);
                Ok(Steer::Refused)
            }
            Err(failure) => {
                // It may have been taken. The turn goes on, and says so or ends without it.
                log_error!("Could not steer Codex: {}", failure.message);
                Ok(Steer::Unanswered)
            }
        }
    }

    fn answer(&mut self, prompt_key: &str, decision: &Decision) -> Result<(), Failure> {
        // Forgotten only once handed over, so that a failure leaves it there to answer again.
        let answered = lock(&self.translator).answer(prompt_key, decision)?;
        let replied = answered.reply.is_some();
        if let Some(reply) = answered.reply {
            self.client.write(reply)?;
        }
        if let Some(text) = answered.message {
            let turn = lock(&self.translator).turn();
            let sent = match turn {
                Some(turn) => self.add(&turn, &text),
                None => self.send(text.as_str().into()),
            };
            match sent {
                // The decision has gone, so only the words that came with it are lost.
                Err(failure) if replied => {
                    log_error!("Could not send Codex a note: {}", failure.message);
                }
                sent => sent?,
            }
        }
        lock(&self.translator).settle(prompt_key, decision);
        Ok(())
    }

    fn decline_question(&mut self, key: &str) -> Result<(), Failure> {
        let declined = lock(&self.translator).decline(key);
        self.close(declined)
    }

    fn interrupt(&mut self) -> Result<(), Failure> {
        // A question the model did not wait on outlives its turn, so stopping has to close it.
        let declined = lock(&self.translator).decline_unblocking();
        self.close(declined)?;
        let Some(turn) = lock(&self.translator).turn() else {
            return Ok(());
        };
        self.client.send(
            "turn/interrupt",
            json!({"threadId": self.thread, "turnId": turn}),
        )
    }

    fn stop_background(&mut self) -> Result<(), Failure> {
        let requests = lock(&self.translator).stop_background();
        for request in requests {
            if request["id"].is_string() {
                self.client.write(request)?;
            } else {
                let method = request["method"].as_str().unwrap_or_default();
                self.client.send(method, request["params"].clone())?;
            }
        }
        Ok(())
    }

    fn set_model(&mut self, model: &str) -> Result<(), Failure> {
        lock(&self.translator).set_model(model)
    }

    fn set_reasoning(&mut self, reasoning: &str) -> Result<(), Failure> {
        lock(&self.translator).set_effort(reasoning)
    }

    fn set_permissions(&mut self, permissions: Permissions) -> Result<(), Failure> {
        self.permissions = permissions;
        Ok(())
    }

    fn catalogue(&self, refresh: bool) -> Commands {
        let (commands, again) = lock(&self.translator).catalogue(refresh);
        if let Some(ask) = again {
            if let Err(failure) = self.client.write(ask) {
                return Commands::unavailable(failure.message);
            }
        }
        commands
    }
}
