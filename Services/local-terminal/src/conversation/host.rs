//! Every conversation, the log behind them and the clients listening.
//!
//! Each conversation has one actor thread, which is the only writer of its events and its state.

mod actor;
mod catalogue;
pub(crate) mod older;
mod peer;
mod recovery;

use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::DirBuilder;
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::UnixStream;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use super::images;
use super::agent::{AgentFactory, AgentInfo};
use super::claude::ClaudeFactory;
use super::codex::CodexFactory;
use super::events::{Event, EventBody, Permissions, State, Summary, WaitingFor};
use super::fanout::Hub;
use super::grok::GrokFactory;
use super::open::Shims;
use super::processes::{self, Started};
use super::protocol::{self, kind, ErrorCode, Failure};
use super::setup;
use super::store::{Detail, Log, Record, Request, Store, MAX_DETAIL, MAX_EVENT};
use super::supervisor;
use super::util::{self, lock};

/// The most answer text one delta carries.
pub(crate) const DELTA_LIMIT: usize = 16 * 1024;

pub(crate) use actor::{Change, Command, Reply};

/// Where a frontend says which build of the server it is.
const BUILD_FILE: &str = "conversations.build";
const MARKER: &str = "conversations.enabled";
/// Present beside the socket while the app's setting allows full access.
const FULL_ACCESS_MARKER: &str = "conversations.full-access";
/// Present while full access is also to answer for the person's own hooks and rules.
const APPROVE_ALL_MARKER: &str = "conversations.approve-all";

pub struct Config {
    pub state_directory: PathBuf,
    /// What agents and the setup script start with.
    pub environment: BTreeMap<String, String>,
    /// Where the socket is. Holds the marker that keeps the host running and the app's setup
    /// script setting.
    pub socket_directory: Option<PathBuf>,
    /// Where the server keeps the images clients send it. Only these can come with a message
    /// from another computer.
    pub uploads_directory: Option<PathBuf>,
    /// Wins over every file that names a setup script.
    pub setup_script: Option<PathBuf>,
    /// How often an unused host checks whether to exit.
    pub retire_interval: Duration,
    pub agents: Vec<Arc<dyn AgentFactory>>,
    pub max_live_agents: usize,
    pub idle_timeout: Duration,
    pub setup_timeout: Duration,
    /// How long after the log refused a write before it is tried again.
    pub retry_after: Duration,
    /// Bytes free where a path is kept, or nothing when that cannot be told.
    pub free_space: Box<dyn Fn(&Path) -> Option<u64> + Send + Sync>,
    /// How often a busy conversation looks at how much space is left.
    pub space_interval: Duration,
    /// How long an answer given between turns holds its conversation for the turn it may start.
    pub turn_start_grace: Duration,
    /// Slow requests (create, options, folders) worked on at once, in all and for one client.
    pub max_background: usize,
    pub max_background_per_client: usize,
    /// How long a conversation with nothing to do keeps its thread.
    pub actor_linger: Duration,
    /// How long after an agent is cut off each try at resuming it waits. As many tries as
    /// delays, then it is left for a person.
    pub resume_delays: Vec<Duration>,
    /// Below this many bytes free, a resume waits rather than being tried.
    pub resume_space_floor: u64,
    /// How long a hello waits for the agents to say whether they can run.
    pub probe_wait: Duration,
    /// How long a request for what can be typed waits before answering "loading".
    pub catalogue_wait: Duration,
    /// How long one fetch waits for a busy conversation to answer for its agent.
    pub catalogue_deadline: Duration,
    /// Whether an accepted peer is this server's frontend rather than a client.
    /// What told this program from another when it started, to notice that it has been replaced.
    pub build_line: Option<Vec<u8>>,
    pub is_frontend: Box<dyn Fn(&UnixStream) -> bool + Send + Sync>,
    /// Checks that whoever answers for an older host is this server's own program.
    pub authenticate_host: Box<super::link::Authenticate>,
    /// The release this is, for newer ones to name.
    pub version: Option<String>,
    /// Which log it keeps. Only tests stand in for a release that has the first.
    pub log: Log,
    /// How often older hosts are looked at.
    pub move_interval: Duration,
    /// How long a conversation must have been quiet before it is taken from an older host.
    pub move_quiet: Duration,
    /// Ends an agent left running by a host that has gone.
    pub end_agents: Box<EndAgents>,
    /// Told after each step of a move, for tests that end the process there.
    pub after_step: Option<Box<dyn Fn(&str) + Send + Sync>>,
}

type EndAgents = dyn Fn(&str, Option<Started>) -> std::io::Result<()> + Send + Sync;

impl Config {
    pub fn new(state_directory: PathBuf, environment: BTreeMap<String, String>) -> Self {
        Self {
            state_directory,
            environment,
            socket_directory: None,
            uploads_directory: None,
            setup_script: None,
            retire_interval: Duration::from_secs(60),
            agents: vec![Arc::new(ClaudeFactory), Arc::new(CodexFactory), Arc::new(GrokFactory)],
            max_live_agents: 16,
            idle_timeout: Duration::from_secs(30 * 60),
            setup_timeout: Duration::from_secs(20),
            retry_after: Duration::from_secs(5),
            free_space: Box::new(util::free_space),
            space_interval: Duration::from_secs(30),
            turn_start_grace: Duration::from_secs(10),
            max_background: 32,
            max_background_per_client: 8,
            actor_linger: Duration::from_secs(60),
            resume_delays: [5, 30, 120].map(Duration::from_secs).into(),
            resume_space_floor: 500_000_000,
            probe_wait: Duration::from_secs(1),
            catalogue_wait: Duration::from_secs(8),
            catalogue_deadline: Duration::from_secs(20),
            build_line: std::env::current_exe()
                .and_then(|program| supervisor::build_line(&program))
                .map_err(|error| log_error!("Could not identify this server's build: {error}."))
                .ok(),
            is_frontend: Box::new(peer::runs_this_executable),
            authenticate_host: Box::new(|stream| {
                peer::runs_this_executable(stream)
                    .then_some(())
                    .ok_or_else(|| std::io::ErrorKind::PermissionDenied.into())
            }),
            version: None,
            log: Log::default(),
            move_interval: Duration::from_secs(1),
            move_quiet: Duration::from_secs(30),
            end_agents: Box::new(processes::end_agents),
            after_step: None,
        }
    }
}

