use crate::direct::PendingRelay;
use myterm_server::enrollment::{
    relay_channel::ServerIdentity, relay_socket, Error as EnrollmentError,
};
use std::collections::{BTreeMap, BTreeSet};
use std::future::Future;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering, AtomicUsize};
use std::sync::{mpsc as blocking, Arc};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{mpsc, watch, Mutex};
use tokio::task::JoinHandle;

/// Lanes one server carries at once, and how many of those one device may hold.
pub(crate) const MAX_RELAY_LANES: usize = 64;
const MAX_PEER_LANES: usize = 16;
/// Lanes opened past a limit only to say so, since a client that is ignored cannot tell a full
/// server from one that is gone.
const REFUSAL_LANES: usize = 4;
/// What a lane past a limit is told. Clients match on it.
pub(crate) const LANES_FULL: &str =
    "This server has too many connections open. Close one and try again.";
/// What one lane may have waiting to be read. Bounded by size and not by number: a client with many
/// connections on a lane sends bursts of very small frames, and a lane closed for those loses the
/// end of every download on it.
const LANE_BACKLOG: usize = 8 * 1024 * 1024;
/// What a waiting chunk costs besides its bytes.
const CHUNK_COST: usize = 64;
const MAX_CHUNK: usize = 16 * 1024;
const CARRIER_HEADER: usize = 17;
const NUMBERED_HEADER: usize = CARRIER_HEADER + 4;
/// Lanes already answered as gone, remembered so that each is told once.
const MAX_TOLD: usize = 256;
const PIN_REFRESH: Duration = Duration::from_millis(250);
/// Refreshes in a row a lane's approval may go unread, about five seconds, before it is dropped.
const PIN_FAILURES: u32 = 20;
const PIN_TRIES: u32 = 5;
const PIN_RETRY: Duration = Duration::from_millis(50);
const MEMBERSHIP_INTERVAL: Duration = Duration::from_secs(30);

type Peer = [u8; 32];
type Generation = [u8; 16];
type PinSource = dyn Fn(&Peer) -> io::Result<Option<[u8; 32]>> + Send + Sync;
/// Picks up devices other servers approved or removed. True when approvals changed.
type MembershipSource = dyn Fn(&Path) -> io::Result<bool> + Send + Sync;

pub(crate) struct RelayIngress {
    candidates: blocking::Receiver<RelayCandidate>,
    stop: watch::Sender<bool>,
}

pub(crate) struct RelayCandidate {
    pub tls: PendingRelay,
    pub client_id: [u8; 16],
    pub authorized: Arc<AtomicBool>,
    /// Past a limit: it is told so and closed.
    pub refused: bool,
}

impl RelayIngress {
    /// The link looks after itself from here on: it waits for enrollment to appear in
    /// `directory`, and comes back after anything that takes it down, until this is dropped.
    pub fn start(
        directory: PathBuf,
        approved_pin: impl Fn(&Peer) -> io::Result<Option<[u8; 32]>> + Send + Sync + 'static,
        membership: impl Fn(&Path) -> io::Result<bool> + Send + Sync + 'static,
    ) -> io::Result<Self> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        let (enabled, permission) = watch::channel(true);
        let (offers, candidates) = blocking::sync_channel(MAX_RELAY_LANES);
        let pins: Arc<PinSource> = Arc::new(approved_pin);
        let membership: Arc<MembershipSource> = Arc::new(membership);
        std::thread::Builder::new()
            .name("myterm-relay-ingress".into())
            .spawn(move || {
                let watched = directory.clone();
                runtime.block_on(supervise(
                    Timing::default(),
                    permission.clone(),
                    move || fingerprint(&watched),
                    move || {
                        attempt(
                            directory.clone(),
                            pins.clone(),
                            membership.clone(),
                            offers.clone(),
                            permission.clone(),
                        )
                    },
                ));
            })?;
        Ok(Self {
            candidates,
            stop: enabled,
        })
    }

    pub fn take_candidate(&self) -> Option<RelayCandidate> {
        self.candidates.try_recv().ok()
    }
}

