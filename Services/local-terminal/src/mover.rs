//! Moves the sessions of an earlier release's owner to the one of this release, one at a time and
//! only while there is nothing in them to lose. A session is stopped in one place and started in
//! another, and the ledger says at every moment which of the two may have it.

use crate::handoff::{answers_first, hold_saved_sessions, saved_store, saved_store_of, slot_endpoint, SLOTS};
use crate::idle::{judge, Front, Pane as Seat, Report, Staying, Table, START_WINDOW};
use crate::inventory::named_agent;
use crate::launch_options::Launch;
use crate::resume_command::{hides_background_work, launch_of, Unresumable};
use crate::ledger::{next, Ledger, Move, Next, OldOwner, Seen, Step};
use crate::leftover::{self, Shells, BY_FRONTEND};
use crate::line::{Line, Typed};
use crate::move_now;
use crate::owners::{frame, receive, Identifier, Owner, Owners, Route, Trouble};
use crate::restore::{Adoption, RestoreStore, SavedSession};
use crate::screen::{self, SavedScreen};
use crate::server::{SessionLine, ADOPT, ADOPTED, HEADER_SIZE, LINES, LINES_REPLY, MAX_FRAME};
use crate::session::Shell;
use crate::shell_integration::ShellIntegration;
use myterm_server::update_journal::{self, Update};
use myterm_terminal_state::{History, MAXIMUM_CHECKPOINT_BYTES};
use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const INPUT: u8 = 3;
const TAKE_CONTROL: u8 = 7;
const RELEASE_CONTROL: u8 = 8;
const CHECKPOINT_ATTACH: u8 = 12;
const CHECKPOINT_APPLIED: u8 = 13;
const STOP_SESSION: u8 = 14;
/// The same for the session a connection is attached to.
const STOP: u8 = 9;
const RESTART_SERVER: u8 = 23;
const READY: u8 = 0x81;
const OUTPUT: u8 = 0x82;
const END: u8 = 0x83;
const CONTROL: u8 = 0x84;
const CONTROL_REJECTED: u8 = 0x85;
const CHECKPOINT_BEGIN: u8 = 0x86;
const CHECKPOINT_CHUNK: u8 = 0x87;
const GEOMETRY: u8 = 0x88;
const RESTART_STATUS: u8 = 0x8d;
const STOPPED: &[u8] = b"Terminal session stopped";

/// The same in every frontend, so that control one of them took and left behind is known as such.
const MOVER: Identifier = *b"myterm-mover-v1\0";
const NOBODY: Identifier = [0; 16];

const STEP: Duration = Duration::from_millis(50);
/// How often it is seen whether there is anything to do. Sessions can stay with an earlier owner
/// for days, and waiting for them has to cost next to nothing.
const TURN: Duration = Duration::from_millis(500);
const LOOK: Duration = Duration::from_millis(if cfg!(test) { 200 } else { 2000 });
/// How often it is written down that a shell of an earlier owner still runs.
const SHELLS_SEEN: Duration = Duration::from_millis(if cfg!(test) { 200 } else { 5000 });
const ATTACH_TIMEOUT: Duration = Duration::from_secs(5);
const HOLD_TIMEOUT: Duration = Duration::from_secs(1);
const RETRY: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 15 });
/// How long what is left of a stopped session gets to leave by itself, and then when asked.
const LEAVE: Duration = Duration::from_secs(3);
const LEAVE_ASKED: Duration = Duration::from_secs(8);
/// An owner that says twice, this far apart, that it has nothing really has nothing.
const STAYS_EMPTY: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 5 });
/// Sessions the new owner must be able to take beside the ones it has.
const ROOM: usize = 120;
/// How long a move holds the others up. One that takes longer waits for something of its own.
const STUCK: Duration = Duration::from_secs(if cfg!(test) { 3 } else { 20 });
const FORCED_TRIES: u32 = 5;
const RETRY_FORCED: Duration = Duration::from_secs(1);
const ANSWER_TIMEOUT: Duration = Duration::from_secs(20);

struct Hold {
    session: Identifier,
    settled: bool,
    commit: Option<Commit>,
    outcome: Option<Option<UnixStream>>,
}

/// A stop that goes out in the same step that finds nothing waiting to be read.
struct Commit {
    stop: UnixStream,
    request: Vec<u8>,
    watch: UnixStream,
}

#[derive(Default)]
struct GateState {
    typed: BTreeMap<Identifier, Typed>,
    hold: Option<Hold>,
    let_go: Vec<u32>,
    /// Whether a mover is there to answer.
    moving: bool,
    asked: Vec<Asked>,
    /// Who wants the current owner restarted once no earlier one waits for an agent.
    restart_after: Option<Identifier>,
    held: BTreeMap<Identifier, Held>,
    /// Owners that were asked to leave and did not.
    stayed: BTreeSet<u32>,
    /// Nothing moves before the update has been accepted.
    unfinished: bool,
}

/// What can be told of a session a person wants moved: why it stays, or nothing when it goes.
pub(crate) type Answer = Vec<(Identifier, Option<Staying>)>;

/// A person wants these sessions moved, or all of them, and knows that lines not sent are lost.
struct Asked {
    sessions: Option<Vec<Identifier>>,
    answer: mpsc::Sender<Answer>,
}

/// Where the thread that serves the clients and the one that moves sessions meet.
#[derive(Default)]
pub(crate) struct Gate {
    state: Mutex<GateState>,
    changed: Condvar,
}

impl Gate {
    fn state(&self) -> MutexGuard<'_, GateState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn typed(&self, session: &Identifier) -> Typed {
        self.state().typed.get(session).copied().unwrap_or_default()
    }

    /// Called before the owner gets it.
    fn sent(&self, session: Identifier, input: &[u8]) {
        self.state().typed.entry(session).or_default().sent(input);
    }

    /// The session whose clients must not be read now.
    pub(crate) fn held(&self) -> Option<Identifier> {
        let state = self.state();
        state.hold.as_ref().filter(|hold| hold.outcome.is_none()).map(|hold| hold.session)
    }

    /// Said by the thread that serves the clients, each time round while a session is held. With
    /// `disturbed`, someone sent something and the session stays. With `settled`, all that was
    /// sent before has reached the owner. True once the session has been told to stop, after
    /// which its clients must go without another word from the old owner.
    pub(crate) fn report(&self, disturbed: bool, settled: bool, before_stop: impl FnOnce(Identifier)) -> bool {
        let mut state = self.state();
        let Some(hold) = state.hold.as_mut().filter(|hold| hold.outcome.is_none()) else {
            return false;
        };
        hold.settled = settled;
        if disturbed {
            hold.outcome = Some(None);
        } else if let Some(mut commit) = hold.commit.take_if(|_| settled) {
            let sent = !is_readable(&commit.watch) && {
                before_stop(hold.session);
                // A part of it is nothing to the owner once the connection closes.
                matches!(commit.stop.write(&commit.request), Ok(count) if count == commit.request.len())
            };
            hold.outcome = Some(sent.then_some(commit.stop));
        }
        let sent = matches!(hold.outcome, Some(Some(_)));
        self.changed.notify_all();
        sent
    }

    /// Nothing without a mover. The answer comes with its next look, and the moves after that. It
    /// waits, so it is not for the thread that serves the clients.
    pub(crate) fn ask_to_move(&self, sessions: Option<Vec<Identifier>>) -> io::Result<Option<Answer>> {
        let (answer, answered) = mpsc::channel();
        {
            let mut state = self.state();
            if !state.moving {
                return Ok(None);
            }
            state.asked.push(Asked { sessions, answer });
        }
        // A mover that ends before it answers drops the other side.
        answered.recv_timeout(ANSWER_TIMEOUT).map(Some).map_err(io::Error::other)
    }

    fn set_moving(&self, moving: bool) {
        let mut state = self.state();
        state.moving = moving;
        state.asked.clear();
        state.restart_after = None;
        state.held.clear();
        state.stayed.clear();
        state.unfinished = false;
    }

    /// Whether nothing moves because the update of the server has not been accepted.
    pub(crate) fn waits_for_update(&self) -> bool {
        self.state().unfinished
    }

    /// The current owner is restarted when the earlier ones have done so, and not before. False
    /// when nobody is there to see to that.
    pub(crate) fn restart_after_the_others(&self, client: Identifier) -> bool {
        let mut state = self.state();
        if state.moving {
            state.restart_after = Some(client);
        }
        state.moving
    }

    pub(crate) fn forget_restart(&self) {
        self.state().restart_after = None;
    }

    /// Every session that is not with the current owner, and the owners that have none and do not
    /// leave. Nothing without a mover.
    pub(crate) fn held_back(&self) -> Option<(BTreeMap<Identifier, Held>, BTreeSet<u32>)> {
        let state = self.state();
        state.moving.then(|| (state.held.clone(), state.stayed.clone()))
    }

    /// The owners whose lease is to end.
    pub(crate) fn take_let_go(&self) -> Vec<u32> {
        std::mem::take(&mut self.state().let_go)
    }

    fn hold(&self, session: Identifier) {
        self.state().hold = Some(Hold {
            session,
            settled: false,
            commit: None,
            outcome: None,
        });
    }

    fn release(&self) {
        self.state().hold = None;
    }

    fn wait(&self, done: impl Fn(&Hold) -> bool) -> MutexGuard<'_, GateState> {
        let waiting = |state: &mut GateState| state.hold.as_ref().is_some_and(|hold| !done(hold));
        self.changed
            .wait_timeout_while(self.state(), HOLD_TIMEOUT, waiting)
            .unwrap_or_else(PoisonError::into_inner)
            .0
    }

    fn wait_until_settled(&self) -> bool {
        let state = self.wait(|hold| hold.settled || hold.outcome.is_some());
        state.hold.as_ref().is_some_and(|hold| hold.settled && hold.outcome.is_none())
    }

    /// The connection the stop went out on. Without one, nothing was sent and nothing will be.
    fn commit(&self, commit: Commit) -> Option<UnixStream> {
        if let Some(hold) = &mut self.state().hold {
            hold.commit = Some(commit);
        }
        let mut state = self.wait(|hold| hold.outcome.is_some());
        // Taken back under the lock it would be sent under.
        state.hold.take().and_then(|hold| hold.outcome).flatten()
    }
}

