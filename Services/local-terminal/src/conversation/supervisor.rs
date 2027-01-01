//! Keeps the conversation host running for as long as conversations are turned on.
//!
//! The frontend drives this from its poll loop. The host runs in its own session, so it outlives
//! the frontend that started it, and the next frontend finds it by its socket.

use std::fs;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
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
    /// Where the choice to hold conversations is kept, which outlives the socket's folder.
    pub switches: Option<PathBuf>,
    /// Names the program that hosts are to run, as [`build_line`] does. A host that runs another
    /// one leaves when it has no turn running. Empty while hosts of several builds run.
    pub build: PathBuf,
    /// Where the server keeps the images clients send, when it can keep any.
    pub uploads: Option<PathBuf>,
}

/// Where the host that clients talk to listens, beside the server's public socket.
pub(crate) const SOCKET: &str = "conversation-host.sock";

/// Tells a host where [`Paths::uploads`] is.
pub const UPLOADS_VARIABLE: &str = "MYTERM_CONVERSATION_UPLOADS";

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
            socket: public_socket.with_file_name(SOCKET),
            state: durable
                .filter(|directory| directory.is_absolute())
                .map_or_else(
                    || public_socket.with_file_name("conversations"),
                    |directory| directory.join("conversations"),
                ),
            marker: public_socket.with_file_name("conversations.enabled"),
            switches: durable
                .filter(|directory| directory.is_absolute())
                .and_then(Path::parent)
                .map(|parent| parent.join("conversation-switches")),
            uploads: None,
            build: public_socket.with_file_name("conversations.build"),
        })
    }
}

/// What turns conversations on and configures them, which the app writes beside the socket.
const SWITCHES: [&str; 4] = [
    "conversations.enabled",
    "conversations.setup-script",
    "conversations.full-access",
    "conversations.approve-all",
];
const SWITCH_LIMIT: u64 = 8 * 1024;

/// The owner's "no". The app writes it empty when its setting goes off, and still keeps
/// conversations for saved panes; with `STOP` in it, from the command line, they stop.
const DISABLED: &str = "conversations.disabled";
const STOP: &[u8] = b"stop\n";

fn told_to_stop(switches: &Path) -> bool {
    fs::read(switches.join(DISABLED)).is_ok_and(|content| content == STOP)
}

/// Brings the marker beside the socket in line with the choice kept beside the account, so that
/// turning conversations on or off, or joining an account, needs no restart.
fn follow_choice(switches: &Path, marker: &Path) -> io::Result<()> {
    if told_to_stop(switches) {
        return match fs::remove_file(marker) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        };
    }
    // Any other record is the app's, which looks after its own marker.
    if switches.join(DISABLED).try_exists()? {
        return Ok(());
    }
    restore_switch(&switches.join("conversations.enabled"), marker)
}

/// The socket's folder is emptied by a boot, and the app that writes the switches may not be
/// opened for a long while after one. It keeps a second copy of each in `durable`, and removes
/// both when a switch goes off, so whatever is missing here is put back. Never fails: terminals
/// do not depend on it.
pub fn restore_switches(durable: &Path, runtime: &Path) {
    for name in SWITCHES {
        if name == "conversations.enabled" && told_to_stop(durable) {
            continue;
        }
        if let Err(error) = restore_switch(&durable.join(name), &runtime.join(name)) {
            log_error!("Could not restore the {name} setting: {error}");
        }
    }
}

fn restore_switch(kept: &Path, live: &Path) -> io::Result<()> {
    let file = match fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(kept)
    {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
    };
    let metadata = file.metadata()?;
    // SAFETY: geteuid has no preconditions.
    if !metadata.is_file()
        || metadata.uid() != unsafe { libc::geteuid() }
        || metadata.mode() & 0o022 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "the kept copy could have been written by another account",
        ));
    }
    if fs::symlink_metadata(live).is_ok() {
        return Ok(());
    }
    let mut contents = Vec::new();
    file.take(SWITCH_LIMIT).read_to_end(&mut contents)?;
    replace(live, &contents)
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

/// Says which build a host runs, beside its socket. Written while it holds the socket's lock and
/// before it listens, so that whoever finds it listening can tell. One from before this existed
/// says nothing, and is an older one.
pub fn announce(socket: &Path, build: &[u8]) -> io::Result<()> {
    let mut line = format!("{} ", std::process::id()).into_bytes();
    line.extend(build);
    replace(&socket.with_extension("running"), &line)
}

/// Whether the host that listens on `socket` runs `build`.
fn runs(socket: &Path, process: libc::pid_t, build: &[u8]) -> io::Result<bool> {
    match fs::read(socket.with_extension("running")) {
        Ok(line) => Ok(line
            .strip_prefix(format!("{process} ").as_bytes())
            .is_some_and(|announced| announced == build)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error),
    }
}

