use crate::direct::DirectListener;
use crate::frontend::{self, Conversations};
use crate::relay_ingress::RelayIngress;
use crate::restart::{self, Exit, FrontendRestart, PreviousOwner, ServiceRestarter};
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
    // Set for an owner that is a service job itself, so that a restart reloads its definition.
    service: Option<&dyn ServiceRestarter>,
    authenticate_frontend: impl Fn(&UnixStream) -> io::Result<u32>,
    stopping: impl Fn() -> bool,
) -> io::Result<Exit> {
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
                    return Ok(Exit::Finished);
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
        if server.restart_due() {
            // An owner that retires when idle was started by a frontend, which nothing else
            // restarts, so it leaves a marker for that frontend to find.
            let sockets = [&listener, &probe_socket];
            if let Some(exit) =
                restart_owner(&mut server, &owner_path, sockets, idle_grace.is_some(), service)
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
        if listener_ready & POLL_FAILURE != 0 {
            // Keep the ownership lock and PTYs even if the listener cannot
            // accept a new frontend. Polling the failed descriptor would spin.
            log_error!("Local terminal owner listener failed. Existing terminal sessions are still running.");
            listener_available = false;
        } else if listener_ready & libc::POLLIN != 0 {
            match listener.listener.accept() {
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
    Ok(Exit::Finished)
}

/// Stop every shell and say how the owner should exit. None when the restart could not be
/// prepared, in which case the shells are still running and the owner carries on.
fn restart_owner(
    server: &mut Server,
    owner: &Path,
    sockets: [&Socket; 2],
    leave_marker: bool,
    service: Option<&dyn ServiceRestarter>,
) -> Option<Exit> {
    // The saved panes go to disk first: they are what the next owner brings back.
    if let Err(error) = server.prepare_restart() {
        log_error!("Not restarting: could not save terminal restore state: {error}");
        return None;
    }
    if leave_marker {
        if let Err(error) = restart::write_marker(owner) {
            log_error!("Not restarting: could not leave the restart marker: {error}");
            server.abandon_restart("The restart was cancelled because it could not be recorded.");
            return None;
        }
    }
    // A frontend that reconnects while the shells are leaving would find a server that no longer
    // answers. Its names go first, and the locks stay until the process is gone.
    for socket in sockets {
        socket.withdraw();
    }
    let report = server.stop_for_restart();
    log_error!(
        "Restarting the session owner: {} busy agents, {} shells stopped, {} killed, {} left running",
        report.busy_agents, report.stopped, report.forced, report.abandoned
    );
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
        start_owner,
        authenticate_owner,
        authenticate_client,
        direct,
        relay,
        None,
        restart,
        stopping,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn run_frontend_with_conversations(
    path: &Path,
    start_owner: Option<impl FnOnce() -> io::Result<()>>,
    authenticate_owner: impl FnMut(&UnixStream) -> io::Result<()>,
    authenticate_client: impl Fn(&UnixStream) -> io::Result<()>,
    direct: Option<DirectListener>,
    relay: Option<RelayIngress>,
    conversations: Option<Conversations>,
    restart: FrontendRestart,
    stopping: impl Fn() -> bool,
) -> io::Result<Exit> {
    // Retaining the public socket lock prevents simultaneous frontends for one
    // instance. The owner also fences the previous lease before granting a new one.
    let reservation = Socket::reserve(path)?;
    let (owner_path, hello) = endpoint(path)?;
    let lease = connect_owner(
        &owner_path,
        &hello,
        start_owner,
        restart.external_owner,
        authenticate_owner,
    )?;
    let owner = peer_audit_token(&lease)?;
    let owner_pid = crate::socket::peer_pid(&lease)?;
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
        conversations,
        || restart.owner_restarted(&owner_path, owner_pid),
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
    // Where the owner is supervised elsewhere, only a requested restart lets this frontend
    // start one: the old owner is gone on purpose and its supervisor may not bring it back.
    let start_owner = start_owner.filter(|_| !external_owner || restarting);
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

/// The owner's own endpoint for the public socket `path`, which names its lock and marker.
pub(crate) fn owner_endpoint(path: &Path) -> io::Result<PathBuf> {
    endpoint(path).map(|(owner, _)| owner)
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
        Ok(())
    }

    #[test]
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
        Ok(())
    }

    fn hello_for(path: &Path) -> io::Result<(PathBuf, [u8; LEASE_HELLO_SIZE])> {
        endpoint(path)
    }

    #[test]
    fn an_externally_supervised_frontend_starts_an_owner_only_for_a_requested_restart() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let (owner_path, hello) = hello_for(&path)?;

        // No marker: the supervisor owns the owner, so nothing is started.
        let started = AtomicBool::new(false);
        let error = connect_owner(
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
        Ok(())
    }

    #[test]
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
    fn a_frontend_that_may_start_owners_does_not_need_a_marker() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let (owner_path, hello) = hello_for(&path)?;
        let started = AtomicBool::new(false);
        let error = connect_owner(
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
        assert!(started.load(Ordering::SeqCst));
        assert_eq!(error.to_string(), "Local terminal session owner did not start");
        Ok(())
    }
}