/// Finds the input in what a client sends to an earlier owner.
pub(crate) struct Typing {
    gate: Arc<Gate>,
    session: Identifier,
    frame: Vec<u8>,
}

impl Typing {
    pub(crate) fn new(gate: Arc<Gate>, session: Identifier) -> Self {
        Self {
            gate,
            session,
            frame: Vec::new(),
        }
    }

    pub(crate) fn observe(&mut self, bytes: &[u8]) {
        self.frame.extend(bytes);
        let mut done = 0;
        while let Some(&[kind, a, b, c, d]) = self.frame[done..].first_chunk::<HEADER_SIZE>() {
            let start = done + HEADER_SIZE;
            let Some(payload) =
                start.checked_add(u32::from_be_bytes([a, b, c, d]) as usize).and_then(|end| self.frame.get(start..end))
            else {
                break;
            };
            if kind == INPUT {
                self.gate.sent(self.session, payload);
            }
            done = start + payload.len();
        }
        self.frame.drain(..done);
    }
}

fn is_readable(stream: &UnixStream) -> bool {
    use std::os::fd::AsRawFd;
    let mut entry = libc::pollfd {
        fd: stream.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: one initialised entry is passed. A failure counts as something to read.
    unsafe { libc::poll(&mut entry, 1, 0) != 0 }
}

/// One session of an earlier owner, watched as any other client would.
struct Pane {
    slot: u32,
    shell: libc::pid_t,
    stream: UnixStream,
    incoming: Vec<u8>,
    control: [u8; 24],
    line: Line,
    /// When it last printed or changed its size.
    changed: Instant,
    /// What has to be gone before the session is started elsewhere, should its owner end.
    processes: Vec<Seen>,
    ended: bool,
}

impl Pane {
    /// Attaches, and gives what the session shows at that moment.
    fn open(owner: &Owner, session: Identifier) -> io::Result<(Self, Vec<u8>)> {
        let mut stream = owner.connect()?;
        stream.set_read_timeout(Some(ATTACH_TIMEOUT))?;
        stream.set_write_timeout(Some(ATTACH_TIMEOUT))?;
        stream.write_all(&frame(CHECKPOINT_ATTACH, &[session, MOVER].concat())?)?;
        let refused = |(kind, reply): (u8, Vec<u8>)| {
            let reason = String::from_utf8_lossy(&reply);
            io::Error::other(format!("An earlier owner did not show a session ({kind:#x}): {reason}"))
        };
        let (kind, identity) = receive(&mut stream)?;
        let Some(shell) = identity.get(4..8).filter(|_| kind == READY).and_then(|pid| pid.try_into().ok())
        else {
            return Err(refused((kind, identity)));
        };
        let shell = libc::pid_t::try_from(u32::from_be_bytes(shell)).map_err(io::Error::other)?;
        let mut control = [0; 24];
        let (sequence, length) = loop {
            let (kind, reply) = receive(&mut stream)?;
            match (kind, reply.as_slice()) {
                (CONTROL, state) => copy_control(&mut control, state)?,
                (CHECKPOINT_BEGIN, begin) if begin.len() == 12 => {
                    let (sequence, length) = begin.split_at(8);
                    let length = u32::from_be_bytes(length.try_into().map_err(io::Error::other)?);
                    break (sequence.to_vec(), length as usize);
                }
                _ => return Err(refused((kind, reply))),
            }
        };
        if length > MAXIMUM_CHECKPOINT_BYTES {
            return Err(io::Error::other("An earlier owner's picture of a session is too large"));
        }
        let mut checkpoint = Vec::with_capacity(length);
        while checkpoint.len() < length {
            match receive(&mut stream)? {
                (CHECKPOINT_CHUNK, bytes) if !bytes.is_empty() => checkpoint.extend(bytes),
                (CONTROL, state) => copy_control(&mut control, &state)?,
                other => return Err(refused(other)),
            }
        }
        stream.write_all(&frame(CHECKPOINT_APPLIED, &sequence)?)?;
        stream.set_nonblocking(true)?;
        let pane = Self {
            slot: owner.slot,
            shell,
            stream,
            incoming: Vec::new(),
            control,
            line: Line::default(),
            changed: Instant::now(),
            processes: Vec::new(),
            ended: false,
        };
        Ok((pane, checkpoint))
    }

    /// Takes in what has arrived.
    fn advance(&mut self, session: &Identifier, gate: &Gate) -> io::Result<()> {
        let mut buffer = [0; 16 * 1024];
        while !self.ended {
            match self.stream.read(&mut buffer) {
                Ok(0) => self.ended = true,
                Ok(count) => self.incoming.extend(&buffer[..count]),
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) => return Err(error),
            }
        }
        let incoming = std::mem::take(&mut self.incoming);
        let mut rest = incoming.as_slice();
        while let Some(&[kind, a, b, c, d]) = rest.first_chunk::<HEADER_SIZE>() {
            let length = u32::from_be_bytes([a, b, c, d]) as usize;
            let Some(payload) = rest.get(HEADER_SIZE..HEADER_SIZE + length) else {
                break;
            };
            match kind {
                CONTROL => copy_control(&mut self.control, payload)?,
                OUTPUT => {
                    self.changed = Instant::now();
                    self.line.printed(payload, gate.typed(session));
                }
                GEOMETRY => self.changed = Instant::now(),
                // The end, and being left behind, which also ends it.
                _ => self.ended = true,
            }
            rest = &rest[HEADER_SIZE + length..];
        }
        self.incoming = rest.to_vec();
        Ok(())
    }

    fn quiet_for(&self, typed: Typed) -> Duration {
        let last = typed.any.map_or(self.changed, |typed| typed.max(self.changed));
        last.elapsed()
    }

    fn controller(&self) -> Identifier {
        let mut owner = NOBODY;
        owner.copy_from_slice(&self.control[..16]);
        owner
    }

    /// Gives up control and waits for it to be so.
    fn release_control(&mut self, session: &Identifier, gate: &Gate) -> io::Result<()> {
        self.stream.write_all(&frame(RELEASE_CONTROL, &self.control)?)?;
        let deadline = Instant::now() + HOLD_TIMEOUT;
        while self.controller() == MOVER {
            if self.ended || Instant::now() >= deadline {
                return Err(io::Error::other("Control of an earlier owner's session was not given back"));
            }
            std::thread::sleep(Duration::from_millis(2));
            self.advance(session, gate)?;
        }
        Ok(())
    }
}

/// A stop that was sent. On a connection to the session, what it still had to say comes first.
struct Stop {
    stream: UnixStream,
    incoming: Vec<u8>,
}

enum StopAnswer {
    None,
    Stopped,
    Refused(String),
    /// The connection ended without an answer.
    Lost,
}

impl Stop {
    fn answer(&mut self) -> StopAnswer {
        let mut buffer = [0; 16 * 1024];
        let ended = loop {
            match self.stream.read(&mut buffer) {
                Ok(0) => break true,
                Ok(count) => self.incoming.extend(&buffer[..count]),
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break false,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(_) => break true,
            }
        };
        let mut done = 0;
        while let Some(&[kind, a, b, c, d]) = self.incoming[done..].first_chunk::<HEADER_SIZE>() {
            let start = done + HEADER_SIZE;
            let Some(payload) = self.incoming.get(start..start + u32::from_be_bytes([a, b, c, d]) as usize)
            else {
                break;
            };
            match kind {
                END if payload == STOPPED => return StopAnswer::Stopped,
                END => return StopAnswer::Refused(String::from_utf8_lossy(payload).into_owned()),
                CONTROL_REJECTED => return StopAnswer::Refused("someone else took control".into()),
                _ => {}
            }
            done = start + payload.len();
        }
        self.incoming.drain(..done);
        if ended { StopAnswer::Lost } else { StopAnswer::None }
    }
}