const ASIDE_PREFIX: &str = "conversation-host-";

fn beside(socket: &Path, suffix: &str) -> PathBuf {
    let mut path = socket.as_os_str().to_owned();
    path.push(suffix);
    path.into()
}

/// The sockets of hosts that made room for a newer one.
pub(crate) fn set_aside(directory: &Path) -> io::Result<Vec<PathBuf>> {
    let mut sockets = Vec::new();
    for entry in fs::read_dir(directory)? {
        let path = entry?.path();
        if aside_process(&path).is_some() {
            sockets.push(path);
        }
    }
    sockets.sort();
    Ok(sockets)
}

fn aside_process(socket: &Path) -> Option<libc::pid_t> {
    socket
        .file_name()?
        .to_str()?
        .strip_prefix(ASIDE_PREFIX)?
        .strip_suffix(".sock")?
        .parse()
        .ok()
}

/// Removes what a host that has gone left behind. One that still holds its lock is left alone.
pub(crate) fn forget_aside(socket: &Path) -> io::Result<()> {
    let lock = beside(socket, ".lock");
    match fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&lock)
    {
        Ok(file) => {
            // SAFETY: the descriptor is open.
            match check(unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }) {
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(()),
                Err(error) => return Err(error),
            }
        }
        // It stopped between the two renames, or never made them both.
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            let Some(process) = aside_process(socket) else {
                return Ok(());
            };
            // SAFETY: signal 0 only asks whether the process exists.
            if unsafe { libc::kill(process, 0) } == 0 && !crate::process_end::has_ended(process) {
                return Ok(());
            }
        }
        Err(error) => return Err(error),
    }
    for path in [socket, &lock] {
        match fs::remove_file(path) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error),
            _ => {}
        }
    }
    Ok(())
}

/// Moves a running host's socket and lock to other names, which frees the usual ones for its
/// successor and ends nothing. The socket goes first: once it has, nobody new finds the older
/// host, and its lock still keeps a successor from starting too early.
fn step_aside(socket: &Path, process: libc::pid_t) -> io::Result<()> {
    let aside = socket.with_file_name(format!("{ASIDE_PREFIX}{process}.sock"));
    fs::rename(socket, &aside)?;
    take_lock_along(socket, &aside)
}

