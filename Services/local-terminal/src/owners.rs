//! The session owners one frontend serves at a time. New sessions go to the current one. Owners of
//! earlier releases keep the sessions they have until each can be moved.

use crate::server::{HEADER_SIZE, MAX_FRAME, NO_SESSION, RESTORE_UNAVAILABLE};
use crate::socket::{peer_audit_token, peer_pid, PeerAuditToken};
use myterm_server::update_journal::{Update, SETTLE_LIMIT, UNFINISHED};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

pub(crate) type Identifier = [u8; 16];

const START: u8 = 1;
const ATTACH: u8 = 2;
const LAUNCH: u8 = 5;
const VIEW_ATTACH: u8 = 6;
const CHECKPOINT_LAUNCH: u8 = 11;
const CHECKPOINT_ATTACH: u8 = 12;
const STOP_SESSION: u8 = 14;
const QUERY_CONTROL: u8 = 15;
const CAPABILITIES: u8 = 16;
const REPLAY_LAUNCH: u8 = 17;
const REPLAY_ATTACH: u8 = 18;
const RESUME: u8 = 19;
const LIST_SESSIONS: u8 = 20;
const SET_RESTORE: u8 = 21;
const END: u8 = 0x83;
const SESSION_LIST: u8 = 0x8a;
const MORE: u8 = 1;
const SESSION_PAGE_SIZE: usize = 128;
const ASK_TIMEOUT: Duration = Duration::from_secs(5);

/// A session owner that granted this frontend its lease.
pub struct Owner {
    pub slot: u32,
    pub path: PathBuf,
    pub pid: u32,
    identity: PeerAuditToken,
}

impl Owner {
    pub fn leased(slot: u32, path: &Path, lease: &UnixStream) -> io::Result<Arc<Self>> {
        Ok(Arc::new(Self {
            slot,
            path: path.to_owned(),
            pid: peer_pid(lease)?,
            identity: peer_audit_token(lease)?,
        }))
    }

    pub fn connect(&self) -> io::Result<UnixStream> {
        let stream = UnixStream::connect(&self.path)?;
        if peer_audit_token(&stream)? != self.identity {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Local terminal session owner identity changed",
            ));
        }
        Ok(stream)
    }

    /// The first frame the owner answers a request with on a connection of its own. It blocks.
    pub fn ask(&self, kind: u8, payload: &[u8]) -> io::Result<(u8, Vec<u8>)> {
        let mut owner = self.connect()?;
        owner.set_read_timeout(Some(ASK_TIMEOUT))?;
        owner.set_write_timeout(Some(ASK_TIMEOUT))?;
        owner.write_all(&frame(kind, payload)?)?;
        receive(&mut owner)
    }

    pub(crate) fn sessions(&self) -> io::Result<Vec<Identifier>> {
        let mut found = Vec::<Identifier>::new();
        loop {
            let cursor = found.last().map_or(&[][..], |id| &id[..]);
            let (kind, reply) = self.ask(LIST_SESSIONS, cursor)?;
            let Some((&flags, ids)) = reply.split_first().filter(|_| kind == SESSION_LIST) else {
                return Err(io::Error::other("The session owner did not list its sessions"));
            };
            let (ids, _) = ids.as_chunks::<16>();
            // Anything but a later identifier would make this go round for good.
            if ids.first().is_some_and(|id| found.last().is_some_and(|last| id <= last)) {
                return Err(io::Error::other("The session owner lists its sessions out of order"));
            }
            found.extend(ids);
            if flags & MORE == 0 || ids.is_empty() {
                return Ok(found);
            }
        }
    }
}

pub(crate) fn frame(kind: u8, payload: &[u8]) -> io::Result<Vec<u8>> {
    let length = u32::try_from(payload.len()).map_err(io::Error::other)?;
    let mut frame = vec![kind];
    frame.extend(length.to_be_bytes());
    frame.extend(payload);
    Ok(frame)
}

pub(crate) fn receive(stream: &mut impl Read) -> io::Result<(u8, Vec<u8>)> {
    let mut header = [0; HEADER_SIZE];
    stream.read_exact(&mut header)?;
    let length = payload_length(&header);
    if length > MAX_FRAME {
        return Err(io::Error::other("The session owner's reply is too large"));
    }
    let mut payload = vec![0; length];
    stream.read_exact(&mut payload)?;
    Ok((header[0], payload))
}