fn copy_control(control: &mut [u8; 24], state: &[u8]) -> io::Result<()> {
    *control = *state
        .first_chunk()
        .ok_or_else(|| io::Error::other("An earlier owner said who has control in an unknown way"))?;
    Ok(())
}

/// What a client is told of a session that is not with the current owner.
#[derive(Clone, Debug)]
pub(crate) struct Held {
    pub slot: Option<u32>,
    /// Nothing while it moves, or before it was looked at.
    pub staying: Option<Staying>,
}

#[derive(Default)]
struct Shared {
    /// An owner is there that was not when the owners were looked for.
    found: bool,
    /// How many tries are left of the sessions a person asked to move.
    forced: BTreeMap<Identifier, u32>,
}

pub(crate) struct Mover {
    stop: Arc<AtomicBool>,
    shared: Arc<Mutex<Shared>>,
    thread: Option<JoinHandle<()>>,
}

/// What a mover works with.
pub(crate) struct Plan {
    pub owners: Arc<Owners>,
    pub gate: Arc<Gate>,
    pub ledger: Arc<Mutex<Ledger>>,
    /// The name of the first owner.
    pub first: PathBuf,
    /// Where sessions are saved.
    pub directory: PathBuf,
    /// The first owner is started and restarted by its supervisor, who leaves it its sessions.
    pub external_owner: bool,
}

impl Mover {
    pub(crate) fn start(plan: Plan) -> io::Result<Self> {
        let stop = Arc::new(AtomicBool::new(false));
        let shared = Arc::<Mutex<Shared>>::default();
        let mut worker = Worker::new(plan, Arc::clone(&stop), Arc::clone(&shared));
        let thread = std::thread::Builder::new()
            .name("session-mover".into())
            .spawn(move || worker.run())?;
        Ok(Self {
            stop,
            shared,
            thread: Some(thread),
        })
    }
}

impl Mover {
    /// Whether the owners have to be looked for again.
    pub(crate) fn found_an_owner(&self) -> bool {
        self.shared.lock().unwrap_or_else(PoisonError::into_inner).found
    }

    /// For a process that is about to end, which must not wait.
    pub(crate) fn leave(mut self) {
        self.stop.store(true, Ordering::Release);
        self.thread = None;
    }
}

impl Drop for Mover {
    /// Returns once the ledger is free. Whatever step a move is at, the next mover goes on there.
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if self.thread.take().is_some_and(|thread| thread.join().is_err()) {
            log_error!("The thread that moves sessions failed.");
        }
    }
}

enum Attempt {
    /// The old owner has been told to stop it.
    Stopping,
    Stays(Staying),
    /// Someone used it meanwhile.
    Disturbed,
}

struct Worker {
    plan: Plan,
    stop: Arc<AtomicBool>,
    shared: Arc<Mutex<Shared>>,
    panes: BTreeMap<Identifier, Pane>,
    /// Stops that were sent and not answered.
    stops: BTreeMap<Identifier, Stop>,
    /// Sessions the old owner said it stopped.
    let_go: BTreeSet<Identifier>,
    /// Since when what is left of a session is waited for.
    leaving: BTreeMap<Identifier, Instant>,
    not_before: BTreeMap<Identifier, Instant>,
    /// What ran in the sessions of an owner that has gone.
    orphans: BTreeMap<u32, (Instant, Vec<Seen>)>,
    /// The shells of the older owners' sessions, as they are on disk. An owner of an earlier release
    /// writes none down, and whoever brings its sessions back has to know them.
    shells: BTreeMap<u32, Shells>,
    /// The supervised owner ended, and its supervisor may start another.
    first_is_gone: bool,
    /// Since when an owner says it has no sessions, and when it was asked to leave.
    empty: BTreeMap<u32, (Instant, Option<Instant>)>,
    /// Since when each move in the ledger is seen.
    begun: BTreeMap<Identifier, Instant>,
    /// Owners that did not answer in time, and until when they are not asked again. Each try costs
    /// the others that time.
    silent: BTreeMap<u32, Instant>,
    /// The last thing logged of each kind, so that trying again does not fill the log.
    said: BTreeMap<&'static str, String>,
}

impl Worker {
    fn new(plan: Plan, stop: Arc<AtomicBool>, shared: Arc<Mutex<Shared>>) -> Self {
        Self {
            plan,
            stop,
            shared,
            panes: BTreeMap::new(),
            stops: BTreeMap::new(),
            let_go: BTreeSet::new(),
            leaving: BTreeMap::new(),
            not_before: BTreeMap::new(),
            orphans: BTreeMap::new(),
            shells: BTreeMap::new(),
            first_is_gone: false,
            empty: BTreeMap::new(),
            begun: BTreeMap::new(),
            silent: BTreeMap::new(),
            said: BTreeMap::new(),
        }
    }

    fn run(&mut self) {
        self.plan.gate.set_moving(true);
        let sweep = self.sweep_screens();
        self.log("sweep", sweep);
        let (mut next_turn, mut next_look) = (Instant::now(), Instant::now());
        while !self.stop.load(Ordering::Acquire) {
            // One that is started again at once is away for a moment only.
            self.wait_for_supervised();
            if Instant::now() < next_turn && !self.is_at_work() {
                std::thread::sleep(STEP);
                continue;
            }
            next_turn = Instant::now() + TURN;
            // Until then the updater can go back by itself, and the earlier release would start
            // again what was moved. What was already on its way still arrives.
            let accepted = update_journal::state(&self.plan.directory) == Update::Accepted;
            self.plan.gate.state().unfinished = !accepted;
            if accepted {
                let inherited = self.inherit();
                self.log("inherit", inherited);
            }
            let resolved = self.resolve();
            self.log("resolve", resolved);
            self.watch();
            let noted = self.note_shells();
            self.log("note shells", noted);
            if Instant::now() >= next_look || !self.plan.gate.state().asked.is_empty() {
                let looked = self.look();
                self.log("look", looked);
                let restarted = self.restart_last();
                self.log("restart", restarted);
                next_look = Instant::now() + LOOK;
            }
            if self.is_finished() {
                break;
            }
            std::thread::sleep(STEP);
        }
        self.plan.gate.set_moving(false);
        self.plan.gate.release();
    }

    fn log(&mut self, what: &'static str, result: io::Result<()>) {
        match result {
            Ok(()) => {
                self.said.remove(what);
            }
            Err(error) => {
                let error = error.to_string();
                if self.said.get(what) != Some(&error) {
                    log_error!("Moving sessions to the updated server ({what}): {error}");
                    self.said.insert(what, error);
                }
            }
        }
    }

    fn shared(&self) -> MutexGuard<'_, Shared> {
        self.shared.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn ledger(&self) -> MutexGuard<'_, Ledger> {
        self.plan.ledger.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Somebody waits for what comes next.
    fn is_at_work(&self) -> bool {
        !self.orphans.is_empty()
            || !self.plan.gate.state().asked.is_empty()
            || self.ledger().moves().iter().any(|entry| !self.is_stuck(entry))
    }

    fn is_stuck(&self, entry: &Move) -> bool {
        let since = entry.session.record.session().ok().and_then(|id| self.begun.get(&id));
        since.is_some_and(|since| since.elapsed() > STUCK)
    }

    fn is_silent(&self, slot: u32) -> bool {
        self.silent.get(&slot).is_some_and(|until| Instant::now() < *until)
    }

    /// An owner that lets this wait is left alone for a while.
    fn note_silence<T>(&mut self, slot: u32, answer: io::Result<T>) -> io::Result<T> {
        if let Err(error) = &answer {
            if matches!(error.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) {
                self.silent.insert(slot, Instant::now() + RETRY);
            }
        }
        answer
    }

    fn sessions_of(&mut self, owner: &Owner) -> io::Result<Vec<Identifier>> {
        if self.is_silent(owner.slot) {
            return Err(io::Error::new(io::ErrorKind::TimedOut, "An earlier session owner does not answer"));
        }
        self.note_silence(owner.slot, owner.sessions())
    }

    fn is_finished(&self) -> bool {
        self.plan.owners.is_settled()
            && self.plan.gate.state().restart_after.is_none()
            && self.ledger().moves().is_empty() && self.dead_slots().is_empty()
    }

    /// Screens of moves that ended just before a crash.
    fn sweep_screens(&self) -> io::Result<()> {
        for session in screen::saved(&self.plan.directory)? {
            if self.ledger().moving(&session).is_none() {
                screen::remove(&self.plan.directory, &session);
            }
        }
        Ok(())
    }

    /// The slots with saved sessions and nobody to run them.
    fn dead_slots(&self) -> Vec<(u32, RestoreStore)> {
        let owners = &self.plan.owners;
        let older: Vec<u32> = owners.older().iter().map(|owner| owner.slot).collect();
        (0..=SLOTS)
            .filter(|slot| *slot != owners.current.slot && !older.contains(slot))
            .filter(|slot| *slot != 0 || !self.plan.external_owner)
            .map(|slot| (slot, slot_endpoint(&self.plan.first, slot)))
            .filter(|(_, endpoint)| !crate::socket::lock_is_held(endpoint))
            .map(|(slot, endpoint)| (slot, saved_store(&endpoint)))
            .filter(|(_, store)| store.exists())
            .collect()
    }

