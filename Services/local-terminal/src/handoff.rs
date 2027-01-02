use crate::direct::DirectListener;
use crate::frontend::{self, Conversations, Ended};
use crate::inventory::Inventory;
use crate::ledger::{Ledger, Seen, Slot};
use crate::mover::{reached, Gate, Mover, Plan};
use crate::owners::{Identifier, Owner, Owners, Trouble, Unaccepted};
use myterm_server::update_journal;
use crate::relay_ingress::RelayIngress;
use crate::restore::RestoreStore;
use crate::restart::{self, Exit, FrontendRestart, PreviousOwner, ServiceRestarter};
use crate::server::Server;
use crate::session::{check, Shell};
use crate::socket::{peer_audit_token, PeerAuditToken, PeerEvents, Socket};
use sha2::{Digest, Sha256};
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

pub(crate) const OWNER_PROTOCOL: u8 = 1;
const WRONG_INSTANCE: u8 = 0;
const LEASE_HELLO_SIZE: usize = 33;
const OWNER_TIMEOUT: Duration = Duration::from_secs(3);
const POLL_TIMEOUT: i32 = 100;
const POLL_FAILURE: i16 = libc::POLLERR | libc::POLLHUP | libc::POLLNVAL;

#[allow(clippy::too_many_arguments)]
pub fn run_owner(
    path: &Path,
    // Which of the owners side by side this is. The first has the names of an earlier release.
    slot: u32,
    shell: Shell,
    idle_grace: Option<Duration>,
    // Set for an owner that is a service job itself, so that a restart reloads its definition.
    service: Option<&dyn ServiceRestarter>,
    authenticate_frontend: impl Fn(&UnixStream) -> io::Result<u32>,
    stopping: impl Fn() -> bool,
) -> io::Result<Exit> {
    let (first, hello) = endpoint(path)?;
    let owner_path = slot_endpoint(&first, slot);
    let own_place = match Place::take(&owner_path) {
        // Its supervisor would only start this one again, and that server needs no other.
        Err(error) if slot == 0 && error.kind() == io::ErrorKind::WouldBlock && first_is_taken_over(&first)? => {
            log_error!("The session owner that runs has the first place too, so this one is not needed.");
            return Ok(Exit::Finished);
        }
        place => place?,
    };
    let mut probes = Vec::<PreflightProbe>::new();
    let (restore_file, legacy_file) = restore_endpoint(&owner_path);
    if slot != 0 && legacy_file.is_none() {
        return Err(io::Error::other(
            "A second session owner needs a folder that lasts for its saved sessions",
        ));
    }
    // The lock beside the socket goes when the temporary folder does. This one stays where the
    // saved sessions are, so no second owner brings them back while this one runs.
    let _sessions = legacy_file
        .is_some()
        .then(|| hold_saved_sessions(&restore_file))
        .transpose()?;
    // An owner of an earlier release holds no such lock, and its folder may have been cleaned
    // away while it runs. It is looked for before any of its saved sessions are brought back.
    if restart::previous_owner(&owner_path) != PreviousOwner::Gone {
        // One that answers by its own name holds its own sessions, and a frontend serves it too.
        let beside = if slot == 0 { Vec::new() } else { answering_owners(&first)? };
        refuse_beside_running_owner(path, &beside)?;
    }
    // After the places, so that it goes first on every way out, while their locks are still held.
    let mut places = vec![own_place];
    let launchers = Launchers(crate::restore::launcher_directory(&owner_path));
    let mut server = Server::new(shell)?
        .with_restore_store(restore_file)
        .with_run_directory(launchers.0.clone());
    if let Some(legacy) = legacy_file.filter(|_| slot == 0) {
        server = server.with_legacy_restore_file(legacy);
    }
    // Shells lost with the previous owner come back before any frontend can ask for them.
    server.restore_saved_sessions();
    server.persist_restore_state(true);
    let mut lease: Option<Lease> = None;
    let mut idle_since = None;
    let mut next_try = Instant::now();
    let mut place_error: Option<String> = None;
    while !stopping() {
        if let Some(grace) = idle_grace {
            if lease.is_none() && server.is_idle() {
                let since = idle_since.get_or_insert_with(Instant::now);
                if since.elapsed() >= grace {
                    return Ok(Exit::Finished);
                }
            } else {
                idle_since = None;
            }
        }
        if slot != 0 && places.len() == 1 && Instant::now() >= next_try {
            next_try = Instant::now() + FIRST_PLACE_RETRY;
            match take_first_place(&first, &mut server) {
                Ok(place) => places.extend(place),
                Err(error) => {
                    // The next try is soon, so it is not told each time.
                    if place_error.as_deref() != Some(&error.to_string()) {
                        log_error!("The first owner's place could not be taken: {error}");
                        place_error = Some(error.to_string());
                    }
                }
            }
        }
        let accepts = server.accepts_connections();
        let listener_fd = |index: usize| {
            let place = places.get(index).filter(|place| accepts && place.listens);
            place.map(|place| place.listener.listener.as_raw_fd())
        };
        let lease_fd = lease.as_ref().map(|current| current.stream.as_raw_fd());
        let [lease_ready, listeners_ready @ ..] =
            server.step_with_control(POLL_TIMEOUT, [lease_fd, listener_fd(0), listener_fd(1)])?;
        server.persist_restore_state(!stopping());
        if server.restart_due() {
            // An owner that retires when idle was started by a frontend, which nothing else
            // restarts, so it leaves a marker for that frontend to find.
            let paths = if places.len() > 1 { vec![&owner_path, &first] } else { vec![&owner_path] };
            if let Some(exit) =
                restart_owner(&mut server, &paths, &places, &launchers, idle_grace.is_some(), service)
            {
                return Ok(exit);
            }
        }
        if let Some(active) = &mut lease {
            match active.advance(lease_ready, &hello) {
                Ok(LeaseEvent::Waiting) => {}
                Ok(LeaseEvent::Closed) => {
                    server.disconnect_clients();
                    lease = None;
                }
                Err(error) => {
                    log_error!("Discarding local terminal frontend lease: {error}");
                    server.disconnect_clients();
                    lease = None;
                }
            }
        }
        for (place, ready) in places.iter_mut().zip(listeners_ready) {
            if ready & POLL_FAILURE != 0 {
                // Keep the ownership lock and PTYs even if the listener cannot
                // accept a new frontend. Polling the failed descriptor would spin.
                log_error!("Local terminal owner listener failed. Existing terminal sessions are still running.");
                place.listens = false;
            } else if ready & libc::POLLIN != 0 {
                match place.listener.listener.accept() {
                    Ok((stream, _)) if lease.is_none() => {
                        match Lease::new(stream, &authenticate_frontend) {
                            Ok(next) => lease = Some(next),
                            Err(error) => log_error!("Rejected local terminal frontend: {error}"),
                        }
                    }
                    Ok((stream, _)) => {
                        // Only the exact incarnation that negotiated this lease
                        // can deliver its separately authenticated client streams.
                        if let Some(active) = &lease {
                            if active.permits(&stream) {
                                server.admit(stream, active.pid);
                            }
                        }
                    }
                    Err(error)
                        if retryable(&error) || error.kind() == io::ErrorKind::ConnectionAborted => {}
                    Err(error) => {
                        log_error!("Could not accept local terminal frontend: {error}");
                        server.defer_accept();
                    }
                }
            }
        }
        probes.retain_mut(|probe| probe.advance(&hello));
        for place in &places {
            if probes.len() < 8 {
                if let Ok((stream, _)) = place.probe.listener.accept() {
                    if let Ok(probe) = PreflightProbe::new(stream, &authenticate_frontend) {
                        probes.push(probe);
                    }
                }
            }
        }
        // A stream of new connections must leave room to advance each PTY.
        if lease_ready != 0 || listeners_ready != [0; 2] {
            server.step_with_control(0, [None; 3])?;
        }
    }
    Ok(Exit::Finished)
}

/// The folder of the owner's resume launchers. An owner that ends takes its shells with it, and the
/// next one writes launchers of its own, so they go with it however it ends. That happens while it
/// still holds its place, so they can't be another's.
struct Launchers(PathBuf);

impl Launchers {
    fn remove(&self) {
        match std::fs::remove_dir_all(&self.0) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => {
                log_error!("Could not remove the resume launchers in {}: {error}", self.0.display());
            }
            _ => {}
        }
    }
}

impl Drop for Launchers {
    fn drop(&mut self) {
        self.remove();
    }
}

/// The names an owner answers by, and the lock that goes with them.
struct Place {
    listener: Socket,
    probe: Socket,
    /// Nothing once it failed.
    listens: bool,
    /// Keeps other owners from bringing back what is saved for this place.
    _saved: Option<File>,
}

impl Place {
    fn take(owner: &Path) -> io::Result<Self> {
        Ok(Self {
            listener: Socket::bind(owner)?,
            probe: Socket::bind(&probe_endpoint(owner))?,
            listens: true,
            _saved: None,
        })
    }
}

/// How soon an owner looks again whether the first one has left. Releases that know of one owner
/// only start another in this time.
const FIRST_PLACE_RETRY: Duration = Duration::from_millis(50);