fn payload_length(header: &[u8; HEADER_SIZE]) -> usize {
    let [_, a, b, c, d] = *header;
    u32::from_be_bytes([a, b, c, d]) as usize
}

/// Where a session is.
pub enum Route {
    Current,
    Older(Arc<Owner>),
    /// Between two owners. It comes back, so a client is told to wait for it.
    Moving,
}

/// Where a session goes that is started now.
enum Start {
    Current,
    First(Arc<Owner>),
    /// Nowhere yet, because the release before could not find it if it came back.
    Wait(Update),
}

/// Until an update is accepted the updater can go back by itself. The release before only looks in
/// the first place.
pub struct Unaccepted {
    pub update: Box<dyn Fn() -> Update + Send + Sync>,
    /// The process that answers in the first place.
    pub answers_first: Box<dyn Fn() -> Option<u32> + Send + Sync>,
}

/// Why there may be sessions that this frontend does not know of.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Trouble {
    LedgerHeld,
    LedgerUnreadable,
    OwnerUnreachable,
}

#[derive(Default)]
struct Routes {
    older: BTreeMap<u32, Arc<Owner>>,
    /// The sessions that are not with the current owner. Nothing is there for one that is moving.
    elsewhere: BTreeMap<Identifier, Option<u32>>,
    trouble: Option<Trouble>,
}

pub struct Owners {
    pub current: Arc<Owner>,
    routes: Mutex<Routes>,
    unaccepted: Option<Unaccepted>,
    /// Sessions the current owner had while an update was not accepted.
    here: Mutex<BTreeSet<Identifier>>,
}

impl Owners {
    pub fn alone(current: Arc<Owner>) -> Self {
        Self {
            current,
            routes: Mutex::default(),
            unaccepted: None,
            here: Mutex::default(),
        }
    }

    /// `away` are sessions that were saved, or were on their way, and that no owner here may
    /// have. `saved` gives the sessions in the file of an owner that does not say what it has.
    pub fn with_older(
        current: Arc<Owner>,
        older: Vec<Arc<Owner>>,
        away: Vec<Identifier>,
        mut trouble: Option<Trouble>,
        saved: impl Fn(&Owner) -> Vec<Identifier>,
    ) -> Self {
        let mut listed = |owner: &Owner| {
            owner.sessions().unwrap_or_else(|error| {
                log_error!("A session owner did not list its sessions: {error}");
                trouble.get_or_insert(Trouble::OwnerUnreachable);
                saved(owner)
            })
        };
        let mut elsewhere: BTreeMap<_, _> = away.into_iter().map(|id| (id, None)).collect();
        for owner in &older {
            elsewhere.extend(listed(owner).into_iter().map(|id| (id, Some(owner.slot))));
        }
        if !elsewhere.is_empty() {
            for id in listed(&current) {
                elsewhere.remove(&id);
            }
        }
        Self {
            current,
            routes: Mutex::new(Routes {
                older: older.into_iter().map(|owner| (owner.slot, owner)).collect(),
                elsewhere,
                trouble,
            }),
            unaccepted: None,
            here: Mutex::default(),
        }
    }

    /// Keeps what is started before the update is accepted where the release before finds it.
    pub fn until_accepted(mut self, unaccepted: Unaccepted) -> Self {
        // A session that is here already must not be started a second time elsewhere.
        if self.current.slot != 0 && (unaccepted.update)() != Update::Accepted {
            match self.current.sessions() {
                Ok(sessions) => self.here = Mutex::new(sessions.into_iter().collect()),
                Err(error) => log_error!("The updated session owner did not list its sessions: {error}"),
            }
        }
        self.unaccepted = Some(unaccepted);
        self
    }

    fn start(&self, session: &Identifier) -> Start {
        let Some(unaccepted) = self.unaccepted.as_ref().filter(|_| self.current.slot != 0) else {
            return Start::Current;
        };
        let update = (unaccepted.update)();
        if update == Update::Accepted || self.here().contains(session) {
            return Start::Current;
        }
        if let Some(first) = self.routes().older.get(&0) {
            return Start::First(Arc::clone(first));
        }
        if (unaccepted.answers_first)() == Some(self.current.pid) {
            return Start::Current;
        }
        Start::Wait(update)
    }

