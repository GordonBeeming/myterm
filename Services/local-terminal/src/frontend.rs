use crate::conversation_route::{self, HostEndpoint, HostRoute};
use crate::conversation_supervisor::Supervisor;
use crate::direct::{self, DirectListener, DirectStream, PendingDirect};
use crate::relay_ingress::{RelayCandidate, RelayIngress, MAX_RELAY_PEERS};
use crate::restart::Exit;
use crate::server::{
    descriptor_budget, flush, queue_frame, send_rejection, valid_relay_request, HEADER_SIZE,
    MAX_CONNECTIONS, MAX_FRAME,
};
use crate::session::check;
use crate::socket::{PeerEvents, Socket};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const MAX_PENDING_PER_ADDRESS: usize = 4;
const BUFFER: usize = 16 * 1024;
const POLL_TIMEOUT: i32 = 100;
const ACCEPT_BACKOFF: Duration = Duration::from_millis(250);
const CLOSE_DRAIN: Duration = Duration::from_secs(1);
const DIRECT_DRAIN_IDLE: Duration = Duration::from_secs(3);
const DIRECT_DRAIN_LIMIT: Duration = Duration::from_secs(10);
// The updater waits five seconds for the previous frontend to leave.
// Under test it is longer than any test waits, so a test only passes by not needing it.
const RETIRE_DRAIN: Duration = Duration::from_secs(if cfg!(test) { 60 } else { 3 });
const RETIRE_QUIET: Duration = Duration::from_millis(200);
/// How long, in all, the replies an owner left behind get to reach their clients.
const OWNER_REPLY_DRAIN: Duration = Duration::from_secs(1);
/// Descriptors kept for relay clients beside the two that every connection has: the far end of the
/// carrier and both ends of a handshake that has not finished.
const RELAY_RESERVE: usize = 3 * MAX_RELAY_PEERS + 4;
const FAILURE: i16 = libc::POLLERR | libc::POLLHUP | libc::POLLNVAL;

// The terminal frames the bridge needs to recognise when a relay client also has conversations.
const VIEW_ATTACH: u8 = 6;
const DETACH: u8 = 10;
const CHECKPOINT_ATTACH: u8 = 12;
const QUERY_CONTROL: u8 = 15;
const CAPABILITIES: u8 = 16;
const REPLAY_ATTACH: u8 = 18;
const RESUME: u8 = 19;
const LIST_SESSIONS: u8 = 20;
const RESTART_SERVER: u8 = 23;
const READY: u8 = 0x81;
const END: u8 = 0x83;
const OUTPUT_BEHIND: u8 = 0x91;

/// What the frontend does for conversations: keep their host running, and connect relay clients
/// to it. Local clients talk to the host themselves.
pub struct Conversations {
    pub supervisor: Supervisor,
    pub host: HostEndpoint,
}

/// How long the loop sleeps when no descriptor is ready, in milliseconds.
#[cfg(not(test))]
fn idle_wait() -> i32 {
    POLL_TIMEOUT
}

#[cfg(test)]
use conversation_tests::idle_wait;

