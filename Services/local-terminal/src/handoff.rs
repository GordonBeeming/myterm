use crate::direct::DirectListener;
use crate::frontend;
use crate::relay_ingress::RelayIngress;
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
    let probe_socket = Socket::bind(&probe_endpoint(&owner_path))?;
    let mut probes = Vec::<PreflightProbe>::new();
    let (restore_file, legacy_file) = restore_endpoint(&owner_path);
    let mut server = Server::new(shell)?
        .with_restore_store(restore_file)
        .with_run_directory(crate::restore::launcher_directory(&owner_path));
    if let Some(legacy) = legacy_file {
        server = server.with_legacy_restore_file(legacy);
    }
    // Shells lost with the previous owner come back before any frontend can ask for them.
    server.restore_saved_sessions();
    server.persist_restore_state(true);
    let mut lease: Option<Lease> = None;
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
        let listener_fd = (listener_available && server.accepts_connections())
            .then(|| listener.listener.as_raw_fd());
        let lease_fd = lease.as_ref().map(|current| current.stream.as_raw_fd());
        let [lease_ready, listener_ready] =
            server.step_with_control(POLL_TIMEOUT, [lease_fd, listener_fd])?;
        server.persist_restore_state(!stopping());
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
                    server.defer_accept();
                }
            }
        }
        probes.retain_mut(|probe| probe.advance(&hello));
        if probes.len() < 8 {
            if let Ok((stream, _)) = probe_socket.listener.accept() {
                if let Ok(probe) = PreflightProbe::new(stream, &authenticate_frontend) {
                    probes.push(probe);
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
    authenticate_owner: impl FnOnce(&UnixStream) -> io::Result<()>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    direct: Option<DirectListener>,
    stopping: impl Fn() -> bool,
) -> io::Result<()> {
    run_frontend_with_relay(
        path,
        start_owner,
        authenticate_owner,
        authenticate_client,
        direct,
        None,
        stopping,
    )
}

pub fn run_frontend_with_relay(
    path: &Path,
    start_owner: Option<impl FnOnce() -> io::Result<()>>,
    authenticate_owner: impl FnOnce(&UnixStream) -> io::Result<()>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    direct: Option<DirectListener>,
    relay: Option<RelayIngress>,
    stopping: impl Fn() -> bool,
) -> io::Result<()> {
    // Retaining the public socket lock prevents simultaneous frontends for one
    // instance. The owner also fences the previous lease before granting a new one.
    let reservation = Socket::reserve(path)?;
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
    // A public listener means the owner granted the lease to this frontend.
    frontend::run(
        reservation.publish()?,
        lease,
        connect,
        authenticate_client,
        direct,
        relay,
        stopping,
    )
}

/// Authenticate the incumbent owner while its current frontend keeps the lease.
pub(crate) fn probe_owner(
    path: &Path,
    authenticate: impl FnOnce(&UnixStream) -> io::Result<()>,
) -> io::Result<u32> {
    frontend::preflight()?;
    let (owner, hello) = endpoint(path)?;
    let mut peer = UnixStream::connect(probe_endpoint(&owner))?;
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