impl Drop for RelayIngress {
    fn drop(&mut self) {
        let _ = self.stop.send(false);
    }
}

#[derive(Clone, Copy)]
struct Timing {
    first: Duration,
    longest: Duration,
    /// An older frontend lets go of the socket lock within moments of being replaced.
    locked: Duration,
    refused: Duration,
    poll: Duration,
    steady: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Self {
            first: Duration::from_millis(500),
            longest: Duration::from_secs(30),
            locked: Duration::from_secs(2),
            refused: Duration::from_secs(5 * 60),
            poll: Duration::from_millis(500),
            steady: Duration::from_secs(60),
        }
    }
}

/// Why one try at the link ended. `Ok` means there is nothing to connect yet, or the relay
/// setting or location changed under it.
type Outcome = Result<(), Problem>;

#[derive(Debug)]
enum Problem {
    /// The relay will not have this server, so asking again soon is no use.
    Refused,
    /// Another frontend still holds the link.
    Locked,
    Other(String),
}

impl From<EnrollmentError> for Problem {
    fn from(error: EnrollmentError) -> Self {
        match error {
            EnrollmentError::RelayDeliveryRejected | EnrollmentError::IdentityRemoved => {
                Self::Refused
            }
            EnrollmentError::Io(error) if error.kind() == io::ErrorKind::WouldBlock => Self::Locked,
            EnrollmentError::Io(error) => Self::Other(format!("{error}")),
            EnrollmentError::Store(error) => Self::Other(format!("{error}")),
            other => Self::Other(other.to_string()),
        }
    }
}

/// Keeps trying until told to stop. Each kind of trouble is logged once, not once a try.
async fn supervise<A: Future<Output = Outcome>>(
    timing: Timing,
    mut stop: watch::Receiver<bool>,
    fingerprint: impl Fn() -> Fingerprint,
    mut attempt: impl FnMut() -> A,
) {
    let mut delay = timing.first;
    let mut reported: Option<String> = None;
    while *stop.borrow() {
        let before = fingerprint();
        let started = tokio::time::Instant::now();
        let outcome = attempt().await;
        if !*stop.borrow() {
            return;
        }
        if started.elapsed() >= timing.steady {
            delay = timing.first;
            reported = None;
        }
        let (wait, message) = match outcome {
            Ok(()) => (timing.first, None),
            Err(Problem::Refused) => (
                timing.refused,
                Some("The relay refused this server. It may have been removed from the account.".into()),
            ),
            Err(Problem::Locked) => (delay.min(timing.locked), None),
            Err(Problem::Other(reason)) => (delay, Some(format!("The relay link stopped: {reason}."))),
        };
        if let Some(message) = message {
            if reported.as_ref() != Some(&message) {
                log_error!("{message} It is retried. Terminals are not affected.");
                reported = Some(message);
            }
            delay = (delay * 2).min(timing.longest);
        }
        // A change to the enrollment is a reason to try again at once.
        let changed = fingerprint() != before;
        if changed {
            delay = timing.first;
        }
        let until = tokio::time::Instant::now() + if changed { timing.first } else { wait };
        let settled = fingerprint();
        while tokio::time::Instant::now() < until {
            tokio::select! {
                result = stop.changed() => if result.is_err() || !*stop.borrow() { return; },
                _ = tokio::time::sleep(timing.poll.min(wait)) => {}
            }
            if fingerprint() != settled {
                delay = timing.first;
                break;
            }
        }
    }
}

/// The files enrollment and the relay setting are written to.
type Fingerprint = [Option<(u64, u64, i64, i64)>; 4];