/// Once the first owner has left, another one takes its place as well. Releases that know of one
/// owner only look there: they find this one, and can start none beside it. Nothing while the first
/// one is there, or while sessions it left behind are still to be brought back.
fn take_first_place(first: &Path, server: &mut Server) -> io::Result<Option<Place>> {
    let saved = restore_endpoint(first).0;
    let is_free = || {
        !crate::socket::lock_is_held(first)
            && restart::previous_owner(first) == PreviousOwner::NotRestarting
    };
    // Looked at before the lock is taken too, or the supervisor's next owner could find it held.
    if !is_free() || !nothing_saved_in(&saved)? {
        return Ok(None);
    }
    let mut place = match Place::take(first) {
        Ok(place) => place,
        Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(None),
        Err(error) => return Err(error),
    };
    reached("first-place-taken");
    // Held by whoever brings back what is saved there.
    place._saved = match hold_saved_sessions(&saved) {
        Ok(lock) => Some(lock),
        Err(error) if error.kind() == io::ErrorKind::AddrInUse => return Ok(None),
        Err(error) => return Err(error),
    };
    if !nothing_saved_in(&saved)? {
        return Ok(None);
    }
    // An owner that is started there after this one has ended brings these sessions back, whatever
    // its release. Left where they are, they would come back once more with the next update.
    server.keep_saved_sessions_in(saved)?;
    reached("first-place-saved");
    log_error!("The first session owner has left. This one answers in its place too.");
    Ok(Some(place))
}

/// A file that cannot be read is set aside, as the owner that is started there would do.
fn nothing_saved_in(saved: &Path) -> io::Result<bool> {
    let store = RestoreStore::new(saved.to_owned());
    match store.load() {
        Ok((_, records)) => Ok(records.is_empty()),
        Err(error) if error.kind() == io::ErrorKind::InvalidData => {
            store.quarantine()?;
            Ok(true)
        }
        Err(error) => Err(error),
    }
}

/// The process that answers by an owner's names, if one does.
fn answering(owner: &Path) -> io::Result<Option<u32>> {
    match UnixStream::connect(probe_endpoint(owner)) {
        Ok(stream) => crate::socket::peer_pid(&stream).map(Some),
        Err(error) if owner_not_listening(&error) => Ok(None),
        Err(error) => Err(error),
    }
}