impl Config {
    /// Whether another build than this one is wanted.
    fn is_replaced(&self) -> bool {
        let (Some(directory), Some(own)) = (&self.socket_directory, &self.build_line) else {
            return false;
        };
        // A missing, unreadable or half-written file says nothing about a new build.
        std::fs::read(directory.join(BUILD_FILE))
            .is_ok_and(|current| is_build_line(&current) && current != *own)
    }
}

const FAILED: &str = "MyTerm had a problem with this conversation, so its agent was stopped.";

pub(crate) struct Core {
    pub store: Store,
    pub hub: Hub,
    /// Frames waiting for the change they describe to be committed.
    held: Option<Vec<Held>>,
    /// Set once the host has decided to go, so that nothing new is accepted and then lost.
    pub leaving: bool,
    /// The answers still being written, by conversation and item, for whoever subscribes midway.
    streaming: HashMap<String, HashMap<String, String>>,
    /// The conversations whose agents have work running in the background.
    pub background: HashSet<String>,
    /// States that were shown but that the log has yet to take, by conversation.
    unsaved: HashMap<String, State>,
    /// The conversations that hosts of earlier releases still have.
    pub older: HashMap<String, older::Held>,
    /// The last event each client has had of a conversation it follows on an older host.
    pub followed: HashMap<(u64, String), u64>,
}

enum Held {
    Event(String, Vec<u8>),
    Summary(Vec<u8>),
}

impl Core {
    /// Makes every write `work` makes or none of them, and tells clients only afterwards.
    pub fn atomically<T>(
        &mut self,
        work: impl FnOnce(&mut Self) -> Result<T, Failure>,
    ) -> Result<T, Failure> {
        if self.held.is_some() {
            return work(self);
        }
        self.store.begin()?;
        self.held = Some(Vec::new());
        let result = work(self).and_then(|value| self.store.commit().map(|()| value));
        let held = self.held.take().unwrap_or_default();
        match &result {
            Ok(_) => held.into_iter().for_each(|held| self.publish(held)),
            Err(_) => self.store.rollback(),
        }
        result
    }

    fn publish(&mut self, held: Held) {
        match &mut self.held {
            Some(waiting) => waiting.push(held),
            None => match held {
                Held::Event(conversation, frames) => self.hub.publish(&conversation, &frames),
                Held::Summary(frames) => self.hub.publish_list(&frames),
            },
        }
    }

    /// Stores an event and pushes it to subscribers, under the one lock that also flips a
    /// subscriber to live, so none is missed or sent twice.
    pub fn append(&mut self, conversation: &str, body: EventBody) -> Result<u64, Failure> {
        if let EventBody::ItemCompleted { item, .. } = &body {
            if let Some(answers) = self.streaming.get_mut(conversation) {
                answers.remove(item);
            }
        }
        let logs_state = matches!(body, EventBody::StateChanged { .. });
        let event = Event::now(body).map_err(|_| unencodable())?;
        let seq = self.store.append(conversation, &event)?;
        if logs_state {
            self.unsaved.remove(conversation);
        }
        self.push(conversation, Some(seq), &event);
        Ok(seq)
    }

    /// Shows a state the log will not take now, to whoever is watching and whoever looks later.
    pub fn show_unsaved(&mut self, record: &Record, state: State) -> Result<(), Failure> {
        let mut shown = record.clone();
        shown.summary.state = state.clone();
        self.unsaved.insert(shown.summary.id.clone(), state.clone());
        self.push_summary(&shown);
        self.live(&shown.summary.id, EventBody::StateChanged { state })
    }

    /// Shows the state the log has again, if something else was shown since.
    pub fn show_saved(&mut self, record: &Record) -> Result<(), Failure> {
        if self.unsaved.remove(&record.summary.id).is_none() {
            return Ok(());
        }
        self.push_summary(record);
        let state = record.summary.state.clone();
        self.live(&record.summary.id, EventBody::StateChanged { state })
    }

    /// The frames that bring someone who has just read the log up to a state it does not have.
    pub fn unsaved_state(&self, conversation: &str) -> Result<Option<Vec<u8>>, Failure> {
        let Some(state) = self.unsaved.get(conversation).cloned() else {
            return Ok(None);
        };
        let event = event(EventBody::StateChanged { state })?;
        let body = json!({"conversation": conversation, "event": event.raw()});
        protocol::encode(kind::EVENT, &body).map(Some)
    }

    /// Shows that a conversation whose thread failed has stopped, and gives back what it was
    /// last shown to be doing.
    fn show_failed(&mut self, conversation: &str) -> Result<State, Failure> {
        // It may have failed part way through a write, which would hold back everyone's events.
        if self.held.take().is_some() {
            self.store.rollback();
        }
        let record = self.store.record(conversation)?;
        let last = self.unsaved.get(conversation).cloned();
        self.show_unsaved(&record, State::waiting(WaitingFor::Message, None))?;
        Ok(last.unwrap_or(record.summary.state))
    }

    fn close_failed(
        &mut self,
        conversation: &str,
        last: State,
        delays: &[Duration],
    ) -> Result<(), Failure> {
        let mut record = self.store.record(conversation)?;
        record.summary.state = last;
        let closed = self
            .store
            .atomically(|| recovery::close(&self.store, delays, record, FAILED, true))?;
        self.unsaved.remove(conversation);
        for (seq, event) in &closed.events {
            self.push(conversation, Some(*seq), event);
        }
        self.push_summary(&closed.record);
        Ok(())
    }