fn fingerprint(directory: &Path) -> Fingerprint {
    [
        "",
        "server-signing.key",
        "relay-access.sqlite3",
        "relay-access.sqlite3-wal",
    ]
    .map(|name| {
        let metadata = std::fs::symlink_metadata(directory.join(name)).ok()?;
        // The folder's own times move with every file made in it, the link's lock included.
        Some(if name.is_empty() {
            (metadata.ino(), 0, 0, 0)
        } else {
            (metadata.ino(), metadata.len(), metadata.mtime(), metadata.mtime_nsec())
        })
    })
}

/// One connection to the relay, from loading the identity to losing the socket.
async fn attempt(
    directory: PathBuf,
    pins: Arc<PinSource>,
    membership: Arc<MembershipSource>,
    offers: blocking::SyncSender<RelayCandidate>,
    permission: watch::Receiver<bool>,
) -> Outcome {
    // Not enrolled yet is the usual state of a new server, and not worth a line in the log.
    if !directory.join("server-signing.key").exists() {
        return Ok(());
    }
    let identity_directory = directory.clone();
    let server = tokio::task::spawn_blocking(move || ServerIdentity::load(&identity_directory))
        .await
        .map_err(|error| Problem::Other(error.to_string()))??;
    let (events, inbox) = mpsc::channel(32);
    let pull = keep_membership(directory.clone(), membership);
    tokio::select! {
        biased;
        result = relay_socket::run(directory, permission, events) => result.map_err(Problem::from),
        result = bridge(server, pins, inbox, offers) =>
            result.map_err(|error| Problem::Other(error.to_string())),
        never = pull => match never {},
    }
}

async fn keep_membership(directory: PathBuf, membership: Arc<MembershipSource>) -> std::convert::Infallible {
    let mut reported: Option<String> = None;
    loop {
        let (pull, path) = (membership.clone(), directory.clone());
        match tokio::task::spawn_blocking(move || pull(&path)).await {
            Ok(Ok(_)) => reported = None,
            Ok(Err(error)) => {
                let message = error.to_string();
                if reported.as_ref() != Some(&message) {
                    log_error!("Could not refresh the account's devices: {message}");
                    reported = Some(message);
                }
            }
            Err(error) => log_error!("Could not refresh the account's devices: {error}"),
        }
        tokio::time::sleep(MEMBERSHIP_INTERVAL).await;
    }
}

struct Lane {
    input: mpsc::UnboundedSender<Vec<u8>>,
    /// The cost of what is in `input`.
    waiting: Arc<AtomicUsize>,
    pump: JoinHandle<io::Result<()>>,
    authorized: Arc<AtomicBool>,
    pin: [u8; 32],
    /// The number the next numbered chunk must carry.
    next_seq: u32,
}

impl Lane {
    /// Queues a chunk for the lane. False when the lane is gone or too far behind to keep.
    fn push(&self, ciphertext: Vec<u8>) -> bool {
        let cost = ciphertext.len() + CHUNK_COST;
        // Only this thread adds, so what is read here can only have shrunk.
        if self.waiting.load(Ordering::Acquire) + cost > LANE_BACKLOG {
            return false;
        }
        self.waiting.fetch_add(cost, Ordering::AcqRel);
        self.input.send(ciphertext).is_ok()
    }

    /// Whether this chunk is the one to pass on. A repeat, or one that overtook a deferred
    /// chunk, is not.
    fn takes(&mut self, sequence: Option<u32>) -> bool {
        let Some(number) = sequence else { return true };
        if number != self.next_seq {
            return false;
        }
        self.next_seq = self.next_seq.wrapping_add(1);
        true
    }
}

impl Drop for Lane {
    fn drop(&mut self) {
        self.authorized.store(false, Ordering::Release);
        self.pump.abort();
    }
}

#[derive(Debug, Eq, PartialEq)]
enum CarrierRoute {
    Start,
    /// Opened to be told that there is no room for it.
    Refuse,
    Continue,
    /// Carries on a lane that is not here, as after this frontend was restarted.
    Gone,
    Ignore,
}