/// Whether the owner in the first place is one that was started beside an earlier one.
fn first_is_taken_over(first: &Path) -> io::Result<bool> {
    let Some(pid) = answering(first)? else {
        return Ok(false);
    };
    for slot in live_slots(first).into_iter().filter(|slot| *slot != 0) {
        if answering(&slot_endpoint(first, slot))? == Some(pid) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Where an owner has its sessions saved now, which changes when it takes the first place.
pub(crate) fn saved_store_of(owner: &Owner, first: &Path) -> RestoreStore {
    let own = saved_store(&owner.path);
    if owner.slot != 0
        && !own.exists()
        && answering(first).is_ok_and(|pid| pid == Some(owner.pid))
    {
        return saved_store(first);
    }
    own
}

/// The process in the first place, for who waits for a new one there.
pub(crate) fn answers_first(first: &Path) -> Option<u32> {
    answering(first).ok().flatten()
}

/// Stop every shell and say how the owner should exit. None when the restart could not be
/// prepared, in which case the shells are still running and the owner carries on.
fn restart_owner(
    server: &mut Server,
    // The names of the owner, the first place last if it has that too.
    owner: &[&PathBuf],
    places: &[Place],
    launchers: &Launchers,
    leave_marker: bool,
    service: Option<&dyn ServiceRestarter>,
) -> Option<Exit> {
    // The saved panes go to disk first: they are what the next owner brings back.
    if let Err(error) = server.prepare_restart() {
        log_error!("Not restarting: could not save terminal restore state: {error}");
        return None;
    }
    if leave_marker {
        if let Err(error) = owner.iter().try_for_each(|owner| restart::write_marker(owner)) {
            owner.iter().for_each(|owner| restart::remove_marker(owner));
            log_error!("Not restarting: could not leave the restart marker: {error}");
            server.abandon_restart("The restart was cancelled because it could not be recorded.");
            return None;
        }
    }
    // A frontend that reconnects while the shells are leaving would find a server that no longer
    // answers. Its names go first, and the locks stay until the process is gone.
    for place in places {
        place.listener.withdraw();
        place.probe.withdraw();
    }
    let report = server.stop_for_restart();
    log_error!(
        "Restarting the session owner: {} busy agents, {} shells stopped, {} killed, {} left running",
        report.busy_agents, report.stopped, report.forced, report.abandoned
    );
    // A reload can end this process before it returns from here.
    launchers.remove();
    // A frontend-spawned owner leaves the reload to its frontend.
    Some(if leave_marker {
        Exit::RestartRequested
    } else {
        restart::reload_or_exit("This session owner", service)
    })
}

// A dedicated bounded endpoint lets a candidate authenticate the owner and
// negotiate the instance and protocol while the active frontend keeps its lease.
struct PreflightProbe {
    stream: UnixStream,
    hello: [u8; LEASE_HELLO_SIZE],
    received: usize,
    deadline: Instant,
}

impl PreflightProbe {
    fn new(
        stream: UnixStream,
        authenticate: &impl Fn(&UnixStream) -> io::Result<u32>,
    ) -> io::Result<Self> {
        authenticate(&stream)?;
        stream.set_nonblocking(true)?;
        Ok(Self {
            stream,
            hello: [0; LEASE_HELLO_SIZE],
            received: 0,
            deadline: Instant::now() + OWNER_TIMEOUT,
        })
    }

    fn advance(&mut self, expected: &[u8; LEASE_HELLO_SIZE]) -> bool {
        if Instant::now() >= self.deadline {
            return false;
        }
        match self.stream.read(&mut self.hello[self.received..]) {
            Ok(0) => return false,
            Ok(count) => self.received += count,
            Err(error) => return retryable(&error),
        }
        if self.received < self.hello.len() {
            return true;
        }
        let answer = if self.hello == *expected {
            OWNER_PROTOCOL
        } else {
            WRONG_INSTANCE
        };
        let _ = self.stream.write_all(&[answer]);
        false
    }
}

struct Lease {
    stream: UnixStream,
    events: PeerEvents,
    pid: u32,
    peer: PeerAuditToken,
    hello: [u8; LEASE_HELLO_SIZE],
    received: usize,
    deadline: Instant,
}

enum LeaseEvent {
    Waiting,
    Closed,
}

impl Lease {
    fn new(
        stream: UnixStream,
        authenticate: impl FnOnce(&UnixStream) -> io::Result<u32>,
    ) -> io::Result<Self> {
        stream.set_nonblocking(true)?;
        let pid = authenticate(&stream)?;
        Ok(Self {
            events: PeerEvents::new(&stream)?,
            peer: peer_audit_token(&stream)?,
            stream,
            pid,
            hello: [0; LEASE_HELLO_SIZE],
            received: 0,
            deadline: Instant::now() + OWNER_TIMEOUT,
        })
    }

    fn permits(&self, stream: &UnixStream) -> bool {
        self.received == self.hello.len()
            && peer_audit_token(stream).is_ok_and(|peer| peer == self.peer)
    }

    fn advance(&mut self, ready: i16, expected: &[u8; LEASE_HELLO_SIZE]) -> io::Result<LeaseEvent> {
        if ready & POLL_FAILURE != 0 || self.events.closed()? {
            return Ok(LeaseEvent::Closed);
        }
        let granted = self.received == self.hello.len();
        if !granted && Instant::now() >= self.deadline {
            return Ok(LeaseEvent::Closed);
        }
        if ready & libc::POLLIN == 0 {
            return Ok(LeaseEvent::Waiting);
        }
        if granted {
            // A live lease is quiet. Any read readiness after the handshake
            // indicates closure or a protocol violation.
            return Ok(LeaseEvent::Closed);
        }

        match self.stream.read(&mut self.hello[self.received..]) {
            Ok(0) => return Ok(LeaseEvent::Closed),
            Ok(count) => self.received += count,
            Err(error) if retryable(&error) => return Ok(LeaseEvent::Waiting),
            Err(error) => return Err(error),
        }
        if self.received < self.hello.len() {
            return Ok(LeaseEvent::Waiting);
        }

        // Peer signing identity authenticates the program. The canonical
        // endpoint also binds this lease to the requested server instance.
        let version = if self.hello[1..] == expected[1..] {
            OWNER_PROTOCOL
        } else {
            WRONG_INSTANCE
        };
        self.stream.write_all(&[version])?;
        if self.hello[0] != OWNER_PROTOCOL || version == WRONG_INSTANCE {
            return Ok(LeaseEvent::Closed);
        }
        Ok(LeaseEvent::Waiting)
    }
}

#[cfg(test)]
pub fn run_frontend(
    path: &Path,
    start_owner: Option<impl FnOnce() -> io::Result<()>>,
    authenticate_owner: impl FnMut(&UnixStream) -> io::Result<()>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    direct: Option<DirectListener>,
    stopping: impl Fn() -> bool,
) -> io::Result<Exit> {
    run_frontend_with_relay(
        path,
        start_owner,
        authenticate_owner,
        authenticate_client,
        direct,
        None,
        FrontendRestart::standalone(),
        stopping,
    )
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub fn run_frontend_with_relay(
    path: &Path,
    start_owner: Option<impl FnOnce() -> io::Result<()>>,
    authenticate_owner: impl FnMut(&UnixStream) -> io::Result<()>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    direct: Option<DirectListener>,
    relay: Option<RelayIngress>,
    restart: FrontendRestart,
    stopping: impl Fn() -> bool,
) -> io::Result<Exit> {
    run_frontend_with_conversations(
        path,
        start_owner.map(|start| {
            let mut start = Some(start);
            move |_| start.take().map_or(Ok(()), |start| start())
        }),
        authenticate_owner,
        authenticate_client,
        direct,
        relay,
        None,
        None,
        restart,
        stopping,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn run_frontend_with_conversations(
    path: &Path,
    // Starts an owner in the slot it is given.
    start_owner: Option<impl FnMut(u32) -> io::Result<()>>,
    authenticate_owner: impl FnMut(&UnixStream) -> io::Result<()>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    direct: Option<DirectListener>,
    relay: Option<RelayIngress>,
    conversations: Option<Conversations>,
    account: Option<PathBuf>,
    restart: FrontendRestart,
    stopping: impl Fn() -> bool,
) -> io::Result<Exit> {
    // Retaining the public socket lock prevents simultaneous frontends for one
    // instance. The owner also fences the previous lease before granting a new one.
    let reservation = Socket::reserve(path)?;
    let (owner_path, hello) = endpoint(path)?;
    let mut authenticate_owner = authenticate_owner;
    let mut start_owner = start_owner;
    // A supervisor looks after the first owner only. One of this build beside it is this
    // frontend's to start there as well, or an update would never reach the sessions.
    let mut beside = start_owner
        .as_ref()
        .and_then(|_| SideBySide::new(&owner_path, restart.external_owner));
    let mut reservation = Some(reservation);
    let mut published = None;
    let mut direct = direct;
    let mut conversations = conversations;
    loop {
        let found = loop {
            let gathered = match &mut beside {
                Some(beside) => beside.gather(
                    path,
                    &owner_path,
                    &hello,
                    start_owner.as_mut(),
                    &mut authenticate_owner,
                ),
                None => connect_owner(
                    path,
                    &owner_path,
                    &hello,
                    start_owner.as_mut().map(|start| || start(0)),
                    restart.external_owner,
                    &mut authenticate_owner,
                )
                .map(|stream| Found::only(Lent { slot: 0, stream })),
            };
            match gathered {
                Ok(found) => break found,
                Err(error) if is_unreachable_owner(&error) => {
                    // Leaving would end the clients' only way to hear why, so this waits.
                    if let Some(reservation) = reservation.take() {
                        log_error!("{error}. No other owner is started beside it.");
                        published = Some(reservation.publish()?);
                    }
                    if let Some(public) = &published {
                        turn_clients_away(public, &error.to_string(), OWNER_RETRY, &stopping)?;
                    }
                    if stopping() {
                        return Ok(Exit::Finished);
                    }
                }
                Err(error) => return Err(error),
            }
        };
        let owner_of = |lent: &Lent| {
            Owner::leased(lent.slot, &slot_endpoint(&owner_path, lent.slot), &lent.stream)
        };
        let current = owner_of(&found.current)?;
        let mut owners = Owners::with_older(
            Arc::clone(&current),
            found.older.iter().map(owner_of).collect::<io::Result<_>>()?,
            found.away,
            found.trouble,
            |owner| sessions_in(&saved_store_of(owner, &owner_path)),
        );
        if let Some(beside) = &beside {
            let (directory, first) = (beside.directory.clone(), owner_path.clone());
            owners = owners.until_accepted(Unaccepted {
                update: Box::new(move || update_journal::state(&directory)),
                answers_first: Box::new(move || answers_first(&first)),
            });
        }
        let owners = Arc::new(owners);
        let gate = Arc::default();
        if let Some(beside) = &mut beside {
            beside.start_mover(&owners, &gate);
        }
        let inventory = Inventory::of(&owners, |owner| {
            let (durable, beside_socket) = restore_endpoint(owner);
            // It may take the first place while it is served here.
            let later = (owner != owner_path).then(|| restore_endpoint(&owner_path).0);
            std::iter::once(durable).chain(later).chain(beside_socket).collect()
        });
        if let Some(reservation) = reservation.take() {
            published = Some(reservation.publish()?);
        }
        let public = published
            .as_ref()
            .ok_or_else(|| io::Error::other("The public terminal socket was lost"))?;
        // A public listener means the owner granted the lease to this frontend.
        let ended = frontend::run(
            public,
            found.current.stream,
            Arc::clone(&owners),
            found.older.into_iter().map(|lent| (lent.slot, lent.stream)).collect(),
            &authenticate_client,
            &mut direct,
            relay.as_ref(),
            &mut conversations,
            account.clone(),
            Some(Arc::new(inventory)),
            &gate,
            || restart.owner_restarted(&current.path, current.pid),
            || beside.as_mut().is_some_and(|beside| beside.look_again(&owners, &gate)),
            &stopping,
        )?;
        match ended {
            Ended::Exit(exit) => {
                if let Some(mover) = beside.as_mut().and_then(|beside| beside.mover.take()) {
                    mover.leave();
                }
                return Ok(exit);
            }
            Ended::LookAgain => log_error!("Looking for the session owners again."),
        }
    }
}

/// The owner in the first place has one of the others too, and its lease is there.
#[derive(Debug)]
struct SameOwner;

impl std::fmt::Display for SameOwner {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("This session owner was already found")
    }
}

impl std::error::Error for SameOwner {}

/// A lease that the owner in a slot granted.
struct Lent {
    slot: u32,
    stream: UnixStream,
}

/// Every owner this frontend serves, and what it knows to be missing.
struct Found {
    current: Lent,
    older: Vec<Lent>,
    /// Sessions that were saved or on their way, whoever has them by now.
    away: Vec<Identifier>,
    trouble: Option<Trouble>,
}

impl Found {
    fn only(current: Lent) -> Self {
        Self {
            current,
            older: Vec::new(),
            away: Vec::new(),
            trouble: None,
        }
    }
}

/// How long a frontend that is leaving gets to let go of the ledger before this one serves the
/// owners without it.
const LEDGER_WAIT: Duration = Duration::from_secs(5);
const LEDGER_RETRY: Duration = Duration::from_secs(1);
/// Each new look costs every client its connection, so one that finds the same is not repeated
/// soon.
const UNREACHABLE_RETRY: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 30 });

/// What it takes to run an owner of this build beside one of an earlier release.
struct SideBySide {
    directory: PathBuf,
    build: String,
    /// The first owner is started by its supervisor.
    external_owner: bool,
    first: PathBuf,
    ledger: Option<Arc<Mutex<Ledger>>>,
    mover: Option<Mover>,
    /// Why there is no ledger.
    ledger_trouble: Option<Trouble>,
    /// Whether new sessions go to an owner of this build.
    updated: bool,
    next_look: Instant,
    /// Set once an owner that could not be reached may be reachable, or has gone.
    changed: Option<Arc<AtomicBool>>,
}

impl SideBySide {
    /// Nothing without a folder that lasts, since what is moved has to survive a restart.
    fn new(owner: &Path, external_owner: bool) -> Option<Self> {
        let (saved, legacy) = restore_endpoint(owner);
        legacy?;
        let build = std::env::current_exe().and_then(|program| {
            myterm_server::conversation::supervisor::build_line(&program)
        });
        match build {
            Ok(build) => Some(Self {
                directory: saved.parent()?.to_owned(),
                build: hex::encode(Sha256::digest(build)),
                external_owner,
                first: owner.to_owned(),
                ledger: None,
                mover: None,
                ledger_trouble: None,
                updated: false,
                next_look: Instant::now(),
                changed: None,
            }),
            Err(error) => {
                log_error!("Sessions stay with the owner they have: this program could not be identified: {error}");
                None
            }
        }
    }

    /// One try at the ledger. While another frontend has it, or when it cannot be read, no owner
    /// is started beside one that runs.
    fn try_ledger(&mut self) -> bool {
        match Ledger::open(&self.directory) {
            Ok(ledger) => {
                self.ledger = Some(Arc::new(Mutex::new(ledger)));
                self.ledger_trouble = None;
                true
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                self.ledger_trouble = Some(Trouble::LedgerHeld);
                false
            }
            Err(error) => {
                if self.ledger_trouble != Some(Trouble::LedgerUnreadable) {
                    log_error!("Sessions stay with the owner they have: {error}");
                }
                self.ledger_trouble = Some(Trouble::LedgerUnreadable);
                false
            }
        }
    }

    fn ledger(&self) -> Option<MutexGuard<'_, Ledger>> {
        self.ledger.as_ref().map(|ledger| ledger.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// Only an owner of this release can be given a session of another.
    fn start_mover(&mut self, owners: &Arc<Owners>, gate: &Arc<Gate>) {
        let Some(ledger) = self.ledger.as_ref().filter(|_| self.updated) else {
            return;
        };
        let mover = Mover::start(Plan {
            owners: Arc::clone(owners),
            gate: Arc::clone(gate),
            ledger: Arc::clone(ledger),
            first: self.first.clone(),
            directory: self.directory.clone(),
            external_owner: self.external_owner,
        });
        match mover {
            Ok(mover) => self.mover = Some(mover),
            Err(error) => log_error!("Sessions stay with the owner they have: {error}"),
        }
    }

    fn open_ledger(&mut self) {
        let deadline = Instant::now() + LEDGER_WAIT;
        while self.ledger.is_none() && !self.try_ledger() {
            if self.ledger_trouble != Some(Trouble::LedgerHeld) {
                return;
            }
            if Instant::now() >= deadline {
                log_error!("Another frontend still has the list of session owners. Nothing is moved until it lets go.");
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    /// Asked all the time by the frontend that serves the owners. True when looking for them
    /// again would find more than it has.
    fn look_again(&mut self, owners: &Arc<Owners>, gate: &Arc<Gate>) -> bool {
        if self.mover.as_ref().is_some_and(Mover::found_an_owner) {
            return true;
        }
        if self.changed.as_ref().is_some_and(|changed| changed.load(Ordering::Acquire)) {
            return true;
        }
        if self.ledger.is_some() || Instant::now() < self.next_look {
            return false;
        }
        self.next_look = Instant::now() + LEDGER_RETRY;
        if !self.try_ledger() {
            return false;
        }
        // With an owner of this build in place there is nothing to start, and no client has to
        // notice. Moves another frontend began are still taken up from the ledger.
        let settled = self.updated && self.changed.is_none() && self.ledger().is_some_and(|ledger| {
            ledger.owners().iter().any(|known| {
                known.number == owners.current.slot
                    && known.build.as_deref() == Some(&self.build)
                    && u32::try_from(known.process.pid) == Ok(owners.current.pid)
            })
        });
        if settled {
            if let Some(ledger) = self.ledger() {
                for session in ledger.moves().iter().filter_map(|entry| entry.session.record.session().ok()) {
                    owners.set_moving(session);
                }
            }
            owners.clear_trouble();
            self.start_mover(owners, gate);
        }
        !settled
    }

    /// Waits for an owner that holds its lock and does not answer to do either no longer.
    fn watch_unreachable(&mut self, public: &Path, first: &Path, hello: &[u8; LEASE_HELLO_SIZE], lent: &[u32]) {
        let changed = Arc::new(AtomicBool::new(false));
        self.changed = Some(Arc::clone(&changed));
        let (public, first, hello, known) = (public.to_owned(), first.to_owned(), *hello, lent.to_vec());
        let watch = move || {
            // Ends with the frontend that stopped asking.
            while Arc::strong_count(&changed) > 1 {
                std::thread::sleep(UNREACHABLE_RETRY);
                let silent = live_slots(&first)
                    .into_iter()
                    .any(|slot| !probe_answers(&slot_endpoint(&first, slot), &hello));
                let found = answering_owners(&first).is_ok_and(|found| found.len() > known.len());
                let gone = matches!(running_owner(&public, &known), Ok(None));
                if !silent && (found || gone) {
                    changed.store(true, Ordering::Release);
                    return;
                }
            }
        };
        if let Err(error) = std::thread::Builder::new().name("owner-watch".into()).spawn(watch) {
            log_error!("An owner that cannot be reached is not looked for again: {error}");
        }
    }

    /// Every owner that runs, the one for new sessions first.
    fn gather(
        &mut self,
        public: &Path,
        first: &Path,
        hello: &[u8; LEASE_HELLO_SIZE],
        mut start: Option<&mut impl FnMut(u32) -> io::Result<()>>,
        authenticate: &mut impl FnMut(&UnixStream) -> io::Result<()>,
    ) -> io::Result<Found> {
        self.changed = None;
        // It ends before anything it relies on is looked at again.
        self.mover = None;
        self.open_ledger();
        let mut lent = Vec::new();
        let mut unreachable = None;
        let mut leased = Vec::new();
        // The first place last: the owner that has it may be one of the others.
        for slot in live_slots(first).into_iter().rev() {
            let path = slot_endpoint(first, slot);
            // One that is restarting is as good as gone, and comes back by being started.
            if wait_for_previous_owner(&path) {
                continue;
            }
            let mut is_another = |stream: &UnixStream| {
                authenticate(stream)?;
                if leased.contains(&crate::socket::peer_pid(stream)?) {
                    return Err(io::Error::new(io::ErrorKind::PermissionDenied, SameOwner));
                }
                Ok(())
            };
            match reach(&path, hello, &mut is_another) {
                Ok(Some(stream)) => {
                    leased.push(crate::socket::peer_pid(&stream)?);
                    lent.push(Lent { slot, stream });
                }
                Err(error) if error.get_ref().is_some_and(|inner| inner.is::<SameOwner>()) => {}
                Ok(None) => {
                    unreachable.get_or_insert_with(|| {
                        unreachable_owner(
                            "An earlier terminal session owner is running and does not answer".into(),
                        )
                    });
                }
                Err(error) => {
                    log_error!("A session owner cannot be used: {error}");
                    unreachable.get_or_insert(error);
                }
            }
        }
        lent.sort_by_key(|lent| lent.slot);
        if lent.is_empty() {
            if let Some(error) = unreachable {
                return Err(error);
            }
        }
        let known = lent
            .iter()
            .map(|lent| crate::socket::peer_pid(&lent.stream))
            .collect::<io::Result<Vec<_>>>()?;
        if !lent.is_empty() && unreachable.is_none() {
            // One whose folder was emptied has no name to be found by.
            unreachable = refuse_beside_running_owner(public, &known).err();
        }
        let mine = lent.iter().rposition(|lent| {
            let written_down = self.ledger().is_some_and(|ledger| {
                ledger.owners().iter().any(|known| {
                    known.slot_is(lent.slot, &lent.stream)
                        && known.build.as_deref() == Some(&self.build)
                })
            });
            // One that a supervisor or an earlier frontend started is not always written down.
            written_down || crate::socket::peer_pid(&lent.stream).is_ok_and(is_this_build)
        });
        self.updated = true;
        let mut first_found = None;
        if lent.is_empty() {
            // The supervised owner left for good once it was empty. Only a new folder means that its
            // supervisor starts it again.
            let left = !never_owned(first)
                && self.ledger().is_some_and(|ledger| {
                    !ledger.owners().is_empty() && ledger.owners().iter().all(|known| known.number != 0)
                });
            let stream = connect_owner(
                public,
                first,
                hello,
                start.as_mut().map(|start| || start(0)),
                self.external_owner && !left,
                &mut *authenticate,
            )?;
            for slot in 1..=SLOTS {
                restart::remove_marker(&slot_endpoint(first, slot));
            }
            let found = Lent { slot: 0, stream };
            // After a login the supervisor can start an owner of an earlier release later than this
            // frontend. It gets one of this release beside it like any other.
            if self.external_owner && !is_this_build(crate::socket::peer_pid(&found.stream)?) {
                lent.push(found);
            } else {
                first_found = Some(found);
            }
        }
        let current = if let Some(index) = mine {
            lent.remove(index)
        } else if let Some(found) = first_found {
            found
        } else {
            let started = match (&unreachable, &self.ledger) {
                (None, Some(_)) => self.start_beside(first, hello, &lent, start, authenticate),
                _ => Err(io::Error::other("not every owner could be looked at")),
            };
            started.unwrap_or_else(|error| {
                log_error!("No session owner of this release was started: {error}");
                let index = newest(&lent);
                let current = lent.remove(index);
                // Every one of this build was looked for above.
                self.updated = false;
                current
            })
        };
        if self.updated {
            self.record(&current, &lent);
        }
        if let Some(error) = &unreachable {
            log_error!("{error}. Its sessions are waited for.");
            self.watch_unreachable(public, first, hello, &known);
        }
        let mut away: Vec<Identifier> = self.ledger().map_or_else(Vec::new, |ledger| {
            let moves = ledger.moves().iter();
            moves.filter_map(|entry| entry.session.record.session().ok()).collect()
        });
        for slot in (0..=SLOTS).filter(|slot| {
            *slot != current.slot && !lent.iter().any(|lent| lent.slot == *slot)
        }) {
            away.extend(saved_in(&slot_endpoint(first, slot)));
        }
        Ok(Found {
            current,
            older: lent,
            away,
            trouble: self
                .ledger_trouble
                .or(unreachable.map(|_| Trouble::OwnerUnreachable)),
        })
    }

    fn start_beside(
        &self,
        first: &Path,
        hello: &[u8; LEASE_HELLO_SIZE],
        running: &[Lent],
        start: Option<&mut impl FnMut(u32) -> io::Result<()>>,
        authenticate: &mut impl FnMut(&UnixStream) -> io::Result<()>,
    ) -> io::Result<Lent> {
        let start = start.ok_or_else(|| io::Error::other("none can be started here"))?;
        let free = |slot: &u32| !running.iter().any(|lent| lent.slot == *slot);
        // One that ended left its sessions where the next in its place finds them.
        let saved = |slot: &u32| restore_endpoint(&slot_endpoint(first, *slot)).0.exists();
        let slots = 1..=SLOTS;
        let slot = slots
            .clone()
            .filter(free)
            .find(saved)
            .or_else(|| slots.clone().find(free))
            .ok_or_else(|| io::Error::other("too many earlier owners still have sessions"))?;
        start(slot)?;
        let path = slot_endpoint(first, slot);
        let deadline = Instant::now() + OWNER_TIMEOUT;
        loop {
            match negotiate(&path, hello, authenticate) {
                Ok(stream) => {
                    restart::remove_marker(&path);
                    return Ok(Lent { slot, stream });
                }
                Err(Negotiation::Gone(error))
                    if owner_not_listening(&error) && Instant::now() < deadline =>
                {
                    std::thread::sleep(Duration::from_millis(20));
                }
                Err(Negotiation::Gone(error) | Negotiation::Refused(error)) => return Err(error),
            }
        }
    }

    /// An owner that is not written down counts as one of an earlier release, so a failure here
    /// costs a move that was not needed and nothing else.
    fn record(&mut self, current: &Lent, older: &[Lent]) {
        let Some(mut ledger) = self.ledger() else {
            return;
        };
        let slots = std::iter::once((current, true))
            .chain(older.iter().map(|lent| (lent, false)))
            .filter_map(|(lent, mine)| {
                let pid = crate::socket::peer_pid(&lent.stream).ok()?;
                let known = ledger
                    .owners()
                    .iter()
                    .find(|known| known.slot_is(lent.slot, &lent.stream));
                // The first owner may have been started by an earlier frontend, which is the only
                // one that could say what it runs.
                let build = known
                    .and_then(|known| known.build.clone())
                    .or_else(|| is_this_build(pid).then(|| self.build.clone()).filter(|_| mine));
                Some(Slot {
                    number: lent.slot,
                    build,
                    process: Seen::now(libc::pid_t::try_from(pid).ok()?)?,
                })
            })
            .collect::<Vec<_>>();
        if slots != ledger.owners() {
            if let Err(error) = ledger.set_owners(slots) {
                log_error!("Could not save which session owners run: {error}");
            }
        }
    }
}

impl Slot {
    fn slot_is(&self, number: u32, lease: &UnixStream) -> bool {
        self.number == number
            && self.process.is_running()
            && crate::socket::peer_pid(lease)
                .is_ok_and(|pid| libc::pid_t::try_from(pid) == Ok(self.process.pid))
    }
}

/// Whether a process runs what this one runs: it was started from the same file, and after that
/// file was put there. An update can replace the file under an owner that goes on running.
fn is_this_build(pid: u32) -> bool {
    use std::os::unix::fs::MetadataExt;
    let placed = || {
        let file = std::fs::metadata(std::env::current_exe().ok()?).ok()?;
        let (seconds, nanoseconds) =
            (file.mtime(), file.mtime_nsec()).max((file.ctime(), file.ctime_nsec()));
        Some((u64::try_from(seconds).ok()?, u64::try_from(nanoseconds / 1000).ok()?))
    };
    // To the microsecond, because an update can start an owner right after it placed the file.
    let started = || {
        process_info(libc::pid_t::try_from(pid).ok()?)
            .map(|info| (info.pbi_start_tvsec, info.pbi_start_tvusec))
    };
    runs_this_program(pid)
        && placed()
            .zip(started())
            .is_some_and(|(placed, started)| started > placed)
}

/// Whether a process was started from the path this one runs from, whatever file is there now.
fn runs_this_program(pid: u32) -> bool {
    let running = libc::pid_t::try_from(pid)
        .ok()
        .and_then(crate::session::executable_path);
    std::env::current_exe().is_ok_and(|own| running.is_some_and(|path| same_file(&own, &path)))
}

fn same_file(one: &Path, other: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    match (std::fs::metadata(one), std::fs::metadata(other)) {
        (Ok(one), Ok(other)) => (one.dev(), one.ino()) == (other.dev(), other.ino()),
        _ => false,
    }
}

/// How many owners may run beside the first.
pub(crate) const SLOTS: u32 = 8;

/// The first owner keeps the names an earlier release gives it, so that such a release finds it.
pub(crate) fn slot_endpoint(first: &Path, slot: u32) -> PathBuf {
    if slot == 0 {
        return first.to_owned();
    }
    let name = first.file_name().unwrap_or_default().to_string_lossy();
    first.with_file_name(format!("{name}-{slot}"))
}

/// The slots whose owner is running, whatever else is known of them.
fn live_slots(first: &Path) -> Vec<u32> {
    (0..=SLOTS)
        .filter(|slot| crate::socket::lock_is_held(&slot_endpoint(first, *slot)))
        .collect()
}

/// Which of the owners started last.
fn newest(lent: &[Lent]) -> usize {
    let started = |lent: &Lent| {
        let pid = crate::socket::peer_pid(&lent.stream).ok()?;
        let pid = libc::pid_t::try_from(pid).ok()?;
        process_info(pid).map(|info| (info.pbi_start_tvsec, info.pbi_start_tvusec))
    };
    (0..lent.len())
        .max_by_key(|index| (runs_this_program_as(&lent[*index]), started(&lent[*index])))
        .unwrap_or_default()
}

fn runs_this_program_as(lent: &Lent) -> bool {
    crate::socket::peer_pid(&lent.stream).is_ok_and(runs_this_program)
}

/// The file of the owner at `path`, whether or not it runs.
pub(crate) fn saved_store(path: &Path) -> RestoreStore {
    RestoreStore::new(restore_endpoint(path).0)
}

fn saved_in(path: &Path) -> Vec<Identifier> {
    sessions_in(&saved_store(path))
}

fn sessions_in(store: &RestoreStore) -> Vec<Identifier> {
    match store.load() {
        Ok((_, records)) => records.iter().filter_map(|record| record.session().ok()).collect(),
        Err(error) => {
            log_error!("Could not read the saved sessions of an owner: {error}");
            Vec::new()
        }
    }
}

/// Whether an owner answers on the socket that leaves its lease alone.
fn probe_answers(path: &Path, hello: &[u8; LEASE_HELLO_SIZE]) -> bool {
    let ask = || {
        let mut peer = UnixStream::connect(probe_endpoint(path))?;
        peer.set_write_timeout(Some(OWNER_TIMEOUT))?;
        peer.set_read_timeout(Some(OWNER_TIMEOUT))?;
        peer.write_all(hello)?;
        let mut version = [0];
        peer.read_exact(&mut version)?;
        Ok::<_, io::Error>(version[0] == OWNER_PROTOCOL)
    };
    ask().unwrap_or(false)
}

/// The owners that can be reached, as their own sockets tell.
fn answering_owners(first: &Path) -> io::Result<Vec<u32>> {
    let own = std::process::id();
    let mut found = Vec::new();
    for slot in live_slots(first) {
        found.extend(answering(&slot_endpoint(first, slot))?);
    }
    found.retain(|pid| *pid != own);
    // One can answer in two places.
    found.sort_unstable();
    found.dedup();
    Ok(found)
}

/// The lease of an owner that runs, which may still be starting. Nothing when it does not answer.
fn reach(
    path: &Path,
    hello: &[u8; LEASE_HELLO_SIZE],
    authenticate: &mut impl FnMut(&UnixStream) -> io::Result<()>,
) -> io::Result<Option<UnixStream>> {
    let deadline = Instant::now() + OWNER_TIMEOUT;
    loop {
        match negotiate(path, hello, authenticate) {
            Ok(stream) => return Ok(Some(stream)),
            Err(Negotiation::Refused(error)) => return Err(error),
            Err(Negotiation::Gone(_)) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(Negotiation::Gone(error)) => {
                log_error!("An earlier session owner does not answer: {error}");
                return Ok(None);
            }
        }
    }
}

/// Authenticate the incumbent owner while its current frontend keeps the lease.
pub(crate) fn probe_owner(
    path: &Path,
    authenticate: impl FnOnce(&UnixStream) -> io::Result<()>,
) -> io::Result<u32> {
    frontend::preflight()?;
    let (owner, hello) = endpoint(path)?;
    // Any of the owners side by side speaks for the instance.
    let slots = live_slots(&owner);
    let slot = slots.first().copied().unwrap_or_default();
    let mut peer = UnixStream::connect(probe_endpoint(&slot_endpoint(&owner, slot)))?;
    authenticate(&peer)?;
    let pid = crate::socket::peer_pid(&peer)?;
    peer.set_write_timeout(Some(OWNER_TIMEOUT))?;
    peer.set_read_timeout(Some(OWNER_TIMEOUT))?;
    peer.write_all(&hello)?;
    let mut version = [0];
    peer.read_exact(&mut version)?;
    if version[0] != OWNER_PROTOCOL {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "The local terminal owner did not confirm this instance and protocol",
        ));
    }
    Ok(pid)
}

fn connect_owner(
    public: &Path,
    path: &Path,
    hello: &[u8; LEASE_HELLO_SIZE],
    start_owner: Option<impl FnOnce() -> io::Result<()>>,
    external_owner: bool,
    mut authenticate: impl FnMut(&UnixStream) -> io::Result<()>,
) -> io::Result<UnixStream> {
    match negotiate(path, hello, &mut authenticate) {
        Ok(stream) => return Ok(stream),
        Err(Negotiation::Refused(error)) => return Err(error),
        // An owner that withdrew its name just after this frontend connected answers nothing. A
        // restart marker says why, and the wait below is for the owner to be gone.
        Err(Negotiation::Gone(error))
            if owner_not_listening(&error)
                || restart::previous_owner(path) != PreviousOwner::NotRestarting => {}
        Err(Negotiation::Gone(error)) => return Err(error),
    }
    // The owner that asked for a restart withdraws its name before its shells have left.
    // Starting the next one waits for it, or the two would hold the same sessions.
    let restarting = wait_for_previous_owner(path);
    // A boot empties the temporary folder. An owner that a supervisor starts at the same time
    // gets the first chance, and only a folder no owner has used since is a boot.
    if external_owner && !restarting && never_owned(path) {
        let deadline = Instant::now() + OWNER_TIMEOUT;
        while never_owned(path) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    // Where the owner is supervised elsewhere, only a requested restart or a boot lets this
    // frontend start one: otherwise the old owner is gone on purpose and its supervisor may not
    // bring it back.
    let start_owner =
        start_owner.filter(|_| !external_owner || restarting || never_owned(path));
    // Unless the last owner was seen to leave, one may still be running with its folder gone
    // from under it. A second one would bring the same saved sessions back beside it.
    // One that is found may only be starting at the same moment, so it is waited for like any
    // other before it counts as unreachable.
    let mut beside = None;
    let start_owner = match start_owner {
        Some(start_owner) if !restarting => match refuse_beside_running_owner(public, &[]) {
            Ok(()) => Some(start_owner),
            Err(error) => {
                beside = Some(error);
                None
            }
        },
        other => other,
    };
    let owner_is_managed = start_owner.is_none();
    let started = start_owner.is_some();
    if let Some(start_owner) = start_owner {
        start_owner()?;
    }
    let deadline = Instant::now() + OWNER_TIMEOUT;
    let stream = loop {
        match negotiate(path, hello, &mut authenticate) {
            Ok(stream) => break stream,
            Err(Negotiation::Gone(error)) if owner_not_listening(&error) && Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(Negotiation::Gone(error)) if owner_not_listening(&error) => {
                if let Some(unreachable) = beside.take() {
                    return Err(unreachable);
                }
                return Err(io::Error::new(
                    error.kind(),
                    if owner_is_managed {
                        "The managed local terminal session owner is unavailable"
                    } else {
                        "Local terminal session owner did not start"
                    },
                ));
            }
            Err(Negotiation::Gone(error) | Negotiation::Refused(error)) => return Err(error),
        }
    };
    if started {
        // The permission to start an owner is spent once one answers.
        restart::remove_marker(path);
    }
    Ok(stream)
}

/// How long between tries at an owner that runs but cannot be reached.
const OWNER_RETRY: Duration = Duration::from_secs(1);

#[derive(Debug)]
struct UnreachableOwner(String);

impl std::fmt::Display for UnreachableOwner {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for UnreachableOwner {}

fn unreachable_owner(message: String) -> io::Error {
    io::Error::new(io::ErrorKind::AddrInUse, UnreachableOwner(message))
}

fn is_unreachable_owner(error: &io::Error) -> bool {
    error
        .get_ref()
        .is_some_and(|inner| inner.is::<UnreachableOwner>())
}

/// `known` are owners this process can reach.
fn refuse_beside_running_owner(public: &Path, known: &[u32]) -> io::Result<()> {
    match running_owner(public, known) {
        Ok(None) => Ok(()),
        Ok(Some(pid)) => Err(unreachable_owner(format!(
            "The earlier terminal session owner (process {pid}) is still running and cannot be \
             reached"
        ))),
        Err(error) => Err(unreachable_owner(format!(
            "An earlier terminal session owner may still be running: the processes could not be \
             checked ({error})"
        ))),
    }
}

/// Tells each client that connects in the next `wait` why there is no terminal for it.
fn turn_clients_away(
    public: &Socket,
    reason: &str,
    wait: Duration,
    stopping: &impl Fn() -> bool,
) -> io::Result<()> {
    let deadline = Instant::now() + wait;
    while Instant::now() < deadline && !stopping() {
        match public.listener.accept() {
            Ok((client, _)) => match client.set_nonblocking(true) {
                Ok(()) => crate::server::send_rejection(client, reason),
                Err(error) => log_error!("Could not answer a terminal client: {error}"),
            },
            Err(error)
                if retryable(&error) || error.kind() == io::ErrorKind::ConnectionAborted =>
            {
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

const ARGUMENT_ATTEMPTS: u32 = 10;

/// The process of a session owner started for this public socket, found by its arguments, so
/// that one of an older release is found too. An error means one may be running.
fn running_owner(public: &Path, known: &[u32]) -> io::Result<Option<libc::pid_t>> {
    let own = std::process::id();
    // SAFETY: geteuid has no preconditions.
    let user = unsafe { libc::geteuid() };
    let mut buffer = vec![0_u8; argument_limit()?];
    for pid in process_ids()? {
        if u32::try_from(pid).is_ok_and(|pid| pid == own || known.contains(&pid))
            || live_owner_of(pid) != Some(user) {
            continue;
        }
        // The arguments of a process that is starting or leaving cannot be read for a moment.
        for attempt in 1.. {
            match arguments(pid, &mut buffer) {
                Ok(arguments) => {
                    if arguments.windows(2).any(|pair| {
                        pair[0] == b"session-owner" && pair[1] == public.as_os_str().as_bytes()
                    }) {
                        return Ok(Some(pid));
                    }
                    break;
                }
                // One that is still there and could be a server is not taken to be something
                // else.
                Err(error) => {
                    if live_owner_of(pid).is_none() || !may_be_a_server(pid) {
                        break;
                    }
                    if attempt == ARGUMENT_ATTEMPTS {
                        return Err(error);
                    }
                    std::thread::sleep(Duration::from_millis(20));
                }
            }
        }
    }
    Ok(None)
}

fn may_be_a_server(pid: libc::pid_t) -> bool {
    let own = std::env::current_exe().ok();
    crate::session::executable_path(pid).is_none_or(|path| {
        path.file_name().is_some_and(|name| {
            own.as_deref().and_then(Path::file_name) == Some(name)
                || ["myterm-server", "myterm-local-terminal", "MyTerm Terminal Server"]
                    .iter()
                    .any(|server| name == *server)
        })
    })
}

pub(crate) fn process_ids() -> io::Result<Vec<libc::pid_t>> {
    let unreadable = || io::Error::other("The process list could not be read");
    // SAFETY: a null buffer only asks how many processes there are.
    let wanted = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    let mut capacity = usize::try_from(wanted).map_err(|_| unreadable())? + 64;
    // A listing that fills the buffer may be cut short, so it is read again with more room.
    for _ in 0..8 {
        let mut pids = vec![0 as libc::pid_t; capacity];
        let size = libc::c_int::try_from(std::mem::size_of_val(pids.as_slice()))
            .map_err(|_| unreadable())?;
        // SAFETY: the buffer is `size` bytes long.
        let count = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), size) };
        let count = usize::try_from(count)
            .ok()
            .filter(|count| *count > 0)
            .ok_or_else(unreadable)?;
        if count < pids.len() {
            pids.truncate(count);
            pids.retain(|&pid| pid > 0);
            return Ok(pids);
        }
        capacity *= 2;
    }
    Err(unreadable())
}

/// The account of a process that is running. Nothing for one that has gone or is only waiting to
/// be reaped.
fn live_owner_of(pid: libc::pid_t) -> Option<libc::uid_t> {
    process_info(pid).map(|info| info.pbi_uid)
}

pub(crate) fn process_info(pid: libc::pid_t) -> Option<libc::proc_bsdinfo> {
    // SAFETY: the struct is plain data that the kernel fills, and the size passed is its size.
    unsafe {
        let mut info: libc::proc_bsdinfo = std::mem::zeroed();
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        let written =
            libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size);
        (written == size && info.pbi_status != libc::SZOMB).then_some(info)
    }
}

pub(crate) fn argument_limit() -> io::Result<usize> {
    let mut name = [libc::CTL_KERN, libc::KERN_ARGMAX];
    let mut limit: libc::c_int = 0;
    let mut size = size_of_val(&limit);
    // SAFETY: the option writes at most `size` bytes into `limit`.
    check(unsafe {
        libc::sysctl(
            name.as_mut_ptr(),
            2,
            (&raw mut limit).cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    })?;
    usize::try_from(limit).map_err(io::Error::other)
}

pub(crate) fn arguments(pid: libc::pid_t, buffer: &mut [u8]) -> io::Result<Vec<&[u8]>> {
    started_with(pid, buffer).map(|(arguments, _)| arguments)
}

/// Whether a process was started with this in its environment, as `NAME=value`. The system shows
/// none of it for its own programs.
pub(crate) fn has_in_environment(pid: libc::pid_t, buffer: &mut [u8], entry: &[u8]) -> io::Result<bool> {
    started_with(pid, buffer).map(|(_, environment)| environment.contains(&entry))
}

/// The arguments and the environment of a process.
fn started_with(pid: libc::pid_t, buffer: &mut [u8]) -> io::Result<(Vec<&[u8]>, Vec<&[u8]>)> {
    let mut name = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let mut size = buffer.len();
    // SAFETY: the option writes at most `size` bytes into the buffer.
    check(unsafe {
        libc::sysctl(
            name.as_mut_ptr(),
            3,
            buffer.as_mut_ptr().cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    })?;
    let unreadable = || io::Error::other("A process's arguments could not be read");
    let (count, rest) = buffer
        .get(..size)
        .and_then(|bytes| bytes.split_first_chunk::<4>())
        .ok_or_else(unreadable)?;
    let count = usize::try_from(i32::from_ne_bytes(*count)).map_err(|_| unreadable())?;
    // The program's path comes first, padded with zeros, and then the arguments.
    let program = rest.iter().position(|byte| *byte == 0).ok_or_else(unreadable)?;
    let rest = &rest[program..];
    let start = rest.iter().position(|byte| *byte != 0).ok_or_else(unreadable)?;
    let mut words = rest[start..].split(|byte| *byte == 0);
    Ok((words.by_ref().take(count).collect(), words.collect()))
}

/// Whether no owner has run here since the folder was made. An owner leaves its lock behind.
fn never_owned(owner: &Path) -> bool {
    let mut lock = owner.as_os_str().to_os_string();
    lock.push(".lock");
    matches!(
        std::fs::symlink_metadata(lock),
        Err(error) if error.kind() == io::ErrorKind::NotFound
    )
}

/// How a try at the owner's lease ended when it did not give one.
enum Negotiation {
    /// The owner is not there, or went away before it answered.
    Gone(io::Error),
    /// The owner answered, or was found, and is not one this frontend may use.
    Refused(io::Error),
}

fn negotiate(
    path: &Path,
    hello: &[u8; LEASE_HELLO_SIZE],
    authenticate: &mut impl FnMut(&UnixStream) -> io::Result<()>,
) -> Result<UnixStream, Negotiation> {
    let mut stream = UnixStream::connect(path).map_err(Negotiation::Gone)?;
    authenticate(&stream).map_err(|error| {
        if error.kind() == io::ErrorKind::PermissionDenied {
            Negotiation::Refused(error)
        } else {
            Negotiation::Gone(error)
        }
    })?;
    stream
        .set_write_timeout(Some(OWNER_TIMEOUT))
        .and_then(|()| stream.write_all(hello))
        .and_then(|()| stream.set_read_timeout(Some(OWNER_TIMEOUT)))
        .map_err(Negotiation::Gone)?;
    let mut version = [0];
    stream.read_exact(&mut version).map_err(|error| {
        Negotiation::Gone(io::Error::new(
            error.kind(),
            "Local terminal session owner did not grant a replacement lease",
        ))
    })?;
    if version[0] == WRONG_INSTANCE {
        return Err(Negotiation::Refused(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Local terminal session owner belongs to a different server instance",
        )));
    }
    if version[0] != OWNER_PROTOCOL {
        return Err(Negotiation::Refused(io::Error::new(
            io::ErrorKind::Unsupported,
            "Incompatible local terminal session owner protocol. Keep the owner running and use a compatible server.",
        )));
    }
    stream
        .set_read_timeout(None)
        .and_then(|()| stream.set_write_timeout(None))
        .and_then(|()| stream.set_nonblocking(true))
        .map_err(Negotiation::Gone)?;
    Ok(stream)
}

/// How long the owner that asked for a restart gets to stop its shells and leave.
const PREVIOUS_OWNER_WAIT: Duration = Duration::from_secs(20);

/// Whether a restart was requested and its owner is gone, waiting for it to be when it is not.
fn wait_for_previous_owner(owner: &Path) -> bool {
    let deadline = Instant::now() + PREVIOUS_OWNER_WAIT;
    loop {
        match restart::previous_owner(owner) {
            PreviousOwner::NotRestarting => return false,
            PreviousOwner::Gone if !crate::socket::lock_is_held(owner) => return true,
            _ if Instant::now() >= deadline => {
                log_error!("The previous session owner did not leave in time.");
                return false;
            }
            _ => std::thread::sleep(Duration::from_millis(50)),
        }
    }
}

#[cfg(test)]
pub(crate) fn lease_for_test(public: &Path) -> io::Result<(PathBuf, UnixStream)> {
    let (first, hello) = endpoint(public)?;
    match negotiate(&first, &hello, &mut |_: &UnixStream| Ok(())) {
        Ok(stream) => Ok((first, stream)),
        Err(Negotiation::Gone(error) | Negotiation::Refused(error)) => Err(error),
    }
}

fn owner_not_listening(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
    )
}

pub(crate) fn hold_saved_sessions(restore_file: &Path) -> io::Result<File> {
    if let Some(directory) = restore_file.parent() {
        crate::socket::prepare_private_directory(directory)?;
    }
    let mut path = restore_file.as_os_str().to_os_string();
    path.push(".lock");
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    lock.try_lock().map_err(|_| {
        io::Error::new(
            io::ErrorKind::AddrInUse,
            "Another session owner still holds the saved terminal sessions",
        )
    })?;
    Ok(lock)
}

/// Saved panes must outlive a restart, and the socket directory does not: it lives under the
/// system's temporary files. The installer names a durable private directory for them. Without
/// one, the file sits beside the owner socket, which only survives the owner's own restarts.
fn restore_endpoint(owner_path: &Path) -> (PathBuf, Option<PathBuf>) {
    let name = owner_path
        .file_name()
        .map(|name| name.to_string_lossy().replacen(".o.", ".r.", 1))
        .unwrap_or_default();
    let beside_socket = owner_path.with_file_name(format!("{name}.json"));
    match std::env::var_os("MYTERM_RESTORE_DIRECTORY").map(PathBuf::from) {
        Some(directory) if directory.is_absolute() => {
            (directory.join(format!("{name}.json")), Some(beside_socket))
        }
        _ => (beside_socket, None),
    }
}

/// The owner's own endpoint for the public socket `path`, which names its lock and marker.
pub(crate) fn owner_endpoint(path: &Path) -> io::Result<PathBuf> {
    endpoint(path).map(|(owner, _)| owner)
}

pub(crate) fn endpoint(path: &Path) -> io::Result<(PathBuf, [u8; LEASE_HELLO_SIZE])> {
    if !path.is_absolute() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "An absolute local terminal socket path is required",
        ));
    }
    let name = path.file_name().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "Local terminal socket filename is required",
        )
    })?;
    let canonical = path
        .parent()
        .ok_or_else(|| io::Error::other("Missing local terminal directory"))?
        .canonicalize()?
        .join(name);
    let mut hello = [OWNER_PROTOCOL; LEASE_HELLO_SIZE];
    hello[1..].copy_from_slice(&Sha256::digest(canonical.as_os_str().as_bytes()));
    let digest = Sha256::digest(name.as_bytes());
    // Use the original parent path to preserve Socket's private-directory
    // checks and the Unix socket pathname length budget.
    Ok((
        path.with_file_name(format!(".o.{}", hex::encode(&digest[..8]))),
        hello,
    ))
}