    /// Sends a piece of an answer and remembers the answer so far.
    pub fn stream(&mut self, conversation: &str, body: EventBody) -> Result<(), Failure> {
        if let EventBody::ItemDelta { item, offset, text } = &body {
            let answers = self.streaming.entry(conversation.to_owned()).or_default();
            let so_far = answers.entry(item.clone()).or_default();
            // Past what a completed item can hold, there is no whole answer left to offer.
            if so_far.len() as u64 == *offset && so_far.len() + text.len() <= MAX_EVENT {
                so_far.push_str(text);
            } else {
                answers.remove(item);
            }
        }
        self.live(conversation, body)
    }

    /// One delta from the start for each answer being written, split so that each fits a frame.
    pub fn answers_so_far(&self, conversation: &str) -> Result<Vec<Vec<u8>>, Failure> {
        let mut frames = Vec::new();
        for (item, so_far) in self.streaming.get(conversation).into_iter().flatten() {
            let mut offset = 0;
            while offset < so_far.len() {
                let piece = util::prefix(&so_far[offset..], DELTA_LIMIT);
                let delta = event(EventBody::ItemDelta {
                    item: item.clone(),
                    offset: offset as u64,
                    text: piece.to_owned(),
                })?;
                offset += piece.len();
                frames.push(protocol::encode(
                    kind::EVENT,
                    &json!({"conversation": conversation, "event": delta.raw()}),
                )?);
            }
        }
        Ok(frames)
    }

    /// Pushes an event that is never stored.
    pub fn live(&mut self, conversation: &str, body: EventBody) -> Result<(), Failure> {
        let event = event(body)?;
        self.push(conversation, None, &event);
        Ok(())
    }

    fn push(&mut self, conversation: &str, seq: Option<u64>, event: &Event) {
        let mut body = json!({"conversation": conversation, "event": event.raw()});
        if let Some(seq) = seq {
            body["seq"] = seq.into();
        }
        match protocol::encode(kind::EVENT, &body) {
            Ok(frames) => self.publish(Held::Event(conversation.to_owned(), frames)),
            Err(failure) => log_error!("Could not send a conversation event: {}", failure.message),
        }
    }

    pub fn save(&mut self, record: &Record) -> Result<(), Failure> {
        self.store.save(record)?;
        self.push_summary(record);
        Ok(())
    }

    fn push_summary(&mut self, record: &Record) {
        match protocol::encode(kind::LIST_UPDATE, &json!({"summary": record.summary})) {
            Ok(frames) => self.publish(Held::Summary(frames)),
            Err(failure) => {
                log_error!("Could not send a conversation summary: {}", failure.message)
            }
        }
    }
}

fn event(body: EventBody) -> Result<Event, Failure> {
    Event::new(body).map_err(|_| unencodable())
}

fn unencodable() -> Failure {
    Failure::internal("A conversation event could not be encoded.")
}

struct Actor {
    commands: Sender<Command>,
    thread: JoinHandle<()>,
}

/// A request's client and id.
type RequestKey = (String, String);

pub(crate) struct Claim {
    host: Arc<Host>,
    key: RequestKey,
}

impl Drop for Claim {
    fn drop(&mut self) {
        let (claims, changed) = &self.host.claims;
        lock(claims).remove(&self.key);
        changed.notify_all();
    }
}

pub struct Host {
    pub(crate) config: Config,
    pub(crate) core: Mutex<Core>,
    actors: Mutex<HashMap<String, Actor>>,
    /// Conversations with a running agent, and since when each has had nothing to do.
    live: Mutex<HashMap<String, Option<Instant>>>,
    /// Requests being acted on, by client and id, with what each one asks.
    claims: (Mutex<HashMap<RequestKey, String>>, Condvar),
    pub(crate) background: Arc<AtomicUsize>,
    /// What each agent last said about itself, and which are being asked now.
    catalogues: catalogue::Catalogues,
    probes: (Mutex<Probes>, Condvar),
    pub(crate) shims: Shims,
    stopping: AtomicBool,
    older: older::Registry,
    /// The conversations this host has started an agent for itself. Held while an agent that an
    /// earlier host may have left is dealt with.
    started: Mutex<HashSet<String>>,
}

#[derive(Default)]
struct Probes {
    known: HashMap<&'static str, AgentInfo>,
    running: HashSet<&'static str>,
}