fn carrier_route(
    lanes: &BTreeMap<(Peer, Generation), Lane>,
    peer: Peer,
    generation: Generation,
    starts: bool,
) -> CarrierRoute {
    let existing = lanes.get(&(peer, generation));
    let open = existing.is_some_and(|lane| !lane.pump.is_finished());
    if !starts {
        return if open {
            CarrierRoute::Continue
        } else {
            CarrierRoute::Gone
        };
    }
    let held = lanes.keys().filter(|(owner, _)| *owner == peer).count();
    if open
        || held >= MAX_PEER_LANES + REFUSAL_LANES
        || lanes.len() >= MAX_RELAY_LANES + REFUSAL_LANES
    {
        CarrierRoute::Ignore
    } else if held >= MAX_PEER_LANES || lanes.len() >= MAX_RELAY_LANES {
        CarrierRoute::Refuse
    } else {
        CarrierRoute::Start
    }
}

/// A carrier frame with nothing in it: the lane it names is not here, so the client should close it
/// and open another. Clients that do not know this discard it.
fn gone_notice(generation: Generation) -> Vec<u8> {
    let mut frame = vec![0];
    frame.extend(generation);
    frame
}

/// Says once that a lane is gone. Sent from a task of its own, so that a slow socket does not hold
/// up the lanes that are here.
fn tell_gone(
    told: &mut BTreeSet<(Peer, Generation)>,
    peer: Peer,
    generation: Generation,
    connection: relay_socket::Connection,
    outgoing: Arc<Mutex<()>>,
) {
    if told.len() >= MAX_TOLD {
        told.clear();
    }
    if !told.insert((peer, generation)) {
        return;
    }
    tokio::spawn(async move {
        let _ordered = outgoing.lock().await;
        match connection.send(peer, gone_notice(generation)).await {
            Ok(())
            | Err(relay_socket::SendError::Disconnected | relay_socket::SendError::PeerUnavailable) => {}
            Err(error) => log_error!("Could not tell a client its connection is gone: {}", send_error(error)),
        }
    });
}

/// An approval that cannot be read for a moment, as while another process writes, is asked again.
fn lookup_pin(pins: &PinSource, peer: &Peer) -> io::Result<Option<[u8; 32]>> {
    let mut tries = 1;
    loop {
        match pins(peer) {
            Err(_) if tries < PIN_TRIES => {
                tries += 1;
                std::thread::sleep(PIN_RETRY);
            }
            result => return result,
        }
    }
}

struct Carrier {
    generation: Generation,
    starts: bool,
    /// Set by a client that sends chunks without waiting, so that it can send a batch again after
    /// the relay deferred part of it and nothing is taken twice or out of order.
    sequence: Option<u32>,
    header: usize,
}

// The terminal carrier prefixes each TLS chunk with its connection generation.
// Only the client's first chunk can open or replace a lane.
fn carrier_header(frame: &[u8]) -> Option<Carrier> {
    let (starts, header) = match frame.first()? {
        0 => (false, CARRIER_HEADER),
        1 => (true, CARRIER_HEADER),
        2 => (false, NUMBERED_HEADER),
        _ => return None,
    };
    if !(header + 1..=header + MAX_CHUNK).contains(&frame.len()) {
        return None;
    }
    let sequence = match frame.get(CARRIER_HEADER..header)? {
        [] => None,
        number => Some(u32::from_be_bytes(number.try_into().ok()?)),
    };
    Some(Carrier {
        generation: frame[1..CARRIER_HEADER].try_into().ok()?,
        starts,
        sequence,
        header,
    })
}