    fn here(&self) -> MutexGuard<'_, BTreeSet<Identifier>> {
        self.here.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether what is started may not go to the current owner yet.
    pub fn starts_elsewhere(&self) -> bool {
        self.current.slot != 0
            && self.unaccepted.as_ref().is_some_and(|unaccepted| (unaccepted.update)() != Update::Accepted)
    }

    pub fn trouble(&self) -> Option<Trouble> {
        self.routes().trouble
    }

    pub fn clear_trouble(&self) {
        self.routes().trouble = None;
    }

    fn routes(&self) -> MutexGuard<'_, Routes> {
        self.routes.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether every session is with the current owner, so that no client has to be looked at.
    pub fn is_settled(&self) -> bool {
        let routes = self.routes();
        routes.older.is_empty() && routes.elsewhere.is_empty() && routes.trouble.is_none()
    }

    pub fn older(&self) -> Vec<Arc<Owner>> {
        self.routes().older.values().cloned().collect()
    }

    pub fn route(&self, session: &Identifier) -> Route {
        let routes = self.routes();
        match routes.elsewhere.get(session) {
            None => Route::Current,
            Some(slot) => slot
                .and_then(|slot| routes.older.get(&slot))
                .map_or(Route::Moving, |owner| Route::Older(Arc::clone(owner))),
        }
    }

    pub fn set_moving(&self, session: Identifier) {
        self.routes().elsewhere.insert(session, None);
    }

    pub fn return_to(&self, session: Identifier, slot: u32) {
        self.routes().elsewhere.insert(session, Some(slot));
    }

    /// The session is with the current owner, or ended where it was.
    pub fn settle(&self, session: &Identifier) {
        self.here().insert(*session);
        self.routes().elsewhere.remove(session);
    }

    /// An older owner has gone. What it still had is not lost: it waits to be brought back.
    pub fn lose(&self, slot: u32) {
        let mut routes = self.routes();
        routes.older.remove(&slot);
        for at in routes.elsewhere.values_mut() {
            at.take_if(|at| *at == slot);
        }
    }

    pub fn moving(&self) -> Vec<Identifier> {
        let routes = self.routes();
        let moving = routes.elsewhere.iter().filter(|(_, at)| at.is_none());
        moving.map(|(id, _)| *id).collect()
    }

    /// The sessions of an older owner, as far as they were not moved.
    pub fn held_by(&self, slot: u32) -> Vec<Identifier> {
        let routes = self.routes();
        let held = routes.elsewhere.iter().filter(|(_, at)| **at == Some(slot));
        held.map(|(id, _)| *id).collect()
    }

    /// The current owner's page of sessions with the ones it does not have put in between.
    fn complete_page(&self, after: Option<Identifier>, page: &[u8]) -> Option<Vec<u8>> {
        let (&flags, ids) = page.split_first()?;
        let (ids, []) = ids.as_chunks::<16>() else {
            return None;
        };
        // What comes after the last one listed belongs on a later page, when there is one.
        let last = ids.last().filter(|_| flags & MORE != 0).copied();
        let mut all = ids.to_vec();
        all.extend(
            self.routes()
                .elsewhere
                .keys()
                .filter(|id| after.is_none_or(|after| **id > after))
                .filter(|id| last.is_none_or(|last| **id < last)),
        );
        all.sort_unstable();
        all.dedup();
        let more = flags & MORE != 0 || all.len() > SESSION_PAGE_SIZE;
        all.truncate(SESSION_PAGE_SIZE);
        let mut page = vec![(flags & !MORE) | u8::from(more)];
        page.extend(all.iter().flatten());
        Some(page)
    }
}

/// What the current owner was asked on a connection that has not named a session.
enum Asked {
    Sessions(Option<Identifier>),
    Other,
}

/// What to do with a connection once it has named a session.
pub enum Decision {
    /// Too little has arrived, or the replies to what was asked before have not.
    Undecided,
    /// It is with the owner it has.
    Stay,
    Switch(Arc<Owner>),
    /// End it with this frame.
    Refuse(Vec<u8>),
}