fn probe_endpoint(owner: &Path) -> PathBuf {
    let name = owner.file_name().expect("owner endpoint has a filename");
    owner.with_file_name(format!(".p.{}", &name.to_string_lossy()[3..]))
}

fn retryable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

#[cfg(test)]
mod restart_tests {
    use super::*;
    use crate::restart::ServiceRestarter;
    use crate::tests::{receive, send, TestDirectory};
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::thread::{self, JoinHandle};

    const LAUNCH: u8 = 5;
    const RESTART_SERVER: u8 = 23;
    const RESTART_STATUS: u8 = 0x8d;
    const READY: u8 = 0x81;

    struct Recorder(Arc<AtomicUsize>);

    impl ServiceRestarter for Recorder {
        fn restart(&self) -> io::Result<()> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
    }

    fn spawn_owner(
        path: PathBuf,
        retire_when_idle: bool,
        stop: Arc<AtomicBool>,
    ) -> JoinHandle<io::Result<Exit>> {
        thread::spawn(move || {
            run_owner(
                &path,
                0,
                Shell::for_test(),
                retire_when_idle.then_some(Duration::from_secs(600)),
                None,
                crate::socket::peer_pid,
                || stop.load(Ordering::Acquire),
            )
        })
    }

    fn spawn_frontend(
        path: PathBuf,
        restarts: Arc<AtomicUsize>,
        stop: Arc<AtomicBool>,
    ) -> JoinHandle<io::Result<Exit>> {
        spawn_frontend_with(path, Some(restarts), stop)
    }