fn take_lock_along(socket: &Path, aside: &Path) -> io::Result<()> {
    match fs::rename(beside(socket, ".lock"), beside(aside, ".lock")) {
        // Nothing to take along, so nothing that keeps a successor from starting.
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

/// Undoes `step_aside` for the host at `aside`, so that an earlier release which was gone back to
/// finds it and does not start a second one on the same log. Both names have to be this process's.
pub(crate) fn step_back(aside: &Path, socket: &Path) -> io::Result<()> {
    // From the moment the socket is there nobody starts another, so the lock can come after it.
    fs::rename(aside, socket)?;
    match fs::rename(beside(aside, ".lock"), beside(socket, ".lock")) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

/// Finishes what a frontend that died between the two renames of `step_aside` left undone.
fn finish_stepping_aside(socket: &Path) -> io::Result<()> {
    let directory = socket.parent().ok_or(io::ErrorKind::InvalidInput)?;
    for aside in set_aside(directory)? {
        let lock = beside(&aside, ".lock");
        if fs::symlink_metadata(&lock).is_ok() {
            continue;
        }
        // While that host runs, the lock under the usual name can only be its own.
        if let Some((_, process)) = find(&aside)? {
            if aside_process(&aside) == Some(process) {
                take_lock_along(socket, &aside)?;
            }
        }
    }
    Ok(())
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
    match &paths.uploads {
        Some(uploads) => command.env(UPLOADS_VARIABLE, uploads),
        None => command.env_remove(UPLOADS_VARIABLE),
    };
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
        if let Some(switches) = &self.paths.switches {
            if let Err(error) = follow_choice(switches, &self.paths.marker) {
                log_error!("Could not follow the conversations setting: {error}");
            }
        }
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
        match self.find_current() {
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

    /// The running host, if it is of this build. One of another build makes room for a successor
    /// and keeps the conversations it has until the successor has taken them one by one.
    fn find_current(&self) -> io::Result<Option<ProcessExit>> {
        finish_stepping_aside(&self.paths.socket)?;
        let Some((exit, process)) = find(&self.paths.socket)? else {
            return Ok(None);
        };
        let build = match (self.program)().and_then(|program| build_line(&program)) {
            Ok(build) => build,
            Err(error) => {
                // Without knowing that it is another build, the one that runs is good enough.
                log_error!("Could not tell which build this server is: {error}");
                return Ok(Some(exit));
            }
        };
        if runs(&self.paths.socket, process, &build)? {
            return Ok(Some(exit));
        }
        step_aside(&self.paths.socket, process)?;
        Ok(None)
    }

    /// Without this file, or with an old one, conversations still work, so a failure is only logged.
    ///
    /// An older host leaves altogether when this names another build and it takes itself for idle.
    /// It does not count everything as work that its successor does, so until the successor has
    /// looked, the file names none.
    fn record_build(&self) {
        let older = self
            .paths
            .socket
            .parent()
            .ok_or_else(|| io::ErrorKind::InvalidInput.into())
            .and_then(set_aside);
        let written = older.and_then(|older| match older.is_empty() {
            true => (self.program)().and_then(|program| build_line(&program)),
            false => Ok(Vec::new()),
        });
        let written = written.and_then(|line| replace(&self.paths.build, &line));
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
pub(crate) fn replace(path: &Path, contents: &[u8]) -> io::Result<()> {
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
fn find(socket: &Path) -> io::Result<Option<(ProcessExit, libc::pid_t)>> {
    // Never waits: Darwin refuses a local connection at once when the backlog is full.
    match UnixStream::connect(socket) {
        Ok(mut connection) => {
            connection.set_nonblocking(true)?;
            let process = peer_process(&connection)?;
            let exit = match ProcessExit::watch(process) {
                Ok(exit) => exit,
                Err(error) if error.raw_os_error() == Some(libc::ESRCH) => return Ok(None),
                Err(error) => return Err(error),
            };
            // Still connected, so the id watched is the host's and was not used again.
            let gone = matches!(connection.read(&mut [0; 1]), Ok(0));
            Ok((!gone).then_some((exit, process)))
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

#[cfg(test)]
mod restore_switch_tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn switches_lost_with_the_runtime_folder_come_back_and_live_ones_stay() -> io::Result<()> {
        let root = tempfile::tempdir()?;
        let durable = root.path().join("conversation-switches");
        let runtime = root.path().join("runtime");
        fs::create_dir(&durable)?;
        fs::create_dir(&runtime)?;
        let write = |path: &Path, text: &str, mode: u32| -> io::Result<()> {
            fs::write(path, text)?;
            fs::set_permissions(path, fs::Permissions::from_mode(mode))
        };
        write(&durable.join("conversations.enabled"), "1", 0o600)?;
        write(&durable.join("conversations.full-access"), "old", 0o600)?;
        write(&runtime.join("conversations.full-access"), "new", 0o600)?;
        write(&durable.join("conversations.approve-all"), "1", 0o622)?;
        restore_switches(&durable, &runtime);
        assert_eq!(fs::read_to_string(runtime.join("conversations.enabled"))?, "1");
        assert_eq!(fs::read_to_string(runtime.join("conversations.full-access"))?, "new");
        // A copy another account could have written turns nothing on.
        assert!(!runtime.join("conversations.approve-all").exists());
        assert!(!runtime.join("conversations.setup-script").exists());
        Ok(())
    }
}

#[cfg(test)]
mod choice_tests {
    use super::*;

    #[test]
    fn the_kept_choice_turns_conversations_on_and_off_without_a_restart() -> io::Result<()> {
        let root = tempfile::tempdir()?;
        let switches = root.path().join("conversation-switches");
        let runtime = root.path().join("runtime");
        fs::create_dir(&switches)?;
        fs::create_dir(&runtime)?;
        let marker = runtime.join("conversations.enabled");
        let (enabled, disabled) = (switches.join("conversations.enabled"), switches.join(DISABLED));
        let follow = || follow_choice(&switches, &marker);

        // Never chosen, and nothing written yet.
        follow()?;
        assert!(!marker.exists());
        // Joining an account writes the kept copy.
        replace(&enabled, b"")?;
        follow()?;
        assert!(marker.is_file());
        // The app's setting off leaves the marker to the app, and keeps it after a boot.
        replace(&disabled, b"")?;
        follow()?;
        assert!(marker.is_file());
        // Off from the command line takes it away, now and after a boot.
        replace(&disabled, STOP)?;
        follow()?;
        assert!(!marker.exists());
        restore_switches(&switches, &runtime);
        assert!(!marker.exists());
        // Full access and approving everything are never turned on by any of this.
        assert_eq!(fs::read_dir(&runtime)?.count(), 0);
        // On again.
        fs::remove_file(&disabled)?;
        follow()?;
        assert!(marker.is_file());
        Ok(())
    }

    #[test]
    fn the_switches_are_beside_the_saved_panes() {
        let paths = Paths::new(Path::new("/tmp/x/terminal.sock"), Some(Path::new("/var/state/restore")));
        assert_eq!(
            paths.and_then(|paths| paths.switches),
            Some(PathBuf::from("/var/state/conversation-switches"))
        );
    }
}