    /// The sessions of a supervised owner come back with the one that takes its place.
    fn wait_for_supervised(&mut self) {
        let owners = &self.plan.owners;
        if !self.plan.external_owner
            || owners.current.slot == 0
            || owners.older().iter().any(|owner| owner.slot == 0)
        {
            return;
        }
        if !crate::socket::lock_is_held(&self.plan.first) {
            self.first_is_gone = true;
        } else if self.first_is_gone {
            // An owner that is served here already may have taken the place.
            if answers_first(&self.plan.first).is_some_and(|pid| !self.serves(pid)) {
                self.shared().found = true;
            }
        }
    }

    /// Takes over the sessions that owners left behind when they ended.
    fn inherit(&mut self) -> io::Result<()> {
        // One that runs without a name can only be of a release that knows of the first place.
        // The others lock what they save for as long as they run.
        let nameless = self.plan.owners.trouble() == Some(Trouble::OwnerUnreachable);
        let mut failed = None;
        for (slot, store) in self.dead_slots().into_iter().filter(|(slot, _)| *slot != 0 || !nameless) {
            if let Err(error) = self.inherit_from(slot, &store) {
                failed = Some(error);
            }
        }
        failed.map_or(Ok(()), Err)
    }

    fn inherit_from(&mut self, slot: u32, store: &RestoreStore) -> io::Result<()> {
        if !self.orphans.contains_key(&slot) {
            let mut left = Vec::new();
            self.panes.retain(|_, pane| {
                if pane.slot == slot {
                    left.append(&mut pane.processes);
                }
                pane.slot != slot
            });
            self.orphans.insert(slot, (Instant::now(), left));
        }
        if let Some((since, left)) = self.orphans.get(&slot) {
            if left.iter().any(Seen::is_running) {
                see_off(left, *since);
                return Ok(());
            }
        }
        // An owner that takes this place meanwhile puts its own sessions in the file.
        let _hold = match hold_saved_sessions(store.path()) {
            Ok(lock) => lock,
            Err(error) if error.kind() == io::ErrorKind::AddrInUse => return Ok(()),
            Err(error) => return Err(error),
        };
        if crate::socket::lock_is_held(&slot_endpoint(&self.plan.first, slot)) {
            return Ok(());
        }
        let (generation, records) = store.load()?;
        let closed = store.closed_ids();
        let records: Vec<SavedSession> = records
            .into_iter()
            .filter(|record| record.session().is_ok_and(|id| !closed.contains(&id)))
            .filter(|record| !record.is_expired())
            .collect();
        let sessions: Vec<Identifier> = records.iter().filter_map(|record| record.session().ok()).collect();
        let current = self.plan.owners.current.slot;
        self.ledger().inherit(slot, current, records, generation)?;
        reached("inherited");
        // Before any of them is started, or the file could start them a second time.
        std::fs::remove_file(store.path())?;
        if let Some(directory) = store.path().parent() {
            std::fs::File::open(directory)?.sync_all()?;
        }
        store.remove_closed(&closed);
        for session in sessions {
            self.plan.owners.set_moving(session);
        }
        self.orphans.remove(&slot);
        Ok(())
    }

    /// Takes every move in the ledger as far as it can go, whoever began it.
    fn resolve(&mut self) -> io::Result<()> {
        let moves = self.ledger().moves().to_vec();
        let ids: Vec<_> = moves.iter().filter_map(|entry| entry.session.record.session().ok()).collect();
        self.begun.retain(|session, _| ids.contains(session));
        for session in ids {
            self.begun.entry(session).or_insert_with(Instant::now);
        }
        let mut failed = None;
        for entry in moves {
            let session = entry.session.record.session()?;
            if self.not_before.get(&session).is_some_and(|at| Instant::now() < *at) {
                continue;
            }
            let old = self.old_owner(&session, entry.from);
            let step = next(entry.step, old, entry.has_stopped_running());
            #[cfg(test)]
            if std::env::var_os("MYTERM_TEST_TRACE").is_some() {
                let left: Vec<_> = entry.processes.iter().filter(|seen| seen.is_running()).collect();
                log_error!("resolve {:x?}: {old:?} {step:?} {left:?}", session[0]);
            }
            let result = match step {
                Next::Withdraw => self.withdraw(&session, entry.from),
                Next::Wait => {
                    if matches!(old, OldOwner::LetItGo | OldOwner::Gone) {
                        let since = *self.leaving.entry(session).or_insert_with(Instant::now);
                        see_off(&entry.processes, since);
                    }
                    Ok(())
                }
                Next::MarkStopped => {
                    let marked = self.ledger().mark_stopped(&session);
                    reached("stopped");
                    marked.and_then(|()| self.adopt(&session, &entry.session))
                }
                Next::Adopt => self.adopt(&session, &entry.session),
            };
            if let Err(error) = result {
                self.not_before.insert(session, Instant::now() + RETRY);
                failed = Some(error);
            }
        }
        failed.map_or(Ok(()), Err)
    }

    fn old_owner(&mut self, session: &Identifier, slot: u32) -> OldOwner {
        if self.let_go.contains(session) {
            return OldOwner::LetItGo;
        }
        if let Some(stop) = self.stops.get_mut(session) {
            match stop.answer() {
                // Nothing else it says can be believed before it has answered this.
                StopAnswer::None => return OldOwner::Unknown,
                StopAnswer::Stopped => {
                    self.stops.remove(session);
                    self.let_go.insert(*session);
                    return OldOwner::LetItGo;
                }
                StopAnswer::Refused(reason) => {
                    self.stops.remove(session);
                    log_error!("An earlier owner did not stop a session: {reason}");
                    return OldOwner::StillHasIt;
                }
                StopAnswer::Lost => {
                    self.stops.remove(session);
                }
            }
        }
        let owner = self.plan.owners.older().into_iter().find(|owner| owner.slot == slot);
        match owner.map(|owner| self.sessions_of(&owner)) {
            Some(Ok(sessions)) if sessions.contains(session) => OldOwner::StillHasIt,
            Some(Ok(_)) => OldOwner::LetItGo,
            Some(Err(_)) => OldOwner::Unknown,
            None if (slot == 0 && self.plan.owners.trouble() == Some(Trouble::OwnerUnreachable))
                || self.is_with_someone_else(slot) =>
            {
                OldOwner::Unknown
            }
            None => OldOwner::Gone,
        }
    }

    /// Whether an owner runs there that is not served here. One that is may have the first place
    /// beside its own.
    fn is_with_someone_else(&self, slot: u32) -> bool {
        crate::socket::lock_is_held(&slot_endpoint(&self.plan.first, slot))
            && !(slot == 0 && answers_first(&self.plan.first).is_some_and(|pid| self.serves(pid)))
    }

    fn serves(&self, pid: u32) -> bool {
        let owners = &self.plan.owners;
        pid == owners.current.pid || owners.older().iter().any(|owner| owner.pid == pid)
    }

    /// It stays with the owner it has. Should that one not have it either, because its shell had
    /// just ended, the next look finds that out.
    fn withdraw(&mut self, session: &Identifier, slot: u32) -> io::Result<()> {
        self.ledger().withdraw(session)?;
        self.plan.owners.return_to(*session, slot);
        self.forget(session);
        Ok(())
    }

    fn forget(&mut self, session: &Identifier) {
        screen::remove(&self.plan.directory, session);
        self.let_go.remove(session);
        self.leaving.remove(session);
        self.not_before.remove(session);
    }

    fn adopt(&mut self, session: &Identifier, adoption: &Adoption) -> io::Result<()> {
        let owners = Arc::clone(&self.plan.owners);
        // One that was adopted just before a crash may be with an owner that is no longer current.
        // An owner that does not answer still has what it was given in its file.
        for owner in owners.older() {
            let has_it = match self.sessions_of(&owner) {
                Ok(sessions) => sessions.contains(session),
                Err(error) => {
                    let (_, saved) = saved_store_of(&owner, &self.plan.first).load()?;
                    if saved.iter().any(|record| record.session().is_ok_and(|id| id == *session)) {
                        return Err(error);
                    }
                    false
                }
            };
            if has_it {
                self.ledger().finish(session)?;
                owners.return_to(*session, owner.slot);
                self.forget(session);
                return Ok(());
            }
        }
        let store = saved_store_of(&owners.current, &self.plan.first);
        if store.closed_ids().contains(session) {
            self.ledger().finish(session)?;
            store.remove_closed(&[*session]);
        } else {
            match owners.current.ask(ADOPT, &adoption.encode()?)? {
                (ADOPTED, id) if id == session => {}
                (_, reason) => {
                    let reason = String::from_utf8_lossy(&reason).into_owned();
                    return Err(io::Error::other(reason));
                }
            }
            reached("adopted");
            self.ledger().finish(session)?;
        }
        owners.settle(session);
        self.forget(session);
        Ok(())
    }

