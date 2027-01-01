//! One conversation: its agent, its turn and everything waiting on a person.

use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::atomic::AtomicUsize;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::older::staying;
use super::{recovery, Core, Host, DELTA_LIMIT};
use crate::conversation::agent::AgentFactory;
use crate::conversation::agent::{
    Agent, AgentEvent, AgentSink, Catalogue, ItemEnd, ItemStart, PromptAsk, StartOptions, Steer,
};
use crate::conversation::artifacts::{self, Found, Origin};
use crate::conversation::connection::Work;
use crate::conversation::events::{
    lost_work, ArtifactKind, Author, BackgroundTask, Choice, Delivery, EventBody, Image, ItemKind,
    ItemStatus, Permissions, PromptKind, PromptOutcome, State, StateKind, Status, TurnStatus,
    WaitingFor,
};
use crate::conversation::gh;
use crate::conversation::images;
use crate::conversation::processes::{self, Started};
use crate::conversation::protocol::{Decision, ErrorCode, Failure, LEAVING};
use crate::conversation::setup;
use crate::conversation::status;
use crate::conversation::store::{Detail, Message, Record, Request, Resume, MAX_EVENT};
use crate::conversation::util::{self, lock};

/// How often a conversation waiting for a free agent asks again.
const TICK: Duration = Duration::from_millis(200);
/// How long a new conversation waits for an idle agent to stop and make room.
const ROOM_WAIT: Duration = Duration::from_secs(2);
const HEADLINE_LIMIT: usize = 200;
/// More than anyone reads, and it goes out with every change of state.
const BACKGROUND_LIMIT: usize = 50;
const PROMPT_LIMIT: usize = 32 * 1024;
const OPTION_LIMIT: usize = 64;
const OPTION_BYTES: usize = 32 * 1024;
const PREVIEW_LIMIT: usize = 8192;
/// What all the previews of one question may come to before they are left out.
const PREVIEW_BYTES: usize = 128 * 1024;
const NOTE_LIMIT: usize = 2000;

pub type Reply = Box<dyn FnOnce(Result<Value, Failure>) + Send>;

pub enum Change {
    Model(String),
    Reasoning(String),
    Permissions(Permissions),
}

/// A message as it was sent.
struct Said {
    text: String,
    images: Vec<Image>,
    author: Author,
}

pub enum Command {
    Start {
        request: Request,
        reply: Reply,
    },
    Send {
        request: Request,
        /// The sending client's requests in progress, which a setup script counts against.
        background: Arc<AtomicUsize>,
        text: String,
        images: Vec<Image>,
        /// Into the turn that is running, rather than after it.
        steer: bool,
        author: Author,
        reply: Reply,
    },
    Steer {
        message: String,
        reply: Reply,
    },
    Answer {
        request: Request,
        prompt: String,
        decision: Decision,
        author: Author,
        reply: Reply,
    },
    Interrupt {
        background: bool,
        reply: Reply,
    },
    Set {
        change: Change,
        author: Author,
        reply: Reply,
    },
    Archive {
        reply: Reply,
    },
    /// Stops everything of the conversation, which stays as it is for the next message.
    End {
        reply: Reply,
    },
    /// Asks the running agent what can be typed at it.
    Catalogue {
        refresh: bool,
        reply: Sender<Option<Catalogue>>,
    },
    Agent {
        generation: u64,
        event: AgentEvent,
    },
    Open {
        url: String,
    },
    Evict,
    /// Gives the conversation to a newer host, if nothing of it is running.
    Release {
        to: i64,
        reply: Reply,
    },
    /// Only makes the thread look at what it owes.
    Wake,
    Stop,
}

impl Command {
    /// Answers a command that reached a conversation's thread after the conversation had left.
    /// Nothing of it was done, so whoever asked can ask again.
    pub fn refuse(self) {
        let reply = match self {
            Self::Start { reply, .. }
            | Self::Send { reply, .. }
            | Self::Steer { reply, .. }
            | Self::Answer { reply, .. }
            | Self::Interrupt { reply, .. }
            | Self::Set { reply, .. }
            | Self::Archive { reply }
            | Self::End { reply }
            | Self::Release { reply, .. } => reply,
            // Dropping the sender of a catalogue says that there is none.
            Self::Catalogue { .. }
            | Self::Agent { .. }
            | Self::Open { .. }
            | Self::Evict
            | Self::Wake
            | Self::Stop => return,
        };
        reply(Err(Failure::new(ErrorCode::Busy, LEAVING)));
    }
}

struct Turn {
    id: String,
    started: Instant,
    tool_calls: u64,
}

/// What git said of a folder, when it was last asked.
struct FolderFacts {
    folder: String,
    status: Status,
    origin: Option<Origin>,
}

struct Item {
    key: String,
    id: String,
    kind: ItemKind,
    headline: String,
    started: Instant,
    input: Option<Value>,
    tool: Option<String>,
    shell: bool,
    /// A subagent's words are not said to the person.
    subagent: bool,
    answer_bytes: u64,
}

struct Prompt {
    key: String,
    id: String,
    kind: PromptKind,
    title: String,
    options: Vec<Choice>,
    multi: bool,
    blocking: bool,
}

enum Owed {
    Event(Box<EventBody>),
    Delivery(String, Delivery),
    Answered(Box<EventBody>, Request),
    /// Whatever is remembered of the resume by the time the log takes it.
    Resume,
}

enum Wake {
    Command,
    After(Duration),
    /// Nothing is left to hold in memory once this passes quietly.
    Retire(Duration),
}

pub struct Running {
    host: Arc<Host>,
    record: Record,
    commands: Sender<Command>,
    agent: Option<Box<dyn Agent>>,
    /// Tells a stopped agent's late events apart from the current one's.
    generation: u64,
    turn: Option<Turn>,
    /// A message is with the agent and its turn has not started yet.
    awaiting_turn: bool,
    items: Vec<Item>,
    prompts: Vec<Prompt>,
    /// What the agent has running that its turns do not wait for.
    background: Vec<BackgroundTask>,
    /// Items of `background` whose turn is over, still to be told how they end.
    outliving: Vec<Item>,
    review: bool,
    spoken: bool,
    waiting_for_room: bool,
    /// False once the queue has been read and found empty.
    may_queue: bool,
    /// The message handed to the agent that it has not yet shown it received.
    sending: Option<String>,
    /// The last queued message to go into the running turn; those ahead of it go too.
    steer_through: Option<String>,
    /// Messages steered in that the agent has not yet said anything of.
    steered: Vec<String>,
    retry_at: Option<Instant>,
    /// Writes the log refused about things that have already happened.
    owed: Vec<Owed>,
    owed_at: Option<Instant>,
    space_checked: Option<Instant>,
    space_low: bool,
    /// The folder last asked about, and what git said of it.
    /// Set after an answer between turns. No turn may follow it, so it lapses; while it
    /// stands nothing is delivered and neither eviction nor a new build takes the agent.
    late_answer: Option<(Instant, Work)>,
    /// An agent told to end that has not confirmed it. No other starts while it is here.
    stale: Option<Box<dyn Agent>>,
    stop_retry_at: Instant,
    /// The questions of one group that have arrived, until all of them have.
    group: Vec<PromptAsk>,
    /// What the agent last reported before the person chose another, still being repeated.
    outdated: Status,
    folder_facts: Option<FolderFacts>,
    idle_since: Option<Instant>,
    /// What the agent has reported about itself.
    figures: Status,
    status: Status,
    /// The log's row, or what it should be while the log will not take it.
    resume: Resume,
    /// Why the agent did not start the last time a resume tried it.
    would_not_start: Option<String>,
    /// The process recorded for the agent.
    process: Option<Started>,
    /// The conversation is being ended, so a stop asked of its turn outlasts that turn.
    ending: bool,
    /// Commands of an agent that has ended which may still run, for the next try to end.
    left: processes::Commands,
    /// Resuming was given up on, and nobody has said anything since.
    given_up: bool,
    /// The resume that is due is waiting for disk space.
    resume_held: bool,
    /// A newer host has the conversation now.
    released: bool,
}

/// Below this a build or a large download can use up what is left.
const SPACE_LOW: u64 = 2_000_000_000;
/// Well above it, so that hovering around the limit warns once.
const SPACE_RECOVERED: u64 = 4_000_000_000;

impl Running {
    pub fn new(host: Arc<Host>, record: Record, commands: Sender<Command>) -> Self {
        let spoken = record.summary.state.kind != StateKind::Idle;
        let given_up = recovery::has_given_up(&record.summary.state);
        Self {
            host,
            record,
            commands,
            agent: None,
            generation: 0,
            turn: None,
            awaiting_turn: false,
            items: Vec::new(),
            prompts: Vec::new(),
            background: Vec::new(),
            outliving: Vec::new(),
            ending: false,
            left: processes::Commands::new(),
            review: false,
            spoken,
            waiting_for_room: false,
            may_queue: true,
            sending: None,
            steer_through: None,
            steered: Vec::new(),
            retry_at: None,
            owed: Vec::new(),
            owed_at: None,
            space_checked: None,
            space_low: false,
            late_answer: None,
            stale: None,
            stop_retry_at: Instant::now(),
            group: Vec::new(),
            outdated: Status::default(),
            folder_facts: None,
            idle_since: None,
            figures: Status::default(),
            status: Status::default(),
            resume: Resume::default(),
            would_not_start: None,
            process: None,
            given_up,
            resume_held: false,
            released: false,
        }
    }

