//! The hosts of earlier releases that still run beside this one, and how their conversations come
//! here one at a time.
//!
//! An update does not end the host it replaces, because that host may have a turn running. This
//! one starts beside it, answers every client, and passes on what is for a conversation that the
//! older host still has. Each conversation is taken over once it has nothing running.
//!
//! A release that shares this log gives a conversation up when asked. One from before the second
//! log can only archive it, which stops its agent and refuses it new messages; its rows are then
//! copied here. What is about to happen is in the log before it does, so that whichever process
//! dies, the next start can tell where the conversation is.

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use super::{actor::Command, recovery, Core, Host};
use crate::conversation::events::{Delivery, StateKind, Summary, WaitingFor};
use crate::conversation::link::{self, Link};
use crate::conversation::processes;
use crate::conversation::protocol::{self, kind, ErrorCode, Failure};
use crate::conversation::store::{forwarded_client, Intent, Log, Member, Record, Request, Store};
use crate::conversation::supervisor;
use crate::conversation::util::{self, lock};
use crate::release;
use crate::update_journal::{self, Update};

/// How long a request waits for a conversation that is moving, or whose host has just gone.
const HOLD: Duration = Duration::from_secs(30);
/// How long a move waits for requests already passed on.
const DRAIN: Duration = Duration::from_secs(5);
/// How long an older host may take to end an agent.
const STOP_TIMEOUT: Duration = Duration::from_secs(60);
const ASK_TIMEOUT: Duration = Duration::from_secs(10);
/// A request sent just before this host's predecessor died reaches the older host well within it.
const LATE: Duration = Duration::from_secs(3);

/// Why a conversation stays with an older host, as clients are told it.
pub(crate) mod staying {
    pub const WORKING: &str = "working";
    pub const AWAITING_INPUT: &str = "awaitingInput";
    pub const BACKGROUND_JOBS: &str = "backgroundJobs";
    pub const RECENT_INPUT: &str = "recentInput";
    /// An app from before the update is still connected straight to the older host.
    pub const CLIENT_CONNECTED: &str = "clientConnected";
    pub const LOW_SPACE: &str = "lowSpace";
    pub const STOPPING: &str = "stopping";
    /// It could not be found out. Never taken for idle.
    pub const UNKNOWN: &str = "unknown";
}

/// The refusal a person reads when they ask for a move that has to wait.
fn refusal(code: &str) -> Failure {
    let why = match code {
        staying::WORKING => "It is still working.",
        staying::AWAITING_INPUT => "It is waiting for an answer.",
        staying::BACKGROUND_JOBS => "It has work running in the background.",
        staying::CLIENT_CONNECTED => "An older MyTerm window has to close first.",
        staying::LOW_SPACE => "There is not enough disk space to move it.",
        staying::STOPPING => "It is being moved now.",
        _ => "It could not be checked. Try again shortly.",
    };
    Failure::new(ErrorCode::Busy, why)
}

/// A running host that is older than this one.
pub(crate) struct Older {
    /// Its number in the shared log, or nothing for one from before there was one.
    pub shared: Option<i64>,
    pub process: Option<libc::pid_t>,
    version: Option<String>,
    /// Where it answers, which is not where it was started. Nothing until it has answered once.
    socket: Mutex<Option<PathBuf>>,
    /// Its log as it is now, whoever holds what.
    view: Mutex<Store>,
    control: Mutex<Option<Arc<Control>>>,
}

impl Older {
    pub fn socket(&self) -> Option<PathBuf> {
        lock(&self.socket).clone()
    }

    pub fn takes_images(&self) -> bool {
        self.shared.is_some()
    }

