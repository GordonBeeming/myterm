//! Durable launch specs for terminal sessions.
//!
//! A reboot kills every shell and the session owner with them. The specs on disk let the next
//! owner bring each shell back in its folder without waiting for a client to ask.

use crate::session::LaunchOptions;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub(crate) type Identifier = [u8; 16];

/// A pane that nobody opened for this long is treated as abandoned rather than resurrected.
const MAX_AGE_SECONDS: u64 = 30 * 24 * 60 * 60;
const FORMAT_VERSION: u8 = 1;
pub(crate) const MAX_COMMAND_BYTES: usize = 4096;

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SavedSession {
    session: String,
    client: String,
    checkpoint: bool,
    options: LaunchOptions,
    /// Run once in the restored shell, when it is verifiably at its prompt in its folder.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    command: Option<String>,
    /// Where the restored shell starts when it differs from where the first one did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    directory: Option<PathBuf>,
    saved_at: u64,
}

impl SavedSession {
    pub(crate) fn new(
        session: Identifier,
        client: Identifier,
        checkpoint: bool,
        options: &LaunchOptions,
    ) -> Self {
        Self {
            session: hex::encode(session),
            client: hex::encode(client),
            checkpoint,
            options: options.for_restore(),
            command: None,
            directory: None,
            saved_at: now(),
        }
    }

    pub(crate) fn session(&self) -> io::Result<Identifier> {
        identifier(&self.session)
    }

    pub(crate) fn client(&self) -> io::Result<Identifier> {
        identifier(&self.client)
    }

    pub(crate) fn checkpoint(&self) -> bool {
        self.checkpoint
    }

    pub(crate) fn command(&self) -> Option<&str> {
        self.command.as_deref()
    }

    pub(crate) fn is_expired(&self) -> bool {
        now().saturating_sub(self.saved_at) > MAX_AGE_SECONDS
    }

    /// A restart is a fresh start for the age limit, so a long-lived pane is not aged out by
    /// the reboots it survives.
    pub(crate) fn touch(&mut self) {
        self.saved_at = now();
    }

    pub(crate) fn set_restore(&mut self, command: Option<String>, directory: Option<PathBuf>) {
        self.command = command;
        self.directory = directory;
    }

    pub(crate) fn clear_command(&mut self) {
        self.command = None;
    }

    /// The folder a restored shell belongs in.
    pub(crate) fn expected_directory(&self) -> Option<PathBuf> {
        self.directory
            .clone()
            .or_else(|| self.options.working_directory().map(Path::to_path_buf))
    }

    /// The settings for the replacement shell, or `None` when the folder it belongs in is gone.
    /// Starting somewhere else would run an agent's resume command outside its conversation.
    pub(crate) fn restart_options(&self) -> io::Result<Option<LaunchOptions>> {
        // A file written by an earlier build may hold more than the allowlist keeps.
        let mut options = self.options.for_restore().revalidated()?;
        if let Some(directory) = &self.directory {
            options.set_working_directory(directory.clone());
        }
        match options.working_directory() {
            Some(directory) if !directory.is_dir() => Ok(None),
            _ => Ok(Some(options)),
        }
    }
}

/// The command is passed to a shell, so a control character could end the line early or smuggle
/// in a second command.
pub(crate) fn valid_command(command: &str) -> bool {
    command.len() <= MAX_COMMAND_BYTES && !command.chars().any(char::is_control)
}

fn identifier(value: &str) -> io::Result<Identifier> {
    hex::decode(value)
        .ok()
        .and_then(|bytes| bytes.try_into().ok())
        .ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "Invalid saved terminal identifier",
            )
        })
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs())
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Document {
    version: u8,
    sessions: Vec<SavedSession>,
}

pub(crate) struct RestoreStore {
    path: PathBuf,
}

impl RestoreStore {
    pub(crate) fn new(path: PathBuf) -> Self {
        Self { path }
    }