    pub fn run(mut self, inbox: Receiver<Command>) {
        let resume = lock(&self.host.core).store.resume(self.id());
        match resume {
            Ok(resume) => self.resume = resume,
            Err(failure) => self.report(Err(failure)),
        }
        let mut next = None;
        loop {
            let (command, retiring) = match next.take() {
                Some(command) => (Some(command), false),
                None => match self.next_wake() {
                    Wake::Command => match inbox.recv() {
                        Ok(command) => (Some(command), false),
                        Err(_) => break,
                    },
                    Wake::After(wait) | Wake::Retire(wait) => {
                        let retiring = matches!(self.next_wake(), Wake::Retire(_));
                        match inbox.recv_timeout(wait) {
                            Ok(command) => (Some(command), false),
                            Err(RecvTimeoutError::Timeout) => (None, retiring),
                            Err(RecvTimeoutError::Disconnected) => break,
                        }
                    }
                },
            };
            match command {
                Some(Command::Stop) => {
                    // Cut off by the server leaving: remembered while the background work is
                    // still known.
                    let working = self.turn.is_some() || self.awaiting_turn;
                    if working || (!self.background.is_empty() && !self.resume.failed) {
                        self.owe_resume(&lost_work(&self.background));
                    }
                    break;
                }
                Some(command) => self.handle(command),
                None => {}
            }
            if self.released {
                return self.host.let_go(self.id(), &inbox);
            }
            self.retry_owed();
            self.late_answer
                .take_if(|(until, _)| *until <= Instant::now());
            if self.stale.is_some() && Instant::now() >= self.stop_retry_at {
                let stopped = self.confirm_stopped();
                self.report(stopped);
            }
            self.deliver();
            self.check_idle();
            if retiring && matches!(self.next_wake(), Wake::Retire(_)) {
                next = self.host.retire_actor(self.id(), &inbox);
                if next.is_none() {
                    return;
                }
            }
        }
        self.end_agent();
    }

    /// When there is next something to do without being told. Most conversations have nothing.
    fn next_wake(&self) -> Wake {
        if self.stale.is_some() {
            return Wake::After(self.stop_retry_at.saturating_duration_since(Instant::now()));
        }
        if self.waiting_for_room {
            return Wake::After(TICK);
        }
        if let Some((until, _)) = &self.late_answer {
            return Wake::After(until.saturating_duration_since(Instant::now()));
        }
        if let Some(at) = self.retry_at.into_iter().chain(self.owed_at).min() {
            return Wake::After(at.saturating_duration_since(Instant::now()));
        }
        if let Some(due) = self.resume_due() {
            return Wake::After(self.wait_until(due));
        }
        if !self.is_idle() || (self.may_queue && self.spoken && !self.record.summary.archived) {
            return Wake::Command;
        }
        match (&self.agent, self.idle_since) {
            // Kept for a question still open, however long that takes.
            (Some(_), Some(_)) if !self.prompts.is_empty() => Wake::Command,
            (Some(_), Some(since)) => Wake::After(
                self.host
                    .config
                    .idle_timeout
                    .saturating_sub(since.elapsed()),
            ),
            (Some(_), None) => Wake::After(TICK),
            // An open review is only remembered here.
            (None, _) if self.review => Wake::Command,
            (None, _) => Wake::Retire(self.host.config.actor_linger),
        }
    }

    fn id(&self) -> &str {
        &self.record.summary.id
    }

    fn report(&self, result: Result<(), Failure>) {
        if let Err(failure) = result {
            log_error!("Conversation {}: {}", self.id(), failure.message);
        }
    }

    /// Appends something that has happened whether or not the log will take it now.
    fn append(&mut self, body: EventBody) {
        // What is owed happened first, and is said first.
        if self.owes_events() {
            self.owe(body);
            return;
        }
        let result = lock(&self.host.core).append(&self.record.summary.id, body.clone());
        if let Err(failure) = result {
            // One the log will never take must not hold back everything after it.
            let refused = failure.code == ErrorCode::TooLarge;
            self.report(Err(failure));
            if !refused {
                self.owe(body);
            }
        }
    }

    fn owes_events(&self) -> bool {
        self.owed
            .iter()
            .any(|owed| matches!(owed, Owed::Event(_) | Owed::Answered(..)))
    }

    fn owe(&mut self, body: EventBody) {
        self.owed.push(Owed::Event(Box::new(body)));
        self.owe_later();
    }

    fn live(&self, body: EventBody) {
        let result = lock(&self.host.core).live(&self.record.summary.id, body);
        self.report(result);
    }

    fn save(&mut self) -> Result<(), Failure> {
        self.record.summary.updated_at = util::now_iso();
        lock(&self.host.core).save(&self.record)
    }

    fn replay(&self, request: &Request) -> Result<Option<Value>, Failure> {
        lock(&self.host.core).store.replay(request)
    }

    fn state(&self) -> State {
        if self.record.summary.archived {
            return State::idle();
        }
        State {
            background: self
                .background
                .iter()
                .take(BACKGROUND_LIMIT)
                .cloned()
                .collect(),
            ..self.foreground()
        }
    }

    fn foreground(&self) -> State {
        if let Some(prompt) = self.prompts.iter().find(|prompt| prompt.blocking) {
            let waiting = match prompt.kind {
                PromptKind::Permission => WaitingFor::Permission,
                PromptKind::Question => WaitingFor::Question,
            };
            return State::waiting(waiting, Some(prompt.title.clone()));
        }
        if self.review {
            return State::waiting(WaitingFor::Review, Some("Review opened".into()));
        }
        if self.turn.is_some() || self.awaiting_turn {
            return State::working(self.items.last().map(|item| item.headline.clone()));
        }
        if self.resume_due().is_some() && !self.tries_used() {
            let headline = if self.resume_held {
                recovery::WAITING_FOR_SPACE
            } else {
                recovery::RESUMING
            };
            return State::working(Some(headline.into()));
        }
        if self.waiting_for_room {
            return State::working(Some("Waiting for a free agent".into()));
        }
        if self.given_up {
            return recovery::given_up();
        }
        if self.spoken {
            State::waiting(WaitingFor::Message, None)
        } else {
            State::idle()
        }
    }

    fn update_state(&mut self) {
        let state = self.state();
        if state == self.record.summary.state {
            let result = lock(&self.host.core).show_saved(&self.record);
            self.report(result);
            return;
        }
        if self.owes_events() {
            self.show_unsaved(state);
            self.owe_later();
            return;
        }
        let previous = std::mem::replace(&mut self.record.summary.state, state.clone());
        self.record.summary.updated_at = util::now_iso();
        let result = lock(&self.host.core).atomically(|core| {
            let state = state.clone();
            core.append(&self.record.summary.id, EventBody::StateChanged { state })?;
            core.save(&self.record)
        });
        if result.is_err() {
            // Still to be said. A finished agent may give no other reason to try again.
            self.record.summary.state = previous;
            self.show_unsaved(state);
            self.owe_later();
        }
        self.report(result);
    }

    /// Tells whoever is watching now. The log says it again once it can.
    fn show_unsaved(&self, state: State) {
        let result = lock(&self.host.core).show_unsaved(&self.record, state);
        self.report(result);
    }

    /// A busy agent keeps adding to what is owed, which must not keep putting the retry off.
    fn owe_later(&mut self) {
        let next = Instant::now() + self.host.config.retry_after;
        self.owed_at.get_or_insert(next);
    }

    fn retry_owed(&mut self) {
        if self.owed_at.is_none_or(|at| at > Instant::now()) {
            return;
        }
        self.owed_at = None;
        for owed in std::mem::take(&mut self.owed) {
            match owed {
                Owed::Event(body) => self.append(*body),
                Owed::Delivery(message, delivery) => self.record_delivery(message, delivery),
                Owed::Answered(body, request) => self.record_answer(*body, request),
                Owed::Resume => self.write_resume(),
            }
        }
        self.update_state();
    }

    /// The request's result and the prompt's end are written together, or both are owed.
    fn record_answer(&mut self, body: EventBody, request: Request) {
        if self.owes_events() {
            self.owed.push(Owed::Answered(Box::new(body), request));
            self.owe_later();
            return;
        }
        let result = lock(&self.host.core).atomically(|core| {
            core.append(&self.record.summary.id, body.clone())?;
            core.store.confirm(&request, &json!({}))
        });
        if let Err(failure) = result {
            self.report(Err(failure));
            self.owed.push(Owed::Answered(Box::new(body), request));
            self.owe_later();
        }
    }

    fn record_delivery(&mut self, message: String, delivery: Delivery) {
        if self.owes_events() {
            self.owed.push(Owed::Delivery(message, delivery));
            self.owe_later();
            return;
        }
        if let Err(failure) = self.set_delivery(&message, delivery) {
            self.report(Err(failure));
            self.owed.push(Owed::Delivery(message, delivery));
            self.owe_later();
        }
    }

    /// The time the resume that is owed is due, if one is owed and nothing is running.
    fn resume_due(&self) -> Option<u64> {
        let idle = self.turn.is_none() && !self.awaiting_turn && !self.record.summary.archived;
        self.resume.due_ms.filter(|_| idle)
    }

    /// How long until a resume due at `due`. One further off than any wait there is means the
    /// clock was set back, and it is due now.
    fn wait_until(&self, due: u64) -> Duration {
        let config = &self.host.config;
        let longest = config.resume_delays.iter().max().copied();
        let longest = longest.unwrap_or_default().max(config.space_interval);
        let wait = Duration::from_millis(due.saturating_sub(recovery::now_ms()));
        if wait > longest {
            Duration::ZERO
        } else {
            wait
        }
    }

    fn tries_used(&self) -> bool {
        self.resume.attempts as usize >= self.host.config.resume_delays.len()
    }

    fn set_resume(&mut self, resume: Resume) {
        if resume != self.resume {
            self.resume = resume;
            self.write_resume();
        }
    }

    fn write_resume(&mut self) {
        let result = lock(&self.host.core)
            .store
            .save_resume(self.id(), &self.resume);
        if result.is_err() {
            // A full disk must not lose the resume.
            if !self.owed.iter().any(|owed| matches!(owed, Owed::Resume)) {
                self.owed.push(Owed::Resume);
            }
            self.owe_later();
        }
        self.report(result);
    }

    /// Records that the agent cut off just now is to be resumed. Called while its turn is still
    /// open, so that nothing reads as finished in between.
    fn owe_resume(&mut self, lost: &str) {
        if recovery::eligible(&self.record, &self.resume) {
            let delays = &self.host.config.resume_delays;
            let next = recovery::next_try(&self.resume, delays, lost);
            self.resume_held = false;
            self.set_resume(next);
        }
    }

    /// The turn has ended, so a stop asked of it is spent.
    fn turn_ended(&mut self, status: TurnStatus) {
        let mut resume = self.resume.clone();
        if status == TurnStatus::Completed {
            resume = Resume::default();
        }
        resume.stopped = self.ending;
        resume.failed = status == TurnStatus::Failed;
        self.set_resume(resume);
    }