impl Host {
    pub fn new(config: Config) -> Result<Arc<Self>, Failure> {
        DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&config.state_directory)
            .map_err(|error| {
                Failure::internal(format!("Could not create the state folder: {error}."))
            })?;
        let mut store = Store::open_log(&config.state_directory, config.log)?;
        let found = match config.log {
            Log::First => {
                recovery::run(&mut store, &config.resume_delays)?;
                older::Found::default()
            }
            Log::Second => older::start(&config, &mut store)?,
        };
        let slot: Arc<Mutex<Weak<Host>>> = Arc::default();
        let report = Arc::clone(&slot);
        let shims = Shims::new(move |conversation, url| {
            lock(&report)
                .upgrade()
                .is_some_and(|host| host.open(conversation, url))
        })
        .map_err(|error| Failure::internal(format!("Could not set up page opening: {error}.")))?;
        let host = Arc::new(Self {
            config,
            core: Mutex::new(Core {
                store,
                hub: Hub::default(),
                held: None,
                leaving: false,
                streaming: HashMap::new(),
                background: HashSet::new(),
                unsaved: HashMap::new(),
                older: found.held,
                followed: HashMap::new(),
            }),
            actors: Mutex::default(),
            live: Mutex::default(),
            claims: Default::default(),
            background: Arc::default(),
            catalogues: Default::default(),
            probes: Default::default(),
            shims,
            stopping: AtomicBool::new(false),
            older: older::Registry::default(),
            started: Mutex::default(),
        });
        host.keep_older(found.hosts);
        *lock(&slot) = Arc::downgrade(&host);
        // Asked early, so the first hello usually has the answer.
        host.probe();
        host.wake_waiting()?;
        if host.config.log == Log::Second {
            host.end_left_agents();
        }
        host.watch_older()?;
        Ok(host)
    }

    /// Makes sure that no agent from before this host still runs for a conversation: two would
    /// work in one folder, and on one session. Then records that one is about to start.
    pub(crate) fn expect_agent(&self, conversation: &str) -> Result<(), Failure> {
        let mut started = lock(&self.started);
        self.end_left_agent(conversation)?;
        lock(&self.core).store.expect_agent(conversation, None)?;
        started.insert(conversation.to_owned());
        Ok(())
    }

    fn end_left_agent(&self, conversation: &str) -> Result<(), Failure> {
        let Some(known) = lock(&self.core).store.expected_agent(conversation)? else {
            return Ok(());
        };
        (self.config.end_agents)(conversation, known).map_err(|error| {
            log_error!("Conversation {conversation}: an earlier agent may still run: {error}");
            Failure::new(
                ErrorCode::AgentUnavailable,
                "An agent from before the server restarted may still be working on this \
                 conversation, and it could not be stopped. Restart the computer if this goes on.",
            )
        })?;
        lock(&self.core).store.forget_agent(conversation)
    }

    /// Ends what earlier hosts left running, also for conversations nobody opens: nobody sees
    /// what such an agent does.
    fn end_left_agents(self: &Arc<Self>) {
        let host = Arc::clone(self);
        let spawned = thread::Builder::new()
            .name("conversation-left".into())
            .spawn(move || {
                while !host.stopping.load(Ordering::SeqCst) {
                    match host.end_known_agents() {
                        Ok(true) => return,
                        Ok(false) => {}
                        Err(failure) => {
                            log_error!("Could not look for earlier agents: {}", failure.message)
                        }
                    }
                    let next = Instant::now() + host.config.retry_after;
                    while Instant::now() < next && !host.stopping.load(Ordering::SeqCst) {
                        thread::sleep(host.config.retry_after.min(Duration::from_millis(100)));
                    }
                }
            });
        if let Err(error) = spawned {
            log_error!("Could not look for earlier agents: {error}");
        }
    }

    /// Says whether none is left.
    fn end_known_agents(&self) -> Result<bool, Failure> {
        let expected = {
            let core = lock(&self.core);
            // Another host records an agent before the conversation it is for.
            let alone = core.store.others(&self.config.state_directory)?.is_empty();
            core.store.agents_expected(alone)?
        };
        let mut ended = true;
        for conversation in expected {
            self.step("leftover");
            // Handing a conversation over waits for this too. Whoever has it next starts its own
            // agent, which looks just like one that was left.
            let started = lock(&self.started);
            if !started.contains(&conversation) && self.sees_to_agent(&conversation)? {
                ended &= self.end_left_agent(&conversation).is_ok();
            }
        }
        Ok(ended)
    }

    /// Whether an agent of this conversation is still this host's to end.
    fn sees_to_agent(&self, conversation: &str) -> Result<bool, Failure> {
        let core = lock(&self.core);
        let alone = core.store.others(&self.config.state_directory)?.is_empty();
        let expected = core.store.agents_expected(alone)?;
        Ok(expected.iter().any(|expected| expected == conversation))
    }

    /// Hands a conversation over, once nothing here is ending an agent for it.
    pub(crate) fn give(&self, conversation: &str, to: i64) -> Result<(), Failure> {
        let _started = lock(&self.started);
        lock(&self.core).store.give(conversation, to)
    }

    /// Starts a thread for each conversation that owes its agent something. Nobody else will.
    fn wake_waiting(self: &Arc<Self>) -> Result<(), Failure> {
        let waiting = lock(&self.core).store.waiting_to_send()?;
        for conversation in waiting {
            // One that cannot be woken must not keep the server from serving the rest.
            let record = lock(&self.core).store.record(&conversation);
            let woken = record.and_then(|record| match record.summary.archived {
                true => Ok(()),
                false => self.command(&conversation, Command::Wake),
            });
            if let Err(failure) = woken {
                log_error!("Conversation {conversation}: {}", failure.message);
            }
        }
        Ok(())
    }

    /// Stops every agent. Turns still running are closed off at the next start.
    pub fn shutdown(&self) {
        self.stopping.store(true, Ordering::SeqCst);
        let actors: Vec<_> = lock(&self.actors).drain().map(|(_, actor)| actor).collect();
        for actor in &actors {
            // An actor that already ended has nothing left to stop.
            let _ = actor.commands.send(Command::Stop);
        }
        for actor in actors {
            if actor.thread.join().is_err() {
                log_error!("A conversation stopped unexpectedly.");
            }
        }
        // Last, because from here on another host may take what this one had.
        lock(&self.core).store.leave();
    }

    /// Whether nothing needs this host once nobody is connected: it has not been asked to stay,
    /// and every conversation is archived. An archived conversation has no turn running.
    pub(crate) fn may_retire(&self) -> bool {
        let Some(directory) = &self.config.socket_directory else {
            return false;
        };
        if !matches!(directory.join(MARKER).try_exists(), Ok(false))
            || !lock(&self.claims.0).is_empty()
        {
            return false;
        }
        let core = lock(&self.core);
        // A log that cannot be read is no reason to leave.
        core.older.is_empty()
            && core
                .store
                .records()
                .is_ok_and(|records| records.iter().all(|record| record.summary.archived))
    }

    pub(crate) fn was_uploaded(&self, path: &str) -> bool {
        self.config
            .uploads_directory
            .as_ref()
            .is_some_and(|folder| images::is_upload(folder, Path::new(path)))
    }

    /// Whether the server's program has been replaced and nothing would be cut off by leaving
    /// for the new one. Deciding to go stops new work being accepted.
    pub(crate) fn leave_for_new_build(&self) -> bool {
        if !self.config.is_replaced() || !lock(&self.claims.0).is_empty() {
            return false;
        }
        let mut core = lock(&self.core);
        if self.background.load(Ordering::SeqCst) != 0
            || !matches!(core.store.busy(), Ok(false))
            || !core.background.is_empty()
        {
            return false;
        }
        core.leaving = true;
        true
    }

    /// Read at each use, so that turning the setting off needs no restart.
    fn full_access(&self) -> bool {
        self.config
            .socket_directory
            .as_ref()
            .is_some_and(|directory| {
                matches!(directory.join(FULL_ACCESS_MARKER).try_exists(), Ok(true))
            })
    }

    /// Handed to agents rather than its answer, so that it counts for those already running.
    pub(crate) fn approve_all_marker(&self) -> Option<PathBuf> {
        let directory = self.config.socket_directory.as_ref()?;
        Some(directory.join(APPROVE_ALL_MARKER))
    }

    /// Refuses full access where the server does not allow it, whoever asks.
    pub(crate) fn permit(&self, permissions: Permissions) -> Result<(), Failure> {
        if permissions != Permissions::Full || self.full_access() {
            return Ok(());
        }
        Err(Failure::new(
            ErrorCode::Disabled,
            "Full access is turned off on this server.",
        ))
    }

    pub(crate) fn agent(&self, name: &str) -> Option<&Arc<dyn AgentFactory>> {
        self.config
            .agents
            .iter()
            .find(|factory| factory.name() == name)
    }

    /// Asks every agent not already being asked whether it can run, each on its own thread.
    fn probe(self: &Arc<Self>) {
        let mut probes = lock(&self.probes.0);
        for factory in &self.config.agents {
            let name = factory.name();
            if !probes.running.insert(name) {
                continue;
            }
            let host = Arc::clone(self);
            let factory = Arc::clone(factory);
            let spawned = thread::Builder::new()
                .name("conversation-probe".into())
                .spawn(move || {
                    let info = factory.info();
                    let mut probes = lock(&host.probes.0);
                    probes.known.insert(name, info);
                    probes.running.remove(name);
                    host.probes.1.notify_all();
                });
            if spawned.is_err() {
                probes.running.remove(name);
            }
        }
    }

    /// What the agents say, waiting only briefly. One still being asked is shown as it last was,
    /// or as available the first time: creating a conversation asks it again and can refuse.
    pub(crate) fn agents(self: &Arc<Self>) -> Vec<AgentInfo> {
        self.probe();
        let (probes, changed) = &self.probes;
        let (probes, _) = changed
            .wait_timeout_while(lock(probes), self.config.probe_wait, |probes| {
                !probes.running.is_empty()
            })
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        self.config
            .agents
            .iter()
            .map(|factory| {
                let name = factory.name();
                probes
                    .known
                    .get(name)
                    .cloned()
                    .unwrap_or_else(|| AgentInfo {
                        agent: name.into(),
                        available: true,
                        version: None,
                        problem: None,
                    })
            })
            .collect()
    }

    /// The environment a conversation's agent gets, without what only a running one needs.
    pub(crate) fn agent_environment(&self, record: &Record) -> BTreeMap<String, String> {
        let mut environment = self.config.environment.clone();
        // A named profile is never satisfied by whichever login this server happens to carry.
        if record.summary.agent == "claude" && record.summary.profile.is_some() {
            environment.remove("CLAUDE_CONFIG_DIR");
        }
        environment.extend(record.environment.clone());
        environment
    }

    fn actor(self: &Arc<Self>, record: Record) -> Result<Sender<Command>, Failure> {
        let mut actors = lock(&self.actors);
        let id = record.summary.id.clone();
        if let Some(actor) = actors.get(&id) {
            if !actor.thread.is_finished() {
                return Ok(actor.commands.clone());
            }
        }
        let (commands, inbox) = mpsc::channel();
        let running = actor::Running::new(Arc::clone(self), record, commands.clone());
        let (host, conversation) = (Arc::clone(self), id.clone());
        let thread = thread::Builder::new()
            .name("conversation".into())
            .spawn(move || {
                // Its agent is dropped as this unwinds, which ends it.
                if catch_unwind(AssertUnwindSafe(|| running.run(inbox))).is_err() {
                    host.close_failed(&conversation);
                }
            })
            .map_err(|_| Failure::internal("The conversation could not be started."))?;
        actors.insert(
            id,
            Actor {
                commands: commands.clone(),
                thread,
            },
        );
        Ok(commands)
    }

    /// Says that a conversation whose thread failed has stopped. Nothing else would, and it would
    /// show as working for good. Tried until the log takes it; no new thread starts meanwhile.
    fn close_failed(self: &Arc<Self>, conversation: &str) {
        log_error!("Conversation {conversation} failed and its agent was stopped.");
        self.release_agent(conversation);
        self.forget_catalogue(conversation);
        {
            let mut core = lock(&self.core);
            core.background.remove(conversation);
            core.streaming.remove(conversation);
        }
        let mut last = None;
        while !self.stopping.load(Ordering::SeqCst) {
            let closed = {
                let mut core = lock(&self.core);
                let shown = match last.take() {
                    Some(state) => Ok(state),
                    None => core.show_failed(conversation),
                };
                shown.and_then(|state| {
                    last = Some(state.clone());
                    core.close_failed(conversation, state, &self.config.resume_delays)
                })
            };
            match closed {
                Ok(()) => return self.replace_failed(conversation),
                Err(failure) => {
                    log_error!("Conversation {conversation}: {}", failure.message);
                    // It failed before it was ever saved, so there is nothing to close.
                    if failure.code == ErrorCode::NotFound {
                        return;
                    }
                }
            }
            let next = Instant::now() + self.config.retry_after;
            while Instant::now() < next && !self.stopping.load(Ordering::SeqCst) {
                thread::sleep(self.config.retry_after.min(Duration::from_millis(100)));
            }
        }
    }

    /// Lets a new thread take the place of a failed one, and starts it if a resume is owed.
    fn replace_failed(self: &Arc<Self>, conversation: &str) {
        // This thread is the old actor, which is not finished and would otherwise be reused.
        // Gone before anything else, so that whoever has just read the failure can carry on.
        lock(&self.actors).remove(conversation);
        // A host that is shutting down has already counted its threads; the row waits.
        if self.stopping.load(Ordering::SeqCst) {
            return;
        }
        let owed = lock(&self.core)
            .store
            .resume(conversation)
            .map(|resume| resume.due_ms.is_some());
        let woken = owed.and_then(|owed| match owed {
            true => self.command(conversation, Command::Wake),
            false => Ok(()),
        });
        if let Err(failure) = woken {
            log_error!("Conversation {conversation}: {}", failure.message);
        }
    }

    /// Hands a command to the conversation's actor, starting one if it has none. Sent under the
    /// lock an actor retires under, so a command never goes to a thread that has left.
    pub(crate) fn command(
        self: &Arc<Self>,
        conversation: &str,
        command: Command,
    ) -> Result<(), Failure> {
        let stopped = || Failure::internal("The conversation stopped unexpectedly.");
        loop {
            {
                let actors = lock(&self.actors);
                if let Some(actor) = actors
                    .get(conversation)
                    .filter(|actor| !actor.thread.is_finished())
                {
                    return actor.commands.send(command).map_err(|_| stopped());
                }
            }
            let record = lock(&self.core).store.record(conversation)?;
            self.actor(record)?;
        }
    }

    /// Removes a conversation's actor if nothing has reached it. Gives back a command that did.
    pub(crate) fn retire_actor(
        &self,
        conversation: &str,
        inbox: &Receiver<Command>,
    ) -> Option<Command> {
        let mut actors = lock(&self.actors);
        let waiting = inbox.try_recv().ok();
        if waiting.is_none() {
            actors.remove(conversation);
        }
        waiting
    }

    /// Forgets a conversation that a newer host has now. Whoever still asked for it here is told.
    pub(crate) fn let_go(&self, conversation: &str, inbox: &Receiver<Command>) {
        // Under the lock that commands are sent under, so none is left behind.
        let mut actors = lock(&self.actors);
        while let Ok(command) = inbox.try_recv() {
            command.refuse();
        }
        actors.remove(conversation);
    }

    /// How many conversations have a thread.
    pub fn actor_count(&self) -> usize {
        lock(&self.actors).len()
    }

    fn open(self: &Arc<Self>, conversation: &str, url: String) -> bool {
        self.command(conversation, Command::Open { url }).is_ok()
    }

    pub(crate) fn acquire_agent(&self, conversation: &str) -> bool {
        let mut live = lock(&self.live);
        if live.contains_key(conversation) || live.len() < self.config.max_live_agents {
            live.insert(conversation.to_owned(), None);
            true
        } else {
            false
        }
    }

    pub(crate) fn release_agent(&self, conversation: &str) {
        lock(&self.live).remove(conversation);
    }

    pub(crate) fn agent_idle(&self, conversation: &str, since: Option<Instant>) {
        if let Some(entry) = lock(&self.live).get_mut(conversation) {
            *entry = since;
        }
    }

    /// Every slot is taken and no agent could be stopped to free one.
    fn all_agents_busy(&self) -> bool {
        let live = lock(&self.live);
        live.len() >= self.config.max_live_agents && live.values().all(Option::is_none)
    }

    /// Asks the agent that has waited longest to stop, to make room.
    pub(crate) fn evict_idle_agent(self: &Arc<Self>) {
        let oldest = lock(&self.live)
            .iter()
            .filter_map(|(id, since)| since.map(|since| (since, id.clone())))
            .min();
        if let Some((_, conversation)) = oldest {
            if let Err(failure) = self.command(&conversation, Command::Evict) {
                log_error!("Could not stop an idle agent: {}", failure.message);
            }
        }
    }

    /// Holds a request's id while it is acted on, so that two uses of it cannot both reach an
    /// agent or a script. The same request again waits; a different one under its id is refused.
    pub(crate) fn claim(self: &Arc<Self>, request: &Request) -> Result<Claim, Failure> {
        let key = (request.client.clone(), request.id.clone());
        let (claims, changed) = &self.claims;
        let mut claims = lock(claims);
        while let Some(fingerprint) = claims.get(&key) {
            if *fingerprint != request.fingerprint {
                return Err(Failure::invalid(
                    "That request id was already used for something else.",
                ));
            }
            claims = changed
                .wait(claims)
                .unwrap_or_else(std::sync::PoisonError::into_inner);
        }
        claims.insert(key.clone(), request.fingerprint.clone());
        Ok(Claim {
            host: Arc::clone(self),
            key,
        })
    }

    /// What this very request for a new conversation was already answered, here or by an older host.
    pub(crate) fn created_before(&self, request: &Request) -> Result<Option<Value>, Failure> {
        if let Some(result) = lock(&self.core).store.replay(request)? {
            return Ok(Some(result));
        }
        self.answered_before(request)
    }

    /// Creates a conversation. The caller holds the request's claim and knows that it is new.
    pub(crate) fn create_new(
        self: &Arc<Self>,
        request: Request,
        create: protocol::Create,
    ) -> Result<Value, Failure> {
        let factory = self
            .agent(&create.agent)
            .ok_or_else(|| Failure::invalid("That agent is not known."))?;
        let info = factory.info();
        if !info.available {
            return Err(Failure::new(
                ErrorCode::AgentUnavailable,
                info.problem
                    .unwrap_or_else(|| "That agent is not available.".into()),
            ));
        }
        if !Path::new(&create.base_folder).is_absolute() || !Path::new(&create.folder).is_absolute()
        {
            return Err(Failure::invalid("Folders must be full paths."));
        }
        let needs_setup = setup::configured(&self.config)?.is_some();
        self.permit(create.permissions.unwrap_or(Permissions::Ask))?;
        // Only a setup script can make one, and without it the agent would work in the original.
        if create.worktree == Some(true) && !needs_setup {
            return Err(Failure::invalid(
                "A new worktree needs a setup script, and none is set.",
            ));
        }
        if !needs_setup && !Path::new(&create.folder).is_dir() {
            return Err(Failure::invalid("That folder does not exist."));
        }
        // A full house with an idle agent in it is not full: the actor stops that one.
        if self.all_agents_busy() {
            return Err(Failure::new(
                ErrorCode::Busy,
                "Too many agents are busy. Try again when one finishes.",
            ));
        }
        let title = create
            .title
            .as_deref()
            .map(str::trim)
            .filter(|title| !title.is_empty());
        let record = Record {
            summary: Summary {
                id: util::uuid(),
                title: title.map_or_else(
                    || {
                        Path::new(&create.folder).file_name().map_or_else(
                            || create.folder.clone(),
                            |name| name.to_string_lossy().into_owned(),
                        )
                    },
                    |title| util::prefix(title, 200).to_owned(),
                ),
                agent: create.agent,
                profile: create.profile,
                model: create.model,
                reasoning: create.reasoning,
                permissions: create.permissions.unwrap_or(Permissions::Ask),
                base_folder: create.base_folder,
                start_folder: create.folder.clone(),
                folder: create.folder,
                state: State::idle(),
                updated_at: util::now_iso(),
                archived: false,
            },
            session_id: None,
            environment: BTreeMap::new(),
            needs_setup,
            untitled: title.is_none(),
            worktree: create.worktree,
        };
        let conversation = record.summary.id.clone();
        let (sender, receiver) = mpsc::channel();
        let actor = self.actor(record)?;
        actor
            .send(Command::Start {
                request,
                reply: Box::new(move |result| {
                    // The requester may have disconnected.
                    let _ = sender.send(result);
                }),
            })
            .map_err(|_| Failure::internal("The conversation stopped unexpectedly."))?;
        let result = receiver
            .recv()
            .map_err(|_| Failure::internal("The conversation stopped unexpectedly."))?;
        if result.is_err() {
            // Nothing was stored, so nothing can ever reach this actor again.
            if let Some(actor) = lock(&self.actors).remove(&conversation) {
                // It may already have ended.
                let _ = actor.commands.send(Command::Stop);
            }
        }
        result
    }

    /// Summaries that fit one reply: conversations in use first, then the newest archived ones.
    pub(crate) fn list(&self) -> Result<Value, Failure> {
        let (mut summaries, held) = {
            let core = lock(&self.core);
            let mut summaries = core.store.summaries()?;
            // Copied already, and still shown as the older host's until this one serves it.
            summaries.retain(|summary| !core.older.contains_key(&summary.id));
            for summary in &mut summaries {
                if let Some(state) = core.unsaved.get(&summary.id) {
                    summary.state = state.clone();
                }
            }
            let held: Vec<_> = core.held_summaries().collect();
            (summaries, held)
        };
        let mut summaries: Vec<_> = summaries
            .drain(..)
            .map(|summary| (summary.archived, summary.updated_at.clone(), json!(summary)))
            .chain(held)
            .collect();
        summaries.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| b.1.cmp(&a.1)));
        let total = summaries.len();
        let mut bytes = 0;
        let conversations: Vec<_> = summaries
            .into_iter()
            .map(|(_, _, summary)| summary)
            .take_while(|summary| {
                bytes += summary.to_string().len() + 1;
                bytes < protocol::MAX_JOINED - 4096
            })
            .collect();
        let truncated = conversations.len() < total;
        let mut result = json!(protocol::ListResult { conversations });
        if truncated {
            result["truncated"] = Value::from(true);
        }
        Ok(result)
    }

    pub(crate) fn item_detail(&self, request: protocol::ItemDetail) -> Result<Value, Failure> {
        let mut detail = lock(&self.core)
            .store
            .detail(&request.conversation, &request.item)?
            .ok_or_else(|| Failure::not_found("That item does not exist."))?;
        if !request.raw {
            detail.input = detail.input.map(readable);
            detail.output = detail.output.map(readable);
        }
        Ok(fit(request.item, detail))
    }

    pub(crate) fn options(self: &Arc<Self>, request: protocol::Options) -> Result<Value, Failure> {
        if let Some(starting) = &request.starting {
            check_starting(starting)?;
        }
        let script = setup::configured(&self.config)?;
        let mut answer = match script {
            Some(script) => {
                let mut input = json!({
                    "agent": request.agent,
                    "baseFolder": request.base_folder,
                    "project": request.project,
                });
                if let Some(starting) = request.starting {
                    input["starting"] = starting;
                }
                if let Some(all) = request.all_profiles {
                    input["allProfiles"] = all.into();
                }
                script.run("options", &input, &self.config.environment)?
            }
            None => json!({}),
        };
        let Some(answer_fields) = answer.as_object_mut() else {
            return Err(Failure::invalid(
                "The setup script did not answer with a JSON object.",
            ));
        };
        let agents = self.agents();
        let scripted_default = answer_fields
            .get("defaults")
            .and_then(|defaults| defaults["agent"].as_str())
            .map(str::to_owned);
        // The script's default only speaks when the person has not picked.
        if let Some(asked) = &request.agent {
            if scripted_default
                .as_ref()
                .is_some_and(|other| other != asked)
            {
                answer_fields.remove("models");
                answer_fields.remove("reasonings");
                answer_fields.remove("profiles");
                // Only what belongs to the other agent goes: a worktree or permissions
                // default is the script's whichever agent runs.
                if let Some(defaults) = answer_fields
                    .get_mut("defaults")
                    .and_then(Value::as_object_mut)
                {
                    for field in ["model", "reasoning", "profile"] {
                        defaults.remove(field);
                    }
                    defaults.insert("agent".into(), Value::from(asked.as_str()));
                }
            }
        }
        let chosen = request
            .agent
            .or(scripted_default.filter(|name| self.agent(name).is_some()))
            .or_else(|| {
                agents
                    .iter()
                    .find(|agent| agent.available)
                    .map(|agent| agent.agent.clone())
            })
            .unwrap_or_else(|| "claude".into());
        let mut levels = vec![Permissions::Ask, Permissions::Plan, Permissions::Skip];
        if self.full_access() {
            levels.push(Permissions::Full);
        }
        // A profile's environment is for the host alone, and can hold secrets.
        if let Some(profiles) = answer_fields
            .get_mut("profiles")
            .and_then(Value::as_array_mut)
        {
            for profile in profiles.iter_mut().filter_map(Value::as_object_mut) {
                profile.remove("environment");
            }
        }
        // What this server allows is not for a setup script to say.
        answer_fields.insert("permissions".into(), json!(levels));
        // Clients need the agent in the defaults, and a script may well set only the rest.
        // Only the agent is the host's to add: anything else would read as the script's choice
        // and override the person's own setting.
        let defaults = answer_fields.entry("defaults").or_insert(Value::Null);
        match defaults.as_object_mut() {
            Some(fields) => {
                let named = fields.get("agent").and_then(Value::as_str);
                if !named.is_some_and(|name| self.agent(name).is_some()) {
                    fields.insert("agent".into(), Value::from(chosen.as_str()));
                }
            }
            None => *defaults = json!({"agent": chosen}),
        }
        let factory = self.agent(&chosen);
        for (key, value) in [
            ("agents", json!(agents)),
            ("profiles", json!([])),
            (
                "models",
                json!(factory.map(|factory| factory.models()).unwrap_or_default()),
            ),
            (
                "reasonings",
                json!(factory
                    .map(|factory| factory.reasonings())
                    .unwrap_or_default()),
            ),
        ] {
            answer_fields.entry(key).or_insert(value);
        }
        Ok(answer)
    }
}