async fn bridge(
    server: ServerIdentity,
    pins: Arc<PinSource>,
    mut events: mpsc::Receiver<relay_socket::Event>,
    offers: blocking::SyncSender<RelayCandidate>,
) -> io::Result<()> {
    let mut active = None;
    let mut lanes = BTreeMap::<(Peer, Generation), Lane>::new();
    let mut unread = BTreeMap::<Peer, u32>::new();
    let mut told = BTreeSet::<(Peer, Generation)>::new();
    let outgoing = Arc::new(Mutex::new(()));
    let mut refresh = tokio::time::interval(PIN_REFRESH);
    refresh.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tokio::select! {
            biased;
            _ = refresh.tick(), if !lanes.is_empty() => {
                lanes.retain(|_, lane| !lane.pump.is_finished());
                let known = lanes.iter().map(|((peer, _), lane)| (*peer, lane.pin))
                    .collect::<BTreeMap<_, _>>();
                let lookup = pins.clone();
                let answers = tokio::task::spawn_blocking(move || known.into_iter()
                    .map(|(peer, pin)| (peer, lookup(&peer).map(|current| current == Some(pin))))
                    .collect::<Vec<_>>()).await.map_err(io::Error::other)?;
                for (peer, approved) in answers {
                    let keep = match approved {
                        Ok(true) => { unread.remove(&peer); true }
                        Ok(false) => false,
                        Err(_) => {
                            let failures = unread.entry(peer).or_default();
                            *failures += 1;
                            *failures < PIN_FAILURES
                        }
                    };
                    if !keep {
                        lanes.retain(|(owner, _), _| *owner != peer);
                        unread.remove(&peer);
                    }
                }
            }
            event = events.recv() => {
                match event {
                    Some(relay_socket::Event::Connected(connection)) => {
                        lanes.clear();
                        told.clear();
                        active = Some(connection);
                    }
                    Some(relay_socket::Event::Disconnected) => {
                        lanes.clear();
                        active = None;
                    }
                    Some(relay_socket::Event::Frame(mut incoming)) => {
                        // What was queued behind a socket that has gone has nowhere to be answered.
                        let Some(connection) = active.clone() else { continue };
                        let peer = incoming.sender;
                        if let Some(carrier) = carrier_header(&incoming.ciphertext) {
                            let Carrier { generation, starts, .. } = carrier;
                            if starts {
                                lanes.retain(|_, lane| !lane.pump.is_finished());
                            }
                            let mut route = carrier_route(&lanes, peer, generation, starts);
                            if matches!(route, CarrierRoute::Start | CarrierRoute::Refuse) {
                                let lookup = pins.clone();
                                let pin = tokio::task::spawn_blocking(move || lookup_pin(&*lookup, &peer))
                                    .await.map_err(io::Error::other)?;
                                match pin {
                                    Ok(Some(pin)) => match open_lane(&server, peer, pin, generation,
                                        &offers, connection.clone(), outgoing.clone(),
                                            route == CarrierRoute::Refuse) {
                                        Ok(lane) => { lanes.insert((peer, generation), lane); }
                                        Err(error) => log_error!("Rejected native relay terminal lane: {error}"),
                                    },
                                    Ok(None) => route = CarrierRoute::Ignore,
                                    Err(error) => log_error!("Could not check a relay client's approval: {error}"),
                                }
                            }
                            let mut gone = false;
                            if route == CarrierRoute::Gone {
                                // Only an approved device is answered at all.
                                if !told.contains(&(peer, generation)) {
                                    let lookup = pins.clone();
                                    let pin = tokio::task::spawn_blocking(move || lookup_pin(&*lookup, &peer))
                                        .await.map_err(io::Error::other)?;
                                    gone = matches!(pin, Ok(Some(_)));
                                }
                            } else if let Some(lane) = lanes.get_mut(&(peer, generation))
                                .filter(|_| route != CarrierRoute::Ignore)
                                .and_then(|lane| lane.takes(carrier.sequence).then_some(lane)) {
                                let ciphertext = incoming.ciphertext.split_off(carrier.header);
                                if !lane.push(ciphertext) {
                                    log_error!("Closed a client's connection that is not being read");
                                    lanes.remove(&(peer, generation));
                                    gone = true;
                                }
                            }
                            if gone {
                                tell_gone(&mut told, peer, generation, connection.clone(), outgoing.clone());
                            }
                        }
                        // TLS handshake records also use this queue. A receipt releases only
                        // carrier storage; TLS opens the owner path after proof of possession.
                        match connection.acknowledge(incoming.receipt) {
                            Ok(()) => {}
                            Err(relay_socket::SendError::Disconnected) => {
                                lanes.clear();
                                active = None;
                            }
                            Err(error) => return Err(send_error(error)),
                        }
                    }
                    None => return Ok(()),
                }
            }
        }
    }
}