    /// Follows every session that an earlier owner has.
    fn watch(&mut self) {
        let owners = Arc::clone(&self.plan.owners);
        for owner in owners.older() {
            for session in owners.held_by(owner.slot) {
                if self.stop.load(Ordering::Acquire) {
                    return;
                }
                if self.is_silent(owner.slot) {
                    break;
                }
                if self.panes.contains_key(&session)
                    || self.not_before.get(&session).is_some_and(|at| Instant::now() < *at)
                {
                    continue;
                }
                let opened = Pane::open(&owner, session).and_then(|(mut pane, _)| {
                    // Left behind by a move that the owner only did half of.
                    if pane.controller() == MOVER {
                        pane.release_control(&session, &self.plan.gate)?;
                    }
                    Ok(pane)
                });
                match self.note_silence(owner.slot, opened) {
                    Ok(pane) => {
                        self.panes.insert(session, pane);
                    }
                    Err(error) => {
                        self.not_before.insert(session, Instant::now() + RETRY);
                        self.log("watch", Err(error));
                    }
                }
            }
        }
        let gate = Arc::clone(&self.plan.gate);
        self.panes.retain(|session, pane| {
            let advanced = pane.advance(session, &gate);
            // One that fell behind is opened again, and then knows nothing of what was typed.
            // One that has control here was left with it by a stop that only half went out.
            advanced.is_ok() && !pane.ended && pane.controller() != MOVER && matches!(owners.route(session), Route::Older(_))
        });
    }

    /// A session keeps its entry until it is with the current owner, also when the owner it had is
    /// gone.
    fn note_shells(&mut self) -> io::Result<()> {
        let owners = Arc::clone(&self.plan.owners);
        for slot in 0..=SLOTS {
            let saved = saved_store(&slot_endpoint(&self.plan.first, slot)).path().to_owned();
            let noted = match self.shells.get(&slot) {
                Some(noted) => noted,
                None => {
                    // One that cannot be read says nothing, and is written again.
                    let found = leftover::load_one(&saved, BY_FRONTEND).unwrap_or_else(|error| {
                        log_error!("Could not read which shells an earlier owner had: {error}");
                        Shells::new()
                    });
                    self.shells.entry(slot).or_insert(found)
                }
            };
            let mut shells = noted.clone();
            shells.retain(|session, _| {
                let mut id = NOBODY;
                hex::decode_to_slice(session, &mut id).is_ok() && !matches!(owners.route(&id), Route::Current)
            });
            for (session, pane) in self.panes.iter().filter(|(_, pane)| pane.slot == slot) {
                let known = shells.entry(leftover::key(session)).or_default();
                match known.shell(pane.shell) {
                    // By its start time too, or a later process with its number would be taken in.
                    Some(shell) if known.is_older_than(SHELLS_SEEN) => known.see(shell),
                    Some(_) => {}
                    None => Seen::now(pane.shell).into_iter().for_each(|shell| known.see(shell)),
                }
            }
            if shells != *noted {
                leftover::save(&saved, BY_FRONTEND, &shells)?;
                self.shells.insert(slot, shells);
            }
        }
        Ok(())
    }

    /// Restarts the current owner once no earlier one waits for an agent any more, because this
    /// server leaves with it.
    fn restart_last(&mut self) -> io::Result<()> {
        let Some(client) = self.plan.gate.state().restart_after else {
            return Ok(());
        };
        for owner in self.plan.owners.older() {
            let waits = move_now::ask_to_restart(&owner, &client, "status")?
                .is_some_and(|status| status["state"] == "waiting" || status["state"] == "restarting");
            if waits {
                return Ok(());
            }
        }
        move_now::ask_to_restart(&self.plan.owners.current, &client, "whenIdle")?;
        self.plan.gate.forget_restart();
        Ok(())
    }

    /// Looks at every session once, and begins to move the first that can be.
    fn look(&mut self) -> io::Result<()> {
        let owners = Arc::clone(&self.plan.owners);
        let asked = std::mem::take(&mut self.plan.gate.state().asked);
        for asked in &asked {
            let all = || owners.older().iter().flat_map(|owner| owners.held_by(owner.slot)).collect();
            for session in asked.sessions.clone().unwrap_or_else(all) {
                self.shared().forced.insert(session, FORCED_TRIES);
                self.not_before.remove(&session);
            }
        }
        let mut held = BTreeMap::new();
        let mut ready = Vec::new();
        let mut failed = None;
        match Table::read() {
            Ok(table) => {
                for owner in owners.older() {
                    // The others are looked at whatever is wrong with this one.
                    if let Err(error) = self.look_at(&owner, &table, &mut held, &mut ready) {
                        failed = Some(error);
                    }
                }
            }
            Err(error) => failed = Some(error),
        }
        if self.plan.gate.waits_for_update() {
            for (_, session, owner) in &ready {
                held.insert(*session, Held { slot: Some(owner.slot), staying: Some(Staying::Unknown) });
            }
        }
        for owner in owners.older() {
            for session in owners.held_by(owner.slot) {
                let unknown = Held { slot: Some(owner.slot), staying: Some(Staying::Unknown) };
                held.entry(session).or_insert(unknown);
            }
        }
        for session in owners.moving() {
            held.insert(session, Held { slot: None, staying: None });
        }
        {
            let mut shared = self.shared();
            // What a person asked for and cannot be has its reason in the list.
            shared.forced.retain(|session, tries| {
                *tries > 0 && held.get(session).is_some_and(|held| held.staying.is_none())
            });
            for Asked { sessions, answer } in asked {
                let told = held
                    .iter()
                    .filter(|(id, _)| sessions.as_ref().is_none_or(|asked| asked.contains(id)))
                    .map(|(id, held)| (*id, held.staying));
                // Who asked may have gone.
                let _ = answer.send(told.collect());
            }
        }
        self.plan.gate.state().held = held;
        if self.plan.gate.waits_for_update() {
            return failed.map_or(Ok(()), Err);
        }
        // Told apart, or what is wrong with one owner would hide why another's session stays.
        let begun = self.begin(ready);
        self.log("begin", begun);
        failed.map_or(Ok(()), Err)
    }

    fn look_at(
        &mut self,
        owner: &Arc<Owner>,
        table: &Table,
        held: &mut BTreeMap<Identifier, Held>,
        ready: &mut Vec<(Duration, Identifier, Arc<Owner>)>,
    ) -> io::Result<()> {
        let owners = Arc::clone(&self.plan.owners);
        let sessions = self.sessions_of(owner)?;
        for session in owners.held_by(owner.slot) {
            if !sessions.contains(&session) && self.ledger().moving(&session).is_none() {
                owners.settle(&session);
            }
        }
        if !self.plan.gate.waits_for_update() {
            let seen_out = self.see_out(owner, &sessions);
            self.log("see out", seen_out);
        }
        let here = owners.held_by(owner.slot);
        if here.is_empty() {
            return Ok(());
        }
        let agents = busy_agents(owner)?;
        let lines = lines_of(owner, &here)?;
        let (_, records) = saved_store_of(owner, &self.plan.first).load()?;
        for session in here {
            let Some(pane) = self.panes.get_mut(&session) else {
                held.insert(session, Held { slot: Some(owner.slot), staying: Some(Staying::Unknown) });
                continue;
            };
            pane.processes = table.shell_and_agents(pane.shell, START_WINDOW, is_agent);
            let pane = &self.panes[&session];
            let known = Known {
                report: agents.of(&session, &pane.line),
                line: lines.get(&session),
                record: records.iter().find(|record| record.session().is_ok_and(|id| id == session)),
                typed: self.plan.gate.typed(&session),
                forced: self.shared().forced.contains_key(&session),
            };
            let judged = front_of(table, pane).and_then(|(front, agent)| {
                judge(&seat(pane, front, &known), known.forced)
                    .and_then(|()| agent.map_or(Ok(()), |agent| comes_back_as_it_is(agent).map(|_| ())))
                    .map_err(|staying| better_reason(staying, table, pane, agent))
            });
            if judged.is_ok() {
                ready.push((pane.quiet_for(known.typed), session, Arc::clone(owner)));
            }
            held.insert(session, Held { slot: Some(owner.slot), staying: judged.err() });
            #[cfg(test)]
            if std::env::var_os("MYTERM_TEST_TRACE").is_some() {
                log_error!("look {:x?}: {:?}", session[0], held[&session]);
            }
        }
        Ok(())
    }

