//! Keeps the conversation host running for as long as conversations are turned on.
//!
//! The frontend drives this from its poll loop. The host runs in its own session, so it outlives
//! the frontend that started it, and the next frontend finds it by its socket.

use std::fs;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

const PUBLIC_SOCKET: &str = "terminal.sock";
const CHECK_INTERVAL: Duration = Duration::from_secs(1);
const FIRST_DELAY: Duration = Duration::from_secs(1);
const LONGEST_DELAY: Duration = Duration::from_secs(30);
/// A host that ran this long was healthy, so its end is not part of a run of failures.
const STEADY_UPTIME: Duration = Duration::from_secs(60);

/// Where the conversation host of one server keeps its things.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Paths {
    pub socket: PathBuf,
    pub state: PathBuf,
    /// Conversations are turned on while this file exists.
    pub marker: PathBuf,
    /// Names the program that hosts are to run, as [`build_line`] does. A host that runs another
    /// one leaves when it has no turn running, and the supervisor starts its successor.
    pub build: PathBuf,
}

impl Paths {
    /// The socket and marker go beside the server's public socket. That directory is under the
    /// system's temporary files, which a restart can clear, so the conversations themselves go in
    /// `durable`, where the installer keeps saved panes. A relative one is ignored, as it is for
    /// the panes, and without one they too sit beside the socket.
    ///
    /// These names are the same for every server, so only the one with the usual socket name in a
    /// directory has conversations. Another there would share its host and transcripts.
    pub fn new(public_socket: &Path, durable: Option<&Path>) -> Option<Self> {
        if public_socket.file_name()? != PUBLIC_SOCKET {
            return None;
        }
        Some(Self {
            socket: public_socket.with_file_name("conversation-host.sock"),
            state: durable
                .filter(|directory| directory.is_absolute())
                .map_or_else(
                    || public_socket.with_file_name("conversations"),
                    |directory| directory.join("conversations"),
                ),
            marker: public_socket.with_file_name("conversations.enabled"),
            build: public_socket.with_file_name("conversations.build"),
        })
    }
}

/// Tells one build of the server from another: the program's canonical path, size and modification
/// time in seconds, with a space between them and a newline at the end. A process has to ask this
/// about its own program when it starts, because an update can put another file at the same path.
pub fn build_line(program: &Path) -> io::Result<Vec<u8>> {
    let program = fs::canonicalize(program)?;
    let file = fs::metadata(&program)?;
    let mut line = program.as_os_str().as_bytes().to_vec();
    line.extend(format!(" {} {}\n", file.size(), file.mtime()).into_bytes());
    Ok(line)
}

/// The command that runs `executable` as the host. The caller adds its own session and limits.
pub fn host_command(executable: &Path, paths: &Paths) -> Command {
    let mut command = Command::new(executable);
    command
        .arg("conversation-host")
        .arg(&paths.socket)
        .arg(&paths.state)
        .stdin(Stdio::null())
        .stdout(Stdio::null());
    command
}

enum Running {
    /// Started here, so its end is reported by the system.
    Child(Child),
    /// Started by an earlier frontend.
    Found(ProcessExit),
}

impl Running {
    /// How the host ended, or `None` while it runs.
    fn ended(&mut self) -> Option<String> {
        match self {
            Self::Child(child) => match child.try_wait() {
                Ok(None) => None,
                Ok(Some(status)) => Some(status.to_string()),
                Err(error) => Some(error.to_string()),
            },
            Self::Found(process) => match process.happened() {
                Ok(true) => Some("it exited".into()),
                Ok(false) => None,
                Err(error) => Some(error.to_string()),
            },
        }
    }
}

pub struct Supervisor {
    paths: Paths,
    program: Box<dyn Fn() -> io::Result<PathBuf>>,
    start: Box<dyn FnMut(&Paths) -> io::Result<Child>>,
    running: Option<(Running, Instant)>,
    next_check: Option<Instant>,
    /// The wait before the start after the next one, once a start has failed.
    delay: Option<Duration>,
    retry_at: Option<Instant>,
}

impl Supervisor {
    /// `program` is where this server's own executable is, which `start` runs as the host.
    pub fn new(
        paths: Paths,
        program: impl Fn() -> io::Result<PathBuf> + 'static,
        start: impl FnMut(&Paths) -> io::Result<Child> + 'static,
    ) -> Self {
        Self {
            paths,
            program: Box::new(program),
            start: Box::new(start),
            running: None,
            next_check: None,
            delay: None,
            retry_at: None,
        }
    }