    pub(crate) fn load(&self) -> io::Result<Vec<SavedSession>> {
        let bytes = match fs::read(&self.path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(error) => return Err(error),
        };
        let document: Document = serde_json::from_slice(&bytes).map_err(|error| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("Unreadable restore state: {error}"),
            )
        })?;
        if document.version != FORMAT_VERSION {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Restore state was written by an incompatible server",
            ));
        }
        Ok(document.sessions)
    }

    /// Replace the file in one rename so a crash mid-write leaves the previous state intact. The
    /// temporary file is created fresh and refuses a link, so a planted file cannot redirect the
    /// write or keep looser permissions.
    pub(crate) fn save(&self, sessions: &BTreeMap<Identifier, SavedSession>) -> io::Result<()> {
        let document = Document {
            version: FORMAT_VERSION,
            sessions: sessions.values().cloned().collect(),
        };
        let bytes = serde_json::to_vec(&document).map_err(io::Error::other)?;
        if let Some(parent) = self.path.parent() {
            private_directory(parent)?;
        }
        let temporary = self.path.with_extension("tmp");
        match fs::remove_file(&temporary) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&temporary)?;
        let metadata = file.metadata()?;
        // SAFETY: geteuid has no preconditions.
        if metadata.uid() != unsafe { libc::geteuid() } || metadata.mode() & 0o077 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Restore state file is not private to this account",
            ));
        }
        file.write_all(&bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, &self.path)
    }

    /// An unreadable file is set aside so a stuck file cannot block every later start, and the
    /// next save cannot silently destroy the evidence of what went wrong.
    pub(crate) fn quarantine(&self) -> io::Result<()> {
        fs::rename(&self.path, self.path.with_extension("rejected"))
    }
}

/// Create the directory if needed and refuse one another account could write to or swap.
pub(crate) fn private_directory(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(_) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::DirBuilder::new().recursive(true).mode(0o700).create(path)?;
        }
        Err(error) => return Err(error),
    }
    let metadata = fs::symlink_metadata(path)?;
    // SAFETY: geteuid has no preconditions.
    let account = unsafe { libc::geteuid() };
    if !metadata.is_dir() || metadata.uid() != account || metadata.permissions().mode() & 0o022 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Restore state directory is not private to this account",
        ));
    }
    Ok(())
}

/// Every wait and window in a restore, so tests can run them in milliseconds.
#[derive(Clone)]
pub struct RestoreTiming {
    /// How long a restored shell may take to show a verified prompt before the resume is given up.
    pub prompt_wait: Duration,
    /// A resume that fails sooner than this is assumed to have hit a service that was not ready.
    /// One that ran longer may have been left on purpose.
    pub early_failure_window: Duration,
    /// One retry per entry. The list's length is the retry limit.
    pub backoff: Vec<Duration>,
    /// How long to hold the resume for the network before telling the person it is waiting.
    pub network_wait_cap: Duration,
    /// After this long without a network the resume is abandoned, so it cannot fire days later.
    pub network_expiry: Duration,
    pub network_poll: Duration,
}

impl Default for RestoreTiming {
    fn default() -> Self {
        Self {
            prompt_wait: Duration::from_secs(60),
            early_failure_window: Duration::from_secs(30),
            backoff: vec![
                Duration::from_secs(5),
                Duration::from_secs(15),
                Duration::from_secs(45),
            ],
            network_wait_cap: Duration::from_secs(120),
            network_expiry: Duration::from_secs(24 * 60 * 60),
            network_poll: Duration::from_secs(1),
        }
    }
}

enum Phase {
    AwaitingPrompt,
    Ready,
    Running { started: Instant, files: ScriptFiles },
    Backoff { until: Instant },
    Finished,
}

/// What a run needs from the shell it belongs to.
pub(crate) struct ShellState<'a> {
    pub prompt_ready: bool,
    pub pid: u32,
    pub network: bool,
    /// Where the run may place its launcher. Its path must be safe to type unquoted.
    pub scripts: Option<&'a Path>,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Effect {
    /// Typed at the prompt.
    Type(Vec<u8>),
    /// Shown in the pane. It never reaches the shell.
    Notice(String),
    /// The agent exited cleanly, so a restart has nothing left to resume.
    Completed,
}

struct ScriptFiles {
    script: PathBuf,
    command: PathBuf,
    status: PathBuf,
}

impl ScriptFiles {
    fn remove(&self) {
        for path in [&self.script, &self.command, &self.status] {
            if let Err(error) = fs::remove_file(path) {
                if error.kind() != io::ErrorKind::NotFound {
                    eprintln!("Could not remove a terminal restore launcher: {error}");
                }
            }
        }
    }
}

/// One restored shell's resume command. It is held for a verified prompt, the right folder and
/// the network, run once through a launcher that reports its exit status out of band, and retried
/// while it keeps failing early. It lives with the shell, so no client has to be attached.
pub(crate) struct RestoreRun {
    command: String,
    expected_directory: Option<PathBuf>,
    token: String,
    phase: Phase,
    retries: usize,
    created: Instant,
    waiting_for_network_since: Option<Instant>,
    offline_notice_sent: bool,
}

impl RestoreRun {
    pub(crate) fn new(command: String, expected_directory: Option<PathBuf>, token: String) -> Self {
        Self {
            command,
            expected_directory,
            token,
            phase: Phase::AwaitingPrompt,
            retries: 0,
            created: Instant::now(),
            waiting_for_network_since: None,
            offline_notice_sent: false,
        }
    }

    pub(crate) fn is_finished(&self) -> bool {
        matches!(self.phase, Phase::Finished)
    }