    /// One at a time: the next waits until this one is where it belongs, or cannot get there for a
    /// reason of its own.
    fn begin(&mut self, mut ready: Vec<(Duration, Identifier, Arc<Owner>)>) -> io::Result<()> {
        let moves = self.ledger().moves().to_vec();
        if moves.iter().any(|entry| !self.is_stuck(entry)) {
            return Ok(());
        }
        // An owner that has yet to answer for one is not asked for another.
        ready.retain(|(_, _, owner)| {
            !moves.iter().any(|entry| entry.from == owner.slot && entry.step == Step::Stopping)
        });
        // Who is waiting for it goes first.
        ready.sort_by_key(|(quiet, session, _)| {
            std::cmp::Reverse((self.shared().forced.contains_key(session), *quiet))
        });
        let mut failed = None;
        for (_, session, owner) in ready {
            if self.not_before.get(&session).is_some_and(|at| Instant::now() < *at) {
                continue;
            }
            let attempt = self.attempt(&owner, session);
            self.plan.gate.release();
            if matches!(attempt, Ok(Attempt::Stopping)) {
                // It has to come back whoever asked, and what follows needs no more tries.
                self.shared().forced.remove(&session);
                return Ok(());
            }
            let forced = {
                let mut shared = self.shared();
                let tries = shared.forced.get_mut(&session);
                tries.is_some_and(|tries| {
                    *tries -= 1;
                    *tries > 0
                })
            };
            #[cfg(test)]
            if std::env::var_os("MYTERM_TEST_TRACE").is_some() {
                log_error!("attempt {:x?}: {:?}", session[0], attempt.as_ref().map(|attempt| match attempt {
                    Attempt::Stays(staying) => staying.code(),
                    Attempt::Disturbed => "disturbed",
                    Attempt::Stopping => "stopping",
                }));
            }
            let staying = match attempt {
                Ok(Attempt::Stays(staying)) => staying,
                Ok(Attempt::Disturbed | Attempt::Stopping) => Staying::RecentActivity,
                Err(error) => {
                    failed = Some(error);
                    Staying::Unknown
                }
            };
            self.not_before.insert(session, Instant::now() + if forced { RETRY_FORCED } else { RETRY });
            // One that is tried again in a moment is still about to go.
            if let Some(held) = self.plan.gate.state().held.get_mut(&session).filter(|_| !forced) {
                held.staying = Some(staying);
            }
        }
        failed.map_or(Ok(()), Err)
    }

    fn attempt(&mut self, owner: &Arc<Owner>, session: Identifier) -> io::Result<Attempt> {
        let gate = Arc::clone(&self.plan.gate);
        let forced = self.shared().forced.contains_key(&session);
        if self.plan.owners.current.sessions()?.len() >= ROOM {
            return Ok(Attempt::Stays(Staying::NoRoom));
        }
        // A new look at the screen takes the place of the one that was watching, which may have
        // had something left to say.
        let (mut fresh, checkpoint) = Pane::open(owner, session)?;
        let Some(mut pane) = self.panes.remove(&session) else {
            return Ok(Attempt::Disturbed);
        };
        let before = pane.changed;
        let deadline = Instant::now() + HOLD_TIMEOUT;
        while !pane.ended && Instant::now() < deadline {
            pane.advance(&session, &gate)?;
            std::thread::sleep(Duration::from_millis(2));
        }
        let same = pane.changed == before && pane.shell == fresh.shell;
        fresh.line = pane.line;
        fresh.changed = pane.changed;
        fresh.processes = pane.processes;
        self.panes.insert(session, fresh);
        if !same {
            return Ok(Attempt::Disturbed);
        }

        let history = History::from_checkpoint(&checkpoint)?;
        if history.missing.is_some() && !forced {
            return Ok(Attempt::Stays(Staying::ScreenIncomplete));
        }
        let (after_generation, records) = saved_store_of(owner, &self.plan.first).load()?;
        let Some(mut record) = records
            .into_iter()
            .find(|record| record.session().is_ok_and(|id| id == session))
            .filter(SavedSession::checkpoint)
        else {
            return Ok(Attempt::Stays(Staying::NotResumable));
        };

        // From here nothing a client sends reaches the session.
        gate.hold(session);
        if !gate.wait_until_settled() {
            return Ok(Attempt::Disturbed);
        }
        reached("held");
        let result = self.stop_held(owner, session, &mut record, after_generation, &history, forced, before);
        if !matches!(result, Ok(Attempt::Stopping)) {
            let begun = self.ledger().moving(&session).is_some();
            if begun {
                self.withdraw(&session, owner.slot)?;
            }
            screen::remove(&self.plan.directory, &session);
        }
        result
    }

    #[allow(clippy::too_many_arguments)]
    fn stop_held(
        &mut self,
        owner: &Arc<Owner>,
        session: Identifier,
        record: &mut SavedSession,
        after_generation: u64,
        history: &History,
        forced: bool,
        unchanged_since: Instant,
    ) -> io::Result<Attempt> {
        let gate = Arc::clone(&self.plan.gate);
        let agents = busy_agents(owner)?;
        let lines = lines_of(owner, &[session])?;
        let table = Table::read()?;
        let typed = gate.typed(&session);
        let Some(pane) = self.panes.get_mut(&session) else {
            return Ok(Attempt::Disturbed);
        };
        pane.advance(&session, &gate)?;
        if pane.ended || pane.changed != unchanged_since {
            return Ok(Attempt::Disturbed);
        }
        let (front, agent) = match front_of(&table, pane) {
            Ok(front) => front,
            Err(staying) => return Ok(Attempt::Stays(staying)),
        };
        let known = Known {
            report: agents.of(&session, &pane.line),
            line: lines.get(&session),
            record: Some(record),
            typed,
            forced,
        };
        let seat = seat(pane, front, &known);
        if let Err(staying) = judge(&seat, forced) {
            return Ok(Attempt::Stays(staying));
        }
        if front == Front::Prompt {
            // The shell is what comes back, where it is now. An agent that was left is not.
            let shell = u32::try_from(pane.shell).map_err(io::Error::other)?;
            let Some(directory) = crate::restore::process_directory(shell) else {
                return Ok(Attempt::Stays(Staying::FolderMissing));
            };
            record.set_restore(None, Some(directory), None);
        }
        // From here on the record is all that is left of how the agent was started.
        if let (Front::Agent, Some(command)) = (front, record.command()) {
            let launch = match agent.ok_or(Staying::Unknown).and_then(comes_back_as_it_is) {
                Ok(launch) => launch,
                Err(staying) => return Ok(Attempt::Stays(staying)),
            };
            let (command, directory) = (launch.added_to(command), record.directory());
            if !crate::restore::valid_command(&command) {
                return Ok(Attempt::Stays(Staying::LaunchOptions));
            }
            record.set_restore(Some(command), directory, None);
        }
        // Without it the command that brings the agent back is never run.
        if front == Front::Agent && !comes_back_ready(&self.plan.directory, record)? {
            return Ok(Attempt::Stays(Staying::NotResumable));
        }
        if !record.restart_options().is_ok_and(|options| options.is_some()) {
            return Ok(Attempt::Stays(Staying::FolderMissing));
        }
        let adoption = Adoption {
            record: record.clone(),
            after_generation,
            screen: true,
        };
        if adoption.encode().is_err() {
            return Ok(Attempt::Stays(Staying::NotResumable));
        }
        let control = pane.control;
        let attached = pane.controller() == NOBODY;
        let watch = pane.stream.try_clone()?;
        let processes = table.pane(pane.shell);
        SavedScreen {
            geometry: history.geometry,
            output: history.output.clone(),
        }
        .save(&self.plan.directory, &session)?;
        reached("screened");
        let current = self.plan.owners.current.slot;
        self.ledger().begin(owner.slot, current, adoption, processes)?;
        reached("begun");
        // Control that nobody has is taken together with the stop. Taken any earlier, it would
        // turn away a client that asks for it with what it last knew of it.
        let (stop, request) = if attached {
            (watch.try_clone()?, [frame(TAKE_CONTROL, &control)?, frame(STOP, &[])?].concat())
        } else {
            let request = [&session[..], &control[..16], &control].concat();
            let stop = owner.connect()?;
            stop.set_nonblocking(true)?;
            (stop, frame(STOP_SESSION, &request)?)
        };
        let commit = Commit { stop, request, watch };
        let Some(stop) = gate.commit(commit) else {
            return Ok(Attempt::Disturbed);
        };
        reached("sent");
        let stop = match self.panes.remove(&session) {
            // What had arrived of a frame belongs to what follows on the same connection.
            Some(pane) if attached => Stop { stream: stop, incoming: pane.incoming },
            _ => Stop { stream: stop, incoming: Vec::new() },
        };
        self.stops.insert(session, stop);
        Ok(Attempt::Stopping)
    }