    /// Looks at the marker and the host, at most once a second, and starts the host when it is
    /// wanted and absent. Never fails: terminals do not depend on it.
    pub fn tick(&mut self, now: Instant) {
        if self.next_check.is_some_and(|next| now < next) {
            return;
        }
        self.next_check = Some(now + CHECK_INTERVAL);
        if let Some((running, since)) = &mut self.running {
            let Some(reason) = running.ended() else {
                return;
            };
            if now.saturating_duration_since(*since) >= STEADY_UPTIME {
                self.delay = None;
            }
            self.running = None;
            self.back_off(now, &format!("The conversation host stopped: {reason}."));
        }
        // A marker that is a link or a folder was not left by the app.
        let wanted = fs::symlink_metadata(&self.paths.marker).is_ok_and(|marker| marker.is_file());
        if !wanted || self.retry_at.is_some_and(|retry| now < retry) {
            return;
        }
        match find(&self.paths.socket) {
            Ok(Some(process)) => {
                self.record_build();
                self.running = Some((Running::Found(process), now));
                return;
            }
            Ok(None) => {}
            Err(error) => {
                self.back_off(
                    now,
                    &format!("Could not look for the conversation host: {error}."),
                );
                return;
            }
        }
        // Before the start, so that the new host never reads what an earlier frontend wrote.
        self.record_build();
        match (self.start)(&self.paths) {
            Ok(child) => self.running = Some((Running::Child(child), now)),
            Err(error) => self.back_off(
                now,
                &format!("Could not start the conversation host: {error}."),
            ),
        }
    }

    /// Without this file, or with an old one, conversations still work, so a failure is only logged.
    fn record_build(&self) {
        let written = (self.program)()
            .and_then(|program| build_line(&program))
            .and_then(|line| replace(&self.paths.build, &line));
        if let Err(error) = written {
            log_error!("Could not record which build the conversation host should run: {error}");
        }
    }

    fn back_off(&mut self, now: Instant, problem: &str) {
        let delay = self.delay.unwrap_or(FIRST_DELAY);
        self.delay = Some((delay * 2).min(LONGEST_DELAY));
        self.retry_at = Some(now + delay);
        log_error!("{problem} Terminals are not affected. The next start waits {delay:?}.");
    }
}

/// Puts a private file in place whole, so that a reader never sees a part of it.
fn replace(path: &Path, contents: &[u8]) -> io::Result<()> {
    let directory = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
    // Readable by this account only from the moment it exists.
    let mut file = tempfile::NamedTempFile::new_in(directory)?;
    file.write_all(contents)?;
    file.persist(path).map_err(|failure| failure.error)?;
    Ok(())
}

/// Tells when a process that is not a child ends. A connection would tell too, but the host counts
/// connections as clients, and stays for as long as it has one.
struct ProcessExit(OwnedFd);

impl ProcessExit {
    fn watch(pid: libc::pid_t) -> io::Result<Self> {
        // SAFETY: kqueue has no preconditions.
        let queue = check(unsafe { libc::kqueue() })?;
        // SAFETY: the descriptor is new and nothing else owns it.
        let queue = unsafe { OwnedFd::from_raw_fd(queue) };
        // SAFETY: the descriptor is open.
        check(unsafe { libc::fcntl(queue.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) })?;
        let exit = libc::kevent {
            ident: pid as libc::uintptr_t,
            filter: libc::EVFILT_PROC,
            flags: libc::EV_ADD,
            fflags: libc::NOTE_EXIT,
            data: 0,
            udata: std::ptr::null_mut(),
        };
        // SAFETY: one initialised change, and no room for events, matching the counts.
        check(unsafe {
            libc::kevent(
                queue.as_raw_fd(),
                &exit,
                1,
                std::ptr::null_mut(),
                0,
                std::ptr::null(),
            )
        })?;
        Ok(Self(queue))
    }

    fn happened(&self) -> io::Result<bool> {
        let now = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        let mut event = std::mem::MaybeUninit::<libc::kevent>::uninit();
        // SAFETY: no changes, and room for the one event that is asked for.
        let result = check(unsafe {
            libc::kevent(
                self.0.as_raw_fd(),
                std::ptr::null(),
                0,
                event.as_mut_ptr(),
                1,
                &now,
            )
        });
        match result {
            Ok(count) => Ok(count > 0),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => Ok(false),
            Err(error) => Err(error),
        }
    }
}

fn check(result: libc::c_int) -> io::Result<libc::c_int> {
    if result == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(result)
}

fn peer_process(stream: &UnixStream) -> io::Result<libc::pid_t> {
    let mut pid: libc::pid_t = 0;
    let mut length = size_of_val(&pid) as libc::socklen_t;
    // SAFETY: the option writes at most `length` bytes into `pid`.
    check(unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            (&mut pid as *mut libc::pid_t).cast(),
            &mut length,
        )
    })?;
    Ok(pid)
}

/// The host already serving `socket`. A second host could not take its lock, so a host that is
/// missed here costs one failed start and nothing else.
fn find(socket: &Path) -> io::Result<Option<ProcessExit>> {
    // Never waits: Darwin refuses a local connection at once when the backlog is full.
    match UnixStream::connect(socket) {
        Ok(mut connection) => {
            connection.set_nonblocking(true)?;
            let exit = match ProcessExit::watch(peer_process(&connection)?) {
                Ok(exit) => exit,
                Err(error) if error.raw_os_error() == Some(libc::ESRCH) => return Ok(None),
                Err(error) => return Err(error),
            };
            // Still connected, so the id watched is the host's and was not used again.
            let gone = matches!(connection.read(&mut [0; 1]), Ok(0));
            Ok((!gone).then_some(exit))
        }
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
            ) =>
        {
            Ok(None)
        }
        Err(error) => Err(error),
    }
}