    /// Stop everything not yet started and forget any launcher. A command already running is the
    /// person's to end.
    pub(crate) fn cancel(&mut self) {
        if let Phase::Running { files, .. } = &self.phase {
            files.remove();
        }
        self.phase = Phase::Finished;
    }

    pub(crate) fn advance(&mut self, shell: &ShellState<'_>, timing: &RestoreTiming) -> Vec<Effect> {
        let now = Instant::now();
        match &self.phase {
            Phase::AwaitingPrompt => {
                if shell.prompt_ready {
                    self.phase = Phase::Ready;
                    return self.advance(shell, timing);
                }
                if now.duration_since(self.created) >= timing.prompt_wait {
                    self.phase = Phase::Finished;
                    return vec![Effect::Notice(format!(
                        "this shell did not report a prompt, so the saved command was not run. Run it when ready: {}",
                        self.command
                    ))];
                }
                Vec::new()
            }
            Phase::Backoff { until } if now >= *until => {
                self.phase = Phase::Ready;
                self.advance(shell, timing)
            }
            Phase::Ready => self.start_or_wait(shell, timing),
            Phase::Running { started, files } => {
                let Ok(text) = fs::read_to_string(&files.status) else {
                    return Vec::new();
                };
                let Ok(status) = text.trim().parse::<i32>() else {
                    return Vec::new();
                };
                let elapsed = started.elapsed();
                files.remove();
                self.finish_attempt(status, elapsed, timing)
            }
            Phase::Backoff { .. } | Phase::Finished => Vec::new(),
        }
    }

    fn finish_attempt(
        &mut self,
        status: i32,
        elapsed: Duration,
        timing: &RestoreTiming,
    ) -> Vec<Effect> {
        if status == 0 {
            self.phase = Phase::Finished;
            return vec![Effect::Completed];
        }
        if elapsed >= timing.early_failure_window {
            self.phase = Phase::Finished;
            return Vec::new();
        }
        match timing.backoff.get(self.retries) {
            Some(delay) => {
                self.phase = Phase::Backoff {
                    until: Instant::now() + *delay,
                };
                self.retries += 1;
                Vec::new()
            }
            None => {
                self.phase = Phase::Finished;
                vec![Effect::Notice(
                    "the agent could not be resumed automatically. The shell is ready.".to_owned(),
                )]
            }
        }
    }

    fn start_or_wait(&mut self, shell: &ShellState<'_>, timing: &RestoreTiming) -> Vec<Effect> {
        let now = Instant::now();
        if let Some(expected) = &self.expected_directory {
            if !same_directory(expected, process_directory(shell.pid).as_deref()) {
                self.phase = Phase::Finished;
                return vec![Effect::Notice(format!(
                    "the shell is not in {}, so the saved command was not run.",
                    expected.display()
                ))];
            }
        }
        if !shell.network {
            let since = *self.waiting_for_network_since.get_or_insert(now);
            let waited = now.duration_since(since);
            if waited >= timing.network_expiry {
                self.phase = Phase::Finished;
                return vec![Effect::Notice(
                    "the network did not return, so the saved command was not run.".to_owned(),
                )];
            }
            if !self.offline_notice_sent && waited >= timing.network_wait_cap {
                self.offline_notice_sent = true;
                return vec![Effect::Notice(
                    "waiting for the network. The agent will resume when it is back.".to_owned(),
                )];
            }
            return Vec::new();
        }
        self.waiting_for_network_since = None;
        let Some(directory) = shell.scripts else {
            self.phase = Phase::Finished;
            return vec![Effect::Notice(
                "no safe place to start the saved command, so it was not run.".to_owned(),
            )];
        };
        match self.write_launcher(directory) {
            Ok(files) => {
                let line = format!("{}\n", files.script.display()).into_bytes();
                self.phase = Phase::Running {
                    started: now,
                    files,
                };
                vec![Effect::Type(line)]
            }
            Err(error) => {
                eprintln!("Could not prepare the terminal restore launcher: {error}");
                self.phase = Phase::Finished;
                vec![Effect::Notice(
                    "the saved command could not be prepared, so it was not run.".to_owned(),
                )]
            }
        }
    }