    /// Lets an owner leave that has nothing left. One that a frontend started does so by itself
    /// once its lease ends. One with a supervisor has to be asked, and only when it is certain
    /// that it has nothing: it is asked again right before, and nobody else can give it a session.
    fn see_out(&mut self, owner: &Owner, sessions: &[Identifier]) -> io::Result<()> {
        let slot = owner.slot;
        let in_use = !sessions.is_empty()
            || !self.plan.owners.held_by(slot).is_empty()
            || self.ledger().moves().iter().any(|entry| entry.from == slot);
        if in_use {
            self.empty.remove(&slot);
            return Ok(());
        }
        if slot != 0 || !self.plan.external_owner {
            self.plan.owners.lose(slot);
            self.plan.gate.state().let_go.push(slot);
            return Ok(());
        }
        let (since, asked) = *self.empty.entry(slot).or_insert((Instant::now(), None));
        if let Some(asked) = asked {
            if asked.elapsed() > Duration::from_secs(30) {
                self.plan.gate.state().stayed.insert(slot);
            }
            return Ok(());
        }
        if since.elapsed() < STAYS_EMPTY {
            return Ok(());
        }
        let pid = libc::pid_t::try_from(owner.pid).map_err(io::Error::other)?;
        let seen = Seen::now(pid);
        // The connection is to the process that granted the lease, or it fails.
        if !owner.sessions()?.is_empty() || !seen.is_some_and(|seen| seen.is_running()) {
            self.empty.remove(&slot);
            return Ok(());
        }
        // SAFETY: the process was the owner an instant ago.
        if unsafe { libc::kill(pid, libc::SIGTERM) } != 0 {
            return Err(io::Error::last_os_error());
        }
        log_error!("The earlier session owner has no sessions left and was asked to leave.");
        self.empty.insert(slot, (since, Some(Instant::now())));
        // Its supervisor does not start one again that left when asked, so after this a frontend
        // that finds nobody does not wait for it.
        let mut ledger = self.ledger();
        let others = ledger.owners().iter().filter(|known| known.number != slot).cloned().collect();
        ledger.set_owners(others)
    }
}

/// What is left of a session that was stopped has to go before it is started elsewhere.
fn see_off(processes: &[Seen], since: Instant) {
    let signal = match since.elapsed() {
        waited if waited >= LEAVE_ASKED => libc::SIGKILL,
        waited if waited >= LEAVE => libc::SIGTERM,
        _ => return,
    };
    for process in processes.iter().filter(|process| process.is_running()) {
        // SAFETY: it is still the process that ran in the pane. One that left is no error.
        unsafe { libc::kill(process.pid, signal) };
    }
}

/// Whether the shell that replaces this one will say when it can be typed in.
fn comes_back_ready(directory: &Path, record: &SavedSession) -> io::Result<bool> {
    let login_shell = Shell::for_user()?;
    // The new owner, which is of this build, adds the same files from the same place.
    let home = login_shell.home().map(Into::into);
    let ours = ShellIntegration::install(directory, home)
        .inspect_err(|error| log_error!("Shell integration could not be written: {error}"))
        .ok();
    Ok(record.missing_integration_with(login_shell.executable(), ours.as_ref()).is_none())
}

fn is_agent(words: &[&[u8]]) -> bool {
    named_agent(words).is_some()
}

fn front_of(table: &Table, pane: &Pane) -> Result<(Front, Option<Seen>), Staying> {
    table.front_and_agent(pane.shell, START_WINDOW, is_agent).map_err(|_| Staying::ProgramRunning)
}

/// How the agent was started, when the command that brings it back can say all of it. A person who
/// asks for the move has not asked for another agent either.
fn comes_back_as_it_is(agent: Seen) -> Result<Launch, Staying> {
    let launch = launch_of(agent).ok_or(Staying::Unknown)?;
    match launch.lost() {
        None => Ok(launch),
        Some(Unresumable::PermissionMode) => Err(Staying::PermissionMode),
        Some(Unresumable::PluginMissing) => Err(Staying::PluginMissing),
        Some(_) => Err(Staying::LaunchOptions),
    }
}

/// Says what is behind a reason that tells a person little.
fn better_reason(staying: Staying, table: &Table, pane: &Pane, agent: Option<Seen>) -> Staying {
    match (staying, agent) {
        (Staying::NotResumable, Some(agent)) => comes_back_as_it_is(agent).err().unwrap_or(staying),
        (Staying::ProgramRunning, _) if table.has_in_front(pane.shell, hides_background_work) => {
            Staying::BackgroundUnknown
        }
        _ => staying,
    }
}

/// What is known of a session besides what its own pane shows.
struct Known<'a> {
    report: Report,
    /// Nothing from an owner too old to say it.
    line: Option<&'a SessionLine>,
    record: Option<&'a SavedSession>,
    typed: Typed,
    forced: bool,
}

/// Whether the saved command is for the agent that is there now. One saved for an agent that ran
/// here earlier would bring back that one.
fn brings_back(command: &str, agent: Option<&str>, forced: bool) -> bool {
    // Every command contains an empty name, so one proves nothing.
    agent.map_or(forced, |agent| !agent.is_empty() && command.contains(agent))
}

fn seat(pane: &Pane, front: Front, known: &Known) -> Seat {
    let running = known.line.map_or_else(|| pane.line.is_running(), |line| line.running);
    // Some of what a shell runs in its own process reads keys the way a prompt does.
    let front = if front == Front::Prompt && running { Front::Program } else { front };
    let of_agent = front == Front::Agent;
    let agent = known.line.and_then(|line| line.agent.as_deref()).or_else(|| pane.line.agent());
    let command = known.record.and_then(SavedSession::command);
    Seat {
        front,
        report: known.report,
        resumable: command.is_some_and(|command| brings_back(command, agent, known.forced)),
        quiet_for: pane.quiet_for(known.typed),
        nothing_typed: known.line.map_or_else(
            || pane.line.is_empty(of_agent, known.typed),
            |line| if of_agent { line.empty_agent } else { line.empty_prompt },
        ),
    }
}

/// What an owner that has seen its sessions from their start knows of their lines. Nothing from
/// one of a release that did not look.
fn lines_of(owner: &Owner, sessions: &[Identifier]) -> io::Result<BTreeMap<Identifier, SessionLine>> {
    let mut lines = BTreeMap::new();
    for some in sessions.chunks(MAX_FRAME / 512) {
        let (kind, reply) = owner.ask(LINES, &some.concat())?;
        if kind != LINES_REPLY {
            return Ok(BTreeMap::new());
        }
        let told: Vec<SessionLine> = serde_json::from_slice(&reply)?;
        lines.extend(told.into_iter().map(|line| (line.id, line)));
    }
    Ok(lines)
}

/// What an owner says of the agents in its sessions, which depends on its release.
enum Agents {
    /// The ones at work or waiting for a person. The others are neither.
    Busy(BTreeMap<Identifier, Report>),
    /// Some are, without saying which.
    Some,
    Untold,
}

impl Agents {
    fn of(&self, session: &Identifier, line: &Line) -> Report {
        match (self, line.turn_ended()) {
            (Self::Busy(busy), _) => busy.get(session).copied().unwrap_or(Report::NotBusy),
            (_, Some(true)) => Report::NotBusy,
            (_, Some(false)) => Report::Working,
            (_, None) => Report::Unknown,
        }
    }
}

fn busy_agents(owner: &Owner) -> io::Result<Agents> {
    let request = [&MOVER[..], br#"{"action":"status"}"#].concat();
    let unreadable = || io::Error::other("An earlier owner did not say which agents are at work");
    let (kind, reply) = owner.ask(RESTART_SERVER, &request)?;
    match kind {
        RESTART_STATUS => {}
        // It does not know the request.
        END => return Ok(Agents::Untold),
        _ => return Err(unreadable()),
    }
    let status: serde_json::Value = serde_json::from_slice(&reply)?;
    let Some(agents) = status.get("agents") else {
        return match status["busy"].as_u64().ok_or_else(unreadable)? {
            0 => Ok(Agents::Busy(BTreeMap::new())),
            _ => Ok(Agents::Some),
        };
    };
    let agents = agents.as_array().ok_or_else(unreadable)?;
    // A list that was cut would make the rest look idle.
    if status["agentsTotal"].as_u64() != u64::try_from(agents.len()).ok() {
        return Err(unreadable());
    }
    let busy = agents
        .iter()
        .map(|agent| {
            let mut session = NOBODY;
            let text = agent["session"].as_str().ok_or_else(unreadable)?.replace('-', "");
            hex::decode_to_slice(text, &mut session).map_err(io::Error::other)?;
            let report = match agent["activity"].as_str() {
                Some("awaitingInput") => Report::AwaitingInput,
                _ => Report::Working,
            };
            Ok((session, report))
        })
        .collect::<io::Result<_>>()?;
    Ok(Agents::Busy(busy))
}

/// Where a test ends the process, to see what the next one makes of it.
#[cfg(test)]
pub(crate) fn reached(step: &str) {
    let at = std::env::var("MYTERM_TEST_CRASH_AT").unwrap_or_default();
    // Once only, and for as long as the test says.
    if at.strip_prefix("wait:") == Some(step) {
        let beside = PathBuf::from(std::env::var_os("MYTERM_TEST_HANDOFF_PATH").unwrap_or_default());
        let (reached, go_on) = (beside.with_file_name("reached"), beside.with_file_name("go-on"));
        if !reached.exists() && std::fs::write(&reached, b"").is_ok() {
            let deadline = Instant::now() + Duration::from_secs(10);
            while !go_on.exists() && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(5));
            }
        }
    }
    if at == step {
        // SAFETY: it ends this process, as a crash would.
        unsafe { libc::kill(libc::getpid(), libc::SIGKILL) };
    }
}