/// The part of a connection that comes before it names a session. It starts with the current
/// owner, and only the name tells whether another owner has to serve it.
pub struct Unrouted {
    owners: Arc<Owners>,
    /// What the client sent that no owner has been given.
    held: VecDeque<u8>,
    /// Payload still to come of a frame that is passing to the current owner.
    passing: usize,
    asked: VecDeque<Asked>,
    /// Requests that set a connection up, which another owner has to be given as well.
    preface: Vec<Vec<u8>>,
    /// An unfinished frame of the owner.
    reply: Vec<u8>,
    /// How many answers to the preface the client already has from another owner.
    skip: usize,
    decided: bool,
    session: Option<Identifier>,
    /// The answer to come may be that there is no such session, which nobody can know.
    in_doubt: bool,
    /// Since when a launch waits for the update to be accepted.
    waits: Option<Instant>,
}

impl Unrouted {
    pub fn new(owners: Arc<Owners>) -> Self {
        Self {
            owners,
            held: VecDeque::new(),
            passing: 0,
            asked: VecDeque::new(),
            preface: Vec::new(),
            reply: Vec::new(),
            skip: 0,
            decided: false,
            session: None,
            in_doubt: false,
            waits: None,
        }
    }

    pub fn held(&self) -> usize {
        self.held.len()
    }

    /// The session, when an older owner has it.
    pub fn session(&self) -> Option<Identifier> {
        self.session
    }

    /// Whether the connection needs no more attention, and its bytes can pass as they are.
    pub fn is_done(&self) -> bool {
        self.decided
            && !self.in_doubt
            && self.asked.is_empty()
            && self.skip == 0
            && self.reply.is_empty()
            && self.held.is_empty()
    }

    /// Takes what the client sent out of `to_owner`, and gives back what the current owner may
    /// have. `finished` when the client sends no more.
    pub fn sort(&mut self, to_owner: &mut VecDeque<u8>, arrived: usize, finished: bool) -> Decision {
        if self.decided {
            return Decision::Stay;
        }
        self.held
            .extend(to_owner.drain(to_owner.len().saturating_sub(arrived)..));
        loop {
            if self.passing != 0 {
                let count = self.passing.min(self.held.len());
                to_owner.extend(self.held.drain(..count));
                self.passing -= count;
                if self.passing != 0 {
                    return Decision::Undecided;
                }
            }
            let incomplete = |unrouted: &mut Self, to_owner: &mut VecDeque<u8>| {
                // The owner is who says what is wrong with a request that was cut off.
                if finished {
                    to_owner.extend(unrouted.held.drain(..));
                }
                Decision::Undecided
            };
            let Some(header) = self.front::<HEADER_SIZE>() else {
                return incomplete(self, to_owner);
            };
            let length = payload_length(&header);
            let kind = header[0];
            if names_a_session(kind) && length >= 16 {
                let Some(named) = self.front::<{ HEADER_SIZE + 16 }>() else {
                    return incomplete(self, to_owner);
                };
                let mut session = Identifier::default();
                session.copy_from_slice(&named[HEADER_SIZE..]);
                let mut route = self.owners.route(&session);
                if let (Route::Current, LAUNCH | CHECKPOINT_LAUNCH | REPLAY_LAUNCH) = (&route, kind) {
                    match self.owners.start(&session) {
                        Start::Current => {}
                        Start::First(_) if !self.asked.is_empty() || !to_owner.is_empty() => {
                            return Decision::Undecided;
                        }
                        Start::First(owner) => {
                            // Every later connection for it goes there too. Should it not start,
                            // the next look at that owner finds that out.
                            self.owners.return_to(session, owner.slot);
                            route = Route::Older(owner);
                        }
                        Start::Wait(update) => {
                            let waited = self.waits.get_or_insert_with(Instant::now).elapsed();
                            if waited < SETTLE_LIMIT && !finished {
                                return Decision::Undecided;
                            }
                            // Nobody goes back with a journal that cannot be read.
                            if update != Update::Unreadable {
                                self.held.clear();
                                return frame(END, UNFINISHED.as_bytes())
                                    .map_or(Decision::Undecided, Decision::Refuse);
                            }
                        }
                    }
                }
                return match route {
                    Route::Current => {
                        self.decided = true;
                        self.in_doubt = self.owners.trouble().is_some();
                        to_owner.extend(self.held.drain(..));
                        Decision::Stay
                    }
                    Route::Moving => {
                        self.held.clear();
                        frame(END, RESTORE_UNAVAILABLE.as_bytes())
                            .map_or(Decision::Undecided, Decision::Refuse)
                    }
                    // An answer on its way would be lost with the owner it comes from.
                    Route::Older(_) if !self.asked.is_empty() || !to_owner.is_empty() => {
                        Decision::Undecided
                    }
                    Route::Older(owner) => {
                        self.session = Some(session);
                        Decision::Switch(owner)
                    }
                };
            }
            if matches!(kind, LIST_SESSIONS | CAPABILITIES) && length <= 64 {
                if self.held.len() < HEADER_SIZE + length {
                    return incomplete(self, to_owner);
                }
                let request: Vec<u8> = self.held.drain(..HEADER_SIZE + length).collect();
                let cursor = request[HEADER_SIZE..].first_chunk::<16>().copied();
                // A zero cursor also asks for another way to view.
                let sets_up = kind == CAPABILITIES || cursor == Some(Identifier::default());
                self.asked.push_back(if kind == LIST_SESSIONS {
                    Asked::Sessions(cursor)
                } else {
                    Asked::Other
                });
                to_owner.extend(&request);
                if sets_up && !self.preface.contains(&request) {
                    self.preface.push(request);
                }
                continue;
            }
            self.asked.push_back(Asked::Other);
            to_owner.extend(self.held.drain(..HEADER_SIZE));
            self.passing = length;
        }
    }

