use crate::server::{descriptor_budget, flush, send_rejection, HEADER_SIZE, MAX_CONNECTIONS};
use crate::session::check;
use crate::socket::{PeerEvents, Socket};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::io::{self, Read};
use std::net::Shutdown;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

const BUFFER: usize = 16 * 1024;
const POLL_TIMEOUT: i32 = 100;
const ACCEPT_BACKOFF: Duration = Duration::from_millis(250);
const CLOSE_DRAIN: Duration = Duration::from_secs(1);
// The updater waits five seconds for the previous frontend to leave.
const RETIRE_DRAIN: Duration = Duration::from_secs(3);
const RETIRE_QUIET: Duration = Duration::from_millis(200);
const FAILURE: i16 = libc::POLLERR | libc::POLLHUP | libc::POLLNVAL;

pub fn preflight() -> io::Result<()> {
    PeerEvents::queue()?;
    if descriptor_budget()? < 2 {
        return Err(io::Error::other(
            "No descriptors are available for terminal connections",
        ));
    }
    Ok(())
}

pub fn run(
    public: Socket,
    lease: UnixStream,
    connect_owner: impl Fn() -> io::Result<UnixStream>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    stopping: impl Fn() -> bool,
) -> io::Result<()> {
    let peers = PeerEvents::queue()?;
    let limit = MAX_CONNECTIONS.min(descriptor_budget()? / 2);
    let mut connections = BTreeMap::<RawFd, Forwarder>::new();
    let mut accept_retry: Option<Instant> = None;
    let mut retire_at = None;
    loop {
        let now = Instant::now();
        if stopping() {
            retire_at.get_or_insert(now + RETIRE_DRAIN);
        }
        if retire_at.is_some_and(|deadline| connections.is_empty() || now >= deadline) {
            return Ok(());
        }
        let retiring = retire_at.is_some();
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
        ];
        let keys: Vec<_> = connections.keys().copied().collect();
        readiness.extend(connections.values().flat_map(Forwarder::poll_entries));
        if let Err(error) = check(unsafe {
            libc::poll(
                readiness.as_mut_ptr(),
                readiness.len() as libc::nfds_t,
                POLL_TIMEOUT,
            )
        }) {
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        if readiness[0].revents & (FAILURE | libc::POLLIN) != 0 {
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
        for (key, events) in keys.into_iter().zip(readiness[2..].chunks_exact(2)) {
            if let Some(proxy) = connections.get_mut(&key) {
                let mut client = events[0].revents;
                let mut owner = events[1].revents;
                if hangups.contains(&key) {
                    client |= libc::POLLHUP;
                }
                if hangups.contains(&proxy.owner.as_raw_fd()) {
                    owner |= libc::POLLHUP;
                }
                match proxy.step_at(client, owner, now, retiring) {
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
                        match connect_owner().and_then(|owner| {
                            owner.set_nonblocking(true)?;
                            peers.watch(&client)?;
                            peers.watch(&owner)?;
                            Ok(Forwarder::new(client, owner))
                        }) {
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
    }
}

struct Forwarder {
    client: UnixStream,
    owner: UnixStream,
    to_client: VecDeque<u8>,
    to_owner: VecDeque<u8>,
    client_read_finished: bool,
    client_write_finished: bool,
    client_hangup: bool,
    owner_hangup: bool,
    input_drain_until: Option<Instant>,
    response_drain_until: Option<Instant>,
    owner_read_finished: bool,
    owner_write_finished: bool,
    client_frame: FrameBoundary,
    client_quiet_since: Option<Instant>,
}

impl Forwarder {
    fn new(client: UnixStream, owner: UnixStream) -> Self {
        Self {
            client,
            owner,
            to_client: VecDeque::new(),
            to_owner: VecDeque::new(),
            client_read_finished: false,
            client_write_finished: false,
            client_hangup: false,
            owner_hangup: false,
            input_drain_until: None,
            response_drain_until: None,
            owner_read_finished: false,
            owner_write_finished: false,
            client_frame: FrameBoundary::default(),
            client_quiet_since: None,
        }
    }

    fn poll_entries(&self) -> [libc::pollfd; 2] {
        let client_read = !self.client_read_finished
            && !self.owner_write_finished
            && self.to_owner.len() < BUFFER;
        let owner_read = !self.owner_read_finished && self.to_client.len() < BUFFER;
        [
            io_events(&self.client, client_read, !self.to_client.is_empty()),
            io_events(&self.owner, owner_read, !self.to_owner.is_empty()),
        ]
    }

    fn step_at(
        &mut self,
        client_events: i16,
        owner_events: i16,
        now: Instant,
        retiring: bool,
    ) -> io::Result<bool> {
        if (client_events | owner_events) & (libc::POLLERR | libc::POLLNVAL) != 0 {
            return Ok(false);
        }
        self.client_hangup |= client_events & libc::POLLHUP != 0;
        self.owner_hangup |= owner_events & libc::POLLHUP != 0;
        let queued_before_read = self.to_owner.len();
        if !self.client_read_finished
            && !self.owner_write_finished
            && (retiring || self.client_hangup || client_events & libc::POLLIN != 0)
        {
            // Once an existing client has no more bytes ready, half-close its
            // owner stream after flushing. Keep the lease while the owner reads
            // those requests, so it cannot fence them out during replacement.
            let progress = read_into(&self.client, &mut self.to_owner, |bytes| {
                self.client_frame.observe(bytes)
            })?;
            self.client_read_finished = match progress {
                ReadProgress::Closed => true,
                ReadProgress::Drained if retiring && self.client_frame.is_at_boundary() => {
                    now.duration_since(*self.client_quiet_since.get_or_insert(now)) >= RETIRE_QUIET
                }
                _ => {
                    self.client_quiet_since = None;
                    false
                }
            };
        }
        let queued_before_write = self.to_owner.len();
        if !self.owner_read_finished && (self.owner_hangup || owner_events & libc::POLLIN != 0) {
            self.owner_read_finished =
                read_into(&self.owner, &mut self.to_client, |_| {})? == ReadProgress::Closed;
        }

        if self.owner_read_finished {
            self.owner_write_finished = true;
            self.to_owner.clear();
        }
        if !self.client_write_finished && !flush_to_peer(&mut self.to_client, &self.client)? {
            self.client_write_finished = true;
        }
        // The closed reader must not hold up earlier requests flowing the other way.
        if self.client_write_finished {
            self.to_client.clear();
        }
        if !self.owner_write_finished {
            if !flush_to_peer(&mut self.to_owner, &self.owner)? {
                self.owner_write_finished = true;
            } else if self.client_read_finished && self.to_owner.is_empty() {
                // Signal EOF only after all residual client bytes reached the owner.
                // Leave the read side open while the owner dispatches those frames.
                self.owner.shutdown(Shutdown::Write)?;
                self.owner_write_finished = true;
            }
        }
        if !retiring
            && !self.owner_write_finished
            && !self.owner_hangup
            && (self.client_hangup || self.client_read_finished || self.client_write_finished)
        {
            // A closing client may still have a complete request in the bridge or kernel buffers.
            if queued_before_read < queued_before_write || self.to_owner.len() < queued_before_write
            {
                self.input_drain_until = Some(now + CLOSE_DRAIN);
            }
            if now >= *self.input_drain_until.get_or_insert(now + CLOSE_DRAIN) {
                return Ok(false);
            }
        } else if !retiring
            && (self.owner_write_finished || self.owner_hangup)
            && now >= *self.response_drain_until.get_or_insert(now + CLOSE_DRAIN)
        {
            return Ok(false);
        }
        Ok(!self.owner_read_finished || !self.to_client.is_empty())
    }
}

fn flush_to_peer(queue: &mut VecDeque<u8>, mut stream: &UnixStream) -> io::Result<bool> {
    match flush(queue, &mut stream) {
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
}

impl FrameBoundary {
    fn observe(&mut self, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            if self.remaining != 0 {
                let consumed = bytes.len().min(self.remaining);
                self.remaining -= consumed;
                bytes = &bytes[consumed..];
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
            }
        }
    }

    fn is_at_boundary(&self) -> bool {
        self.header_len == 0 && self.remaining == 0
    }
}

fn read_into(
    mut stream: &UnixStream,
    queue: &mut VecDeque<u8>,
    observe: impl FnOnce(&[u8]),
) -> io::Result<ReadProgress> {
    let limit = BUFFER - queue.len();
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

fn io_events(stream: &UnixStream, reading: bool, writing: bool) -> libc::pollfd {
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
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn closing_input_keeps_draining_while_forwarding_progresses() -> io::Result<()> {
        let (client, mut client_peer) = UnixStream::pair()?;
        let (owner, mut owner_peer) = UnixStream::pair()?;
        client.set_nonblocking(true)?;
        owner.set_nonblocking(true)?;
        owner_peer.set_read_timeout(Some(CLOSE_DRAIN))?;
        let mut proxy = Forwarder::new(client, owner);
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
        let mut proxy = Forwarder::new(client, owner);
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
        let mut proxy = Forwarder::new(client, owner);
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