#[cfg(not(test))]
pub(crate) fn reached(_: &str) {}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::handover_tests::{current_owner, in_a_process_of_its_own, lease_of, old_owner};
    use crate::tests::TestDirectory;

    #[test]
    fn only_the_command_of_the_agent_that_is_there_brings_it_back() {
        let command = "claude --resume 0b7e";
        for forced in [false, true] {
            assert!(brings_back(command, Some("0b7e"), forced));
            assert!(!brings_back(command, Some("5c11"), forced));
            assert!(!brings_back(command, Some(""), forced));
        }
        // Moved by hand, an agent of an owner that cannot name it goes by what was saved.
        assert!(brings_back(command, None, true));
        assert!(!brings_back(command, None, false));
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn an_owner_that_does_not_answer_does_not_hide_the_others() -> io::Result<()> {
        let mut processes = Vec::new();
        let mut owners = Vec::new();
        let mut roots = Vec::new();
        for slot in 0..3_u32 {
            let root = TestDirectory::new()?;
            let path = root.0.join("s");
            processes.push(old_owner(&path, &root.0.join("restore"))?);
            let (first, lease, _) = lease_of(&path)?;
            owners.push(Owner::leased(slot, &first, &lease)?);
            let mut client = owners.last().ok_or(io::ErrorKind::NotFound)?.connect()?;
            let id = u8::try_from(slot + 7).map_err(io::Error::other)?;
            let settings = br#"{"shell":"/bin/sh","columns":80,"rows":24,"cellWidth":9,"cellHeight":16}"#;
            client.write_all(&frame(11, &[&[id; 16][..], &[8; 16], settings].concat())?)?;
            assert_eq!(receive(&mut client)?.0, READY);
            roots.push((root, lease, client));
        }
        let current = owners.remove(0);
        let first = current.path.clone();
        let directory = roots[0].0 .0.join("restore");
        let mut worker = Worker::new(
            Plan {
                owners: Arc::new(Owners::with_older(current, owners, vec![], None, |_| vec![])),
                gate: Arc::default(),
                ledger: Arc::new(Mutex::new(Ledger::open(&directory)?)),
                first,
                directory,
                external_owner: false,
            },
            Arc::default(),
            Arc::default(),
        );
        worker.watch();
        let stalled = libc::pid_t::try_from(processes[1].child.id()).map_err(io::Error::other)?;
        // SAFETY: a process this test started.
        assert_eq!(unsafe { libc::kill(stalled, libc::SIGSTOP) }, 0);
        let looked = worker.look();
        // SAFETY: as above.
        assert_eq!(unsafe { libc::kill(stalled, libc::SIGCONT) }, 0);
        assert!(looked.is_err());
        let held = worker.plan.gate.state().held.clone();
        let staying = |id: u8| held.get(&[id; 16]).and_then(|held| held.staying);
        assert_eq!(staying(8), Some(Staying::Unknown));
        assert!(staying(9).is_some_and(|staying| staying != Staying::Unknown), "{held:?}");
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn an_owner_that_does_not_answer_does_not_stop_the_moves_of_the_others() -> io::Result<()> {
        in_a_process_of_its_own("mover::tests::moves_beside_an_owner_that_does_not_answer")
    }

    /// The first is the current one, and the last has ended.
    #[test]
    #[ignore = "needs a restore folder in its environment"]
    fn moves_beside_an_owner_that_does_not_answer() -> io::Result<()> {
        let Some(directory) = std::env::var_os("MYTERM_RESTORE_DIRECTORY").map(PathBuf::from) else {
            return Ok(());
        };
        let mut processes = Vec::new();
        let mut owners = Vec::new();
        let mut roots = Vec::new();
        for slot in 0..4_u32 {
            let root = TestDirectory::new()?;
            let path = root.0.join(format!("s{slot}"));
            processes.push(if slot == 0 { current_owner(&path, &directory)? } else { old_owner(&path, &directory)? });
            let (first, lease, _) = lease_of(&path)?;
            let owner = Owner::leased(slot, &first, &lease)?;
            let mut client = owner.connect()?;
            let id = u8::try_from(slot + 7).map_err(io::Error::other)?;
            let settings = br#"{"shell":"/bin/sh","cwd":"/tmp","columns":80,"rows":24,"cellWidth":9,"cellHeight":16}"#;
            client.write_all(&frame(11, &[&[id; 16][..], &[8; 16], settings].concat())?)?;
            assert_eq!(receive(&mut client)?.0, READY);
            owners.push(owner);
            roots.push((root, lease, client));
        }
        let record_of = |owner: &Owner, id: u8| -> io::Result<SavedSession> {
            let deadline = Instant::now() + Duration::from_secs(10);
            loop {
                let (_, records) = saved_store(&owner.path).load()?;
                if let Some(record) = records.into_iter().find(|record| record.session().is_ok_and(|of| of == [id; 16])) {
                    return Ok(record);
                }
                if Instant::now() > deadline {
                    return Err(io::ErrorKind::NotFound.into());
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        };
        let (stuck, stopped) = (record_of(&owners[1], 8)?, record_of(&owners[3], 10)?);
        processes[3].child.kill()?;
        processes[3].child.wait()?;
        owners.pop();
        let current = owners.remove(0);
        let first = current.path.clone();
        let mut ledger = Ledger::open(&directory)?;
        let stalled = libc::pid_t::try_from(processes[1].child.id()).map_err(io::Error::other)?;
        let of = |record| Adoption { record, after_generation: 1, screen: false };
        let running = vec![Seen::now(stalled).ok_or(io::ErrorKind::NotFound)?];
        ledger.begin(1, 0, of(stuck), running)?;
        ledger.inherit(3, 0, vec![stopped], 1)?;
        let mut worker = Worker::new(
            Plan {
                owners: Arc::new(Owners::with_older(Arc::clone(&current), owners, vec![[8; 16], [10; 16]], None, |_| vec![])),
                gate: Arc::default(),
                ledger: Arc::new(Mutex::new(ledger)),
                first,
                directory,
                external_owner: false,
            },
            Arc::default(),
            Arc::default(),
        );
        // Stands for the thread that serves the clients, of which there are none.
        let (gate, served) = (Arc::clone(&worker.plan.gate), Arc::clone(&worker.plan.owners));
        let done = Arc::new(AtomicBool::new(false));
        let ends = Arc::clone(&done);
        let clients = std::thread::spawn(move || {
            while !ends.load(Ordering::Acquire) {
                gate.report(false, true, |session| served.set_moving(session));
                std::thread::sleep(Duration::from_millis(5));
            }
        });
        // SAFETY: a process this test started.
        assert_eq!(unsafe { libc::kill(stalled, libc::SIGSTOP) }, 0);
        let deadline = Instant::now() + Duration::from_secs(40);
        let (mut here, mut said) = (Vec::new(), String::new());
        while here != [[7; 16], [9; 16], [10; 16]] && Instant::now() < deadline {
            // What fails of it is about the owner that is stopped.
            let resolved = worker.resolve();
            worker.watch();
            worker.shared().forced.entry([9; 16]).or_insert(FORCED_TRIES);
            let looked = worker.look();
            said = format!("{resolved:?} {looked:?} {:?}", worker.plan.gate.state().held);
            here = current.sessions()?;
            std::thread::sleep(STEP);
        }
        done.store(true, Ordering::Release);
        clients.join().map_err(|_| io::Error::other("the client thread failed"))?;
        let left: Vec<_> = worker.ledger().moves().iter().map(|entry| (entry.from, entry.step)).collect();
        // SAFETY: as above.
        assert_eq!(unsafe { libc::kill(stalled, libc::SIGCONT) }, 0);
        assert_eq!(here, [[7; 16], [9; 16], [10; 16]], "{said}");
        assert_eq!(left, [(1, Step::Stopping)]);
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn an_owner_that_gains_a_session_is_not_asked_to_leave() -> io::Result<()> {
        let root = TestDirectory::new()?;
        let (path, restore) = (root.0.join("s"), root.0.join("restore"));
        let mut process = old_owner(&path, &restore)?;
        let (first, _lease, owner) = lease_of(&path)?;
        let mut worker = Worker::new(
            Plan {
                owners: Arc::new(Owners::alone(Arc::clone(&owner))),
                gate: Arc::default(),
                ledger: Arc::new(Mutex::new(Ledger::open(&restore)?)),
                first,
                directory: restore,
                external_owner: true,
            },
            Arc::default(),
            Arc::default(),
        );
        worker.see_out(&owner, &[])?;
        std::thread::sleep(STAYS_EMPTY);
        let mut client = owner.connect()?;
        let launch = [&[7; 16][..], &[8; 16], br#"{"shell":"/bin/sh"}"#].concat();
        client.write_all(&frame(5, &launch)?)?;
        assert_eq!(receive(&mut client)?.0, READY);
        // What it said a moment ago no longer holds.
        worker.see_out(&owner, &[])?;
        std::thread::sleep(Duration::from_millis(500));
        assert!(process.child.try_wait()?.is_none(), "an owner with a session was stopped");
        assert_eq!(owner.sessions()?, [[7; 16]]);
        assert!(!worker.empty.contains_key(&0));
        Ok(())
    }
}