    /// The typed line is only the launcher's path, which every shell reads the same way. The
    /// launcher runs the command in the person's own shell and leaves its exit status in a file,
    /// so nothing shell-specific is typed and no marker needs parsing out of the output.
    fn write_launcher(&self, directory: &Path) -> io::Result<ScriptFiles> {
        let stem = directory.join(format!("run-{}-{}", self.token, self.retries));
        let text = stem.to_string_lossy();
        if !text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"/._-".contains(&byte))
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "The launcher path cannot be typed without quoting",
            ));
        }
        let files = ScriptFiles {
            script: PathBuf::from(format!("{text}.sh")),
            command: PathBuf::from(format!("{text}.cmd")),
            status: PathBuf::from(format!("{text}.status")),
        };
        files.remove();
        create_private(&files.command, 0o600, self.command.as_bytes())?;
        let script = "#!/bin/sh\n\
            stem=${0%.sh}\n\
            command=$(cat \"$stem.cmd\") || exit 1\n\
            \"${SHELL:-/bin/sh}\" -i -c \"$command\"\n\
            code=$?\n\
            rm -f \"$stem.cmd\"\n\
            printf '%s' \"$code\" > \"$stem.status.tmp\" && mv \"$stem.status.tmp\" \"$stem.status\"\n\
            exit \"$code\"\n";
        create_private(&files.script, 0o700, script.as_bytes())?;
        Ok(files)
    }
}

fn create_private(path: &Path, mode: u32, bytes: &[u8]) -> io::Result<()> {
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    file.write_all(bytes)?;
    file.sync_all()
}

fn same_directory(expected: &Path, actual: Option<&Path>) -> bool {
    let (Ok(expected), Some(actual)) = (expected.canonicalize(), actual) else {
        return false;
    };
    actual.canonicalize().is_ok_and(|actual| actual == expected)
}

/// The shell's current folder as the kernel reports it. Its own idea of `$PWD` can be changed by
/// a startup file, which is what has to be ruled out before typing anything.
#[cfg(target_os = "macos")]
pub(crate) fn process_directory(pid: u32) -> Option<PathBuf> {
    use std::os::unix::ffi::OsStringExt;
    // SAFETY: the struct is plain data that the kernel fills, and the size passed is its size.
    unsafe {
        let mut info: libc::proc_vnodepathinfo = std::mem::zeroed();
        let size = std::mem::size_of::<libc::proc_vnodepathinfo>() as libc::c_int;
        let written = libc::proc_pidinfo(
            pid.try_into().ok()?,
            libc::PROC_PIDVNODEPATHINFO,
            0,
            (&raw mut info).cast(),
            size,
        );
        if written != size {
            return None;
        }
        let path = &info.pvi_cdir.vip_path;
        let bytes: Vec<u8> = path
            .iter()
            .flatten()
            .take_while(|byte| **byte != 0)
            .map(|byte| *byte as u8)
            .collect();
        Some(PathBuf::from(std::ffi::OsString::from_vec(bytes)))
    }
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn process_directory(pid: u32) -> Option<PathBuf> {
    fs::read_link(format!("/proc/{pid}/cwd")).ok()
}

/// Remove launchers a previous owner left behind.
pub(crate) fn remove_stale_launchers(directory: &Path) {
    let Ok(entries) = fs::read_dir(directory) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.to_string_lossy().starts_with("run-") {
            if let Err(error) = fs::remove_file(entry.path()) {
                eprintln!("Could not remove a stale terminal restore launcher: {error}");
            }
        }
    }
}

/// Whether the Mac currently has a usable route off the machine.
#[cfg(target_os = "macos")]
pub(crate) fn network_available() -> bool {
    use std::ffi::c_void;
    const REACHABLE: u32 = 1 << 1;
    const CONNECTION_REQUIRED: u32 = 1 << 2;
    #[link(name = "SystemConfiguration", kind = "framework")]
    extern "C" {
        fn SCNetworkReachabilityCreateWithAddress(
            allocator: *const c_void,
            address: *const libc::sockaddr,
        ) -> *const c_void;
        fn SCNetworkReachabilityGetFlags(target: *const c_void, flags: *mut u32) -> u8;
    }
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(object: *const c_void);
    }
    // SAFETY: the address outlives the call, the target is released exactly once, and the flags
    // pointer is a valid local.
    unsafe {
        let mut address: libc::sockaddr_in = std::mem::zeroed();
        address.sin_len = std::mem::size_of::<libc::sockaddr_in>() as u8;
        address.sin_family = libc::AF_INET as u8;
        let target = SCNetworkReachabilityCreateWithAddress(
            std::ptr::null(),
            (&raw const address).cast::<libc::sockaddr>(),
        );
        if target.is_null() {
            return false;
        }
        let mut flags = 0_u32;
        let known = SCNetworkReachabilityGetFlags(target, &mut flags) != 0;
        CFRelease(target);
        known && flags & REACHABLE != 0 && flags & CONNECTION_REQUIRED == 0
    }
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn network_available() -> bool {
    true
}

/// A fresh sequence base for a restored shell. Cursors from the shell it replaces count up from
/// a smaller base, so a client holding one is refused instead of continuing into the wrong run.
pub(crate) fn sequence_base() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs().saturating_mul(1_000_000))
}