/// The most a client's starting choices may take up, as JSON.
const STARTING_LIMIT: usize = 4096;

/// The host passes these on without reading them, so only their shape is its business.
fn check_starting(starting: &Value) -> Result<(), Failure> {
    let shaped = starting.as_object().is_some_and(|fields| {
        fields.iter().all(|(name, value)| match name.as_str() {
            "profile" | "model" | "reasoning" => value.is_string(),
            "permissions" => Permissions::deserialize(value).is_ok(),
            "worktree" => value.is_boolean(),
            _ => value.is_string() || value.is_boolean(),
        })
    });
    if !shaped || starting.to_string().len() >= STARTING_LIMIT {
        return Err(Failure::invalid(
            "The starting choices are not ones I can read.",
        ));
    }
    Ok(())
}

/// Whether this is a whole `<program> <size> <modified>` line. Read from the right, because the
/// program's path may hold spaces.
fn is_build_line(line: &[u8]) -> bool {
    let Some(line) = line.strip_suffix(b"\n") else {
        return false;
    };
    let number = |field: Option<&[u8]>| {
        field
            .and_then(|field| std::str::from_utf8(field).ok())
            .is_some_and(|field| field.parse::<i64>().is_ok())
    };
    let mut fields = line.rsplitn(3, |byte| *byte == b' ');
    number(fields.next())
        && number(fields.next())
        && fields.next().is_some_and(|program| !program.is_empty())
}