pub fn preflight() -> io::Result<()> {
    PeerEvents::queue()?;
    if descriptor_budget()? < 2 {
        return Err(io::Error::other(
            "No descriptors are available for terminal connections",
        ));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn run(
    public: Socket,
    lease: UnixStream,
    connect_owner: impl Fn() -> io::Result<UnixStream>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    mut direct: Option<DirectListener>,
    relay: Option<RelayIngress>,
    mut conversations: Option<Conversations>,
    owner_restarted: impl Fn() -> Option<Exit>,
    stopping: impl Fn() -> bool,
) -> io::Result<Exit> {
    let peers = PeerEvents::queue()?;
    let budget = descriptor_budget()?;
    let pending_limit = if direct.is_some() {
        direct::pending_limit(budget)
    } else {
        0
    };
    let relay = relay.filter(|_| relay_fits(budget, pending_limit));
    let limit = connection_limit(budget, pending_limit, relay.is_some());
    let host_endpoint = conversations
        .as_ref()
        .map(|conversations| conversations.host.clone())
        .filter(|_| conversations_fit(budget, pending_limit, limit));
    if relay.is_some() && conversations.is_some() && host_endpoint.is_none() {
        eprintln!("The open-file limit leaves no room for conversations over the relay.");
    }
    let mut connections = BTreeMap::<RawFd, Forwarder>::new();
    let mut accept_retry: Option<Instant> = None;
    let mut direct_retry: Option<Instant> = None;
    let mut retire_at = None;
    let mut pending = VecDeque::<PendingDirect>::new();
    let mut relay_pending = VecDeque::<RelayCandidate>::new();
    loop {
        let now = Instant::now();
        if stopping() {
            retire_at.get_or_insert(now + RETIRE_DRAIN);
        }
        if retire_at.is_some_and(|deadline| connections.is_empty() || now >= deadline) {
            return Ok(Exit::Finished);
        }
        let retiring = retire_at.is_some();
        if let Some(conversations) = conversations.as_mut().filter(|_| !retiring) {
            conversations.supervisor.tick(now);
        }
        if let Some(relay) = relay.as_ref().filter(|_| !retiring) {
            while relay_pending.len() < MAX_RELAY_PEERS {
                let Some(candidate) = relay.take_candidate() else {
                    break;
                };
                relay_pending.push_back(candidate);
            }
        }
        let can_accept = !retiring && accept_retry.is_none_or(|retry| now >= retry);
        let mut readiness = vec![
            poll_entry(lease.as_raw_fd(), libc::POLLIN),
            poll_entry(
                if can_accept {
                    public.listener.as_raw_fd()
                } else {
                    -1
                },
                libc::POLLIN,
            ),
            poll_entry(
                direct
                    .as_ref()
                    .filter(|_| {
                        !retiring
                            && pending_limit != 0
                            && direct_retry.is_none_or(|retry| now >= retry)
                    })
                    .map_or(-1, |listener| listener.listener.as_raw_fd()),
                libc::POLLIN,
            ),
        ];
        readiness.extend(pending.iter().map(|candidate| {
            io_events(candidate, !retiring, !retiring && candidate.wants_write())
        }));
        let first_relay = readiness.len();
        readiness.extend(relay_pending.iter().map(|candidate| {
            io_events(
                &candidate.tls,
                !retiring,
                !retiring && candidate.tls.wants_write(),
            )
        }));
        let first_connection = readiness.len();
        let ready =
            |proxy: &mut Forwarder| proxy.has_buffered_input() || proxy.can_queue_host_reply();
        let timeout = if connections.values_mut().any(ready) {
            0
        } else {
            idle_wait()
        };
        let keys: Vec<_> = connections.keys().copied().collect();
        readiness.extend(connections.values().flat_map(Forwarder::poll_entries));
        let first_host = readiness.len();
        readiness.extend(connections.values().map(Forwarder::host_poll_entry));
        if let Err(error) = check(unsafe {
            libc::poll(
                readiness.as_mut_ptr(),
                readiness.len() as libc::nfds_t,
                timeout,
            )
        }) {
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        if readiness[0].revents & (FAILURE | libc::POLLIN) != 0 {
            // An owner that answered and then left, as a restart does, has its answers already
            // in the streams. They go to the clients before the connections are dropped.
            drain_owner_replies(&mut connections, Instant::now() + OWNER_REPLY_DRAIN);
            if let Some(exit) = owner_restarted() {
                return Ok(exit);
            }
            return Err(io::Error::other(
                "Local terminal session owner disconnected",
            ));
        }
        if readiness[1].revents & FAILURE != 0 {
            return Err(io::Error::other("Local terminal public listener failed"));
        }
        // Darwin poll can suppress EOF when both bridge queues are full.
        let mut hangups = BTreeSet::new();
        for _ in 0..2 * MAX_CONNECTIONS {
            let Some((fd, closed)) = peers.next()? else {
                break;
            };
            if closed {
                hangups.insert(fd);
            }
        }
        let (connection_events, _) = readiness[first_connection..first_host].as_chunks::<2>();
        let events = connection_events.iter().zip(&readiness[first_host..]);
        for (key, (events, host)) in keys.into_iter().zip(events) {
            if let Some(proxy) = connections.get_mut(&key) {
                let mut client = events[0].revents;
                let mut owner = events[1].revents;
                if hangups.contains(&key) {
                    client |= libc::POLLHUP;
                }
                if proxy
                    .owner
                    .as_ref()
                    .is_some_and(|owner| hangups.contains(&owner.as_raw_fd()))
                {
                    owner |= libc::POLLHUP;
                }
                // Before anything moves, so that nothing a revoked client asked still goes out.
                if !proxy.client.is_authorized() {
                    connections.remove(&key);
                    continue;
                }
                proxy.advance_host(host.revents, now);
                match proxy.step_at(client, owner, now, retiring) {
                    Ok(true) if proxy.wants_owner() => match open_owner(&connect_owner, &peers) {
                        Ok(owner) => proxy.attach_owner(owner),
                        Err(error) => {
                            // Only the terminal failed. The client hears so and may ask again.
                            eprintln!("Could not open a relay terminal owner stream: {error}");
                            proxy.release_owner();
                        }
                    },
                    Ok(true) => {}
                    Ok(false) => {
                        connections.remove(&key);
                    }
                    Err(error) => {
                        eprintln!("Local terminal client disconnected: {error}");
                        connections.remove(&key);
                    }
                }
            }
        }

        if !stopping() && readiness[1].revents & libc::POLLIN != 0 {
            match public.listener.accept() {
                Ok((client, _)) => {
                    if let Err(error) = client.set_nonblocking(true) {
                        eprintln!("Could not configure public terminal client: {error}");
                    } else if let Err(error) = authenticate_client(&client) {
                        eprintln!("Rejected local terminal peer: {error}");
                        send_rejection(client, "Untrusted local terminal client");
                    } else if connections.len() >= limit {
                        send_rejection(client, "Local terminal connection limit reached");
                    } else {
                        match connect_client(ClientStream::Local(client), &connect_owner, &peers) {
                            Ok(proxy) => {
                                connections.insert(proxy.client.as_raw_fd(), proxy);
                            }
                            Err(error) if descriptor_exhausted(&error) => {
                                accept_retry = Some(Instant::now() + ACCEPT_BACKOFF);
                            }
                            Err(error) => {
                                eprintln!("Could not open a terminal owner stream: {error}")
                            }
                        }
                    }
                }
                Err(error)
                    if retryable(&error) || error.kind() == io::ErrorKind::ConnectionAborted => {}
                Err(error) if descriptor_exhausted(&error) => {
                    accept_retry = Some(Instant::now() + ACCEPT_BACKOFF);
                }
                Err(error) => return Err(error),
            }
        }

        if stopping() || readiness[2].revents & FAILURE != 0 {
            if !stopping() {
                eprintln!(
                    "Direct terminal listener failed. Local terminal sessions are still running."
                );
            }
            pending.clear();
            direct = None;
        }
        for readiness in &readiness[first_relay..first_connection] {
            let Some(mut candidate) = relay_pending.pop_front() else {
                break;
            };
            if stopping()
                || readiness.revents & FAILURE != 0
                || !candidate.authorized.load(Ordering::Acquire)
            {
                continue;
            }
            match candidate.tls.authenticate() {
                Ok(true) if connections.len() < limit => {
                    let client = ClientStream::Relay {
                        stream: Box::new(candidate.tls.into_stream()),
                        frames: RelayOwnerFrames::new(candidate.client_id),
                        authorized: candidate.authorized,
                    };
                    match connect_client(client, &connect_owner, &peers) {
                        Ok(mut proxy) => {
                            if conversations.is_some() {
                                proxy.route_conversations(HostRoute::new(
                                    host_endpoint.clone(),
                                    &candidate.client_id,
                                ));
                            }
                            connections.insert(proxy.client.as_raw_fd(), proxy);
                        }
                        Err(error) => {
                            eprintln!("Could not open a relay terminal owner stream: {error}")
                        }
                    }
                }
                Ok(true) => eprintln!("Relay terminal connection limit reached"),
                Ok(false) => relay_pending.push_back(candidate),
                Err(_) => eprintln!("Rejected relay terminal peer TLS handshake"),
            }
        }
        if let Some(listener) = &direct {
            for readiness in &readiness[3..first_relay] {
                let Some(mut candidate) = pending.pop_front() else {
                    break;
                };
                if readiness.revents & FAILURE != 0 {
                    continue;
                }
                match listener.authenticate(&mut candidate) {
                    Ok(true) if connections.len() < limit => {
                        let client = ClientStream::Direct(Box::new(candidate.into_stream()));
                        match connect_client(client, &connect_owner, &peers) {
                            Ok(proxy) => {
                                connections.insert(proxy.client.as_raw_fd(), proxy);
                            }
                            Err(error) => {
                                eprintln!("Could not open a direct terminal owner stream: {error}")
                            }
                        }
                    }
                    Ok(true) => eprintln!("Direct terminal connection limit reached"),
                    Ok(false) => pending.push_back(candidate),
                    Err(_) => eprintln!("Rejected direct terminal connection"),
                }
            }
            if readiness[2].revents & libc::POLLIN != 0 {
                match listener.accept() {
                    Ok(Some(candidate))
                        if pending.len() < pending_limit
                            && pending
                                .iter()
                                .filter(|peer| peer.source == candidate.source)
                                .count()
                                < MAX_PENDING_PER_ADDRESS =>
                    {
                        pending.push_back(candidate);
                    }
                    Ok(_) => {}
                    Err(error)
                        if retryable(&error)
                            || matches!(
                                error.kind(),
                                io::ErrorKind::ConnectionAborted | io::ErrorKind::ConnectionReset
                            ) => {}
                    Err(error) => {
                        // Preserve the listener through temporary descriptor or
                        // kernel-buffer exhaustion without spinning the poll loop.
                        eprintln!("Could not accept a direct terminal connection: {error}");
                        direct_retry = Some(Instant::now() + ACCEPT_BACKOFF);
                    }
                }
            }
        }
    }
}

/// Pass on the replies the owner left behind, a step at a time to each connection in turn, so a
/// client that does not read cannot take the time the others need.
fn drain_owner_replies(connections: &mut BTreeMap<RawFd, Forwarder>, deadline: Instant) {
    let mut pending: Vec<&mut Forwarder> = connections.values_mut().collect();
    while !pending.is_empty() && Instant::now() < deadline {
        pending.retain_mut(|proxy| !proxy.drain_step());
        if !pending.is_empty() {
            std::thread::sleep(Duration::from_millis(5));
        }
    }
}

fn connect_client(
    client: ClientStream,
    connect_owner: &impl Fn() -> io::Result<UnixStream>,
    peers: &PeerEvents,
) -> io::Result<Forwarder> {
    let owner = open_owner(connect_owner, peers)?;
    peers.watch(&client)?;
    Ok(Forwarder::new(client, owner))
}

fn open_owner(
    connect_owner: &impl Fn() -> io::Result<UnixStream>,
    peers: &PeerEvents,
) -> io::Result<UnixStream> {
    let owner = connect_owner()?;
    owner.set_nonblocking(true)?;
    peers.watch(&owner)?;
    Ok(owner)
}

fn relay_fits(budget: usize, pending: usize) -> bool {
    budget.saturating_sub(pending) > RELAY_RESERVE
}

/// Whether each relay client can have a connection to the conversation host as well, out of what
/// the terminals leave. Conversations never lower the number of terminals.
fn conversations_fit(budget: usize, pending: usize, limit: usize) -> bool {
    budget.saturating_sub(pending + RELAY_RESERVE + 2 * limit) >= MAX_RELAY_PEERS
}

/// How many clients fit when each needs a descriptor for itself and one for its owner.
fn connection_limit(budget: usize, pending: usize, relay: bool) -> usize {
    let reserve = if relay { RELAY_RESERVE } else { 0 };
    MAX_CONNECTIONS.min((budget - pending - reserve) / 2)
}

enum ClientStream {
    Local(UnixStream),
    Direct(Box<DirectStream>),
    Relay {
        stream: Box<DirectStream>,
        authorized: Arc<AtomicBool>,
        frames: RelayOwnerFrames,
    },
}

impl ClientStream {
    fn tls(&self) -> Option<&DirectStream> {
        match self {
            Self::Direct(stream) | Self::Relay { stream, .. } => Some(stream),
            Self::Local(_) => None,
        }
    }

    fn tls_mut(&mut self) -> Option<&mut DirectStream> {
        match self {
            Self::Direct(stream) | Self::Relay { stream, .. } => Some(stream),
            Self::Local(_) => None,
        }
    }

    fn is_authorized(&self) -> bool {
        match self {
            Self::Relay { authorized, .. } => authorized.load(Ordering::Acquire),
            _ => true,
        }
    }

    fn wants_write(&self) -> bool {
        self.tls().is_some_and(DirectStream::wants_write)
    }

    fn is_tls(&self) -> bool {
        self.tls().is_some()
    }

    fn is_at_record_boundary(&self) -> bool {
        let boundary = self.tls().is_none_or(DirectStream::is_at_record_boundary);
        match self {
            Self::Relay { frames, .. } => boundary && frames.is_at_boundary(),
            _ => boundary,
        }
    }

    fn has_buffered_input(&mut self) -> bool {
        match self {
            Self::Relay { stream, frames, .. } => {
                !frames.waits_for_owner() && (frames.has_output() || stream.has_buffered_input())
            }
            Self::Direct(stream) => stream.has_buffered_input(),
            Self::Local(_) => false,
        }
    }

    fn frames(&self) -> Option<&RelayOwnerFrames> {
        match self {
            Self::Relay { frames, .. } => Some(frames),
            _ => None,
        }
    }

    fn frames_mut(&mut self) -> Option<&mut RelayOwnerFrames> {
        match self {
            Self::Relay { frames, .. } => Some(frames),
            _ => None,
        }
    }

    fn expired(&mut self, blocked: bool, now: Instant) -> bool {
        self.tls_mut()
            .is_some_and(|stream| stream.expired(blocked, now))
    }
}

impl AsRawFd for ClientStream {
    fn as_raw_fd(&self) -> RawFd {
        match self {
            Self::Local(stream) => stream.as_raw_fd(),
            Self::Direct(stream) | Self::Relay { stream, .. } => stream.as_raw_fd(),
        }
    }
}

impl Read for ClientStream {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::Local(stream) => stream.read(bytes),
            Self::Direct(stream) => stream.read(bytes),
            Self::Relay { stream, frames, .. } => frames.read(stream, bytes),
        }
    }
}

impl Write for ClientStream {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        match self {
            Self::Local(stream) => stream.write(bytes),
            Self::Direct(stream) | Self::Relay { stream, .. } => stream.write(bytes),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        self.tls_mut().map_or(Ok(()), DirectStream::flush)
    }
}

/// Which owner connection the next terminal frame of a relay client belongs to.
#[derive(Clone, Copy, PartialEq, Eq)]
enum OwnerStage {
    /// The open one.
    Serving,
    /// None yet: the open one has finished and is about to close, and would lose the frame.
    Finishing,
    /// A new one, which only a request that can come first may open.
    Absent,
}

struct RelayOwnerFrames {
    client_id: [u8; 16],
    bytes: Vec<u8>,
    read_offset: usize,
    permitted: bool,
    /// Whether conversation requests are accepted, rather than refused as unknown.
    conversations: bool,
    /// A whole conversation request, to be taken before the next read.
    request: Option<(u8, Vec<u8>)>,
    /// Whether the client outlives its owner connection.
    outlives_owner: bool,
    stage: OwnerStage,
    /// Whether the owner connection was asked anything.
    asked: bool,
}

impl RelayOwnerFrames {
    fn new(client_id: [u8; 16]) -> Self {
        Self {
            client_id,
            bytes: Vec::new(),
            read_offset: 0,
            permitted: false,
            conversations: false,
            request: None,
            outlives_owner: false,
            stage: OwnerStage::Serving,
            asked: false,
        }
    }

    /// Whether a whole terminal frame is held until the finished owner connection has closed.
    fn waits_for_owner(&self) -> bool {
        self.stage == OwnerStage::Finishing && !self.permitted && self.has_whole_frame()
    }

    fn has_whole_frame(&self) -> bool {
        self.bytes
            .first_chunk::<HEADER_SIZE>()
            .is_some_and(|[_, a, b, c, d]| {
                self.bytes.len() == HEADER_SIZE + u32::from_be_bytes([*a, *b, *c, *d]) as usize
            })
    }

    /// Forgets the owner connection that closed, with what is left of a frame meant for it.
    fn release_owner(&mut self) {
        if self.permitted {
            self.bytes.clear();
            self.read_offset = 0;
            self.permitted = false;
        }
        self.stage = OwnerStage::Absent;
        self.asked = false;
    }

    fn has_output(&self) -> bool {
        self.permitted && self.read_offset < self.bytes.len()
    }
    fn is_at_boundary(&self) -> bool {
        self.bytes.is_empty()
    }

    fn read(&mut self, stream: &mut DirectStream, output: &mut [u8]) -> io::Result<usize> {
        if !self.permitted {
            if !self.fill(stream, HEADER_SIZE)? {
                return Ok(0);
            }
            let payload = u32::from_be_bytes(
                self.bytes[1..HEADER_SIZE]
                    .try_into()
                    .map_err(|_| io::ErrorKind::InvalidData)?,
            ) as usize;
            if payload > MAX_FRAME {
                return Err(io::ErrorKind::InvalidData.into());
            }
            self.fill(stream, HEADER_SIZE + payload)?;
            if self.conversations && conversation_route::is_request(self.bytes[0]) {
                let payload = self.bytes.split_off(HEADER_SIZE);
                self.request = Some((self.bytes[0], payload));
                self.bytes.clear();
                // Nothing for the owner, but more may follow at once.
                return Err(io::ErrorKind::Interrupted.into());
            }
            if !valid_relay_request(self.bytes[0], &self.bytes[HEADER_SIZE..], &self.client_id) {
                return Err(io::ErrorKind::PermissionDenied.into());
            }
            match self.stage {
                OwnerStage::Serving => {}
                OwnerStage::Finishing => return Err(io::ErrorKind::WouldBlock.into()),
                OwnerStage::Absent if opens_owner(self.bytes[0]) => {
                    self.stage = OwnerStage::Serving;
                }
                OwnerStage::Absent => {
                    // It was meant for the terminal that ended while the frame was on its way.
                    self.bytes.clear();
                    return Err(io::ErrorKind::Interrupted.into());
                }
            }
            self.asked = true;
            self.permitted = true;
        }
        let available = &self.bytes[self.read_offset..];
        let count = available.len().min(output.len());
        output[..count].copy_from_slice(&available[..count]);
        self.read_offset += count;
        if self.read_offset == self.bytes.len() {
            // The owner always closes after these, so whatever follows is for the next one.
            if matches!(self.bytes[0], DETACH | QUERY_CONTROL) && self.outlives_owner {
                self.stage = OwnerStage::Finishing;
            }
            self.bytes.clear();
            self.read_offset = 0;
            self.permitted = false;
        }
        Ok(count)
    }

    fn fill(&mut self, stream: &mut DirectStream, length: usize) -> io::Result<bool> {
        let mut buffer = [0; 16 * 1024];
        while self.bytes.len() < length {
            let needed = (length - self.bytes.len()).min(buffer.len());
            let count = stream.read(&mut buffer[..needed])?;
            if count == 0 {
                if self.bytes.is_empty() {
                    return Ok(false);
                }
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            self.bytes.extend_from_slice(&buffer[..count]);
        }
        Ok(true)
    }
}

/// Whether a session owner accepts this as the first thing a connection says.
fn opens_owner(kind: u8) -> bool {
    matches!(
        kind,
        VIEW_ATTACH
            | CHECKPOINT_ATTACH
            | QUERY_CONTROL
            | CAPABILITIES
            | REPLAY_ATTACH
            | RESUME
            | LIST_SESSIONS
            | RESTART_SERVER
    )
}

struct Forwarder {
    client: ClientStream,
    /// Absent only for a relay client whose terminal ended while it still has conversations.
    owner: Option<UnixStream>,
    to_client: VecDeque<u8>,
    to_owner: VecDeque<u8>,
    client_read_finished: bool,
    client_write_finished: bool,
    client_hangup: bool,
    owner_hangup: bool,
    input_drain_until: Option<Instant>,
    response_drain_since: Option<Instant>,
    owner_read_finished: bool,
    owner_write_finished: bool,
    client_frame: FrameBoundary,
    client_quiet_since: Option<Instant>,
    /// Set for relay clients of a server that offers conversations.
    host: Option<HostRoute>,
    owner_frame: FrameBoundary,
    /// How much of `to_client` goes out before the last conversation frame in it has.
    host_queued: usize,
}

impl Forwarder {
    fn new(client: ClientStream, owner: UnixStream) -> Self {
        Self {
            client,
            owner: Some(owner),
            to_client: VecDeque::new(),
            to_owner: VecDeque::new(),
            client_read_finished: false,
            client_write_finished: false,
            client_hangup: false,
            owner_hangup: false,
            input_drain_until: None,
            response_drain_since: None,
            owner_read_finished: false,
            owner_write_finished: false,
            client_frame: FrameBoundary::default(),
            client_quiet_since: None,
            host: None,
            owner_frame: FrameBoundary::default(),
            host_queued: 0,
        }
    }

    fn route_conversations(&mut self, host: HostRoute) {
        if let Some(frames) = self.client.frames_mut() {
            frames.conversations = true;
            self.host = Some(host);
        }
    }

    fn host_poll_entry(&self) -> libc::pollfd {
        self.host
            .as_ref()
            .map_or(poll_entry(-1, 0), HostRoute::poll_entry)
    }

    fn advance_host(&mut self, events: i16, now: Instant) {
        if let Some(host) = &mut self.host {
            host.advance(events, now);
        }
    }

    fn has_conversations(&self) -> bool {
        self.host.as_ref().is_some_and(HostRoute::is_in_use)
    }

    fn submit_conversation_request(&mut self, now: Instant) {
        let request = self
            .client
            .frames_mut()
            .and_then(|frames| frames.request.take());
        if let (Some(host), Some((kind, payload))) = (&mut self.host, request) {
            host.submit(kind, &payload, now);
        }
    }

    /// Whether the client asked for a terminal and has no owner connection to ask.
    fn wants_owner(&self) -> bool {
        self.owner.is_none() && !self.owner_read_finished && !self.to_owner.is_empty()
    }

    fn attach_owner(&mut self, owner: UnixStream) {
        self.owner = Some(owner);
        self.owner_frame = FrameBoundary::default();
    }

    /// Whether the client stays when its owner connection has closed. It must have been told that
    /// its terminal ended, or have had none. A terminal that ends without a word is one the client
    /// recovers by connecting again, so there the connection closes. An attach the owner never
    /// answered gave the client no terminal: it met a connection that was already timing out.
    fn outlives_owner(&self, retiring: bool) -> bool {
        self.has_conversations()
            && !retiring
            && !self.client_read_finished
            && !self.client_write_finished
            && !self.client_hangup
            && self.owner_frame.is_at_boundary()
            && (self.owner_said_goodbye() || !self.owner_frame.ready)
    }

    fn owner_said_goodbye(&self) -> bool {
        matches!(self.owner_frame.last, Some(END | OUTPUT_BEHIND))
    }

    fn release_owner(&mut self) {
        if self.client.frames().is_some_and(|frames| frames.asked) && !self.owner_said_goodbye() {
            // The owner drops a connection that does not attach in time. What the client learned
            // or asked on it is gone, and only the end of the connection would have said so.
            let message = b"Local terminal request ended. Ask again to continue.";
            queue_frame(&mut self.to_client, END, message);
        }
        if let Some(frames) = self.client.frames_mut() {
            frames.release_owner();
        }
        self.owner = None;
        self.owner_hangup = false;
        self.owner_read_finished = false;
        self.owner_write_finished = false;
        self.response_drain_since = None;
        self.to_owner.clear();
        self.client_frame = FrameBoundary::default();
        self.client_quiet_since = None;
        self.owner_frame = FrameBoundary::default();
    }

    /// Reads the owner. While a conversation frame waits its turn, reads no further than the end
    /// of the terminal frame it has to follow.
    fn read_owner(&mut self) -> io::Result<()> {
        let Some(owner) = &self.owner else {
            return Ok(());
        };
        let turn = self.host_queued == 0 && self.host.as_ref().is_some_and(HostRoute::has_reply);
        let limit = match self.owner_frame.until_boundary() {
            0 if turn => return Ok(()),
            rest if turn => rest,
            _ => BUFFER,
        };
        let observed = self.host.is_some().then_some(&mut self.owner_frame);
        let progress = read_up_to(&mut &*owner, &mut self.to_client, limit, |bytes| {
            if let Some(frame) = observed {
                frame.observe(bytes);
            }
        })?;
        self.owner_read_finished = progress == ReadProgress::Closed;
        Ok(())
    }

    /// Nothing in poll stands for a reply that waits here, so the loop must not wait while this is
    /// true.
    fn can_queue_host_reply(&self) -> bool {
        self.host_queued == 0
            && !self.owner_read_finished
            && !self.client_write_finished
            && self.owner_frame.is_at_boundary()
            && self.host.as_ref().is_some_and(HostRoute::has_reply)
    }

    /// Queues the next conversation frame once the last one is out and no terminal frame is open,
    /// so neither side splits a frame of the other or holds it up for longer than one frame.
    fn queue_host_reply(&mut self) {
        if !self.can_queue_host_reply() {
            return;
        }
        if let Some(reply) = self.host.as_mut().and_then(HostRoute::next_reply) {
            self.to_client.extend(reply);
            self.host_queued = self.to_client.len();
        }
    }

    /// One non-blocking move of what the owner already wrote towards the client. True once there
    /// is nothing more to move, or the client cannot take it.
    fn drain_step(&mut self) -> bool {
        if !self.client.is_authorized() {
            return true;
        }
        if !self.owner_read_finished {
            let progress = match &self.owner {
                Some(owner) => read_into(&mut &*owner, &mut self.to_client, |_| {}),
                None => Ok(ReadProgress::Closed),
            };
            match progress {
                Ok(ReadProgress::Pending) => {}
                Ok(ReadProgress::Drained | ReadProgress::Closed) => self.owner_read_finished = true,
                Err(error) => {
                    eprintln!("Could not read the last replies of the owner: {error}");
                    return true;
                }
            }
        }
        match flush_to_peer(&mut self.to_client, &mut self.client) {
            Ok(true) => {}
            Ok(false) => return true,
            Err(error) => {
                eprintln!("Could not pass on the last replies of the owner: {error}");
                return true;
            }
        }
        // A TLS client can hold ciphertext it has not yet written, which is not delivered yet.
        self.owner_read_finished && self.to_client.is_empty() && !self.client.wants_write()
    }

    fn has_buffered_input(&mut self) -> bool {
        !self.client_read_finished
            && (self.owner_read_finished
                || (!self.owner_write_finished && self.to_owner.len() < BUFFER))
            && self.client.has_buffered_input()
    }

    fn poll_entries(&self) -> [libc::pollfd; 2] {
        let held = self
            .client
            .frames()
            .is_some_and(RelayOwnerFrames::waits_for_owner);
        let client_read = !self.client_read_finished
            && !(held && !self.owner_read_finished)
            && ((!self.owner_write_finished && self.to_owner.len() < BUFFER)
                || (self.owner_read_finished && self.client.is_tls()));
        let owner_read = !self.owner_read_finished && self.to_client.len() < BUFFER;
        [
            io_events(
                &self.client,
                client_read,
                !self.client_write_finished
                    && (!self.to_client.is_empty() || self.client.wants_write()),
            ),
            self.owner.as_ref().map_or(poll_entry(-1, 0), |owner| {
                io_events(owner, owner_read, !self.to_owner.is_empty())
            }),
        ]
    }

    fn step_at(
        &mut self,
        client_events: i16,
        owner_events: i16,
        now: Instant,
        retiring: bool,
    ) -> io::Result<bool> {
        if !self.client.is_authorized() {
            return Ok(false);
        }
        let direct = self.client.is_tls();
        let client_failure = if direct {
            libc::POLLNVAL
        } else {
            libc::POLLERR | libc::POLLNVAL
        };
        if client_events & client_failure != 0
            || owner_events & (libc::POLLERR | libc::POLLNVAL) != 0
        {
            return Ok(false);
        }
        self.client_hangup |= client_events & (libc::POLLHUP | libc::POLLERR) != 0;
        self.owner_hangup |= owner_events & libc::POLLHUP != 0;
        let queued_before_read = self.to_owner.len();
        if !self.client_read_finished
            && !self.owner_write_finished
            && (retiring
                || self.client_hangup
                || self.client.is_tls()
                || client_events & libc::POLLIN != 0)
        {
            // Once an existing client has no more bytes ready, half-close its
            // owner stream after flushing. Keep the lease while the owner reads
            // those requests, so it cannot fence them out during replacement.
            let outlives_owner = self.has_conversations();
            if let Some(frames) = self.client.frames_mut() {
                frames.outlives_owner = outlives_owner;
            }
            let progress = read_into(&mut self.client, &mut self.to_owner, |bytes| {
                self.client_frame.observe(bytes)
            })?;
            self.client_read_finished = match progress {
                ReadProgress::Closed => true,
                ReadProgress::Drained
                    if retiring
                        && self.client_frame.is_at_boundary()
                        && self.client.is_at_record_boundary()
                        && !self.has_buffered_input() =>
                {
                    now.duration_since(*self.client_quiet_since.get_or_insert(now)) >= RETIRE_QUIET
                }
                _ => {
                    self.client_quiet_since = None;
                    false
                }
            };
        }
        self.submit_conversation_request(now);
        let queued_before_write = self.to_owner.len();
        if !self.owner_read_finished && (self.owner_hangup || owner_events & libc::POLLIN != 0) {
            self.read_owner()?;
        }
        if self.has_conversations() && self.owner_said_goodbye() {
            if let Some(frames) = self.client.frames_mut() {
                frames.stage = OwnerStage::Finishing;
            }
        }
        if self.owner_read_finished && self.owner.is_some() && self.outlives_owner(retiring) {
            self.release_owner();
        }
        self.queue_host_reply();

        if self.owner_read_finished {
            self.owner_write_finished = true;
            self.to_owner.clear();
        }
        if let Some(stream) = self.client.tls_mut() {
            if self.owner_read_finished {
                if !self.client_read_finished {
                    self.client_read_finished = stream.drain_input()?;
                }
            } else {
                stream.schedule_health(now);
            }
        }
        if !self.client_write_finished {
            let queued = self.to_client.len();
            self.client_write_finished = !flush_to_peer(&mut self.to_client, &mut self.client)?;
            self.host_queued = self
                .host_queued
                .saturating_sub(queued - self.to_client.len());
            if self.owner_read_finished && self.to_client.is_empty() && !self.client_write_finished
            {
                if let Some(stream) = self.client.tls_mut() {
                    self.client_write_finished = stream.finish_output()?;
                }
            }
        }
        // The closed reader must not hold up earlier requests flowing the other way.
        if self.client_write_finished {
            self.to_client.clear();
        }
        if let Some(owner) = self.owner.as_ref().filter(|_| !self.owner_write_finished) {
            if !flush_to_peer(&mut self.to_owner, &mut &*owner)? {
                self.owner_write_finished = true;
            } else if self.client_read_finished && self.to_owner.is_empty() {
                // Signal EOF only after all residual client bytes reached the owner.
                // Leave the read side open while the owner dispatches those frames.
                owner.shutdown(Shutdown::Write)?;
                self.owner_write_finished = true;
            }
        } else if self.owner.is_none() && self.client_read_finished && self.to_owner.is_empty() {
            // With no owner left to end the connection, the client's last byte does.
            self.owner_read_finished = true;
        }
        let held = self
            .client
            .frames()
            .is_some_and(RelayOwnerFrames::waits_for_owner);
        let client_draining =
            self.client_hangup || self.client_read_finished || self.client_write_finished;
        let owner_draining = self.owner_write_finished || self.owner_hangup;
        // Once either end closes, its drain deadline owns the connection.
        if !retiring
            && !client_draining
            && !owner_draining
            && self
                .client
                .expired(self.to_owner.len() == BUFFER || held, now)
        {
            return Ok(false);
        }
        if !retiring && !owner_draining && client_draining {
            // A closing client may still have a complete request in the bridge or kernel buffers.
            if queued_before_read < queued_before_write || self.to_owner.len() < queued_before_write
            {
                self.input_drain_until = Some(now + CLOSE_DRAIN);
            }
            if now >= *self.input_drain_until.get_or_insert(now + CLOSE_DRAIN) {
                return Ok(false);
            }
        } else if !retiring && owner_draining {
            let since = *self.response_drain_since.get_or_insert(now);
            let expired = self
                .client
                .tls()
                .map_or(now >= since + CLOSE_DRAIN, |stream| {
                    now >= since + DIRECT_DRAIN_LIMIT
                        || now >= since.max(stream.last_output) + DIRECT_DRAIN_IDLE
                });
            if expired {
                return Ok(false);
            }
        }
        Ok(!self.owner_read_finished
            || !self.to_client.is_empty()
            || self
                .host
                .as_ref()
                .is_some_and(HostRoute::has_unsent_requests)
            || (direct && (!self.client_read_finished || !self.client_write_finished)))
    }
}

fn flush_to_peer(queue: &mut VecDeque<u8>, stream: &mut impl Write) -> io::Result<bool> {
    match flush(queue, stream).and_then(|_| stream.flush()) {
        Ok(()) => Ok(true),
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionReset
            ) =>
        {
            queue.clear();
            Ok(false)
        }
        Err(error) => Err(error),
    }
}

#[derive(PartialEq, Eq)]
enum ReadProgress {
    Pending,
    Drained,
    Closed,
}

#[derive(Default)]
struct FrameBoundary {
    header: [u8; HEADER_SIZE],
    header_len: usize,
    remaining: usize,
    /// The kind of the last whole frame.
    last: Option<u8>,
    /// Whether one of the frames gave the client a terminal.
    ready: bool,
}

impl FrameBoundary {
    fn observe(&mut self, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            if self.remaining != 0 {
                let consumed = bytes.len().min(self.remaining);
                self.remaining -= consumed;
                bytes = &bytes[consumed..];
                if self.remaining == 0 {
                    self.finish_frame();
                }
                continue;
            }
            let consumed = bytes.len().min(self.header.len() - self.header_len);
            self.header[self.header_len..self.header_len + consumed]
                .copy_from_slice(&bytes[..consumed]);
            self.header_len += consumed;
            bytes = &bytes[consumed..];
            if self.header_len == self.header.len() {
                self.remaining = u32::from_be_bytes(self.header[1..].try_into().unwrap()) as usize;
                self.header_len = 0;
                if self.remaining == 0 {
                    self.finish_frame();
                }
            }
        }
    }

    fn finish_frame(&mut self) {
        self.last = Some(self.header[0]);
        self.ready |= self.header[0] == READY;
    }

    /// The bytes known to be missing from the frame that is open. A header has to arrive before
    /// its payload can be counted.
    fn until_boundary(&self) -> usize {
        match (self.remaining, self.header_len) {
            (0, 0) => 0,
            (0, received) => HEADER_SIZE - received,
            (remaining, _) => remaining,
        }
    }

    fn is_at_boundary(&self) -> bool {
        self.header_len == 0 && self.remaining == 0
    }
}