    /// Makes the resume that is due, or says why it will not be made.
    fn try_resume(&mut self) {
        if self.retry_at.is_some_and(|at| at > Instant::now()) {
            return;
        }
        self.retry_at = None;
        if self.tries_used() {
            let tries = self.host.config.resume_delays.len();
            let why = self.would_not_start.take();
            return self.give_up(recovery::gave_up(tries, why.as_deref()));
        }
        if self
            .resume
            .due_ms
            .is_some_and(|due| !self.wait_until(due).is_zero())
        {
            return;
        }
        // The server is leaving for a new build, which will make it.
        if lock(&self.host.core).leaving {
            self.retry_at = Some(Instant::now() + self.host.config.retry_after);
            return;
        }
        if let Err(failure) = self.host.permit(self.record.summary.permissions) {
            return self.give_up(failure.message);
        }
        if self.short_of_space() {
            self.resume_held = true;
            let mut resume = self.resume.clone();
            let wait = recovery::millis(self.host.config.space_interval);
            resume.due_ms = Some(recovery::now_ms().saturating_add(wait));
            self.set_resume(resume);
            return self.update_state();
        }
        self.resume_held = false;
        if self.agent.is_none() {
            if !self.host.acquire_agent(self.id()) {
                self.host.evict_idle_agent();
                self.waiting_for_room = true;
                return self.update_state();
            }
            self.waiting_for_room = false;
            if let Err(failure) = self.start_agent() {
                return self.resume_would_not_start(failure);
            }
        }
        let message = recovery::own_message_id();
        let text = recovery::instruction(&self.resume.lost);
        let mut resume = self.resume.clone();
        resume.attempts += 1;
        resume.due_ms = None;
        let id = self.record.summary.id.clone();
        // Swapped together, so that a crash either side of this leaves one message to send.
        let stored = lock(&self.host.core).atomically(|core| {
            core.store.add_message_first(&id, &message, &text)?;
            core.append(
                &id,
                EventBody::MessageUser {
                    message: message.clone(),
                    request: None,
                    text: text.clone(),
                    images: Vec::new(),
                    author: recovery::author(),
                    delivery: Delivery::Queued,
                },
            )?;
            core.store.save_resume(&id, &resume)
        });
        if let Err(failure) = stored {
            return self.back_off(failure);
        }
        self.resume = resume;
        self.spoken = true;
        self.may_queue = true;
        self.deliver();
    }

    fn resume_would_not_start(&mut self, failure: Failure) {
        log_error!(
            "Conversation {}: could not resume the agent: {}",
            self.id(),
            failure.message
        );
        self.would_not_start = Some(failure.message);
        let mut used = self.resume.clone();
        used.attempts += 1;
        let next = recovery::next_try(&used, &self.host.config.resume_delays, "");
        self.set_resume(next);
        self.update_state();
    }

    fn short_of_space(&self) -> bool {
        self.free_space()
            .is_some_and(|free| free < self.host.config.resume_space_floor)
    }

    fn free_space(&self) -> Option<u64> {
        let config = &self.host.config;
        let folder = Path::new(&self.record.summary.folder);
        [folder, &config.state_directory]
            .into_iter()
            .filter_map(|path| (config.free_space)(path))
            .min()
    }

    /// Leaves the conversation for a person: what was waiting is not sent, and says so.
    fn give_up(&mut self, reason: String) {
        // What is owed happened first. The resume stays due until it has been said.
        if self.owes_events() {
            self.retry_at = Some(Instant::now() + self.host.config.retry_after);
            return;
        }
        if let Err(failure) = self.abandon_resume(Some(reason)) {
            self.back_off(failure);
        }
        self.update_state();
    }

    /// Forgets the resume and settles what was waiting behind it, all or nothing. `failure` says
    /// why it was given up on; a person's stop has nothing to say.
    fn abandon_resume(&mut self, failure: Option<String>) -> Result<(), Failure> {
        let id = self.record.summary.id.clone();
        let mut record = self.record.clone();
        lock(&self.host.core).atomically(|core| {
            core.undeliver_queued(&id)?;
            core.store.save_resume(&id, &Resume::default())?;
            let Some(message) = failure.clone() else {
                return Ok(());
            };
            core.append(
                &id,
                EventBody::Error {
                    message,
                    code: Some(recovery::RESUME_FAILED.into()),
                },
            )?;
            record.summary.state = recovery::given_up();
            record.summary.updated_at = util::now_iso();
            let state = record.summary.state.clone();
            core.append(&id, EventBody::StateChanged { state })?;
            core.save(&record)
        })?;
        self.record = record;
        self.given_up = failure.is_some();
        self.resume = Resume::default();
        self.resume_held = false;
        self.waiting_for_room = false;
        self.may_queue = false;
        self.steer_through = None;
        Ok(())
    }

    /// A person's stop. One that arrives before a resume has started cancels it.
    fn interrupt(&mut self, background: bool) -> Result<(), Failure> {
        let running = self.turn.is_some() || self.awaiting_turn;
        match &self.agent {
            // Codex cannot tell the commands of a turn from those left by an earlier one.
            Some(_) if background && running => {
                return Err(Failure::invalid(
                    "The agent is working again. Stop that first.",
                ))
            }
            _ => {}
        }
        if !background && !running {
            let unsent = self
                .next_queued()?
                .is_some_and(|message| recovery::is_own_message(&message.message));
            if self.resume_due().is_some() || unsent {
                self.abandon_resume(None)?;
                self.update_state();
                return Ok(());
            }
        }
        if !background && running {
            // Kept before the agent hears of it, so that a crash from here on does not undo it.
            let mut resume = self.resume.clone();
            resume.stopped = true;
            self.set_resume(resume);
        }
        match &mut self.agent {
            Some(agent) if background && !self.background.is_empty() => agent.stop_background(),
            Some(agent) if !background && running => agent.interrupt(),
            _ => Ok(()),
        }
    }

    fn handle(&mut self, command: Command) {
        match command {
            Command::Start { request, reply } => {
                let result = self.create(&request);
                reply(result);
            }
            Command::Send {
                request,
                background,
                text,
                images,
                steer,
                author,
                reply,
            } => {
                let said = Said {
                    text,
                    images,
                    author,
                };
                let result = self.accept(&request, &background, said, steer);
                reply(result);
            }
            Command::Steer { message, reply } => {
                let result = self.request_steer(message);
                reply(result);
            }
            Command::Answer {
                request,
                prompt,
                decision,
                author,
                reply,
            } => {
                let result = self.answer(&request, &prompt, decision, author);
                reply(result);
            }
            Command::Interrupt { background, reply } => {
                let result = self.interrupt(background);
                reply(result.map(|()| json!({})));
            }
            Command::Set {
                change,
                author,
                reply,
            } => {
                let result = self.set(change, author);
                reply(result);
            }
            Command::Archive { reply } => {
                let result = self.archive();
                reply(result);
            }
            Command::End { reply } => {
                let result = self.end();
                reply(result.map(|()| json!({})));
            }
            Command::Agent { generation, event } => {
                if generation == self.generation {
                    self.agent_event(event);
                }
            }
            Command::Catalogue { refresh, reply } => {
                // The asker may have gone.
                let _ = reply.send(self.agent.as_ref().map(|agent| agent.catalogue(refresh)));
            }
            Command::Open { url } => self.open(url),
            Command::Evict => {
                if self.is_idle() {
                    self.end_agent();
                }
            }
            Command::Release { to, reply } => {
                let result = self.release(to);
                self.released = result.is_ok();
                reply(result);
            }
            Command::Wake | Command::Stop => {}
        }
    }

    /// Ends the agent and hands the conversation over. A refusal's message is the reason's code,
    /// which the newer host puts into words.
    fn release(&mut self, to: i64) -> Result<Value, Failure> {
        let refused = |code: &str| Failure::new(ErrorCode::Busy, code);
        if !self.prompts.is_empty() {
            return Err(refused(staying::AWAITING_INPUT));
        }
        let waits = self.sending.is_some()
            || self.stale.is_some()
            || self.waiting_for_room
            || self.retry_at.is_some()
            || self.resume.due_ms.is_some()
            || !self.owed.is_empty()
            || !self.steered.is_empty();
        if waits || !self.is_quiet() || self.next_queued()?.is_some() {
            return Err(refused(staying::WORKING));
        }
        if !self.background.is_empty() {
            return Err(refused(staying::BACKGROUND_JOBS));
        }
        let own = libc::pid_t::try_from(std::process::id())
            .map_err(|_| refused(staying::UNKNOWN))?;
        let session = self.record.session_id.as_deref();
        match processes::has_more_running(own, self.id(), session) {
            Ok(false) => {}
            Ok(true) => return Err(refused(staying::BACKGROUND_JOBS)),
            Err(error) => {
                log_error!("Conversation {} could not be checked: {error}", self.id());
                return Err(refused(staying::UNKNOWN));
            }
        }
        self.stop_agent()?;
        self.host.give(self.id(), to)?;
        Ok(json!({}))
    }

    fn create(&mut self, request: &Request) -> Result<Value, Failure> {
        // With a setup script the folder and environment are not known until the first message.
        if !self.record.needs_setup {
            self.make_room()?;
            self.start_agent()?;
        }
        let summary = self.record.summary.clone();
        let result = json!({"summary": summary});
        let stored = lock(&self.host.core).atomically(|core| {
            core.staying()?;
            core.save(&self.record)?;
            core.append(
                &summary.id,
                EventBody::ConversationCreated {
                    summary: summary.clone(),
                },
            )?;
            core.store.accept(request, &result)
        });
        if let Err(failure) = stored {
            self.end_agent();
            return Err(failure);
        }
        Ok(result)
    }