    fn front<const SIZE: usize>(&self) -> Option<[u8; SIZE]> {
        (self.held.len() >= SIZE).then(|| std::array::from_fn(|index| self.held[index]))
    }

    /// The owner the client named has taken over. Gives what it has to be sent first.
    pub fn switched(&mut self) -> VecDeque<u8> {
        self.decided = true;
        self.skip = self.preface.len();
        self.reply.clear();
        let mut first: VecDeque<u8> = self.preface.drain(..).flatten().collect();
        first.extend(self.held.drain(..));
        first
    }

    /// Sorts what an owner said into whole frames for the client.
    pub fn answer(&mut self, bytes: impl IntoIterator<Item = u8>, to_client: &mut Vec<u8>) {
        self.reply.extend(bytes);
        while let Some(header) = self.reply.first_chunk::<HEADER_SIZE>() {
            let end = HEADER_SIZE + payload_length(header);
            if self.reply.len() < end {
                return;
            }
            let rest = self.reply.split_off(end);
            let whole = std::mem::replace(&mut self.reply, rest);
            let kind = whole[0];
            if self.skip != 0 && kind != END {
                self.skip -= 1;
                continue;
            }
            let asked = self.asked.pop_front();
            let in_doubt = asked.is_none() && std::mem::take(&mut self.in_doubt);
            let completed = match asked {
                None if in_doubt && kind == END && whole[HEADER_SIZE..] == *NO_SESSION.as_bytes() => {
                    frame(END, RESTORE_UNAVAILABLE.as_bytes()).ok()
                }
                Some(Asked::Sessions(after)) if kind == SESSION_LIST => self
                    .owners
                    .complete_page(after, &whole[HEADER_SIZE..])
                    .and_then(|page| frame(SESSION_LIST, &page).ok()),
                _ => None,
            };
            to_client.extend(completed.unwrap_or(whole));
        }
    }

    /// What is left of a frame that the owner did not finish.
    pub fn leftover(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.reply)
    }
}