fn read_into(
    stream: &mut impl Read,
    queue: &mut VecDeque<u8>,
    observe: impl FnOnce(&[u8]),
) -> io::Result<ReadProgress> {
    read_up_to(stream, queue, BUFFER, observe)
}

fn read_up_to(
    stream: &mut impl Read,
    queue: &mut VecDeque<u8>,
    limit: usize,
    observe: impl FnOnce(&[u8]),
) -> io::Result<ReadProgress> {
    // A conversation frame can take the queue past its usual size.
    let limit = limit.min(BUFFER.saturating_sub(queue.len()));
    if limit == 0 {
        return Ok(ReadProgress::Pending);
    }
    let mut bytes = [0; BUFFER];
    match stream.read(&mut bytes[..limit]) {
        Ok(0) => Ok(ReadProgress::Closed),
        Ok(count) => {
            observe(&bytes[..count]);
            queue.extend(&bytes[..count]);
            Ok(ReadProgress::Pending)
        }
        Err(error) if error.kind() == io::ErrorKind::WouldBlock => Ok(ReadProgress::Drained),
        Err(error) if error.kind() == io::ErrorKind::Interrupted => Ok(ReadProgress::Pending),
        Err(error) => Err(error),
    }
}

fn io_events(stream: &impl AsRawFd, reading: bool, writing: bool) -> libc::pollfd {
    let events = if reading { libc::POLLIN } else { 0 } | if writing { libc::POLLOUT } else { 0 };
    poll_entry(if events == 0 { -1 } else { stream.as_raw_fd() }, events)
}