    fn spawn_frontend_with(
        path: PathBuf,
        restarts: Option<Arc<AtomicUsize>>,
        stop: Arc<AtomicBool>,
    ) -> JoinHandle<io::Result<Exit>> {
        thread::spawn(move || {
            run_frontend_with_relay(
                &path,
                None::<fn() -> io::Result<()>>,
                |_| Ok(()),
                |_| Ok(()),
                None,
                None,
                FrontendRestart {
                    external_owner: false,
                    service: restarts.map(|restarts| Box::new(Recorder(restarts)) as _),
                },
                || stop.load(Ordering::Acquire),
            )
        })
    }

    fn connect_public(path: &Path) -> io::Result<UnixStream> {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            match UnixStream::connect(path) {
                Ok(client) => {
                    client.set_read_timeout(Some(Duration::from_secs(10)))?;
                    return Ok(client);
                }
                Err(error) if Instant::now() < deadline && owner_not_listening(&error) => {
                    thread::sleep(Duration::from_millis(20));
                }
                Err(error) => return Err(error),
            }
        }
    }

    fn launch(path: &Path, directory: &Path) -> io::Result<UnixStream> {
        let mut socket = connect_public(path)?;
        let mut payload = [[61u8; 16], [62u8; 16]].concat();
        payload.extend(
            format!(
                r#"{{"shell":"/bin/sh","arguments":["-i"],"cwd":"{}","environment":{{}}}}"#,
                directory.display()
            )
            .as_bytes(),
        );
        send(&mut socket, LAUNCH, &payload)?;
        assert_eq!(receive(&mut socket)?.0, READY);
        Ok(socket)
    }

    fn request_restart(path: &Path, action: &str) -> io::Result<serde_json::Value> {
        let mut socket = connect_public(path)?;
        let body = format!(r#"{{"action":"{action}"}}"#);
        send(&mut socket, RESTART_SERVER, &[&[0u8; 16][..], body.as_bytes()].concat())?;
        let (kind, payload) = receive(&mut socket)?;
        assert_eq!(kind, RESTART_STATUS, "{}", String::from_utf8_lossy(&payload));
        Ok(serde_json::from_slice(&payload)?)
    }

    fn join(worker: JoinHandle<io::Result<Exit>>) -> io::Result<Exit> {
        worker
            .join()
            .map_err(|_| io::Error::other("a server thread panicked"))?
    }

    #[test]
    fn the_launchers_go_when_the_owner_ends_with_an_error() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let folder = directory.0.join("run");
        let owner = || -> io::Result<()> {
            let _launchers = Launchers(folder.clone());
            std::fs::create_dir(&folder)?;
            std::fs::write(folder.join("launcher"), "")?;
            Err(io::Error::other("a step failed"))
        };
        assert_eq!(owner().unwrap_err().to_string(), "a step failed");
        assert!(!folder.exists());
        Ok(())
    }

    fn saved_pane(directory: &Path) -> bool {
        std::fs::read_dir(directory)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|entry| entry.file_name().to_string_lossy().starts_with(".r."))
            .any(|entry| {
                std::fs::read_to_string(entry.path())
                    .is_ok_and(|text| text.contains(&"3d".repeat(16)))
            })
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_frontend_started_owner_leaves_a_marker_and_both_halves_exit_for_a_restart() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let stop = Arc::new(AtomicBool::new(false));
        let restarts = Arc::new(AtomicUsize::new(0));
        let owner = spawn_owner(path.clone(), true, Arc::clone(&stop));
        let frontend = spawn_frontend(path.clone(), Arc::clone(&restarts), Arc::clone(&stop));
        let _pane = launch(&path, &directory.0)?;
        let (owner_path, _) = endpoint(&path)?;
        assert_eq!(restart::previous_owner(&owner_path), PreviousOwner::NotRestarting);

        let status = request_restart(&path, "now")?;
        assert_eq!(status["state"], "restarting");

        assert_eq!(join(owner)?, Exit::RestartRequested);
        assert_eq!(join(frontend)?, Exit::Reloading, "a reload helper replaces it, so it exits cleanly");
        assert_eq!(restarts.load(Ordering::SeqCst), 1);
        assert!(
            restart::marker_is_from(&owner_path, std::process::id()),
            "the marker waits for the next frontend"
        );
        assert!(
            !crate::socket::lock_is_held(&owner_path),
            "the owner let go of its lock when it left"
        );
        assert!(saved_pane(&directory.0), "the pane is still saved for the next owner");
        assert!(!crate::restore::launcher_directory(&owner_path).exists(), "the next owner writes its own launchers");
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_frontend_with_no_service_manager_exits_with_the_restart_code() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let stop = Arc::new(AtomicBool::new(false));
        let owner = spawn_owner(path.clone(), true, Arc::clone(&stop));
        let frontend = spawn_frontend_with(path.clone(), None, Arc::clone(&stop));
        let _pane = launch(&path, &directory.0)?;
        assert_eq!(request_restart(&path, "now")?["state"], "restarting");
        assert_eq!(join(owner)?, Exit::RestartRequested);
        assert_eq!(join(frontend)?, Exit::RestartRequested);
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_frontend_that_connected_just_before_the_owner_withdrew_waits_for_it_to_leave() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let (owner_path, hello) = hello_for(&path)?;
        let mut finished = std::process::Command::new("/usr/bin/true").spawn()?;
        let gone = finished.id();
        finished.wait()?;
        restart::write_marker_as(&owner_path, gone)?;
        // The old owner still has its name when the frontend connects, then drops the connection
        // without a lease, withdraws, and lets go of its lock a little later.
        let old = Socket::bind(&owner_path)?;
        let leaving = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(5);
            let connection = loop {
                match old.listener.accept() {
                    Ok((stream, _)) => break stream,
                    Err(_) if Instant::now() < deadline => thread::sleep(Duration::from_millis(5)),
                    Err(error) => panic!("no frontend connected: {error}"),
                }
            };
            drop(connection);
            old.withdraw();
            thread::sleep(Duration::from_millis(500));
            drop(old);
        });
        let lock_held_at_start = AtomicBool::new(true);
        let error = connect_owner(
            &path,
            &owner_path,
            &hello,
            Some(|| {
                lock_held_at_start.store(crate::socket::lock_is_held(&owner_path), Ordering::SeqCst);
                Ok(())
            }),
            true,
            |_| Ok(()),
        )
        .expect_err("the closure starts nothing");
        leaving.join().map_err(|_| io::Error::other("the old owner thread panicked"))?;
        assert_eq!(error.to_string(), "Local terminal session owner did not start");
        assert!(!lock_held_at_start.load(Ordering::SeqCst), "started before the lock was free");
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_managed_owner_restarts_without_a_marker_and_its_frontend_does_not_restart_itself() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let stop = Arc::new(AtomicBool::new(false));
        let restarts = Arc::new(AtomicUsize::new(0));
        let owner = spawn_owner(path.clone(), false, Arc::clone(&stop));
        let frontend = spawn_frontend(path.clone(), Arc::clone(&restarts), Arc::clone(&stop));
        let _pane = launch(&path, &directory.0)?;
        assert_eq!(request_restart(&path, "now")?["state"], "restarting");

        assert_eq!(join(owner)?, Exit::RestartRequested);
        let error = join(frontend).expect_err("without a marker the frontend treats it as a lost owner");
        assert_eq!(error.to_string(), "Local terminal session owner disconnected");
        assert_eq!(restarts.load(Ordering::SeqCst), 0);
        let (owner_path, _) = endpoint(&path)?;
        assert_eq!(restart::previous_owner(&owner_path), PreviousOwner::NotRestarting);
        assert!(saved_pane(&directory.0));
        assert!(!crate::restore::launcher_directory(&owner_path).exists(), "the next owner writes its own launchers");
        Ok(())
    }

    fn hello_for(path: &Path) -> io::Result<(PathBuf, [u8; LEASE_HELLO_SIZE])> {
        endpoint(path)
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn an_externally_supervised_frontend_starts_an_owner_only_for_a_requested_restart() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let (owner_path, hello) = hello_for(&path)?;
        // An owner has run here, so this is not a boot.
        drop(Socket::bind(&owner_path)?);

        // No marker: the supervisor owns the owner, so nothing is started.
        let started = AtomicBool::new(false);
        let error = connect_owner(
            &path,
            &owner_path,
            &hello,
            Some(|| {
                started.store(true, Ordering::SeqCst);
                Ok(())
            }),
            true,
            |_| Ok(()),
        )
        .expect_err("no owner and no marker");
        assert!(!started.load(Ordering::SeqCst));
        assert_eq!(
            error.to_string(),
            "The managed local terminal session owner is unavailable"
        );

        // An expired marker is no better.
        let marker = restart::marker_path(&owner_path);
        let long_ago = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(io::Error::other)?
            .as_secs()
            - 3600;
        std::fs::write(&marker, format!("1 {long_ago}\n"))?;
        std::fs::set_permissions(&marker, std::os::unix::fs::PermissionsExt::from_mode(0o600))?;
        let error = connect_owner(
            &path,
            &owner_path,
            &hello,
            Some(|| {
                started.store(true, Ordering::SeqCst);
                Ok(())
            }),
            true,
            |_| Ok(()),
        )
        .expect_err("a stale marker");
        assert!(!started.load(Ordering::SeqCst));
        assert_eq!(
            error.to_string(),
            "The managed local terminal session owner is unavailable"
        );

        // A marker whose owner is still running is not yet a reason to start another one.
        restart::write_marker(&owner_path)?;
        assert_eq!(restart::previous_owner(&owner_path), PreviousOwner::Leaving);

        // A fresh marker of an owner that has left lets it start the owner, and the marker is
        // spent once the owner answers.
        let mut finished = std::process::Command::new("/usr/bin/true").spawn()?;
        let gone = finished.id();
        finished.wait()?;
        restart::write_marker_as(&owner_path, gone)?;
        let stop = Arc::new(AtomicBool::new(false));
        let owner = std::cell::RefCell::new(None);
        let lease = connect_owner(
            &path,
            &owner_path,
            &hello,
            Some(|| {
                started.store(true, Ordering::SeqCst);
                *owner.borrow_mut() = Some(spawn_owner(path.clone(), true, Arc::clone(&stop)));
                Ok(())
            }),
            true,
            |_| Ok(()),
        );
        stop.store(true, Ordering::Release);
        let lease = lease?;
        assert!(started.load(Ordering::SeqCst));
        assert_eq!(
            restart::previous_owner(&owner_path),
            PreviousOwner::NotRestarting,
            "the marker is removed"
        );
        drop(lease);
        let worker = owner.borrow_mut().take().expect("the owner was started");
        assert_eq!(join(worker)?, Exit::Finished);
        assert!(!crate::restore::launcher_directory(&owner_path).exists(), "its launchers go with it");
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_replacement_owner_waits_for_the_previous_one_to_let_go_of_its_lock() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let (owner_path, hello) = hello_for(&path)?;
        let mut finished = std::process::Command::new("/usr/bin/true").spawn()?;
        let gone = finished.id();
        finished.wait()?;
        restart::write_marker_as(&owner_path, gone)?;
        // The old owner has withdrawn its name but is still stopping shells, lock in hand.
        let old = Socket::bind(&owner_path)?;
        old.withdraw();
        let leaving = thread::spawn(move || {
            thread::sleep(Duration::from_millis(700));
            drop(old);
        });
        let lock_held_at_start = AtomicBool::new(true);
        let waited = Instant::now();
        let _ = connect_owner(
            &path,
            &owner_path,
            &hello,
            Some(|| {
                lock_held_at_start.store(crate::socket::lock_is_held(&owner_path), Ordering::SeqCst);
                Ok(())
            }),
            true,
            |_| Ok(()),
        );
        leaving.join().map_err(|_| io::Error::other("the old owner thread panicked"))?;
        assert!(waited.elapsed() >= Duration::from_millis(600));
        assert!(!lock_held_at_start.load(Ordering::SeqCst), "started before the lock was free");
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_frontend_that_may_start_owners_does_not_need_a_marker() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let (owner_path, hello) = hello_for(&path)?;
        let started = AtomicBool::new(false);
        let error = connect_owner(
            &path,
            &owner_path,
            &hello,
            Some(|| {
                started.store(true, Ordering::SeqCst);
                Ok(())
            }),
            false,
            |_| Ok(()),
        )
        .expect_err("the closure starts nothing");
        assert!(started.load(Ordering::SeqCst), "{error}");
        assert_eq!(error.to_string(), "Local terminal session owner did not start");
        Ok(())
    }
}
