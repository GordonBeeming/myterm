use crate::frontend;
use crate::server::Server;
use crate::session::Shell;
use crate::socket::{peer_audit_token, PeerAuditToken, PeerEvents, Socket};
use sha2::{Digest, Sha256};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

pub(crate) const OWNER_PROTOCOL: u8 = 1;
const WRONG_INSTANCE: u8 = 0;
const LEASE_HELLO_SIZE: usize = 33;
const OWNER_TIMEOUT: Duration = Duration::from_secs(3);
const POLL_TIMEOUT: i32 = 100;
const POLL_FAILURE: i16 = libc::POLLERR | libc::POLLHUP | libc::POLLNVAL;

pub fn run_owner(
    path: &Path,
    shell: Shell,
    idle_grace: Option<Duration>,
    authenticate_frontend: impl Fn(&UnixStream) -> io::Result<u32>,
    stopping: impl Fn() -> bool,
) -> io::Result<()> {
    let (owner_path, hello) = endpoint(path)?;
    let listener = Socket::bind(&owner_path)?;
    let mut server = Server::new(shell)?;
    let mut lease: Option<Lease> = None;
    let mut accept_retry_at = None;
    let mut idle_since = None;
    let mut listener_available = true;
    while !stopping() {
        if let Some(grace) = idle_grace {
            if lease.is_none() && server.is_idle() {
                let since = idle_since.get_or_insert_with(Instant::now);
                if since.elapsed() >= grace {
                    return Ok(());
                }
            } else {
                idle_since = None;
            }
        }
        let listener_fd = (listener_available
            && accept_retry_at.is_none_or(|retry| Instant::now() >= retry))
        .then(|| listener.listener.as_raw_fd());
        let lease_fd = lease.as_ref().map(|current| current.stream.as_raw_fd());
        let [lease_ready, listener_ready] =
            server.step_with_control(POLL_TIMEOUT, [lease_fd, listener_fd])?;
        if let Some(active) = &mut lease {
            match active.advance(lease_ready, &hello) {
                Ok(LeaseEvent::Waiting) => {}
                Ok(LeaseEvent::Closed) => {
                    server.disconnect_clients();
                    lease = None;
                }
                Err(error) => {
                    eprintln!("Discarding local terminal frontend lease: {error}");
                    server.disconnect_clients();
                    lease = None;
                }
            }
        }
        if listener_ready & POLL_FAILURE != 0 {
            // Keep the ownership lock and PTYs even if the listener cannot
            // accept a new frontend. Polling the failed descriptor would spin.
            eprintln!("Local terminal owner listener failed. Existing terminal sessions are still running.");
            listener_available = false;
        } else if listener_ready & libc::POLLIN != 0 {
            match listener.listener.accept() {
                Ok((stream, _)) if lease.is_none() => {
                    match Lease::new(stream, &authenticate_frontend) {
                        Ok(next) => lease = Some(next),
                        Err(error) => eprintln!("Rejected local terminal frontend: {error}"),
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
                    eprintln!("Could not accept local terminal frontend: {error}");
                    accept_retry_at = Some(Instant::now() + Duration::from_millis(250));
                }
            }
        }
        // A stream of new connections must leave room to advance each PTY.
        if lease_ready != 0 || listener_ready != 0 {
            server.step_with_control(0, [None, None])?;
        }
    }
    Ok(())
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

pub fn run_frontend(
    path: &Path,
    start_owner: Option<impl FnOnce() -> io::Result<()>>,
    authenticate_owner: impl FnOnce(&UnixStream) -> io::Result<()>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    stopping: impl Fn() -> bool,
) -> io::Result<()> {
    // Retaining the public socket lock prevents simultaneous frontends for one
    // instance. The owner also fences the previous lease before granting a new one.
    let public = Socket::bind(path)?;
    let (owner_path, hello) = endpoint(path)?;
    let lease = connect_owner(&owner_path, &hello, start_owner, authenticate_owner)?;
    let owner = peer_audit_token(&lease)?;
    let connect = || {
        let stream = UnixStream::connect(&owner_path)?;
        if peer_audit_token(&stream)? != owner {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Local terminal session owner identity changed",
            ));
        }
        Ok(stream)
    };
    frontend::run(public, lease, connect, authenticate_client, stopping)
}

fn connect_owner(
    path: &Path,
    hello: &[u8; LEASE_HELLO_SIZE],
    start_owner: Option<impl FnOnce() -> io::Result<()>>,
    authenticate: impl FnOnce(&UnixStream) -> io::Result<()>,
) -> io::Result<UnixStream> {
    let mut stream = match UnixStream::connect(path) {
        Ok(stream) => stream,
        Err(error) if owner_not_listening(&error) => {
            let owner_is_managed = start_owner.is_none();
            if let Some(start_owner) = start_owner {
                start_owner()?;
            }
            let deadline = Instant::now() + OWNER_TIMEOUT;
            loop {
                match UnixStream::connect(path) {
                    Ok(stream) => break stream,
                    Err(error) if owner_not_listening(&error) && Instant::now() < deadline => {
                        std::thread::sleep(Duration::from_millis(20));
                    }
                    Err(error) => {
                        return Err(io::Error::new(
                            error.kind(),
                            if owner_is_managed {
                                "The managed local terminal session owner is unavailable"
                            } else {
                                "Local terminal session owner did not start"
                            },
                        ));
                    }
                }
            }
        }
        Err(error) => return Err(error),
    };
    authenticate(&stream)?;
    stream.set_write_timeout(Some(OWNER_TIMEOUT))?;
    stream.write_all(hello)?;
    stream.set_read_timeout(Some(OWNER_TIMEOUT))?;
    let mut version = [0];
    stream.read_exact(&mut version).map_err(|error| {
        io::Error::new(
            error.kind(),
            "Local terminal session owner did not grant a replacement lease",
        )
    })?;
    if version[0] == WRONG_INSTANCE {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Local terminal session owner belongs to a different server instance",
        ));
    }
    if version[0] != OWNER_PROTOCOL {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "Incompatible local terminal session owner protocol. Keep the owner running and use a compatible server.",
        ));
    }
    stream.set_read_timeout(None)?;
    stream.set_write_timeout(None)?;
    stream.set_nonblocking(true)?;
    Ok(stream)
}

fn owner_not_listening(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
    )
}

fn endpoint(path: &Path) -> io::Result<(PathBuf, [u8; LEASE_HELLO_SIZE])> {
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

fn retryable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}