fn poll_entry(fd: RawFd, events: i16) -> libc::pollfd {
    libc::pollfd {
        fd,
        events,
        revents: 0,
    }
}

fn descriptor_exhausted(error: &io::Error) -> bool {
    matches!(error.raw_os_error(), Some(libc::EMFILE | libc::ENFILE))
}

fn retryable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

#[cfg(test)]
#[path = "conversation/relay_route_tests.rs"]
mod conversation_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// A connection of the frontend with both of its far ends: the client's and the owner's.
    fn proxy_with_ends() -> io::Result<(Forwarder, UnixStream, UnixStream)> {
        let (client, client_end) = UnixStream::pair()?;
        let (owner, owner_end) = UnixStream::pair()?;
        for stream in [&client, &client_end, &owner, &owner_end] {
            stream.set_nonblocking(true)?;
        }
        Ok((Forwarder::new(ClientStream::Local(client), owner), client_end, owner_end))
    }

    #[test]
    fn a_client_that_does_not_read_cannot_use_up_the_time_to_pass_on_the_last_replies() -> io::Result<()> {
        let (mut stalled, stalled_client, mut stalled_owner) = proxy_with_ends()?;
        let (healthy, mut healthy_client, mut healthy_owner) = proxy_with_ends()?;
        // Fill the stalled client's socket until it takes no more, so its replies have nowhere to go.
        let filler = [0u8; 4096];
        loop {
            match stalled.client.write(&filler) {
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                Err(error) => return Err(error),
            }
        }
        stalled_owner.write_all(b"stalled reply")?;
        healthy_owner.write_all(b"healthy reply")?;
        // The stalled connection comes first, so a drain that waits on it would starve the other.
        let mut connections = BTreeMap::new();
        connections.insert(1, stalled);
        connections.insert(2, healthy);
        let started = Instant::now();
        drain_owner_replies(&mut connections, started + Duration::from_millis(400));

        let mut received = [0u8; 13];
        healthy_client.set_nonblocking(false)?;
        healthy_client.set_read_timeout(Some(Duration::from_millis(100)))?;
        std::io::Read::read_exact(&mut healthy_client, &mut received)?;
        assert_eq!(&received, b"healthy reply");
        assert!(started.elapsed() < Duration::from_secs(2));
        // The stalled client's end stays open and unread to the end, as a client that hung would.
        drop(stalled_client);
        Ok(())
    }

    #[test]
    #[ignore = "requires the TLS certificate from script/test_rust_direct.sh"]
    fn direct_bridge_drains_accepted_input_when_tls_output_fails() -> io::Result<()> {
        use rustls::pki_types::{pem::PemObject, CertificateDer, ServerName};
        use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
        use std::net::TcpStream;
        use std::path::PathBuf;
        use std::sync::{mpsc, Arc};
        use std::thread;

        let directory = PathBuf::from(std::env::var_os("MYTERM_DIRECT_FIXTURE_DIR").unwrap());
        let certificate = directory.join("server.pem");
        let credential = directory.join("credential");
        let listener = DirectListener::bind(
            "127.0.0.1:0".parse().unwrap(),
            &certificate,
            &directory.join("key.pem"),
            &credential,
        )?;
        let address = listener.listener.local_addr()?;
        let mut roots = RootCertStore::empty();
        roots
            .add(CertificateDer::from_pem_file(certificate).map_err(io::Error::other)?)
            .map_err(io::Error::other)?;
        let mut tls = ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth();
        tls.alpn_protocols = vec![b"myterm-direct-terminal/1".to_vec()];
        let session_input = vec![b'Q'; 48_000];
        let mut request = vec![3];
        request.extend_from_slice(&(session_input.len() as u32).to_be_bytes());
        request.extend_from_slice(&session_input);
        let sent_request = request.clone();
        let credential = std::fs::read(credential)?;

        let (sent, receipt) = mpsc::channel();
        let (complete_fragment, wait_for_retirement) = mpsc::channel();
        let (drained, keep_connection) = mpsc::channel();
        let client = thread::spawn(move || -> io::Result<()> {
            let socket = TcpStream::connect(address)?;
            socket.set_read_timeout(Some(Duration::from_secs(5)))?;
            socket.set_write_timeout(Some(Duration::from_secs(5)))?;
            let tls = ClientConnection::new(
                Arc::new(tls),
                ServerName::try_from("myterm-direct-fixture").unwrap(),
            )
            .map_err(io::Error::other)?;
            let mut stream = StreamOwned::new(tls, socket);
            stream.write_all(&credential)?;
            stream.flush()?;
            let mut admitted = [0];
            stream.read_exact(&mut admitted)?;
            assert_eq!(admitted, [1]);
            let mut records = sent_request.chunks(16 * 1024);
            let first = records.next().unwrap();
            let header = (first.len() as u16).to_be_bytes();
            stream.write_all(&header[..1])?;
            stream.flush()?;
            wait_for_retirement
                .recv_timeout(Duration::from_secs(5))
                .map_err(io::Error::other)?;
            stream.write_all(&header[1..])?;
            stream.write_all(first)?;
            for record in records {
                stream.write_all(&(record.len() as u16).to_be_bytes())?;
                stream.write_all(record)?;
            }
            stream.flush()?;
            // The TCP FIN follows all enqueued bytes. Omit TLS close_notify
            // to exercise the unclean EOF path, without discarding unsent data.
            stream.sock.shutdown(Shutdown::Write)?;
            sent.send(()).map_err(io::Error::other)?;
            let _ = keep_connection.recv_timeout(Duration::from_secs(5));
            Ok(())
        });

        let deadline = Instant::now() + Duration::from_secs(5);
        let mut pending = loop {
            assert!(Instant::now() < deadline, "the TLS client did not connect");
            match listener.accept() {
                Ok(Some(candidate)) => break candidate,
                Ok(None) => {}
                Err(error) if retryable(&error) => {}
                Err(error) => return Err(error),
            }
            thread::sleep(Duration::from_millis(1));
        };
        while !listener.authenticate(&mut pending)? {
            assert!(
                Instant::now() < deadline,
                "the TLS client did not authenticate"
            );
            thread::sleep(Duration::from_millis(1));
        }

        let (owner, mut receiving_owner) = UnixStream::pair()?;
        owner.set_nonblocking(true)?;
        receiving_owner.set_nonblocking(true)?;
        let send_buffer: libc::c_int = 4_096;
        check(unsafe {
            libc::setsockopt(
                owner.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_SNDBUF,
                (&raw const send_buffer).cast(),
                size_of_val(&send_buffer) as libc::socklen_t,
            )
        })?;
        let mut proxy =
            Forwarder::new(ClientStream::Direct(Box::new(pending.into_stream())), owner);
        let deadline = Instant::now() + Duration::from_secs(5);
        while proxy.client.is_at_record_boundary() {
            assert!(
                Instant::now() < deadline,
                "the Direct header did not arrive"
            );
            let mut ready = proxy.poll_entries();
            check(unsafe { libc::poll(ready.as_mut_ptr(), 2, 1) })?;
            assert!(proxy.step_at(ready[0].revents, ready[1].revents, Instant::now(), false)?);
        }
        let quiet = Instant::now();
        assert!(proxy.step_at(0, 0, quiet, true)?);
        assert!(proxy.step_at(0, 0, quiet + RETIRE_QUIET * 2, true)?);
        assert!(
            !proxy.owner_write_finished,
            "the Direct header is incomplete"
        );
        complete_fragment.send(()).map_err(io::Error::other)?;

        let mut sent = false;
        let mut outbound_closed = false;
        let mut recovered = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            assert!(
                Instant::now() < deadline,
                "the bridge did not drain the accepted request"
            );
            sent |= receipt.try_recv().is_ok();
            if !outbound_closed && sent && proxy.to_owner.len() == BUFFER {
                // The owner has stopped accepting input. Force a pending
                // response to fail while valid input is still in the socket.
                check(unsafe { libc::shutdown(proxy.client.as_raw_fd(), libc::SHUT_WR) })?;
                receiving_owner.write_all(b"pending response")?;
                outbound_closed = true;
            }
            if outbound_closed && proxy.client_write_finished {
                let mut bytes = [0; 4_096];
                match receiving_owner.read(&mut bytes) {
                    Ok(0) => break,
                    Ok(count) => recovered.extend_from_slice(&bytes[..count]),
                    Err(error) if retryable(&error) => {}
                    Err(error) => return Err(error),
                }
            }
            let mut ready = proxy.poll_entries();
            check(unsafe { libc::poll(ready.as_mut_ptr(), 2, 1) })?;
            assert!(proxy.step_at(ready[0].revents, ready[1].revents, Instant::now(), false)?);
        }
        let _ = drained.send(());
        client.join().expect("TLS test client panicked")?;
        assert_eq!(recovered, request);
        Ok(())
    }

    #[test]
    fn closing_input_keeps_draining_while_forwarding_progresses() -> io::Result<()> {
        let (client, mut client_peer) = UnixStream::pair()?;
        let (owner, mut owner_peer) = UnixStream::pair()?;
        client.set_nonblocking(true)?;
        owner.set_nonblocking(true)?;
        owner_peer.set_read_timeout(Some(CLOSE_DRAIN))?;
        let mut proxy = Forwarder::new(ClientStream::Local(client), owner);
        let start = Instant::now();

        // Darwin can report a hangup ahead of the last bytes in the client's receive buffer.
        for (index, part) in [b"one", b"two", b"end"].into_iter().enumerate() {
            client_peer.write_all(part)?;
            let now = start + Duration::from_millis(index as u64 * 750);
            assert!(proxy.step_at(libc::POLLHUP, libc::POLLOUT, now, false)?);
            let mut received = [0; 3];
            owner_peer.read_exact(&mut received)?;
            assert_eq!(&received, part);
        }
        client_peer.shutdown(Shutdown::Write)?;
        assert!(proxy.step_at(
            libc::POLLHUP,
            libc::POLLOUT,
            start + Duration::from_secs(2),
            false,
        )?);
        assert_eq!(owner_peer.read(&mut [0])?, 0);
        Ok(())
    }

    #[test]
    fn retiring_frontend_flushes_existing_input_and_waits_for_the_owner() -> io::Result<()> {
        let (client, mut client_peer) = UnixStream::pair()?;
        let (owner, mut owner_peer) = UnixStream::pair()?;
        client.set_nonblocking(true)?;
        owner.set_nonblocking(true)?;
        client_peer.set_read_timeout(Some(CLOSE_DRAIN))?;
        owner_peer.set_read_timeout(Some(CLOSE_DRAIN))?;
        let mut proxy = Forwarder::new(ClientStream::Local(client), owner);
        let now = Instant::now();
        let frame = [b"\x03\x00\x00\x00\x06".as_slice(), b"queued"].concat();
        client_peer.write_all(&frame[..7])?;
        assert!(proxy.step_at(0, libc::POLLOUT, now, true)?);
        let later = now + RETIRE_QUIET * 2;
        assert!(proxy.step_at(0, libc::POLLOUT, later, true)?);
        assert!(!proxy.owner_write_finished, "the first frame is incomplete");
        client_peer.write_all(&frame[7..])?;
        assert!(proxy.step_at(0, libc::POLLOUT, later, true)?);
        assert!(proxy.step_at(0, libc::POLLOUT, later, true)?);
        assert!(proxy.step_at(0, libc::POLLOUT, later + RETIRE_QUIET, true)?);
        let mut input = Vec::new();
        owner_peer.read_to_end(&mut input)?;
        assert_eq!(input, frame);

        // The overall retirement deadline, rather than the normal response
        // timeout, owns a slow client's drain.
        let delayed = later + RETIRE_QUIET + CLOSE_DRAIN * 2;
        assert!(proxy.step_at(0, 0, delayed, true)?);

        owner_peer.write_all(b"saved")?;
        owner_peer.shutdown(Shutdown::Write)?;
        assert!(proxy.step_at(0, libc::POLLIN, delayed, true)?);
        assert!(!proxy.step_at(0, libc::POLLIN, delayed, true)?);
        let mut reply = [0; 5];
        client_peer.read_exact(&mut reply)?;
        assert_eq!(&reply, b"saved");
        Ok(())
    }

    #[test]
    fn retiring_frontend_keeps_the_lease_while_input_is_backpressured() -> io::Result<()> {
        let (client, client_peer) = UnixStream::pair()?;
        let (mut owner, _owner_peer) = UnixStream::pair()?;
        client.set_nonblocking(true)?;
        owner.set_nonblocking(true)?;
        loop {
            match owner.write(&[0; BUFFER]) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                Err(error) => return Err(error),
            }
        }
        let mut proxy = Forwarder::new(ClientStream::Local(client), owner);
        proxy.to_owner.extend(b"queued");
        client_peer.shutdown(Shutdown::Write)?;
        let now = Instant::now();
        assert!(proxy.step_at(libc::POLLIN, 0, now, true)?);
        assert!(proxy.step_at(libc::POLLIN, 0, now + CLOSE_DRAIN * 2, true)?);
        assert_eq!(proxy.to_owner.len(), 6);
        assert!(!proxy.owner_write_finished);
        Ok(())
    }
}