    /// What an earlier release answered to this very request, asked by the client directly.
    pub fn replay(&self, request: &Request) -> Result<Option<Value>, Failure> {
        match self.shared {
            Some(_) => Ok(None),
            None => lock(&self.view).replay(request),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Fence {
    Open,
    /// Requests wait here.
    Closed,
    /// As `Closed`, and the older host has been told to stop, so what it says is not shown.
    Stopping,
}

/// A conversation that an older host has.
pub(crate) struct Held {
    pub older: Arc<Older>,
    summary: Summary,
    staying: Option<&'static str>,
    fence: Fence,
    /// Requests passed on and not answered yet.
    waiting: usize,
}

impl Held {
    fn shown(&self) -> Value {
        let mut shown = json!(self.summary);
        if let Some(version) = &self.older.version {
            shown["heldBy"] = version.as_str().into();
        }
        shown["staying"] = self.staying.unwrap_or(staying::UNKNOWN).into();
        shown
    }
}

#[derive(Default)]
pub(crate) struct Registry {
    hosts: Mutex<Vec<Arc<Older>>>,
    /// Goes with the core's lock. Told whenever a conversation here changes hands or opens up.
    changed: Condvar,
    /// One conversation moves at a time.
    moving: Mutex<()>,
    /// Since when each move left over by a process that died has been looked at.
    unsettled: Mutex<HashMap<String, Instant>>,
}

/// The link that lists an older host's conversations and asks it for them.
struct Control {
    link: Link,
    answers: Arc<Mutex<HashMap<String, mpsc::Sender<(u8, Value)>>>>,
}

enum Asked {
    Done(Value),
    Refused(Failure),
    /// Whether it was carried out is not known.
    Lost,
}

impl Control {
    fn ask(&self, frame: u8, mut body: Value, within: Duration) -> Asked {
        let id = util::uuid();
        body["id"] = id.as_str().into();
        let (sender, receiver) = mpsc::channel();
        lock(&self.answers).insert(id.clone(), sender);
        let answer = match self.link.send(frame, &body) {
            Ok(()) => receiver.recv_timeout(within),
            Err(_) => Err(RecvTimeoutError::Disconnected),
        };
        lock(&self.answers).remove(&id);
        match answer {
            Ok((kind::OK, mut body)) => Asked::Done(body["result"].take()),
            Ok((_, body)) => Asked::Refused(Failure::new(
                ErrorCode::Busy,
                body["message"].as_str().unwrap_or("It was refused."),
            )),
            Err(_) => Asked::Lost,
        }
    }
}

/// The sockets that hosts answer on after a newer one took their place.
fn sockets_aside(directory: &Path) -> Vec<PathBuf> {
    match supervisor::set_aside(directory) {
        Ok(sockets) => sockets,
        Err(error) => {
            log_error!("Could not look for older conversation hosts: {error}");
            Vec::new()
        }
    }
}

/// Only tidies up, and does nothing to a host that still runs.
fn forget(socket: &Path) {
    if let Err(error) = supervisor::forget_aside(socket) {
        log_error!("Could not tidy up after an older conversation host: {error}");
    }
}

/// Where a new conversation has to be created now.
pub(crate) enum Place {
    Here,
    With(Arc<Older>),
    /// Nowhere, until it is known whether the update stays.
    Unsettled(Update),
}

/// Whether the release this host belongs to is there to stay. Until then nothing may be taken out
/// of the first log: an earlier release that is gone back to still has all of it, and would run
/// the same turns again. Once it has been gone back to, its frontend asks for its own build.
fn standing(config: &super::Config) -> Update {
    match update_journal::of_this_server() {
        Update::Accepted if config.is_replaced() => Update::Pending,
        update => update,
    }
}

/// What is known when a host starts.
#[derive(Default)]
pub(super) struct Found {
    pub hosts: Vec<Arc<Older>>,
    pub held: HashMap<String, Held>,
}

/// Joins the shared log, takes what belongs to hosts that have gone, and finds the ones that
/// still run.
pub(super) fn start(config: &super::Config, store: &mut Store) -> Result<Found, Failure> {
    let state = &config.state_directory;
    store.join(state, config.version.as_deref())?;
    // Found first. What one of them has is claimed here if it goes meanwhile, and the other way
    // round it would be neither claimed nor found.
    let mut found = Found {
        hosts: find(config, store)?,
        held: HashMap::new(),
    };
    store.claim(state)?;
    if !found.hosts.iter().any(|older| older.shared.is_none()) {
        if standing(config) == Update::Pending {
            found.hosts.extend(absent(state)?);
        } else {
            import_all(config, store)?;
        }
    }
    recovery::run(store, &config.resume_delays)?;
    let intents: HashSet<_> = store
        .intents()?
        .into_iter()
        .filter(|intent| !intent.given_back)
        .map(|intent| intent.conversation)
        .collect();
    for older in &found.hosts {
        for summary in held_by(older, store)? {
            let fence = match intents.contains(&summary.id) {
                true => Fence::Stopping,
                false => Fence::Open,
            };
            found.held.insert(
                summary.id.clone(),
                Held {
                    older: Arc::clone(older),
                    summary,
                    staying: None,
                    fence,
                    waiting: 0,
                },
            );
        }
    }
    Ok(found)
}

/// The conversations an older host still has, as its log tells it.
fn held_by(older: &Older, store: &Store) -> Result<Vec<Summary>, Failure> {
    let mut kept = Vec::new();
    for summary in lock(&older.view).summaries()? {
        let has_it = match older.shared {
            Some(id) => store.holder(&summary.id)? == Some(id),
            None => !store.has(&summary.id)?,
        };
        if has_it {
            kept.push(summary);
        }
    }
    Ok(kept)
}

/// The older hosts that answer now, and which they say they are.
fn answering(config: &super::Config) -> Vec<(PathBuf, link::Identity)> {
    let mut answering = Vec::new();
    for socket in config
        .socket_directory
        .iter()
        .flat_map(|directory| sockets_aside(directory))
    {
        match link::identify(&socket, &*config.authenticate_host) {
            Ok(identity) => answering.push((socket, identity)),
            Err(error) => {
                log_error!("An older conversation host does not answer: {error}");
                forget(&socket);
            }
        }
    }
    answering
}

fn find(config: &super::Config, store: &Store) -> Result<Vec<Arc<Older>>, Failure> {
    let state = &config.state_directory;
    let answering = answering(config);
    let others = store.others(state)?;
    let mut hosts = Vec::new();
    for other in &others {
        let socket = answering
            .iter()
            .find(|(_, identity)| identity.host == Some(other.id))
            .map(|(socket, _)| socket.clone());
        hosts.push(Arc::new(Older {
            shared: Some(other.id),
            process: Some(other.process),
            version: other
                .version
                .clone()
                .or_else(|| release::of_process(other.process)),
            socket: Mutex::new(socket),
            view: Mutex::new(Store::open(state)?),
            control: Mutex::default(),
        }));
    }
    let Some(view) = Store::view_first(state)? else {
        return Ok(hosts);
    };
    let first = answering
        .iter()
        .find(|(_, identity)| identity.host.is_none())
        .map(|(socket, identity)| (socket.clone(), identity.process));
    let process = match &first {
        Some((_, process)) => Some(*process),
        None => first_log_user(state, &others)?,
    };
    if let Some(process) = process {
        hosts.push(Arc::new(Older {
            shared: None,
            process: Some(process),
            version: release::of_process(process),
            socket: Mutex::new(first.map(|(socket, _)| socket)),
            view: Mutex::new(view),
            control: Mutex::default(),
        }));
    }
    Ok(hosts)
}

/// Stands for the host of the first log while it does not run and nothing may be taken from it.
fn absent(state: &Path) -> Result<Option<Arc<Older>>, Failure> {
    let Some(view) = Store::view_first(state)? else {
        return Ok(None);
    };
    Ok(Some(Arc::new(Older {
        shared: None,
        process: None,
        version: None,
        socket: Mutex::default(),
        view: Mutex::new(view),
        control: Mutex::default(),
    })))
}

/// A host from before the second log that runs and does not answer. Whoever has the first log open
/// and is not one of us is taken for it, and while there is one, nothing of that log is touched.
fn first_log_user(state: &Path, others: &[Member]) -> Result<Option<libc::pid_t>, Failure> {
    let open = processes::with_open(&state.join("conversations.sqlite")).map_err(|error| {
        Failure::internal(format!("Could not tell who has the earlier log: {error}."))
    })?;
    Ok(open.into_iter().find(|pid| {
        u32::try_from(*pid) != Ok(std::process::id())
            && !others.iter().any(|other| other.process == *pid)
    }))
}

/// Copies whatever is left in the first log, whose host has gone.
fn import_all(config: &super::Config, store: &Store) -> Result<Vec<String>, Failure> {
    let state = &config.state_directory;
    let Some(view) = Store::view_first(state)? else {
        return Ok(Vec::new());
    };
    let known = store.known()?;
    let mut left: Vec<_> = view.known()?.difference(&known).cloned().collect();
    left.sort();
    let intents = store.intents()?;
    for conversation in &left {
        // Without the archiving there is nothing of ours to undo, and what it was doing when its
        // host ended is closed off like any other.
        let archived = view.record(conversation)?.summary.archived;
        let intent = intents
            .iter()
            .find(|intent| archived && intent.conversation == *conversation);
        import(config, store, conversation, intent)?;
    }
    Ok(left)
}

fn import(
    config: &super::Config,
    store: &Store,
    conversation: &str,
    intent: Option<&Intent>,
) -> Result<(), Failure> {
    store
        .import(&config.state_directory, conversation, || match intent {
            Some(intent) => recovery::carry_over(store, &config.resume_delays, intent),
            None => Ok(()),
        })
        .map(|_| ())
}

impl Core {
    /// Every conversation that older hosts have, as a list shows them.
    pub(super) fn held_summaries(&self) -> impl Iterator<Item = (bool, String, Value)> + '_ {
        self.older.values().map(|held| {
            (
                held.summary.archived,
                held.summary.updated_at.clone(),
                held.shown(),
            )
        })
    }

    fn show_held(&mut self, conversation: &str) {
        let Some(held) = self.older.get(conversation) else {
            return;
        };
        match protocol::encode(kind::LIST_UPDATE, &json!({"summary": held.shown()})) {
            Ok(frames) => self.hub.publish_list(&frames),
            Err(failure) => log_error!("Could not send a conversation summary: {}", failure.message),
        }
    }

    /// Passes on what an older host said about a conversation to one client, unless the
    /// conversation is no longer that host's to speak for.
    pub(crate) fn relay_event(
        &mut self,
        client: u64,
        older: &Arc<Older>,
        conversation: &str,
        frame: u8,
        body: &Value,
    ) {
        let speaks = self.older.get(conversation).is_some_and(|held| {
            Arc::ptr_eq(&held.older, older) && held.fence != Fence::Stopping
        });
        let key = (client, conversation.to_owned());
        if !speaks || !self.followed.contains_key(&key) {
            return;
        }
        match protocol::encode(frame, body) {
            Ok(frames) => self.hub.send(client, frames),
            Err(failure) => {
                return log_error!("Could not pass on an event: {}", failure.message);
            }
        }
        if frame == kind::ERROR {
            self.followed.remove(&key);
        } else if let Some(seq) = body["seq"].as_u64() {
            self.followed.insert(key, seq);
        }
    }

    /// Notes how far a client is with a conversation an older host sends it, if `last` says it is
    /// up to date. Says `false` when that host does not have the conversation any more.
    pub(crate) fn follow(
        &mut self,
        client: u64,
        older: &Arc<Older>,
        conversation: &str,
        last: Option<u64>,
    ) -> bool {
        let has_it = self
            .older
            .get(conversation)
            .is_some_and(|held| Arc::ptr_eq(&held.older, older));
        let key = (client, conversation.to_owned());
        match last {
            Some(last) if has_it => self.followed.insert(key, last),
            _ => self.followed.remove(&key),
        };
        has_it
    }

    pub(crate) fn unfollow(&mut self, client: u64, conversation: &str) {
        self.followed.remove(&(client, conversation.to_owned()));
    }

    /// Has a client subscribe again to what it followed over a connection that was lost.
    pub(crate) fn lose_track(&mut self, client: u64, older: &Arc<Older>) {
        let followed: Vec<_> = self
            .followed
            .keys()
            .filter(|(follower, conversation)| {
                *follower == client
                    && self
                        .older
                        .get(conversation)
                        .is_some_and(|held| Arc::ptr_eq(&held.older, older))
            })
            .cloned()
            .collect();
        for key in followed {
            self.followed.remove(&key);
            self.hub.fell_behind(client, &key.1);
        }
    }

    pub(crate) fn forget_client(&mut self, client: u64) {
        self.hub.leave(client);
        self.followed.retain(|(follower, _), _| *follower != client);
    }

    /// Gives a client the events it has not had and keeps it up to date from here.
    fn adopt_client(&mut self, client: u64, conversation: &str, mut last: u64) -> Result<(), Failure> {
        loop {
            let events = self.store.after(conversation, last)?;
            let Some(newest) = events.last().map(|event| event.seq) else {
                break;
            };
            last = newest;
            for event in events {
                let body = json!({
                    "conversation": conversation, "seq": event.seq, "event": event.event.raw(),
                });
                self.hub.send(client, protocol::encode(kind::EVENT, &body)?);
            }
        }
        self.hub.subscribe(client, conversation, true);
        Ok(())
    }

    /// Makes clients that follow a conversation start again, when what they have may have a gap.
    fn unsettle_clients(&mut self, conversation: &str) {
        let clients: Vec<_> = self
            .followed
            .keys()
            .filter(|(_, followed)| followed == conversation)
            .cloned()
            .collect();
        for key in clients {
            self.followed.remove(&key);
            self.hub.fell_behind(key.0, conversation);
        }
    }
}

impl Host {
    pub(super) fn keep_older(&self, found: Vec<Arc<Older>>) {
        *lock(&self.older.hosts) = found;
    }

    /// Watches the older hosts and takes their conversations until there are none.
    pub(super) fn watch_older(self: &Arc<Self>) -> Result<(), Failure> {
        if lock(&self.older.hosts).is_empty() {
            self.ask_older_to_leave();
            return Ok(());
        }
        let host = Arc::clone(self);
        thread::Builder::new()
            .name("conversation-moves".into())
            .spawn(move || {
                while !host.stopping.load(Ordering::SeqCst) {
                    match host.look_after_older() {
                        Ok(true) => break,
                        Ok(false) => {}
                        Err(failure) => {
                            log_error!("Could not look after older conversations: {}", failure.message)
                        }
                    }
                    let next = Instant::now() + host.config.move_interval;
                    while Instant::now() < next && !host.stopping.load(Ordering::SeqCst) {
                        thread::sleep(host.config.move_interval.min(Duration::from_millis(100)));
                    }
                }
            })
            .map(|_| ())
            .map_err(|_| Failure::internal("Older conversations could not be looked after."))
    }

    /// One round. Says `true` once no older host is left, or a newer one has taken over.
    fn look_after_older(self: &Arc<Self>) -> Result<bool, Failure> {
        if !lock(&self.core).store.is_newest()? {
            return Ok(true);
        }
        let hosts = lock(&self.older.hosts).clone();
        for older in hosts {
            if self.is_gone(&older)? {
                if !self.awaits_update(&older) {
                    self.take_everything(&older)?;
                }
                continue;
            }
            self.refresh(&older);
        }
        self.settle_left_over()?;
        let conversations: Vec<_> = {
            let core = lock(&self.core);
            let mut held: Vec<_> = core
                .older
                .iter()
                .filter(|(_, held)| held.fence == Fence::Open)
                .map(|(id, held)| (held.summary.updated_at.clone(), id.clone()))
                .collect();
            held.sort();
            held.into_iter().map(|(_, id)| id).collect()
        };
        for conversation in conversations {
            if self.stopping.load(Ordering::SeqCst) {
                return Ok(false);
            }
            if let Err(failure) = self.take(&conversation, false) {
                // Waiting is not worth a line every second.
                if failure.code != ErrorCode::Busy {
                    log_error!("Conversation {conversation} did not move: {}", failure.message);
                }
            }
        }
        if lock(&self.core).older.is_empty() {
            self.ask_older_to_leave();
        }
        Ok(lock(&self.older.hosts).is_empty())
    }

    /// An older host leaves by itself once it has nothing running and this file names another
    /// build. Not said before every conversation has been looked at: by its own account it may
    /// have nothing running while an agent still has helpers at work.
    fn ask_older_to_leave(&self) {
        let (Some(directory), Some(line)) = (&self.config.socket_directory, &self.config.build_line)
        else {
            return;
        };
        let path = directory.join(super::BUILD_FILE);
        // Only the supervisor empties it, while hosts of several builds run. Anything else in it is
        // about the build that is wanted, which may not be this one any more.
        if self.config.log != Log::Second
            || self.is_superseded()
            // What is created meanwhile goes to it.
            || standing(&self.config) == Update::Pending
            || !matches!(fs::read(&path), Ok(current) if current.is_empty())
        {
            return;
        }
        if let Err(error) = supervisor::replace(&path, line) {
            log_error!("Could not ask the older conversation host to leave: {error}");
        }
    }

    fn is_gone(&self, older: &Older) -> Result<bool, Failure> {
        let others = lock(&self.core).store.others(&self.config.state_directory)?;
        if let Some(id) = older.shared {
            return Ok(!others.iter().any(|other| other.id == id));
        }
        // Only asked when the link is down, because that release logs every connection that says
        // nothing.
        let linked = lock(&older.control)
            .as_ref()
            .is_some_and(|control| control.link.is_open());
        if linked
            || older
                .socket()
                .is_some_and(|socket| UnixStream::connect(socket).is_ok())
        {
            return Ok(false);
        }
        Ok(first_log_user(&self.config.state_directory, &others)?.is_none())
    }

    /// Takes what a host that has gone still had. Its open turns are closed off and resumed, as
    /// after any other end of a host.
    fn take_everything(self: &Arc<Self>, older: &Arc<Older>) -> Result<(), Failure> {
        let _one = lock(&self.older.moving);
        let held: Vec<_> = {
            let mut core = lock(&self.core);
            // What it took on after the last look would otherwise be here with nobody to close off
            // and resume its work. Claiming takes it from every host that has gone.
            let hosts = lock(&self.older.hosts).clone();
            for host in hosts.iter().filter(|host| host.shared.is_some() || Arc::ptr_eq(host, older)) {
                core.list_new(host)?;
            }
            match older.shared {
                Some(_) => {
                    core.store.claim(&self.config.state_directory)?;
                }
                None => {
                    import_all(&self.config, &core.store)?;
                }
            }
            core.older
                .iter()
                .filter(|(_, held)| Arc::ptr_eq(&held.older, older))
                .map(|(id, _)| id.clone())
                .collect()
        };
        for conversation in &held {
            {
                let core = lock(&self.core);
                let record = core.store.record(conversation)?;
                core.store.atomically(|| {
                    recovery::close(
                        &core.store,
                        &self.config.resume_delays,
                        record,
                        recovery::STOPPED,
                        false,
                    )
                })?;
            }
            self.serve_from_here(conversation)?;
        }
        self.end_left_agents();
        lock(&self.older.hosts).retain(|other| !Arc::ptr_eq(other, older));
        if let Some(socket) = older.socket() {
            forget(&socket);
        }
        Ok(())
    }

    /// Keeps the link to an older host up, and lists what it has that is not listed yet.
    fn refresh(self: &Arc<Self>, older: &Arc<Older>) {
        let linked = lock(&older.control)
            .as_ref()
            .is_some_and(|control| control.link.is_open());
        if !linked {
            if let Err(error) = self.connect_control(older) {
                log_error!("Could not reach an older conversation host: {error}");
            }
        }
        if let Err(failure) = lock(&self.core).list_new(older) {
            log_error!("Could not read an older log: {}", failure.message);
        }
    }

    fn connect_control(self: &Arc<Self>, older: &Arc<Older>) -> std::io::Result<()> {
        // One that was too busy to answer when this host started may do so now.
        let socket = older.socket().or_else(|| {
            let found = answering(&self.config)
                .into_iter()
                .find(|(_, identity)| match older.shared {
                    Some(id) => identity.host == Some(id),
                    None => identity.host.is_none() && Some(identity.process) == older.process,
                })
                .map(|(socket, _)| socket);
            lock(&older.socket).clone_from(&found);
            found
        });
        let socket = socket.ok_or(std::io::ErrorKind::NotFound)?;
        let answers: Arc<Mutex<HashMap<String, mpsc::Sender<(u8, Value)>>>> = Arc::default();
        let (host, from, waiting) = (Arc::downgrade(self), Arc::clone(older), Arc::clone(&answers));
        let gone = Arc::clone(&answers);
        let client = forwarded_client("myterm-router");
        let link = Link::open(
            &socket,
            &*self.config.authenticate_host,
            json!({"clientId": client, "name": "MyTerm", "kind": "mac", "router": true}),
            move |frame, body| {
                if frame == kind::LIST_UPDATE {
                    if let (Some(host), Ok(summary)) =
                        (host.upgrade(), serde_json::from_value(body["summary"].clone()))
                    {
                        lock(&host.core).hear_of(&from, summary);
                    }
                } else if let Some(sender) =
                    body["id"].as_str().and_then(|id| lock(&waiting).remove(id))
                {
                    // Whoever asked may have given up.
                    let _ = sender.send((frame, body));
                }
            },
            // Dropping the senders tells everyone who waits.
            move || lock(&gone).clear(),
        )?;
        let control = Arc::new(Control { link, answers });
        *lock(&older.control) = Some(Arc::clone(&control));
        control.ask(kind::WATCH_LIST, json!({"on": true}), ASK_TIMEOUT);
        if let Asked::Done(list) = control.ask(kind::LIST, json!({}), ASK_TIMEOUT) {
            let mut core = lock(&self.core);
            for summary in list["conversations"].as_array().into_iter().flatten() {
                if let Ok(summary) = serde_json::from_value(summary.clone()) {
                    core.hear_of(older, summary);
                }
            }
        }
        Ok(())
    }

    /// Deals with moves that a host died in the middle of.
    fn settle_left_over(self: &Arc<Self>) -> Result<(), Failure> {
        let intents = lock(&self.core).store.intents()?;
        let mut unsettled = lock(&self.older.unsettled);
        unsettled.retain(|id, _| intents.iter().any(|intent| intent.conversation == *id));
        for intent in intents {
            self.step("leftOver");
            let conversation = &intent.conversation;
            let older = lock(&self.core)
                .older
                .get(conversation)
                .map(|held| Arc::clone(&held.older));
            let Some(older) = older else {
                lock(&self.core).store.withdraw(conversation)?;
                continue;
            };
            let _one = lock(&self.older.moving);
            let since = *unsettled
                .entry(conversation.clone())
                .or_insert_with(Instant::now);
            let archived = lock(&older.view).record(conversation)?.summary.archived;
            if archived && !self.shut(conversation) {
                continue;
            }
            // Read after the archiving was seen: a person's withdraws the record before it is
            // passed on, and it may have been since the list was read.
            let Some(intent) = lock(&self.core).store.intent(conversation)? else {
                self.reopen(conversation);
                continue;
            };
            if archived {
                self.copy(conversation, Some(&intent))?;
            } else if intent.given_back {
                self.renew(&older, &intent)?;
            } else if since.elapsed() >= LATE {
                lock(&self.core).store.give_back(conversation)?;
                self.reopen(conversation);
            }
        }
        Ok(())
    }

    /// Holds back requests and what the older host says, as while it is told to stop. Says `false`
    /// while a request that was already passed on is not answered.
    fn shut(&self, conversation: &str) -> bool {
        let deadline = Instant::now() + DRAIN;
        let mut core = lock(&self.core);
        while let Some(held) = core.older.get_mut(conversation) {
            held.fence = Fence::Stopping;
            if held.waiting == 0 {
                break;
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            core = self
                .older
                .changed
                .wait_timeout(core, left)
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .0;
        }
        true
    }

    /// Keeps the record of a conversation that was given back up to date, so that an archiving that
    /// happens after all can be told from what went on before it.
    fn renew(&self, older: &Older, known: &Intent) -> Result<(), Failure> {
        let conversation = &known.conversation;
        let now = Intent {
            given_back: true,
            ..intent(older, conversation)?
        };
        if now.summary.archived {
            return Ok(());
        }
        if now != *known {
            lock(&self.core).store.renew(&now)?;
        }
        let is_shut = lock(&self.core)
            .older
            .get(conversation)
            .is_some_and(|held| held.fence == Fence::Stopping);
        if is_shut {
            self.reopen(conversation);
        }
        Ok(())
    }

    /// Leaves a conversation that is known not to be stopped with its older host.
    fn give_back(&self, conversation: &str) -> Result<(), Failure> {
        lock(&self.core).store.withdraw(conversation)?;
        self.reopen(conversation);
        Ok(())
    }

    /// Lets requests through to the older host again, and clients hear it again.
    fn reopen(&self, conversation: &str) {
        let mut core = lock(&self.core);
        core.unsettle_clients(conversation);
        self.open_fence(&mut core, conversation);
    }

    fn open_fence(&self, core: &mut Core, conversation: &str) {
        if let Some(held) = core.older.get_mut(conversation) {
            held.fence = Fence::Open;
        }
        self.older.changed.notify_all();
    }

    /// The older host a request has to go to, counted as waiting there until `answered`. Waits
    /// while the conversation is moving, so that the request reaches one host and only one.
    pub(crate) fn enter(&self, conversation: &str) -> Result<Option<Arc<Older>>, Failure> {
        let deadline = Instant::now() + HOLD;
        let mut core = lock(&self.core);
        loop {
            match core.older.get_mut(conversation) {
                None => return Ok(None),
                Some(held) if held.fence == Fence::Open => {
                    held.waiting += 1;
                    return Ok(Some(Arc::clone(&held.older)));
                }
                Some(_) => {}
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() || self.stopping.load(Ordering::SeqCst) {
                return Err(Failure::new(
                    ErrorCode::Busy,
                    "This conversation is moving to the updated server. Try again shortly.",
                ));
            }
            core = self
                .older
                .changed
                .wait_timeout(core, left.min(Duration::from_millis(500)))
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .0;
        }
    }

    pub(crate) fn answered(&self, core: &mut Core, conversation: &str) {
        if let Some(held) = core.older.get_mut(conversation) {
            held.waiting = held.waiting.saturating_sub(1);
        }
        self.older.changed.notify_all();
    }

    /// The older host that has a conversation now.
    pub(crate) fn older_with(&self, conversation: &str) -> Option<Arc<Older>> {
        lock(&self.core)
            .older
            .get(conversation)
            .map(|held| Arc::clone(&held.older))
    }

    /// Whether a conversation in an older host's log may not be taken from it even if it has gone.
    pub(crate) fn awaits_update(&self, older: &Older) -> bool {
        older.shared.is_none() && standing(&self.config) == Update::Pending
    }

    pub(crate) fn place_for_new(&self) -> Place {
        let update = match self.config.log {
            Log::First => Update::Accepted,
            Log::Second => standing(&self.config),
        };
        let hosts = lock(&self.older.hosts);
        // A release that shares this log finds here whatever it finds anywhere.
        if update == Update::Accepted || hosts.iter().any(|older| older.shared.is_some()) {
            return Place::Here;
        }
        hosts
            .iter()
            .find(|older| older.process.is_some())
            .map_or(Place::Unsettled(update), |older| Place::With(Arc::clone(older)))
    }

    /// As `place_for_new`, except that an earlier release's host that was already asked for this one
    /// is asked again for as long as it runs: it may still be making it, and honours an id once.
    pub(crate) fn place_for_create(&self, request: &Request) -> Result<Place, Failure> {
        let asked = self.config.log == Log::Second
            && lock(&self.core).store.has_passed_create(request)?;
        let older = lock(&self.older.hosts)
            .iter()
            .find(|older| asked && older.shared.is_none())
            .cloned();
        match older {
            Some(older) if !self.is_gone(&older)? => Ok(Place::With(older)),
            _ => Ok(self.place_for_new()),
        }
    }

    pub(crate) fn is_stopping(&self) -> bool {
        self.stopping.load(Ordering::SeqCst)
    }

    /// Whether an earlier release's frontend runs again and asks for its own build.
    pub(crate) fn was_gone_back_from(&self) -> bool {
        self.config.log == Log::Second && !self.is_superseded() && self.config.is_replaced()
    }

    /// Puts a host from before the second log back where its release looks for it. Another one
    /// would otherwise be started beside it, on the same log.
    pub(crate) fn make_way_for_older(&self) {
        let Some(directory) = &self.config.socket_directory else {
            return;
        };
        let aside = lock(&self.older.hosts)
            .iter()
            .filter(|older| older.shared.is_none())
            .find_map(|older| older.socket());
        let Some(aside) = aside else {
            return;
        };
        if let Err(error) = supervisor::step_back(&aside, &directory.join(supervisor::SOCKET)) {
            log_error!("Could not make way for the earlier conversation host: {error}");
        }
    }

    /// What an older host already answered to a request that names no conversation.
    pub(super) fn answered_before(&self, request: &Request) -> Result<Option<Value>, Failure> {
        let hosts = lock(&self.older.hosts).clone();
        for older in hosts {
            if let Some(result) = older.replay(request)? {
                // What the client asks next has to find the conversation.
                lock(&self.core).list_new(&older)?;
                return Ok(Some(result));
            }
        }
        Ok(None)
    }

    /// Moves what a person asked for, without waiting for it to have been quiet. Anything that
    /// is running still keeps a conversation where it is.
    pub(crate) fn move_now(self: &Arc<Self>, target: protocol::Move) -> Result<Value, Failure> {
        let wanted = match (&target.conversation, target.all) {
            (Some(one), false) => vec![one.clone()],
            (None, true) => lock(&self.core).older.keys().cloned().collect(),
            _ => return Err(Failure::invalid("Name one conversation, or ask for all.")),
        };
        if let Some(one) = &target.conversation {
            if self.older_with(one).is_none() {
                lock(&self.core).store.record(one)?;
            }
        }
        let (mut moved, mut staying) = (Vec::new(), Vec::new());
        for conversation in wanted {
            match self.take(&conversation, true) {
                Ok(()) => moved.push(conversation),
                Err(failure) => {
                    if failure.code != ErrorCode::Busy {
                        log_error!("Conversation {conversation} did not move: {}", failure.message);
                    }
                    let core = lock(&self.core);
                    let shown = core.older.get(&conversation).map(Held::shown);
                    staying.push(json!({
                        "conversation": conversation,
                        "heldBy": shown.as_ref().map(|shown| shown["heldBy"].clone()),
                        "staying": shown.map(|shown| shown["staying"].clone()),
                    }));
                }
            }
        }
        Ok(json!({"moved": moved, "staying": staying}))
    }

    /// Takes one conversation from its older host if nothing of it is running.
    pub(crate) fn take(self: &Arc<Self>, conversation: &str, at_once: bool) -> Result<(), Failure> {
        let _one = lock(&self.older.moving);
        let Some(older) = self.older_with(conversation) else {
            return Ok(());
        };
        if !lock(&self.core).store.is_newest()? {
            return Err(refusal(staying::UNKNOWN));
        }
        // The updater may still go back to the older release by itself, which would start it again.
        // One that is already on its way has to arrive.
        let waits = lock(&self.core)
            .older
            .get(conversation)
            .is_some_and(|held| held.fence == Fence::Open);
        if waits && standing(&self.config) != Update::Accepted {
            self.stays(conversation, staying::UNKNOWN);
            return Err(refusal(staying::UNKNOWN));
        }
        let quiet = match at_once {
            true => Duration::ZERO,
            false => self.config.move_quiet,
        };
        if let Err(code) = self.judge(&older, conversation, quiet) {
            self.stays(conversation, code);
            return Err(refusal(code));
        }
        let result = self.close_fence(conversation).and_then(|()| {
            // Read before the second look: whatever the older host adds after this was not there
            // when the conversation was found idle.
            let intent = intent(&older, conversation)?;
            self.judge(&older, conversation, quiet)
                .map_err(|code| {
                    self.stays(conversation, code);
                    refusal(code)
                })?;
            match older.shared {
                Some(_) => self.ask_for(&older, conversation),
                None => self.stop_and_copy(&older, conversation, &intent, quiet),
            }
        });
        let mut core = lock(&self.core);
        let still_fenced = core
            .older
            .get(conversation)
            .is_some_and(|held| held.fence == Fence::Closed);
        if still_fenced {
            self.open_fence(&mut core, conversation);
        }
        result
    }

    fn stays(&self, conversation: &str, code: &'static str) {
        let mut core = lock(&self.core);
        if let Some(held) = core.older.get_mut(conversation) {
            if held.staying.replace(code) != Some(code) {
                core.show_held(conversation);
            }
        }
    }

    /// Holds back new requests and waits for those already passed on.
    fn close_fence(&self, conversation: &str) -> Result<(), Failure> {
        let deadline = Instant::now() + DRAIN;
        let mut core = lock(&self.core);
        loop {
            let Some(held) = core.older.get_mut(conversation) else {
                return Ok(());
            };
            held.fence = Fence::Closed;
            if held.waiting == 0 {
                return Ok(());
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                drop(core);
                self.stays(conversation, staying::WORKING);
                return Err(refusal(staying::WORKING));
            }
            core = self
                .older
                .changed
                .wait_timeout(core, left)
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .0;
        }
    }

    /// Whether nothing of a conversation would be lost by stopping its agent now.
    fn judge(&self, older: &Older, conversation: &str, quiet: Duration) -> Result<(), &'static str> {
        let unknown = |what: String| {
            log_error!("Conversation {conversation} could not be checked: {what}");
            staying::UNKNOWN
        };
        let shown = match lock(&self.core).older.get(conversation) {
            Some(held) => held.summary.state.clone(),
            None => return Ok(()),
        };
        let session = {
            let view = lock(&older.view);
            let read = |failure: Failure| unknown(failure.message);
            let record = view.record(conversation).map_err(read)?;
            if record.summary.archived {
                return Ok(());
            }
            for state in [&shown, &record.summary.state] {
                if matches!(
                    state.waiting_for,
                    Some(WaitingFor::Permission | WaitingFor::Question)
                ) {
                    return Err(staying::AWAITING_INPUT);
                }
                if state.kind == StateKind::Working {
                    return Err(staying::WORKING);
                }
                if !state.background.is_empty() {
                    return Err(staying::BACKGROUND_JOBS);
                }
            }
            for (kind, _) in view.open_work(conversation).map_err(read)? {
                return Err(match kind.as_str() {
                    "prompt" => staying::AWAITING_INPUT,
                    _ => staying::WORKING,
                });
            }
            for delivery in [Delivery::Queued, Delivery::Sending, Delivery::Steering] {
                let message = view.oldest_message(conversation, delivery).map_err(read)?;
                if message.is_some() {
                    return Err(staying::WORKING);
                }
            }
            if view.resume(conversation).map_err(read)?.due_ms.is_some() {
                return Err(staying::WORKING);
            }
            if !quiet.is_zero() && record.summary.updated_at > quiet_since(quiet) {
                return Err(staying::RECENT_INPUT);
            }
            record.session_id
        };
        let Some(process) = older.process else {
            return Err(staying::UNKNOWN);
        };
        if older.shared.is_none() {
            let mut ours = vec![libc::pid_t::try_from(std::process::id())
                .map_err(|error| unknown(error.to_string()))?];
            ours.extend(
                lock(&self.older.hosts)
                    .iter()
                    .filter(|other| other.shared.is_some())
                    .filter_map(|other| other.process),
            );
            match processes::has_other_clients(process, &ours) {
                Ok(false) => {}
                Ok(true) => return Err(staying::CLIENT_CONNECTED),
                Err(error) => return Err(unknown(error.to_string())),
            }
        }
        match processes::has_more_running(process, conversation, session.as_deref()) {
            Ok(false) => Ok(()),
            Ok(true) => Err(staying::BACKGROUND_JOBS),
            Err(error) => Err(unknown(error.to_string())),
        }
    }

    /// Asks a host that shares this log to hand a conversation over. It checks again itself, and
    /// writes the change of hands as one step.
    fn ask_for(self: &Arc<Self>, older: &Older, conversation: &str) -> Result<(), Failure> {
        let own = lock(&self.core).store.host();
        let control = lock(&older.control).clone();
        let asked = match control {
            Some(control) => control.ask(
                kind::RELEASE,
                json!({"conversation": conversation, "to": own}),
                STOP_TIMEOUT,
            ),
            None => Asked::Lost,
        };
        self.step("asked");
        if lock(&self.core).store.holder(conversation)? == own {
            return self.serve_from_here(conversation);
        }
        let code = match asked {
            Asked::Refused(failure) => [
                staying::WORKING,
                staying::AWAITING_INPUT,
                staying::BACKGROUND_JOBS,
            ]
            .into_iter()
            .find(|code| *code == failure.message)
            .unwrap_or(staying::UNKNOWN),
            _ => staying::UNKNOWN,
        };
        self.stays(conversation, code);
        Err(refusal(code))
    }

    /// Moves a conversation from a host that can only archive it.
    fn stop_and_copy(
        self: &Arc<Self>,
        older: &Older,
        conversation: &str,
        intent: &Intent,
        quiet: Duration,
    ) -> Result<(), Failure> {
        if intent.summary.archived {
            // By a person, unless it was given back and then archived for us after all.
            let ours = lock(&self.core).store.intent(conversation)?;
            return self.copy(conversation, ours.as_ref());
        }
        let size = lock(&older.view).size(conversation)?;
        let needed = size.saturating_mul(2).saturating_add(self.config.resume_space_floor);
        if (self.config.free_space)(&self.config.state_directory).is_some_and(|free| free < needed) {
            self.stays(conversation, staying::LOW_SPACE);
            return Err(refusal(staying::LOW_SPACE));
        }
        let Some(control) = lock(&older.control).clone() else {
            self.stays(conversation, staying::UNKNOWN);
            return Err(refusal(staying::UNKNOWN));
        };
        {
            let mut core = lock(&self.core);
            core.store.intend(intent)?;
            if let Some(held) = core.older.get_mut(conversation) {
                held.fence = Fence::Stopping;
            }
        }
        self.step("recorded");
        // Recording it waits for the disk. An agent can start something by itself at any time, and
        // the less there is between the last look and the asking, the less of that is cut off.
        if let Err(code) = self.still_idle(older, intent, quiet) {
            self.give_back(conversation)?;
            self.stays(conversation, code);
            return Err(refusal(code));
        }
        self.step("checked");
        let asked = control.ask(
            kind::ARCHIVE,
            json!({"conversation": conversation}),
            STOP_TIMEOUT,
        );
        self.step("archived");
        // The log says what happened, whatever became of the answer.
        if !lock(&older.view).record(conversation)?.summary.archived {
            if let Asked::Refused(failure) = asked {
                log_error!("An older host kept conversation {conversation}: {}", failure.message);
                self.give_back(conversation)?;
            }
            // Otherwise it may still be on its way, and is settled on a later round.
            self.stays(conversation, staying::STOPPING);
            return Err(refusal(staying::STOPPING));
        }
        self.copy(conversation, Some(intent))
    }

    fn still_idle(
        &self,
        older: &Older,
        intent: &Intent,
        quiet: Duration,
    ) -> Result<(), &'static str> {
        self.judge(older, &intent.conversation, quiet)?;
        // Looking at processes takes a while. Whatever it does shows here first.
        match lock(&older.view).head(&intent.conversation) {
            Ok(head) if head == intent.head => Ok(()),
            Ok(_) => Err(staying::WORKING),
            Err(failure) => {
                log_error!("An older log could not be read: {}", failure.message);
                Err(staying::UNKNOWN)
            }
        }
    }

    fn copy(self: &Arc<Self>, conversation: &str, intent: Option<&Intent>) -> Result<(), Failure> {
        import(&self.config, &lock(&self.core).store, conversation, intent)?;
        self.step("copied");
        self.serve_from_here(conversation)
    }

    /// Makes this host the one clients hear a conversation from, without a gap or a repeat.
    fn serve_from_here(self: &Arc<Self>, conversation: &str) -> Result<(), Failure> {
        let owes = {
            let mut core = lock(&self.core);
            let record = core.store.record(conversation)?;
            let followers: Vec<_> = core
                .followed
                .iter()
                .filter(|((_, followed), _)| followed == conversation)
                .map(|((client, _), last)| (*client, *last))
                .collect();
            core.older.remove(conversation);
            for (client, last) in followers {
                core.followed.remove(&(client, conversation.to_owned()));
                if let Err(failure) = core.adopt_client(client, conversation, last) {
                    log_error!("Conversation {conversation}: {}", failure.message);
                    core.hub.fell_behind(client, conversation);
                }
            }
            core.push_summary(&record);
            !record.summary.archived
                && core
                    .store
                    .waiting_to_send()?
                    .iter()
                    .any(|waiting| waiting == conversation)
        };
        self.older.changed.notify_all();
        self.step("served");
        if owes {
            self.command(conversation, Command::Wake)?;
        }
        Ok(())
    }

    pub(super) fn step(&self, name: &str) {
        if let Some(after_step) = &self.config.after_step {
            after_step(name);
        }
    }

    /// Whether a newer host has everything this one had. Work on a new conversation counts as
    /// having something.
    pub(crate) fn has_handed_over(&self) -> bool {
        if !self.is_superseded()
            || !lock(&self.claims.0).is_empty()
            || self.background.load(Ordering::SeqCst) != 0
        {
            return false;
        }
        let mut core = lock(&self.core);
        let empty = matches!(core.store.records(), Ok(records) if records.is_empty());
        core.leaving |= empty;
        empty
    }

    pub(crate) fn is_superseded(&self) -> bool {
        // A log that cannot be read says nothing about a newer host.
        self.config.log == Log::Second
            && matches!(lock(&self.core).store.is_newest(), Ok(false))
    }
}

impl Core {
    /// Lists what an older host's log says it has and that is not listed yet.
    fn list_new(&mut self, older: &Arc<Older>) -> Result<(), Failure> {
        for summary in held_by(older, &self.store)? {
            if !self.older.contains_key(&summary.id) {
                self.hold(older, summary);
            }
        }
        Ok(())
    }

    fn hold(&mut self, older: &Arc<Older>, summary: Summary) {
        let conversation = summary.id.clone();
        self.older.insert(
            conversation.clone(),
            Held {
                older: Arc::clone(older),
                summary,
                staying: None,
                fence: Fence::Open,
                waiting: 0,
            },
        );
        self.show_held(&conversation);
    }

    /// Takes in what an older host says about one of its conversations. It also lists ones it no
    /// longer has, and ones a still older host has.
    pub(crate) fn hear_of(&mut self, older: &Arc<Older>, summary: Summary) {
        if let Some(held) = self.older.get_mut(&summary.id) {
            if Arc::ptr_eq(&held.older, older) && held.fence != Fence::Stopping {
                let conversation = summary.id.clone();
                // Archived for a move that was given up on, which is now finished instead.
                let late = summary.archived
                    && matches!(self.store.intent(&conversation), Ok(Some(intent)) if intent.given_back);
                if late {
                    held.fence = Fence::Stopping;
                    return;
                }
                held.summary = summary;
                self.show_held(&conversation);
            }
            return;
        }
        let has_it = match older.shared {
            Some(id) => self.store.holder(&summary.id).map(|holder| holder == Some(id)),
            None => self.store.has(&summary.id).map(|has| !has),
        };
        match has_it {
            Ok(true) => self.hold(older, summary),
            Ok(false) => {}
            Err(failure) => log_error!("Could not place a conversation: {}", failure.message),
        }
    }
}

fn intent(older: &Older, conversation: &str) -> Result<Intent, Failure> {
    let view = lock(&older.view);
    // The head first: an event written in between is then seen as later, never missed.
    let head = view.head(conversation)?;
    let Record { summary, .. } = view.record(conversation)?;
    Ok(Intent {
        conversation: conversation.to_owned(),
        head,
        summary,
        resume: view.resume(conversation)?,
        given_back: false,
    })
}

/// The latest time something may have happened for it to count as quiet, as summaries write it.
fn quiet_since(quiet: Duration) -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let then = now.saturating_sub(quiet).as_secs();
    util::iso(i64::try_from(then).unwrap_or(i64::MAX))
}