    /// Takes an agent slot, stopping an idle agent for it if they are all taken.
    fn make_room(&self) -> Result<(), Failure> {
        let deadline = Instant::now() + ROOM_WAIT;
        let mut asked: Option<Instant> = None;
        while !self.host.acquire_agent(self.id()) {
            if Instant::now() >= deadline {
                return Err(Failure::new(
                    ErrorCode::Busy,
                    "Too many agents are busy. Try again when one finishes.",
                ));
            }
            if asked.is_none_or(|at| at.elapsed() >= TICK) {
                self.host.evict_idle_agent();
                asked = Some(Instant::now());
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        Ok(())
    }

    /// The slot must already be held. It is given back if the agent does not start.
    fn start_agent(&mut self) -> Result<(), Failure> {
        // The slot held for the new agent is the old one's until that is gone.
        self.stop_stale()?;
        let result = self
            .host
            .expect_agent(self.id())
            .and_then(|()| self.spawn_agent());
        if result.is_err() {
            self.host.release_agent(self.id());
        } else {
            self.would_not_start = None;
        }
        self.note_process();
        result
    }

    /// Keeps the log's record of the agent's process as it is. Without it the agent is still found
    /// by its conversation, so a log that is full does not stop it.
    fn note_process(&mut self) {
        let process = self.agent.as_ref().and_then(|agent| agent.process());
        let Some(process) = process.and_then(Started::of) else {
            return;
        };
        if self.process != Some(process) {
            let noted = lock(&self.host.core)
                .store
                .expect_agent(self.id(), Some(process));
            if noted.is_ok() {
                self.process = Some(process);
            }
            self.report(noted);
        }
    }

    fn spawn_agent(&mut self) -> Result<(), Failure> {
        // A queued message or a resume must not outlast the setting either.
        self.host.permit(self.record.summary.permissions)?;
        let factory = self
            .host
            .agent(&self.record.summary.agent)
            .ok_or_else(|| Failure::new(ErrorCode::AgentUnavailable, "That agent is not here."))?;
        self.generation += 1;
        let generation = self.generation;
        self.host.forget_catalogue(self.id());
        let commands = self.commands.clone();
        let sink: AgentSink = Arc::new(move |event| {
            // A conversation that has ended no longer needs what its agent says.
            let _ = commands.send(Command::Agent { generation, event });
        });
        let summary = &self.record.summary;
        self.agent = Some(factory.start(
            StartOptions {
                folder: summary.folder.clone().into(),
                environment: self.environment(),
                model: summary.model.clone(),
                reasoning: summary.reasoning.clone(),
                permissions: summary.permissions,
                approve_all: self.host.approve_all_marker(),
                profile: summary.profile.clone(),
                session_id: self.record.session_id.clone(),
            },
            sink,
        )?);
        Ok(())
    }

    fn environment(&self) -> BTreeMap<String, String> {
        let mut environment = self.host.agent_environment(&self.record);
        self.host.shims.apply(self.id(), &mut environment);
        environment
    }

    /// Ends the agent, and says whether it is known to be gone.
    fn stop_agent(&mut self) -> Result<(), Failure> {
        // Nothing can take an answer once the agent has gone.
        for prompt in std::mem::take(&mut self.prompts) {
            self.clear_prompt(prompt.id);
        }
        self.group.clear();
        self.set_background(Vec::new());
        self.late_answer = None;
        for message in std::mem::take(&mut self.steered) {
            self.record_delivery(message, Delivery::Uncertain);
        }
        if let Some(agent) = self.agent.take() {
            self.stale = Some(agent);
            self.outdated = Status::default();
            self.generation += 1;
            self.host.forget_catalogue(self.id());
        }
        self.idle_since = None;
        // Its slot stays taken, but it is no longer one that can be asked to make room.
        self.host.agent_idle(self.id(), None);
        self.confirm_stopped()
    }

    /// Its slot is held until then.
    fn confirm_stopped(&mut self) -> Result<(), Failure> {
        if self.stale.is_some() {
            self.stop_stale()?;
            self.host.release_agent(self.id());
        }
        Ok(())
    }

    fn stop_stale(&mut self) -> Result<(), Failure> {
        if let Some(agent) = &mut self.stale {
            if let Err(failure) = agent.stop() {
                self.stop_retry_at = Instant::now() + self.host.config.retry_after;
                return Err(failure);
            }
            self.stale = None;
            self.process = None;
            let forgotten = lock(&self.host.core).store.forget_agent(self.id());
            self.report(forgotten);
        }
        Ok(())
    }

    /// For where there is nobody to tell that the agent would not stop.
    fn end_agent(&mut self) {
        let stopped = self.stop_agent();
        self.report(stopped);
        self.update_state();
    }

    fn accept(
        &mut self,
        request: &Request,
        background: &Arc<AtomicUsize>,
        said: Said,
        steer: bool,
    ) -> Result<Value, Failure> {
        let Said {
            text,
            images,
            author,
        } = said;
        let _claim = self.host.claim(request)?;
        if let Some(result) = self.replay(request)? {
            return Ok(result);
        }
        if self.record.summary.archived {
            return Err(Failure::invalid("This conversation is archived."));
        }
        if text.trim().is_empty() {
            return Err(Failure::invalid("The message is empty."));
        }
        images::check(&images)?;
        // Asked of every send, so that turning the setting off stops the next one.
        self.host.permit(self.record.summary.permissions)?;
        // Held until the message is stored: a replaced server waits for a setup script at work.
        let _setting_up = match self.record.needs_setup {
            true => {
                let admitted = self.admit_setup(background)?;
                self.prepare(&text)?;
                Some(admitted)
            }
            false => None,
        };
        let found = scan(&text);
        let before = self.record.clone();
        if self.record.untitled {
            let line = text.trim().lines().next().unwrap_or_default();
            self.record.summary.title = util::prefix(line, 80).to_owned();
            self.record.untitled = false;
        }
        self.record.summary.updated_at = util::now_iso();
        let message = util::uuid();
        let result = json!({"messageId": message});
        let id = self.record.summary.id.clone();
        let stored = lock(&self.host.core).atomically(|core| {
            core.staying()?;
            core.store.add_message(&id, &message, &text, &images)?;
            core.append(
                &id,
                EventBody::MessageUser {
                    message: message.clone(),
                    request: Some(request.id.clone()),
                    text: text.clone(),
                    images,
                    author,
                    delivery: Delivery::Queued,
                },
            )?;
            core.add_artifacts(&id, found, None, Some(&message))?;
            core.save(&self.record)?;
            core.store.accept(request, &result)
        });
        if let Err(failure) = stored {
            self.record = before;
            return Err(failure);
        }
        self.spoken = true;
        self.may_queue = true;
        // Only then: otherwise a send would announce "your move" before it is delivered.
        if std::mem::take(&mut self.given_up) {
            self.update_state();
        }
        // A person speaking starts the count again, and does not wait out the delay.
        let mut resume = self.resume.clone();
        resume.attempts = 0;
        // A stop was of what came before. One asked of a turn still running ends with that turn.
        if self.turn.is_none() && !self.awaiting_turn {
            resume.stopped = false;
        }
        if resume.due_ms.is_some() {
            resume.due_ms = Some(recovery::now_ms());
            self.retry_at = None;
        }
        let resuming = resume.due_ms.is_some();
        self.set_resume(resume);
        // Behind MyTerm's message, not into a turn ahead of it.
        if steer && !resuming {
            self.steer_through = Some(message);
        }
        Ok(result)
    }

    /// A setup script is a slow request like any other, and none starts on a server that has
    /// decided to leave.
    fn admit_setup(&self, background: &Arc<AtomicUsize>) -> Result<(Work, Work), Failure> {
        let config = &self.host.config;
        let core = lock(&self.host.core);
        core.staying()?;
        Work::admit(background, config.max_background_per_client)
            .zip(Work::admit(&self.host.background, config.max_background))
            .ok_or_else(|| {
                Failure::new(
                    ErrorCode::Busy,
                    "The server is still working on earlier requests. Try again shortly.",
                )
            })
    }

    fn prepare(&mut self, message: &str) -> Result<(), Failure> {
        let config = &self.host.config;
        let script = setup::configured(config)?;
        if let Some(script) = script {
            let summary = &self.record.summary;
            let answer = script.run(
                "prepare",
                &json!({
                    "agent": summary.agent,
                    "baseFolder": summary.base_folder,
                    "folder": summary.folder,
                    "title": summary.title,
                    "model": summary.model,
                    "reasoning": summary.reasoning,
                    "permissions": summary.permissions,
                    "profile": summary.profile,
                    "worktree": self.record.worktree,
                    "message": message,
                }),
                &config.environment,
            )?;
            let prepared: setup::Prepared = serde_json::from_value(answer).map_err(|_| {
                Failure::invalid("The setup script did not say which folder to use.")
            })?;
            if !Path::new(&prepared.folder).is_absolute() || !Path::new(&prepared.folder).is_dir() {
                return Err(Failure::invalid(
                    "The setup script's folder does not exist.",
                ));
            }
            // Adopted only once it is stored, so a failed send leaves no half of it behind.
            let mut record = self.record.clone();
            let summary = &mut record.summary;
            summary.folder = prepared.folder;
            summary.profile = prepared
                .profile
                .filter(|profile| !profile.is_empty())
                .or_else(|| summary.profile.take());
            summary.model = prepared.model.or_else(|| summary.model.take());
            summary.reasoning = prepared.reasoning.or_else(|| summary.reasoning.take());
            summary.permissions = prepared.permissions.unwrap_or(summary.permissions);
            summary.updated_at = util::now_iso();
            self.host.permit(record.summary.permissions)?;
            record.environment = prepared.environment;
            record.needs_setup = false;
            lock(&self.host.core).save(&record)?;
            self.record = record;
        } else {
            // Going ahead in the original folder would drop the worktree or environment chosen.
            return Err(Failure::invalid(
                "The setup script this conversation was created with is no longer set. \
                 Restore it, or start a new conversation.",
            ));
        }
        self.folder_facts = None;
        self.update_status();
        Ok(())
    }

    /// Records where a message has got to. The caller acts only if this succeeded.
    fn set_delivery(&self, message: &str, delivery: Delivery) -> Result<(), Failure> {
        lock(&self.host.core).atomically(|core| core.deliver(self.id(), message, delivery))
    }

    /// Says what became of the message the agent was handed, if that is still open. It is never
    /// sent again, however long recording this takes.
    fn settle(&mut self, delivery: Delivery) {
        if let Some(message) = self.sending.take() {
            self.record_delivery(message, delivery);
        }
    }

    fn next_queued(&self) -> Result<Option<Message>, Failure> {
        lock(&self.host.core)
            .store
            .oldest_message(self.id(), Delivery::Queued)
    }

    /// Hands the oldest queued message to the agent once it is free.
    fn deliver(&mut self) {
        // An agent still stopping holds its place; the queue waits until it has gone.
        if self.stale.is_some() {
            return;
        }
        // One on its way back to the queue goes before those behind it.
        let returning = |owed: &Owed| matches!(owed, Owed::Delivery(_, Delivery::Queued));
        if self.owed.iter().any(returning) {
            return;
        }
        if self.turn.is_some() {
            return self.steer_queued();
        }
        if self.awaiting_turn || self.late_answer.is_some() {
            return;
        }
        if self.record.summary.archived {
            return;
        }
        // The queue waits until the session is back.
        if self.resume.due_ms.is_some() {
            return self.try_resume();
        }
        // Only a conversation that has been spoken to can have anything queued.
        if !self.spoken || !self.may_queue {
            return;
        }
        if self.retry_at.is_some_and(|at| at > Instant::now()) {
            return;
        }
        self.retry_at = None;
        let message = match self.next_queued() {
            Ok(Some(message)) => message,
            Ok(None) => {
                self.may_queue = false;
                self.waiting_for_room = false;
                return;
            }
            Err(failure) => return self.back_off(failure),
        };
        if self.agent.is_none() {
            if !self.host.acquire_agent(self.id()) {
                // Asked on every wake: an agent busy a moment ago may be idle now.
                self.host.evict_idle_agent();
                self.waiting_for_room = true;
                self.update_state();
                return;
            }
            self.waiting_for_room = false;
            if let Err(failure) = self.start_agent() {
                // Nothing was handed over, so this one is certain.
                match self.set_delivery(&message.message, Delivery::Undelivered) {
                    Ok(()) if recovery::is_own_message(&message.message) => {
                        self.owe_resume("");
                        self.agent_failed(failure);
                    }
                    Ok(()) => self.agent_failed(failure),
                    Err(failure) => self.back_off(failure),
                }
                return;
            }
        }
        self.idle_since = None;
        self.host.agent_idle(self.id(), None);
        // Claimed before the agent sees it, so it can never be picked up twice.
        if let Err(failure) = self.set_delivery(&message.message, Delivery::Sending) {
            return self.back_off(failure);
        }
        self.sending = Some(message.message.clone());
        self.awaiting_turn = true;
        self.update_state();
        let Some(agent) = &mut self.agent else {
            return;
        };
        let sent = agent.send(message.input());
        self.note_process();
        if let Err(failure) = sent {
            // The agent may have received it before failing to say so.
            self.awaiting_turn = false;
            if recovery::is_own_message(&message.message) {
                self.owe_resume(&lost_work(&self.background));
            }
            self.end_agent();
            self.settle(Delivery::Uncertain);
            self.agent_failed(failure);
        }
    }

    fn request_steer(&mut self, message: String) -> Result<Value, Failure> {
        if self.record.summary.archived {
            return Err(Failure::invalid("This conversation is archived."));
        }
        self.host.permit(self.record.summary.permissions)?;
        // One that has just left the queue by itself needs nothing more. One waiting behind a
        // resume stays behind it.
        if self.resume_due().is_none() {
            self.steer_through = Some(message);
        }
        Ok(json!({}))
    }

    /// Hands the running turn what the person asked to put into it, in the order it was queued.
    fn steer_queued(&mut self) {
        let Some(through) = self.steer_through.clone() else {
            return;
        };
        if self.retry_at.is_some_and(|at| at > Instant::now()) {
            return;
        }
        self.retry_at = None;
        let queued = lock(&self.host.core)
            .store
            .messages(self.id(), Delivery::Queued);
        let mut queued = match queued {
            Ok(queued) => queued,
            Err(failure) => return self.back_off(failure),
        };
        let last = queued.iter().position(|queued| queued.message == through);
        queued.truncate(last.map_or(0, |last| last + 1));
        for handed in queued {
            let message = handed.message.clone();
            let Some(agent) = &mut self.agent else {
                return;
            };
            // Claimed before the agent sees it, so it can never be picked up twice.
            let claimed = lock(&self.host.core).atomically(|core| {
                core.deliver(&self.record.summary.id, &message, Delivery::Steering)
            });
            if let Err(failure) = claimed {
                return self.back_off(failure);
            }
            match agent.steer(&message, handed.input()) {
                Ok(Steer::Taken) => self.steered.push(message),
                Ok(Steer::Unanswered) => {
                    self.steered.push(message);
                    break;
                }
                Ok(Steer::Refused) => {
                    // It and those behind it wait for the turn to end, as if never steered.
                    self.record_delivery(message, Delivery::Queued);
                    break;
                }
                Err(failure) => {
                    self.steered.push(message);
                    self.steer_through = None;
                    self.owe_resume(&lost_work(&self.background));
                    self.finish_turn(TurnStatus::Failed);
                    self.end_agent();
                    self.agent_failed(failure);
                    return;
                }
            }
        }
        self.steer_through = None;
    }

    /// Says what became of a steered message, once.
    fn settle_steered(&mut self, message: &str, delivery: Delivery) {
        if let Some(index) = self.steered.iter().position(|steered| steered == message) {
            let message = self.steered.remove(index);
            self.record_delivery(message, delivery);
        }
    }

    fn back_off(&mut self, failure: Failure) {
        self.report(Err(failure));
        self.retry_at = Some(Instant::now() + self.host.config.retry_after);
    }

    fn agent_failed(&mut self, failure: Failure) {
        self.append(EventBody::Error {
            message: failure.message,
            code: None,
        });
        // What is queued behind still has to be tried, and nothing else may wake this actor.
        self.retry_at = Some(Instant::now() + TICK);
        self.update_state();
    }

    fn answer(
        &mut self,
        request: &Request,
        prompt: &str,
        decision: Decision,
        author: Author,
    ) -> Result<Value, Failure> {
        let _claim = self.host.claim(request)?;
        // The agent has it, though the log has yet to take that.
        let owed = self.owed.iter().any(|owed| {
            matches!(owed, Owed::Answered(_, given)
                if given.client == request.client && given.id == request.id
                    && given.fingerprint == request.fingerprint)
        });
        if owed {
            return Ok(json!({}));
        }
        match self.replay(request)? {
            Some(Value::Null) => return Err(unknown_answer()),
            Some(result) => return Ok(result),
            None => {}
        }
        let Some(index) = self.prompts.iter().position(|open| open.id == prompt) else {
            return Err(
                if lock(&self.host.core).store.has_prompt(self.id(), prompt)? {
                    Failure::new(ErrorCode::Resolved, "That was already answered.")
                } else {
                    Failure::not_found("That question does not exist.")
                },
            );
        };
        let open = &self.prompts[index];
        let choices = match open.kind {
            PromptKind::Permission => decision
                .choice
                .clone()
                .filter(|choice| ["allow", "allowSession", "deny"].contains(&choice.as_str()))
                .map(|choice| vec![choice]),
            PromptKind::Question => decision.choices.clone().filter(|choices| {
                choices
                    .iter()
                    .all(|choice| open.options.iter().any(|option| &option.id == choice))
                    && (!choices.is_empty() || decision.text.is_some())
            }),
        }
        .ok_or_else(|| Failure::invalid("That is not one of the answers."))?;
        let repeated = choices
            .iter()
            .enumerate()
            .any(|(at, choice)| choices[..at].contains(choice));
        let blank = decision
            .text
            .as_ref()
            .is_some_and(|text| text.trim().is_empty());
        if repeated || blank || (!open.multi && choices.len() > 1) {
            return Err(Failure::invalid("That is not one of the answers."));
        }
        let mut decision = decision;
        if let Some(mut notes) = decision.notes.take() {
            notes.retain(|_, note| !note.trim().is_empty());
            let misplaced = notes.iter().any(|(option, note)| {
                open.kind != PromptKind::Question
                    || !choices.contains(option)
                    || note.len() > NOTE_LIMIT
            });
            if misplaced {
                return Err(Failure::invalid("That note does not go with the answer."));
            }
            decision.notes = (!notes.is_empty()).then_some(notes);
        }
        let labels: Vec<_> = choices
            .iter()
            .filter_map(|choice| open.options.iter().find(|option| &option.id == choice))
            .map(|option| option.label.as_str())
            .collect();
        let label = match (&decision.text, labels.is_empty()) {
            (Some(text), true) => util::prefix(text, HEADLINE_LIMIT).to_owned(),
            _ => labels.join(", "),
        };
        let agent = self
            .agent
            .as_mut()
            .ok_or_else(|| Failure::internal("The agent is no longer running."))?;
        // Claimed before the agent hears it, with no result yet: what cannot be recorded is
        // not acted on, and a crash from here on leaves a retry told the truth.
        lock(&self.host.core).store.accept(request, &Value::Null)?;
        let answered = agent.answer(&open.key, &decision);
        if let Err(failure) = &answered {
            // These say the agent did not act. Anything else may have failed after it did.
            if matches!(
                failure.code,
                ErrorCode::Invalid
                    | ErrorCode::Resolved
                    | ErrorCode::Unsupported
                    | ErrorCode::AgentUnavailable
            ) {
                let forgotten = lock(&self.host.core).store.forget(request);
                self.report(forgotten);
                return answered.map(|()| Value::Null);
            }
        }
        let open = self.prompts.remove(index);
        self.idle_since = None;
        self.host.agent_idle(self.id(), None);
        if !open.blocking && self.turn.is_none() {
            let held = Work::admit(&self.host.background, usize::MAX);
            let until = Instant::now() + self.host.config.turn_start_grace;
            self.late_answer = held.map(|held| (until, held));
        }
        if let Err(failure) = answered {
            // Not offered again, as that could say the same thing to the agent twice.
            self.report(Err(failure));
            self.append(EventBody::PromptResolved {
                prompt: open.id,
                outcome: PromptOutcome::Cleared,
                by: None,
                choices: None,
                label: None,
            });
            self.append(EventBody::Error {
                message: unknown_answer().message,
                code: None,
            });
            self.update_state();
            return Err(unknown_answer());
        }
        let resolved = EventBody::PromptResolved {
            prompt: open.id,
            outcome: PromptOutcome::Answered,
            by: Some(author),
            choices: Some(choices),
            label: Some(label),
        };
        self.record_answer(resolved, request.clone());
        self.update_state();
        Ok(json!({}))
    }

    fn set(&mut self, change: Change, author: Author) -> Result<Value, Failure> {
        let (mut model, mut reasoning, mut permissions) = (None, None, None);
        match change {
            Change::Model(value) => {
                self.check_offered(&value, |factory| {
                    factory.models().into_iter().map(|model| model.id).collect()
                })?;
                if let Some(agent) = &mut self.agent {
                    agent.set_model(&value)?;
                }
                self.record.summary.model = Some(value.clone());
                // Until the agent says otherwise, the choice is what is in effect.
                self.outdated.model = self.figures.model.take().or(self.outdated.model.take());
                model = Some(value);
            }
            Change::Reasoning(value) => {
                self.check_offered(&value, |factory| factory.reasonings())?;
                if let Some(agent) = &mut self.agent {
                    agent.set_reasoning(&value)?;
                }
                self.record.summary.reasoning = Some(value.clone());
                self.outdated.reasoning = self
                    .figures
                    .reasoning
                    .take()
                    .or(self.outdated.reasoning.take());
                reasoning = Some(value);
            }
            Change::Permissions(value) => {
                self.host.permit(value)?;
                if let Some(agent) = &mut self.agent {
                    agent.set_permissions(value)?;
                }
                self.record.summary.permissions = value;
                permissions = Some(value);
            }
        }
        self.append(EventBody::SettingsChanged {
            model,
            reasoning,
            permissions,
            by: author,
        });
        self.save()?;
        self.update_status();
        Ok(json!({}))
    }

    /// With no agent running to refuse a setting, it is held to what the agent offers. A setup
    /// script may offer others of its own, and then its word is taken.
    fn check_offered(
        &self,
        value: &str,
        offered: impl Fn(&dyn AgentFactory) -> Vec<String>,
    ) -> Result<(), Failure> {
        if self.agent.is_some() || setup::configured(&self.host.config)?.is_some() {
            return Ok(());
        }
        let offered = self
            .host
            .agent(&self.record.summary.agent)
            .map(|factory| offered(factory.as_ref()))
            .unwrap_or_default();
        if offered.is_empty() || offered.iter().any(|known| known == value) {
            return Ok(());
        }
        Err(Failure::invalid("That agent does not offer this setting."))
    }

    fn agent_changed_permissions(&mut self, permissions: Permissions) {
        if self.record.summary.permissions == permissions {
            return;
        }
        self.record.summary.permissions = permissions;
        let name = match self.record.summary.agent.as_str() {
            "claude" => "Claude",
            "codex" => "Codex",
            "grok" => "Grok",
            "scripted" => "Scripted",
            other => other,
        };
        self.append(EventBody::SettingsChanged {
            model: None,
            reasoning: None,
            permissions: Some(permissions),
            by: Author {
                client_id: "agent".into(),
                name: name.to_owned(),
                kind: "agent".into(),
                account: None,
            },
        });
        let saved = self.save();
        self.report(saved);
        self.update_status();
    }

    fn archive(&mut self) -> Result<Value, Failure> {
        let mut record = self.record.clone();
        record.summary.archived = true;
        record.summary.updated_at = util::now_iso();
        // Tried and taken back first: if the log cannot hold it, the turn carries on.
        let tried = lock(&self.host.core).atomically(|core| {
            core.write_archive(&record)?;
            Err::<(), _>(Failure::internal(REHEARSED))
        });
        if let Err(failure) = tried {
            if failure.message != REHEARSED {
                return Err(failure);
            }
        }
        // Nothing is archived while its agent may still be working.
        self.stop_work()?;
        let mut record = self.record.clone();
        record.summary.archived = true;
        record.summary.updated_at = util::now_iso();
        lock(&self.host.core).atomically(|core| core.write_archive(&record))?;
        self.record = record;
        self.resume = Resume::default();
        self.given_up = false;
        self.review = false;
        self.forget_queue();
        self.update_state();
        Ok(json!({}))
    }

    /// Nothing is sent from the queue any more, nor put back on it.
    fn forget_queue(&mut self) {
        self.waiting_for_room = false;
        self.may_queue = false;
        self.steer_through = None;
        for owed in &mut self.owed {
            if let Owed::Delivery(_, delivery @ Delivery::Queued) = owed {
                *delivery = Delivery::Undelivered;
            }
        }
        self.retry_at = None;
    }

    /// Ends the agent, the commands it left running and the turn it was in.
    fn stop_work(&mut self) -> Result<(), Failure> {
        // Looked for first: once the agent has gone, nothing tells whose they were.
        let found = self
            .process
            .map_or_else(|| Ok(processes::Commands::new()), processes::commands_of)
            .map(|commands| self.left.extend(commands));
        let stopped = self.stop_agent();
        let ended = found.and(processes::end_commands(&mut self.left));
        let stopped = stopped.and(ended.map_err(|error| {
            Failure::internal(format!("A command of the agent may still be running: {error}"))
        }));
        if self.turn.is_some() || self.awaiting_turn {
            self.finish_turn(TurnStatus::Interrupted);
        }
        if stopped.is_err() {
            self.update_state();
        }
        stopped
    }

    /// The person closed the conversation. Its turn, queue, background work and any resume that was
    /// due all end, so that nothing of it runs until they write to it again.
    fn end(&mut self) -> Result<(), Failure> {
        if self.record.summary.archived {
            return Ok(());
        }
        // Before the agent is told, so that a crash from here on does not start it again.
        let id = self.id().to_owned();
        lock(&self.host.core).atomically(|core| {
            core.undeliver_queued(&id)?;
            core.store.save_resume(&id, &Resume { stopped: true, ..Resume::default() })
        })?;
        self.resume = Resume { stopped: true, ..Resume::default() };
        self.resume_held = false;
        self.review = false;
        self.forget_queue();
        // The stop stays on record until the next message: the log may not have the state yet, and
        // a crash would otherwise take the work for cut off and start it again.
        self.ending = true;
        let stopped = self.stop_work();
        self.ending = false;
        self.update_state();
        stopped
    }

    /// Goes out with the state, which the caller updates.
    fn set_background(&mut self, mut tasks: Vec<BackgroundTask>) {
        for task in &mut tasks {
            task.title = util::prefix(&task.title, HEADLINE_LIMIT).to_owned();
        }
        let mut core = lock(&self.host.core);
        if tasks.is_empty() {
            core.background.remove(self.id());
        } else if !core.background.contains(self.id()) {
            core.background.insert(self.id().to_owned());
        }
        drop(core);
        self.background = tasks;
        let gone: Vec<_> = self
            .outliving
            .iter()
            .filter(|item| !self.background.iter().any(|task| task.id == item.key))
            .map(|item| item.key.clone())
            .collect();
        for key in gone {
            self.fail_item(key);
        }
    }

    fn is_quiet(&self) -> bool {
        self.turn.is_none()
            && !self.awaiting_turn
            && self.late_answer.is_none()
            && !self.prompts.iter().any(|prompt| prompt.blocking)
    }

    /// Whether stopping the agent would lose nothing.
    fn is_idle(&self) -> bool {
        self.is_quiet() && self.background.is_empty()
    }

    fn check_idle(&mut self) {
        if self.agent.is_none() {
            return;
        }
        if !self.is_idle() {
            if self.idle_since.take().is_some() {
                self.host.agent_idle(self.id(), None);
            }
            return;
        }
        let since = *self.idle_since.get_or_insert_with(Instant::now);
        self.host.agent_idle(self.id(), Some(since));
        if self.prompts.is_empty() && since.elapsed() >= self.host.config.idle_timeout {
            self.end_agent();
        }
    }

    fn begin_turn(&mut self) -> String {
        self.awaiting_turn = false;
        self.late_answer = None;
        if self.resume.failed {
            let mut resume = self.resume.clone();
            resume.failed = false;
            self.set_resume(resume);
        }
        self.given_up = false;
        if let Some(turn) = &self.turn {
            return turn.id.clone();
        }
        let id = util::uuid();
        self.spoken = true;
        // Known before the agent's first command, which may name an issue only by number.
        self.folder_facts();
        self.turn = Some(Turn {
            id: id.clone(),
            started: Instant::now(),
            tool_calls: 0,
        });
        self.append(EventBody::TurnStarted { turn: id.clone() });
        id
    }

    fn agent_event(&mut self, event: AgentEvent) {
        // Only the agent doing something with the message shows it arrived. A turn starting
        // does not: an adapter can say that as soon as the message is queued to be written. Nor
        // does the end of anything this turn did not start.
        let is_late = matches!(&event, AgentEvent::ItemCompleted(end)
            if !self.items.iter().any(|item| item.key == end.key));
        if !is_late
            && matches!(
                event,
                AgentEvent::ItemStarted(_)
                    | AgentEvent::ItemDelta { .. }
                    | AgentEvent::ItemCompleted(_)
                    | AgentEvent::PromptRequested(_)
                    | AgentEvent::OpenUrl { .. }
                    | AgentEvent::TurnCompleted {
                        status: TurnStatus::Completed
                    }
            )
        {
            self.settle(Delivery::Delivered);
        }
        if !is_late
            && !matches!(
                event,
                AgentEvent::OpenUrl { .. }
                    | AgentEvent::Status(_)
                    | AgentEvent::Background(_)
                    | AgentEvent::Session { .. }
                    | AgentEvent::Steered { .. }
                    | AgentEvent::SteerLost { .. }
            )
        {
            self.review = false;
        }
        match event {
            AgentEvent::Session { session_id } => {
                if self.record.session_id.as_ref() != Some(&session_id) {
                    self.record.session_id = Some(session_id.clone());
                    self.append(EventBody::AgentSession { session_id });
                    let saved = self.save();
                    self.report(saved);
                }
            }
            AgentEvent::TurnStarted => {
                self.begin_turn();
            }
            AgentEvent::TurnCompleted { status } => {
                self.abandon_group();
                self.finish_turn(status);
                // The agent goes on to these by itself; nothing queued may cut in.
                self.awaiting_turn = !self.steered.is_empty();
                self.turn_ended(status);
            }
            AgentEvent::Steered { key } => self.settle_steered(&key, Delivery::Delivered),
            AgentEvent::SteerLost { key } => self.settle_steered(&key, Delivery::Uncertain),
            AgentEvent::ItemStarted(start) => self.start_item(start),
            AgentEvent::ItemDelta { key, text } => self.delta(&key, &text),
            AgentEvent::ItemHeadline { key, headline } => {
                if let Some(item) = self.items.iter_mut().find(|item| item.key == key) {
                    item.headline = util::prefix(&headline, HEADLINE_LIMIT).to_owned();
                    let body = EventBody::ItemHeadline {
                        item: item.id.clone(),
                        headline: item.headline.clone(),
                    };
                    self.live(body);
                }
            }
            AgentEvent::ItemCompleted(end) => self.complete_item(end),
            AgentEvent::PromptRequested(ask) => self.ask(ask),
            AgentEvent::PromptCleared { key } => {
                if let Some(index) = self.prompts.iter().position(|prompt| prompt.key == key) {
                    let prompt = self.prompts.remove(index);
                    self.clear_prompt(prompt.id);
                }
            }
            AgentEvent::Status(mut figures) => {
                unless_outdated(&mut figures.model, &mut self.outdated.model);
                unless_outdated(&mut figures.reasoning, &mut self.outdated.reasoning);
                self.figures = figures;
                self.update_status();
            }
            AgentEvent::Permissions(permissions) => self.agent_changed_permissions(permissions),
            AgentEvent::Background(tasks) => self.set_background(tasks),
            AgentEvent::OpenUrl { url } => {
                self.open(url);
                return;
            }
            AgentEvent::Error { message, code } => self.append(EventBody::Error {
                message: util::prefix(&message, PROMPT_LIMIT).to_owned(),
                code,
            }),
            AgentEvent::Exited => {
                let working = self.turn.is_some() || self.awaiting_turn;
                if working || !self.background.is_empty() {
                    let lost = lost_work(&self.background);
                    self.append(EventBody::Error {
                        message: format!("The agent stopped unexpectedly.{lost}"),
                        code: None,
                    });
                    // Background work left by a turn the agent failed is not worth repeating.
                    if working || !self.resume.failed {
                        self.owe_resume(&lost);
                    }
                }
                if working {
                    self.finish_turn(TurnStatus::Failed);
                }
                // What was known of its last turn ends with the agent.
                let mut resume = self.resume.clone();
                resume.stopped = false;
                resume.failed = false;
                self.set_resume(resume);
                self.end_agent();
            }
        }
        if self.turn.is_some() {
            self.check_space();
        }
        self.update_state();
    }

    fn start_item(&mut self, start: ItemStart) {
        let turn = self.begin_turn();
        let id = util::uuid();
        let headline = util::prefix(&start.headline, HEADLINE_LIMIT).to_owned();
        if start.kind == ItemKind::Tool {
            if let Some(turn) = &mut self.turn {
                turn.tool_calls += 1;
            }
        }
        let subagent = start.parent.is_some();
        let parent = start.parent.and_then(|key| {
            self.items
                .iter()
                .find(|item| item.key == key)
                .map(|item| item.id.clone())
        });
        self.save_detail(&id, start.input.as_ref(), None, None);
        self.append(EventBody::ItemStarted {
            item: id.clone(),
            turn,
            kind: start.kind,
            headline: headline.clone(),
            tool: start.tool.clone(),
            parent,
        });
        self.items.push(Item {
            key: start.key,
            id,
            kind: start.kind,
            headline,
            started: Instant::now(),
            input: start.input,
            shell: start.shell,
            tool: start.tool,
            subagent,
            answer_bytes: 0,
        });
    }

    fn delta(&mut self, key: &str, mut text: &str) {
        let Some(index) = self.items.iter().position(|item| item.key == key) else {
            return;
        };
        while !text.is_empty() {
            let piece = util::prefix(text, DELTA_LIMIT);
            text = &text[piece.len()..];
            let item = &mut self.items[index];
            let body = EventBody::ItemDelta {
                item: item.id.clone(),
                offset: item.answer_bytes,
                text: piece.to_owned(),
            };
            item.answer_bytes += piece.len() as u64;
            if item.kind == ItemKind::Text {
                let sent = lock(&self.host.core).stream(&self.record.summary.id, body);
                self.report(sent);
            } else {
                self.live(body);
            }
        }
    }

    fn complete_item(&mut self, end: ItemEnd) {
        let named = |item: &Item| item.key == end.key;
        let item = if let Some(index) = self.items.iter().position(named) {
            self.items.remove(index)
        } else if let Some(index) = self.outliving.iter().position(named) {
            self.outliving.remove(index)
        } else {
            return;
        };
        let input = end.input.or(item.input);
        let is_text = item.kind == ItemKind::Text;
        let mut files = Vec::new();
        let folder = Path::new(&self.record.summary.folder);
        if let Some(tool) = item.tool.as_deref() {
            if end.status == ItemStatus::Ok {
                artifacts::created_files(
                    tool,
                    input.as_ref(),
                    end.output.as_ref(),
                    folder,
                    &mut files,
                );
            }
        }
        if let Some(answer) = end.text.as_deref().filter(|_| is_text) {
            artifacts::linked_files(answer, folder, &mut files);
        }
        self.save_detail(
            &item.id,
            input.as_ref(),
            end.output.as_ref(),
            end.text.as_deref(),
        );
        let answer = end.text.filter(|_| is_text);
        let headline = util::prefix(&end.headline, HEADLINE_LIMIT).to_owned();
        let duration_ms = item.started.elapsed().as_millis() as u64;
        let mut kept = answer.as_deref().map(str::to_owned);
        let mut truncated = None;
        let body = loop {
            let body = EventBody::ItemCompleted {
                item: item.id.clone(),
                status: end.status,
                headline: headline.clone(),
                duration_ms,
                text: kept.clone(),
                truncated,
            };
            let length = serde_json::to_vec(&body).map_or(0, |bytes| bytes.len());
            match &mut kept {
                Some(text) if length > MAX_EVENT => {
                    let keep = util::prefix(text, text.len() / 8 * 7).len();
                    text.truncate(keep);
                    truncated = Some(true);
                }
                _ => break body,
            }
        };
        self.append(body);
        // Only what was said is read for links: a tool's input and output are what the agent
        // was looking at, not what it pointed to.
        if let Some(said) = answer.as_ref().filter(|_| !item.subagent) {
            let found = scan(said);
            self.add_artifacts(found, Some(&item.id), None);
        }
        if end.status == ItemStatus::Ok && item.shell {
            self.add_lookups(input.as_ref(), end.output.as_ref(), &item.id);
        }
        self.add_artifacts(files, Some(&item.id), None);
    }

    /// Warns once as the disk runs low, while there is still room to say so.
    fn check_space(&mut self) {
        let config = &self.host.config;
        if self
            .space_checked
            .is_some_and(|at| at.elapsed() < config.space_interval)
        {
            return;
        }
        self.space_checked = Some(Instant::now());
        let Some(free) = self.free_space() else {
            return;
        };
        if free >= SPACE_RECOVERED {
            self.space_low = false;
        } else if free < SPACE_LOW && !std::mem::replace(&mut self.space_low, true) {
            self.append(EventBody::Error {
                message: format!(
                    "The disk is almost full: {:.1} GB left. Agents can stop, and their work \
                     can be lost, when it runs out.",
                    free as f64 / 1e9
                ),
                code: Some("lowDiskSpace".into()),
            });
        }
    }

    fn save_detail(
        &self,
        item: &str,
        input: Option<&Value>,
        output: Option<&Value>,
        text: Option<&str>,
    ) {
        let stored = |value: &Value| match value.as_str() {
            Some(text) => text.to_owned(),
            None => value.to_string(),
        };
        let detail = Detail {
            input: input.map(stored),
            output: output.map(stored),
            text: text.map(str::to_owned),
            truncated: false,
        };
        let result = lock(&self.host.core)
            .store
            .save_detail(self.id(), item, detail);
        self.report(result);
    }

    /// Questions asked together are shown together or not at all: a card for some of them
    /// could never be finished.
    fn ask(&mut self, ask: PromptAsk) {
        let Some(group) = ask.group.as_ref().filter(|group| group.count > 1) else {
            return self.publish(vec![ask]);
        };
        let other = self.group.first().and_then(|held| held.group.as_ref());
        if other.is_some_and(|other| other.id != group.id) {
            self.abandon_group();
        }
        let count = group.count as usize;
        self.group.push(ask);
        if self.group.len() >= count {
            let asks = std::mem::take(&mut self.group);
            self.publish(asks);
        }
    }

    fn abandon_group(&mut self) {
        if !std::mem::take(&mut self.group).is_empty() {
            self.append(EventBody::Error {
                message: "Not all of the agent's questions arrived, so none are shown.".into(),
                code: None,
            });
        }
    }

    fn publish(&mut self, asks: Vec<PromptAsk>) {
        let turn = self.begin_turn();
        let first = asks.first().map(|ask| (ask.key.clone(), ask.kind));
        let shown: Result<Vec<_>, Failure> = asks
            .into_iter()
            .map(|ask| shown(ask, turn.clone()))
            .collect();
        let published = shown.and_then(|shown| {
            lock(&self.host.core).atomically(|core| {
                for (prompt, body) in &shown {
                    core.store.add_prompt(&self.record.summary.id, &prompt.id)?;
                    core.append(&self.record.summary.id, body.clone())?;
                }
                Ok(())
            })?;
            Ok(shown)
        });
        match published {
            Ok(shown) => self
                .prompts
                .extend(shown.into_iter().map(|(prompt, _)| prompt)),
            Err(failure) => {
                self.report(Err(failure));
                if let Some((key, kind)) = first {
                    self.refuse(&key, kind);
                }
            }
        }
    }

    /// Tells the agent no, for a request a person cannot be shown.
    fn refuse(&mut self, key: &str, kind: PromptKind) {
        self.append(EventBody::Error {
            message: "The agent asked for something too large to show, so it was declined.".into(),
            code: None,
        });
        let Some(agent) = &mut self.agent else {
            return;
        };
        let declined = match kind {
            PromptKind::Permission => agent.answer(
                key,
                &Decision {
                    choice: Some("deny".into()),
                    message: Some("The request was too large to show for approval.".into()),
                    ..Decision::default()
                },
            ),
            // Only that one: others may be waiting on the person.
            PromptKind::Question => agent.decline_question(key),
        };
        if let Err(failure) = declined {
            self.report(Err(failure));
            let stopped = self.agent.as_mut().map(|agent| agent.interrupt());
            if let Some(Err(failure)) = stopped {
                self.report(Err(failure));
            }
        }
    }

    fn clear_prompt(&mut self, prompt: String) {
        self.append(EventBody::PromptResolved {
            prompt,
            outcome: PromptOutcome::Cleared,
            by: None,
            choices: None,
            label: None,
        });
    }

    /// Closes an item the agent will say no more of.
    fn fail_item(&mut self, key: String) {
        let mut items = self.items.iter().chain(&self.outliving);
        let headline = items
            .find(|item| item.key == key)
            .map(|item| item.headline.clone())
            .unwrap_or_default();
        self.complete_item(ItemEnd {
            key,
            status: ItemStatus::Error,
            headline,
            input: None,
            output: None,
            text: None,
        });
    }

    fn finish_turn(&mut self, status: TurnStatus) {
        // A turn that ended without the agent showing anything may never have had the message.
        self.settle(match status {
            TurnStatus::Completed => Delivery::Delivered,
            _ => Delivery::Uncertain,
        });
        // An agent can fail before it ever said the turn had started.
        if self.turn.is_none() {
            if !self.awaiting_turn {
                return;
            }
            self.begin_turn();
        }
        // A question the agent did not wait on can still be answered after the turn.
        let (waited, open): (Vec<_>, Vec<_>) = std::mem::take(&mut self.prompts)
            .into_iter()
            .partition(|prompt| prompt.blocking);
        self.prompts = open;
        for prompt in waited {
            self.clear_prompt(prompt.id);
        }
        let unfinished: Vec<_> = self.items.iter().map(|item| item.key.clone()).collect();
        for key in unfinished {
            if self.background.iter().any(|task| task.id == key) {
                let index = self.items.iter().position(|item| item.key == key);
                self.outliving
                    .extend(index.map(|index| self.items.remove(index)));
            } else {
                self.fail_item(key);
            }
        }
        self.review = false;
        if let Some(turn) = self.turn.take() {
            self.append(EventBody::TurnCompleted {
                turn: turn.id,
                status,
                duration_ms: turn.started.elapsed().as_millis() as u64,
                tool_calls: turn.tool_calls,
            });
        }
        self.folder_facts = None;
        self.update_status();
    }

    /// Git is asked after a turn or a move, not for every figure the agent reports.
    fn folder_facts(&mut self) -> &FolderFacts {
        let folder = &self.record.summary.folder;
        if self
            .folder_facts
            .as_ref()
            .is_some_and(|facts| facts.folder != *folder)
        {
            self.folder_facts = None;
        }
        let environment = &self.host.config.environment;
        self.folder_facts.get_or_insert_with(|| FolderFacts {
            folder: folder.clone(),
            status: status::folder(Path::new(folder), environment),
            origin: status::origin(Path::new(folder), environment),
        })
    }

    fn update_status(&mut self) {
        let mut current = if self.record.needs_setup {
            Status::default()
        } else {
            self.folder_facts().status.clone()
        };
        let summary = &self.record.summary;
        let figures = self.figures.clone();
        current.folder = Some(summary.folder.clone());
        current.context_used = figures.context_used;
        current.context_window = figures.context_window;
        current.usage_limit = figures.usage_limit;
        current.model = figures.model.or_else(|| summary.model.clone());
        current.reasoning = figures.reasoning.or_else(|| summary.reasoning.clone());
        current.permissions = Some(summary.permissions);
        if current != self.status {
            self.status = current.clone();
            self.append(EventBody::StatusChanged { status: current });
        }
    }

    fn open(&mut self, url: String) {
        if self.record.summary.archived {
            return;
        }
        self.append(EventBody::OpenRequested {
            open: util::uuid(),
            url: url.clone(),
            turn: self.turn.as_ref().map(|turn| turn.id.clone()),
        });
        let item = self.items.last().map(|item| item.id.clone());
        self.add_artifacts(
            vec![Found {
                kind: ArtifactKind::Opened,
                url,
                title: None,
                definitive: true,
                path: None,
            }],
            item.as_deref(),
            None,
        );
        self.review = true;
        self.update_state();
    }

    /// The issues, work items and pull requests a shell command looked up or made with `gh`
    /// or `az`.
    fn add_lookups(&self, input: Option<&Value>, output: Option<&Value>, item: &str) {
        let Some(command) = input.and_then(|input| input["command"].as_str()) else {
            return;
        };
        let folder = &self.record.summary.folder;
        let origin = self
            .folder_facts
            .as_ref()
            .filter(|facts| facts.folder == *folder)
            .and_then(|facts| facts.origin.as_ref());
        let environment = self.host.agent_environment(&self.record);
        let found = gh::looked_up(command, output, Path::new(folder), origin, &environment);
        self.add_artifacts(found, Some(item), None);
    }

    fn add_artifacts(&self, found: Vec<Found>, item: Option<&str>, message: Option<&str>) {
        if found.is_empty() {
            return;
        }
        let result = lock(&self.host.core)
            .atomically(|core| core.add_artifacts(self.id(), found, item, message));
        self.report(result);
    }
}

/// Marks the failure that only undoes a rehearsed write.
const REHEARSED: &str = "rehearsed";

fn scan(text: &str) -> Vec<Found> {
    let mut found = Vec::new();
    artifacts::scan(text, &mut found);
    found
}

/// Drops a report that only repeats what held before the person's choice. A different one
/// is news, and ends the wait.
fn unless_outdated(reported: &mut Option<String>, outdated: &mut Option<String>) {
    if reported.is_some() && reported == outdated {
        *reported = None;
    } else if reported.is_some() {
        *outdated = None;
    }
}

/// What a person is told when nobody can say whether the agent got their answer.
fn unknown_answer() -> Failure {
    Failure::new(
        ErrorCode::Resolved,
        "The answer may not have reached the agent. Check its reply before saying it again.",
    )
}

impl Core {
    fn staying(&self) -> Result<(), Failure> {
        if self.leaving {
            return Err(Failure::new(
                ErrorCode::Busy,
                LEAVING,
            ));
        }
        Ok(())
    }

    fn deliver(&mut self, id: &str, message: &str, delivery: Delivery) -> Result<(), Failure> {
        self.store.set_delivery(id, message, delivery)?;
        self.append(
            id,
            EventBody::MessageDelivery {
                message: message.to_owned(),
                delivery,
            },
        )
        .map(|_| ())
    }

    /// What archiving writes: nothing still waiting will be sent.
    fn write_archive(&mut self, record: &Record) -> Result<(), Failure> {
        let id = &record.summary.id;
        self.undeliver_queued(id)?;
        self.store.save_resume(id, &Resume::default())?;
        self.save(record)
    }

    fn undeliver_queued(&mut self, id: &str) -> Result<(), Failure> {
        for message in self.store.messages(id, Delivery::Queued)? {
            self.store
                .set_delivery(id, &message.message, Delivery::Undelivered)?;
            self.append(
                id,
                EventBody::MessageDelivery {
                    message: message.message,
                    delivery: Delivery::Undelivered,
                },
            )?;
        }
        Ok(())
    }

    /// Lists what is new to the conversation. A guess made from a command's number is replaced,
    /// under the same artifact id, once the real URL turns up.
    fn add_artifacts(
        &mut self,
        conversation: &str,
        found: Vec<Found>,
        item: Option<&str>,
        message: Option<&str>,
    ) -> Result<(), Failure> {
        for artifact in found {
            let key = artifact.key();
            let id = match self.store.artifact(conversation, &key)? {
                None => util::uuid(),
                Some((id, false)) if artifact.definitive => id,
                Some(_) => continue,
            };
            if artifact.kind == ArtifactKind::File
                && self
                    .store
                    .artifacts_under(conversation, artifacts::FILE_KEY)?
                    >= artifacts::FILE_LIMIT
            {
                continue;
            }
            let name = artifact
                .path
                .as_deref()
                .and_then(|path| Path::new(path).file_name())
                .and_then(|name| name.to_str())
                .map(String::from);
            self.store
                .save_artifact(conversation, &key, &id, artifact.definitive)?;
            self.append(
                conversation,
                EventBody::ArtifactAdded {
                    artifact: id,
                    kind: artifact.kind,
                    url: artifact.url,
                    title: artifact.title,
                    source_item: item.map(String::from),
                    source_message: message.map(String::from),
                    path: artifact.path,
                    name,
                },
            )?;
        }
        Ok(())
    }
}

/// The event that shows `ask` and what is remembered of it, unless it is too big to show.
fn shown(ask: PromptAsk, turn: String) -> Result<(Prompt, EventBody), Failure> {
    let id = util::uuid();
    let mut options = ask.options;
    for option in &mut options {
        if let Some(preview) = &mut option.preview {
            preview.truncate(util::prefix(preview, PREVIEW_LIMIT).len());
        }
    }
    // A preview only illustrates, so it goes before the question does.
    let previews: usize = options
        .iter()
        .filter_map(|option| option.preview.as_ref().map(String::len))
        .sum();
    if previews > PREVIEW_BYTES {
        options.iter_mut().for_each(|option| option.preview = None);
    }
    let group = ask.group;
    // What a person approves is shown whole or not at all.
    let body = EventBody::PromptRequested {
        prompt: id.clone(),
        turn,
        kind: ask.kind,
        title: ask.title.clone(),
        detail: ask.detail,
        detail_format: ask.detail_format,
        command: ask.command,
        options: options.clone(),
        multi: ask.multi.then_some(true),
        blocking: ask.blocking,
        index: group.as_ref().map(|group| group.index),
        count: group.as_ref().map(|group| group.count),
        group: group.map(|group| group.id),
    };
    let option_bytes: usize = options
        .iter()
        .map(|option| {
            option.id.len()
                + option.label.len()
                + option.description.as_ref().map_or(0, String::len)
        })
        .sum();
    if options.len() > OPTION_LIMIT || option_bytes > OPTION_BYTES {
        return Err(Failure::new(
            ErrorCode::TooLarge,
            "Too many answers to show.",
        ));
    }
    let prompt = Prompt {
        key: ask.key,
        id,
        kind: ask.kind,
        title: util::prefix(&ask.title, HEADLINE_LIMIT).to_owned(),
        options,
        multi: ask.multi,
        blocking: ask.blocking,
    };
    Ok((prompt, body))
}