/// A tool's input or output as a person would read it.
fn readable(stored: String) -> String {
    match serde_json::from_str::<Value>(&stored) {
        Ok(Value::Object(fields)) => fields
            .iter()
            .map(|(key, value)| match value.as_str() {
                Some(text) => format!("{key}: {text}"),
                None => format!("{key}: {value}"),
            })
            .collect::<Vec<_>>()
            .join("\n"),
        Ok(value @ Value::Array(_)) => {
            let blocks = value.as_array().and_then(|blocks| {
                blocks
                    .iter()
                    .map(|block| block["text"].as_str())
                    .collect::<Option<Vec<_>>>()
            });
            match blocks {
                Some(blocks) => blocks.join("\n"),
                None => serde_json::to_string_pretty(&value).unwrap_or(stored),
            }
        }
        _ => stored,
    }
}

/// The detail reply, cut until it fits the largest reply the protocol allows.
fn fit(item: String, mut detail: Detail) -> Value {
    loop {
        let mut reply = json!({"item": item, "truncated": detail.truncated});
        for (key, field) in [
            ("input", &detail.input),
            ("output", &detail.output),
            ("text", &detail.text),
        ] {
            if let Some(text) = field {
                reply[key] = Value::from(text.as_str());
            }
        }
        let length = reply.to_string().len();
        if length <= MAX_DETAIL - 4096 {
            return reply;
        }
        let longest = [&mut detail.input, &mut detail.output, &mut detail.text]
            .into_iter()
            .flatten()
            .max_by_key(|text| text.len());
        let Some(longest) = longest else {
            return reply;
        };
        let keep = util::prefix(longest, longest.len() / 8 * 7).len();
        longest.truncate(keep);
        detail.truncated = true;
    }
}