fn names_a_session(kind: u8) -> bool {
    matches!(
        kind,
        START
            | ATTACH
            | LAUNCH
            | VIEW_ATTACH
            | CHECKPOINT_LAUNCH
            | CHECKPOINT_ATTACH
            | STOP_SESSION
            | QUERY_CONTROL
            | REPLAY_LAUNCH
            | REPLAY_ATTACH
            | RESUME
            | SET_RESTORE
    )
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn owner(slot: u32) -> io::Result<Arc<Owner>> {
        let (stream, _other) = UnixStream::pair()?;
        Owner::leased(slot, Path::new("/nowhere"), &stream)
    }

    /// Session 2 is with an older owner and 4 is moving. Everything else is with the current one.
    pub(crate) fn owners() -> io::Result<Arc<Owners>> {
        let owners = Owners::alone(owner(1)?);
        owners.routes().older.insert(0, owner(0)?);
        owners.return_to([2; 16], 0);
        owners.set_moving([4; 16]);
        Ok(Arc::new(owners))
    }

    fn sent(unrouted: &mut Unrouted, bytes: &[u8]) -> (Decision, Vec<u8>) {
        let mut to_owner: VecDeque<u8> = bytes.iter().copied().collect();
        let decision = unrouted.sort(&mut to_owner, bytes.len(), false);
        (decision, to_owner.into())
    }

    #[test]
    fn a_connection_goes_to_the_owner_of_the_session_it_names() -> io::Result<()> {
        let attach = |id: u8| frame(CHECKPOINT_ATTACH, &[[id; 16], [9; 16]].concat());
        let (decision, passed) = sent(&mut Unrouted::new(owners()?), &attach(1)?);
        assert!(matches!(decision, Decision::Stay));
        assert_eq!(passed, attach(1)?);

        let mut unrouted = Unrouted::new(owners()?);
        let bytes = attach(2)?;
        // However it is cut up, nothing of it may reach the wrong owner.
        for &byte in &bytes[..HEADER_SIZE + 15] {
            let (decision, passed) = sent(&mut unrouted, &[byte]);
            assert!(matches!(decision, Decision::Undecided) && passed.is_empty());
        }
        let (decision, passed) = sent(&mut unrouted, &bytes[HEADER_SIZE + 15..]);
        assert!(matches!(decision, Decision::Switch(owner) if owner.slot == 0) && passed.is_empty());
        assert_eq!(unrouted.switched(), bytes);
        assert_eq!(unrouted.session(), Some([2; 16]));
        assert!(unrouted.is_done());

        let (decision, passed) = sent(&mut Unrouted::new(owners()?), &attach(4)?);
        let refusal = frame(END, RESTORE_UNAVAILABLE.as_bytes())?;
        assert!(matches!(decision, Decision::Refuse(frame) if frame == refusal) && passed.is_empty());
        Ok(())
    }

    fn started(slot: u32, older: bool, update: Update, first: Option<u32>) -> io::Result<Arc<Owners>> {
        let mut owners = Owners::alone(owner(slot)?);
        if older {
            owners.routes().older.insert(0, owner(0)?);
        }
        owners.here().insert([5; 16]);
        owners.unaccepted = Some(Unaccepted {
            update: Box::new(move || update),
            answers_first: Box::new(move || first),
        });
        Ok(Arc::new(owners))
    }

    #[test]
    fn what_starts_before_an_update_is_accepted_goes_where_the_release_before_looks() -> io::Result<()> {
        let launch = |id: u8| frame(CHECKPOINT_LAUNCH, &[[id; 16], [9; 16]].concat());
        let me = Some(std::process::id());
        for update in [Update::Pending, Update::Unreadable] {
            let owners = started(1, true, update, None)?;
            assert!(owners.starts_elsewhere());
            let (decision, passed) = sent(&mut Unrouted::new(Arc::clone(&owners)), &launch(1)?);
            assert!(matches!(decision, Decision::Switch(owner) if owner.slot == 0) && passed.is_empty());
            assert!(matches!(owners.route(&[1; 16]), Route::Older(_)), "the next one would not find it");
            // One that is here already is not started again there.
            let (decision, _) = sent(&mut Unrouted::new(Arc::clone(&owners)), &launch(5)?);
            assert!(matches!(decision, Decision::Stay));
            // Only what is started waits.
            let attach = frame(CHECKPOINT_ATTACH, &[[3; 16], [9; 16]].concat())?;
            let alone = started(1, false, update, None)?;
            assert!(matches!(sent(&mut Unrouted::new(Arc::clone(&alone)), &attach).0, Decision::Stay));
            let listing = frame(LIST_SESSIONS, &[])?;
            assert_eq!(sent(&mut Unrouted::new(Arc::clone(&alone)), &listing).1, listing);

            let mut unrouted = Unrouted::new(alone);
            let (decision, passed) = sent(&mut unrouted, &launch(1)?);
            assert!(matches!(decision, Decision::Undecided) && passed.is_empty());
            unrouted.waits = Instant::now().checked_sub(SETTLE_LIMIT); // not-a-wait: sets the clock back by hand
            let (decision, passed) = sent(&mut unrouted, &[]);
            if update == Update::Pending {
                let refusal = frame(END, UNFINISHED.as_bytes())?;
                assert!(matches!(decision, Decision::Refuse(frame) if frame == refusal) && passed.is_empty());
            } else {
                assert!(matches!(decision, Decision::Stay));
                assert_eq!(passed, launch(1)?);
            }
        }
        for owners in [
            started(0, false, Update::Pending, None)?,
            started(1, false, Update::Pending, me)?,
            started(1, true, Update::Accepted, None)?,
        ] {
            let (decision, passed) = sent(&mut Unrouted::new(owners), &launch(1)?);
            assert!(matches!(decision, Decision::Stay));
            assert_eq!(passed, launch(1)?);
        }
        Ok(())
    }

    #[test]
    fn what_set_a_connection_up_is_repeated_to_the_owner_it_goes_to() -> io::Result<()> {
        let mut unrouted = Unrouted::new(owners()?);
        let hello = frame(CAPABILITIES, b"terminal-replay-v1")?;
        let resume = frame(RESUME, &[[2; 16], [9; 16]].concat())?;
        let (decision, passed) = sent(&mut unrouted, &[hello.clone(), resume.clone()].concat());
        assert!(matches!(decision, Decision::Undecided), "the answer was not waited for");
        assert_eq!(passed, hello);
        let answer = frame(0x89, b"terminal-replay-v1")?;
        let mut to_client = Vec::new();
        unrouted.answer(answer.iter().copied(), &mut to_client);
        assert_eq!(to_client, answer);
        assert!(matches!(sent(&mut unrouted, &[]).0, Decision::Switch(_)));
        assert_eq!(unrouted.switched(), [hello, resume].concat());

        // The client has had the answer to the first, and only wants the second.
        let ready = frame(0x81, b"ready")?;
        to_client.clear();
        unrouted.answer([answer, ready.clone()].concat(), &mut to_client);
        assert_eq!(to_client, ready);
        assert!(unrouted.is_done());
        Ok(())
    }

    #[test]
    fn a_list_has_the_sessions_of_every_owner_on_the_right_page() -> io::Result<()> {
        let listed = |after: &[u8], flags: u8, ids: &[u8]| -> io::Result<Vec<u8>> {
            let mut unrouted = Unrouted::new(owners()?);
            sent(&mut unrouted, &frame(LIST_SESSIONS, after)?);
            let page: Vec<u8> = ids.iter().flat_map(|id| [*id; 16]).collect();
            let mut to_client = Vec::new();
            unrouted.answer(frame(SESSION_LIST, &[&[flags], &page[..]].concat())?, &mut to_client);
            let (ids, _) = to_client[HEADER_SIZE + 1..].as_chunks::<16>();
            Ok([to_client[HEADER_SIZE]].into_iter().chain(ids.iter().map(|id| id[0])).collect())
        };
        assert_eq!(listed(&[], 0, &[1, 3])?, [0, 1, 2, 3, 4]);
        assert_eq!(listed(&[], 1, &[1, 3])?, [1, 1, 2, 3], "4 belongs on the next page");
        assert_eq!(listed(&[3; 16], 0, &[5])?, [0, 4, 5]);
        assert_eq!(listed(&[0; 16], 2, &[])?, [2, 2, 4]);

        let owners = owners()?;
        for id in 10..210 {
            owners.return_to([id; 16], 0);
        }
        let page = owners.complete_page(None, &[0]).ok_or(io::ErrorKind::InvalidData)?;
        assert_eq!((page[0], page.len()), (1, 1 + 16 * SESSION_PAGE_SIZE));
        Ok(())
    }

    #[test]
    fn what_a_lost_owner_had_is_waited_for() -> io::Result<()> {
        let owners = owners()?;
        owners.lose(0);
        assert!(matches!(owners.route(&[2; 16]), Route::Moving));
        assert!(!owners.is_settled());
        owners.settle(&[2; 16]);
        owners.settle(&[4; 16]);
        assert!(owners.is_settled());
        Ok(())
    }
}