fn open_lane(
    server: &ServerIdentity,
    peer: Peer,
    pin: [u8; 32],
    generation: Generation,
    offers: &blocking::SyncSender<RelayCandidate>,
    connection: relay_socket::Connection,
    outgoing: Arc<Mutex<()>>,
    refused: bool,
) -> io::Result<Lane> {
    let tls = server.connection(peer, pin)?;
    let (local, remote) = UnixStream::pair()?;
    remote.set_nonblocking(true)?;
    let remote = tokio::net::UnixStream::from_std(remote)?;
    let authorized = Arc::new(AtomicBool::new(true));
    let candidate = RelayCandidate {
        tls: PendingRelay::new(local, tls)?,
        client_id: peer[..16]
            .try_into()
            .map_err(|_| io::ErrorKind::InvalidData)?,
        authorized: authorized.clone(),
        refused,
    };
    offers
        .try_send(candidate)
        .map_err(|_| io::ErrorKind::WouldBlock)?;
    let (input, incoming) = mpsc::unbounded_channel();
    let waiting = Arc::new(AtomicUsize::new(0));
    let pump = tokio::spawn(forward_encrypted(
        remote, peer, generation, connection, outgoing, incoming, waiting.clone(),
    ));
    Ok(Lane {
        input,
        waiting,
        pump,
        authorized,
        pin,
        next_seq: 0,
    })
}

async fn forward_encrypted(
    mut remote: tokio::net::UnixStream,
    peer: Peer,
    generation: Generation,
    connection: relay_socket::Connection,
    outgoing: Arc<Mutex<()>>,
    mut incoming: mpsc::UnboundedReceiver<Vec<u8>>,
    waiting: Arc<AtomicUsize>,
) -> io::Result<()> {
    let (mut read, mut write) = remote.split();
    let receive = async {
        while let Some(ciphertext) = incoming.recv().await {
            write.write_all(&ciphertext).await?;
            waiting.fetch_sub(ciphertext.len() + CHUNK_COST, Ordering::AcqRel);
        }
        Ok(())
    };
    let send = async {
        let mut buffer = vec![0; CARRIER_HEADER + MAX_CHUNK];
        buffer[1..CARRIER_HEADER].copy_from_slice(&generation);
        loop {
            let count = read.read(&mut buffer[CARRIER_HEADER..]).await?;
            if count == 0 {
                return Ok(());
            }
            let _ordered = outgoing.lock().await;
            connection
                .send(peer, buffer[..CARRIER_HEADER + count].to_vec())
                .await
                .map_err(send_error)?;
        }
    };
    tokio::select! {
        result = receive => result,
        result = send => result,
    }
}

fn send_error(error: relay_socket::SendError) -> io::Error {
    match error {
        relay_socket::SendError::InvalidFrame => io::ErrorKind::InvalidData.into(),
        relay_socket::SendError::Backpressure => io::ErrorKind::WouldBlock.into(),
        relay_socket::SendError::Disconnected | relay_socket::SendError::PeerUnavailable => {
            io::ErrorKind::NotConnected.into()
        }
    }
}

#[cfg(test)]
pub(crate) fn fixture() -> (RelayIngress, blocking::SyncSender<RelayCandidate>) {
    let (offers, candidates) = blocking::sync_channel(MAX_RELAY_LANES);
    let (stop, _) = watch::channel(true);
    (RelayIngress { candidates, stop }, offers)
}

#[cfg(test)]
#[path = "relay_ingress_tests.rs"]
mod tests;
