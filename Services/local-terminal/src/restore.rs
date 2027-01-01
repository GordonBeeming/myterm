//! Durable launch specs for terminal sessions.
//!
//! A reboot kills every shell and the session owner with them. The specs on disk let the next
//! owner bring each shell back in its folder without waiting for a client to ask.

use crate::leftover::Why;
use crate::resume_command::extends;
use crate::session::LaunchOptions;
use crate::shell_integration::ShellIntegration;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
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
    /// The command whose run ended cleanly. The app may not have heard that the agent exited, so
    /// this is what stops it putting the same command back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    completed_command: Option<String>,
    /// Identifies the agent run the app saw start, which is what a finished run belongs to. A
    /// request carrying another identity is a new run, even for the same command.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    command_rearm: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    completed_rearm: Option<String>,
    saved_at: u64,
}

pub(crate) type NotKept = BTreeMap<String, BTreeSet<String>>;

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
            completed_command: None,
            command_rearm: None,
            completed_rearm: None,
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

    pub(crate) fn command_rearm(&self) -> Option<String> {
        self.command_rearm.clone()
    }

    pub(crate) fn command(&self) -> Option<&str> {
        self.command.as_deref()
    }

    pub(crate) fn directory(&self) -> Option<PathBuf> {
        self.directory.clone()
    }

    pub(crate) fn is_expired(&self) -> bool {
        now().saturating_sub(self.saved_at) > MAX_AGE_SECONDS
    }

    /// A restart is a fresh start for the age limit, so a long-lived pane is not aged out by
    /// the reboots it survives.
    pub(crate) fn touch(&mut self) {
        self.saved_at = now();
    }

    pub(crate) fn set_restore(
        &mut self,
        command: Option<String>,
        directory: Option<PathBuf>,
        rearm: Option<String>,
    ) {
        if command.is_none() {
            self.command_rearm = None;
        } else if rearm.is_some() {
            self.command_rearm = rearm;
        }
        self.command = command;
        self.directory = directory;
    }

    /// The saved command finished by itself: remember which run it was, so a late or repeated
    /// request for that run does not bring it back.
    pub(crate) fn complete_run(&mut self, command: &str, rearm: Option<&str>) {
        self.completed_command = Some(command.to_owned());
        self.completed_rearm = rearm.map(str::to_owned);
        // A newer run that was saved while this one ran stays pending.
        if self.command.as_deref() == Some(command) && self.command_rearm.as_deref() == rearm {
            self.command = None;
            self.command_rearm = None;
        }
    }

    /// Whether a request offers a run that already finished. A request that names another run is
    /// a new decision by the app, so the old completion no longer applies. One that names no run
    /// only reports what the app remembers, and the same command stays finished.
    pub(crate) fn already_completed(&mut self, command: Option<&str>, rearm: Option<&str>) -> bool {
        let Some(command) = command else {
            self.completed_command = None;
            self.completed_rearm = None;
            return false;
        };
        // The app gives a command as it knows it, without the options the server added.
        let completed = self.completed_command.as_deref();
        if completed.is_none_or(|ran| ran != command && !extends(ran, command)) {
            self.completed_command = None;
            self.completed_rearm = None;
            return false;
        }
        match rearm {
            Some(id) if self.completed_rearm.as_deref() != Some(id) => {
                self.completed_command = None;
                self.completed_rearm = None;
                false
            }
            _ => true,
        }
    }

    /// Specs read from disk are as untrusted as a client's request, and are written back as they
    /// are held, so they are cleaned once, on the way in.
    pub(crate) fn sanitize(&mut self) {
        self.options = self.options.for_restore();
    }

    /// Why this spec's shell can never announce a prompt, when that is knowable. Waiting for an
    /// announcement that cannot come would only hide the reason.
    ///
    /// `ours` is what the owner that starts the shell adds to one whose client brought nothing.
    pub(crate) fn missing_integration_with(
        &self,
        default_shell: &Path,
        ours: Option<&ShellIntegration>,
    ) -> Option<String> {
        let shell = self.options.shell_path().unwrap_or(default_shell);
        if let (true, Some(ours)) = (self.options.needs_integration(), ours) {
            return ours.missing(shell, self.options.environment_value("HOME"));
        }
        let name = shell.file_name()?.to_string_lossy().into_owned();
        let readable = |path: PathBuf| fs::metadata(path).is_ok_and(|meta| meta.is_file());
        match name.as_str() {
            "zsh" => {
                let found = self
                    .options
                    .environment_value("ZDOTDIR")
                    .is_some_and(|dir| readable(Path::new(dir).join("_myterm_startup")));
                (!found).then(|| "zsh has no MyTerm startup integration here".to_owned())
            }
            "fish" => {
                let found = self
                    .options
                    .arguments()
                    .iter()
                    .any(|argument| argument.contains("myterm-fish-startup"));
                (!found).then(|| "fish was started without MyTerm's startup integration".to_owned())
            }
            "bash" => {
                let resources = self.options.environment_value("MYTERM_RESOURCE_DIR");
                let home = self.options.environment_value("HOME");
                let hooked = home.is_some_and(|home| {
                    [".bash_profile", ".bash_login", ".profile"].iter().any(|name| {
                        fs::read_to_string(Path::new(home).join(name))
                            .is_ok_and(|text| text.contains("myterm-managed-bash-startup"))
                    })
                });
                let present = resources.is_some_and(|dir| readable(Path::new(dir).join("myterm-bash-startup")));
                (!(present && hooked)).then(|| "bash has no MyTerm startup hook".to_owned())
            }
            _ => None,
        }
    }

    pub(crate) fn set_geometry(&mut self, geometry: myterm_terminal_state::Geometry) {
        self.options.set_geometry(geometry);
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

/// A session on its way to the owner that is to bring it back.
#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(crate) struct Adoption {
    pub record: SavedSession,
    /// The next generation of the owner that had it. The shell that replaces it must have this
    /// one or a later.
    pub after_generation: u64,
    /// Whether its screen is saved beside the store.
    #[serde(default)]
    pub screen: bool,
}

impl Adoption {
    /// Fails for a session that no owner could be sent, which must be known before it is stopped.
    pub(crate) fn encode(&self) -> io::Result<Vec<u8>> {
        let bytes = serde_json::to_vec(self).map_err(io::Error::other)?;
        if bytes.len() > crate::server::MAX_FRAME {
            return Err(io::Error::other("The terminal session is too large to move"));
        }
        Ok(bytes)
    }

    pub(crate) fn decode(bytes: &[u8]) -> io::Result<Self> {
        let adoption: Self = serde_json::from_slice(bytes)
            .map_err(|_| io::Error::other("Invalid terminal session to bring back"))?;
        if adoption
            .record
            .command()
            .is_some_and(|command| command.is_empty() || !valid_command(command))
        {
            return Err(io::Error::other("Invalid terminal session to bring back"));
        }
        Ok(adoption)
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
    /// The next shell generation to hand out. It only grows, so two shells never share a
    /// replay range, however close together they start.
    #[serde(default = "first_generation")]
    next_generation: u64,
    sessions: Vec<SavedSession>,
}

fn first_generation() -> u64 {
    1
}

pub(crate) struct RestoreStore {
    path: PathBuf,
    /// Makes the next reads fail, so a read error can be tested at the moment it matters.
    #[cfg(test)]
    fail_loads: std::cell::Cell<u32>,
}

impl RestoreStore {
    pub(crate) fn new(path: PathBuf) -> Self {
        Self {
            path,
            #[cfg(test)]
            fail_loads: std::cell::Cell::new(0),
        }
    }

    #[cfg(test)]
    pub(crate) fn fail_next_loads(&self, count: u32) {
        self.fail_loads.set(count);
    }

    pub(crate) fn exists(&self) -> bool {
        self.path.exists()
    }

    pub(crate) fn path(&self) -> &Path {
        &self.path
    }

    pub(crate) fn load(&self) -> io::Result<(u64, Vec<SavedSession>)> {
        #[cfg(test)]
        if self.fail_loads.get() > 0 {
            self.fail_loads.set(self.fail_loads.get() - 1);
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "injected read failure"));
        }
        let bytes = match fs::read(&self.path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                return Ok((first_generation(), Vec::new()))
            }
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
        Ok((document.next_generation.max(1), document.sessions))
    }

    pub(crate) fn save(
        &self,
        next_generation: u64,
        sessions: &BTreeMap<Identifier, SavedSession>,
    ) -> io::Result<()> {
        let document = Document {
            version: FORMAT_VERSION,
            next_generation,
            sessions: sessions.values().cloned().collect(),
        };
        let bytes = serde_json::to_vec(&document).map_err(io::Error::other)?;
        replace_private(&self.path, &bytes)
    }

    /// Beside the sessions, because an earlier release refuses a file of theirs that says more than
    /// it knows.
    fn not_kept_path(&self) -> PathBuf {
        self.path.with_extension("not-kept")
    }

    /// What each agent loses when it is brought back, by session.
    pub(crate) fn load_not_kept(&self) -> io::Result<NotKept> {
        match fs::read(self.not_kept_path()) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(io::Error::other),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(NotKept::new()),
            Err(error) => Err(error),
        }
    }

    pub(crate) fn save_not_kept(&self, not_kept: &NotKept) -> io::Result<()> {
        replace_private(&self.not_kept_path(), &serde_json::to_vec(not_kept).map_err(io::Error::other)?)
    }

    /// Panes the app closed while no server was running. It cannot stop what is not there, so it
    /// leaves a marker here for the next owner, which must not bring those panes back.
    pub(crate) fn closed_directory(&self) -> Option<PathBuf> {
        self.path.parent().map(|parent| parent.join("closed"))
    }

    pub(crate) fn closed_ids(&self) -> Vec<Identifier> {
        let Some(directory) = self.closed_directory() else {
            return Vec::new();
        };
        let Ok(entries) = fs::read_dir(&directory) else {
            return Vec::new();
        };
        entries
            .flatten()
            .filter_map(|entry| identifier(&entry.file_name().to_string_lossy()).ok())
            .collect()
    }

    /// Only once the specs without these panes are on disk, so a crash in between cannot bring
    /// back a pane the person closed.
    pub(crate) fn remove_closed(&self, ids: &[Identifier]) {
        let Some(directory) = self.closed_directory() else {
            return;
        };
        // Another owner's file may still name it, and whoever reads that one needs the marker.
        let others = self.others();
        let ids = ids.iter().filter(|id| {
            let name = hex::encode(id);
            !others.iter().any(|saved| saved.contains(&name))
        });
        for id in ids {
            if let Err(error) = fs::remove_file(directory.join(hex::encode(id))) {
                if error.kind() != io::ErrorKind::NotFound {
                    log_error!("Could not remove a closed-pane marker: {error}");
                }
            }
        }
    }

    /// What the other owners of this account saved beside this file, and the moves between them.
    fn others(&self) -> Vec<String> {
        let entries = self.path.parent().and_then(|parent| fs::read_dir(parent).ok());
        entries
            .into_iter()
            .flatten()
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| *path != self.path && path.extension().is_some_and(|kind| kind == "json"))
            .filter_map(|path| fs::read_to_string(path).ok())
            .collect()
    }

    /// An unreadable file is set aside so a stuck file cannot block every later start, and the
    /// next save cannot silently destroy the evidence of what went wrong.
    pub(crate) fn quarantine(&self) -> io::Result<()> {
        fs::rename(&self.path, self.path.with_extension("rejected"))
    }
}

/// Replace the file in one rename so a crash mid-write leaves the previous state intact. The
/// temporary file is created fresh and refuses a link, so a planted file cannot redirect the
/// write or keep looser permissions.
pub(crate) fn replace_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    write_private(path, &path.with_extension("tmp"), bytes, true)?;
    // The rename itself must be on disk before anything that relied on it is undone.
    if let Some(parent) = path.parent() {
        fs::File::open(parent)?.sync_all()?;
    }
    Ok(())
}

/// The same for what means nothing after the computer itself has stopped, without the wait for the
/// disk. It is there for every process that looks from here on.
pub(crate) fn replace_private_for_now(path: &Path, bytes: &[u8]) -> io::Result<()> {
    // An owner may be writing the sessions beside it at this moment, under the name above.
    let mut temporary = path.as_os_str().to_owned();
    temporary.push(".tmp");
    write_private(path, Path::new(&temporary), bytes, false)
}

fn write_private(path: &Path, temporary: &Path, bytes: &[u8], lasting: bool) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        private_directory(parent)?;
    }
    match fs::remove_file(temporary) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(temporary)?;
    let metadata = file.metadata()?;
    // SAFETY: geteuid has no preconditions.
    if metadata.uid() != unsafe { libc::geteuid() } || metadata.mode() & 0o077 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Restore state file is not private to this account",
        ));
    }
    file.write_all(bytes)?;
    if lasting {
        file.sync_all()?;
    }
    fs::rename(temporary, path)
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
    /// How long a typed launcher may take to start before it is counted as having failed.
    pub launch_wait: Duration,
    /// How often a running launcher's files are read. The server steps on every burst of output
    /// from any pane, so reading them on each step costs file opens in proportion to output.
    pub launcher_poll: Duration,
    /// How soon a restore that could not be saved is tried again.
    pub restore_retry: Duration,
    /// How often a live pane's saved age is brought up to date.
    pub age_refresh: Duration,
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
            launch_wait: Duration::from_secs(15),
            launcher_poll: Duration::from_secs(1),
            restore_retry: Duration::from_secs(2),
            age_refresh: Duration::from_secs(60 * 60),
        }
    }
}

enum Phase {
    AwaitingPrompt,
    Ready,
    Running {
        started: Instant,
        /// The wall-clock start, to compare with the time the launcher wrote its status.
        started_at: SystemTime,
        files: ScriptFiles,
        next_check: Instant,
    },
    Backoff { until: Instant },
    Finished,
}

/// What a run needs from the shell it belongs to.
pub(crate) struct ShellState<'a> {
    pub prompt_ready: bool,
    /// The shell itself, not a program it started, is in front of the terminal.
    pub foreground_idle: bool,
    /// Nothing is waiting to be written to the terminal, so a typed line cannot land in the middle
    /// of someone else's.
    pub input_idle: bool,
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
    /// The agent exited cleanly, so a restart has nothing left to resume. It names the run that
    /// was launched, which may no longer be the one that is saved.
    Completed { command: String, rearm: Option<String> },
}

struct ScriptFiles {
    script: PathBuf,
    command: PathBuf,
    status: PathBuf,
    pid: PathBuf,
}

impl ScriptFiles {
    fn remove(&self) {
        for path in [&self.script, &self.command, &self.status, &self.pid] {
            if let Err(error) = fs::remove_file(path) {
                if error.kind() != io::ErrorKind::NotFound {
                    log_error!("Could not remove a terminal restore launcher: {error}");
                }
            }
        }
    }

    fn read_status(&self) -> Option<i32> {
        fs::read_to_string(&self.status).ok()?.trim().parse().ok()
    }

    /// How long the launcher ran before it wrote its status.
    fn ran_for(&self, started_at: SystemTime) -> Option<Duration> {
        let written = fs::metadata(&self.status).ok()?.modified().ok()?;
        written.duration_since(started_at).ok()
    }

    /// `None` until the launcher has started.
    fn launcher_alive(&self) -> Option<bool> {
        let pid: libc::pid_t = fs::read_to_string(&self.pid).ok()?.trim().parse().ok()?;
        Some(!myterm_server::process_end::has_ended(pid))
    }
}

/// Where a resume stands, as reported to a client watching a restart.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ResumeState {
    Waiting,
    Resuming,
    WaitingForNetwork,
    /// The agent reported through its hook, or its launcher outlived the early failure window.
    Back,
    Failed(ResumeFailure),
}

impl ResumeState {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Waiting => "waiting",
            Self::Resuming => "resuming",
            Self::WaitingForNetwork => "waitingForNetwork",
            Self::Back => "back",
            Self::Failed(_) => "failed",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ResumeFailure {
    NoPrompt,
    NoShellIntegration,
    PaneBusy,
    FolderMissing,
    WrongFolder,
    NetworkTimeout,
    LaunchFailed,
    AgentFailed,
    Cancelled,
    /// A clean exit before the agent ever counted as back.
    Ended,
    /// The agent that ran before could not be ended, and a second one must not work beside it.
    StillRunning,
}

impl ResumeFailure {
    pub(crate) fn code(self) -> &'static str {
        match self {
            Self::NoPrompt => "noPrompt",
            Self::NoShellIntegration => "noShellIntegration",
            Self::PaneBusy => "paneBusy",
            Self::FolderMissing => "folderMissing",
            Self::WrongFolder => "wrongFolder",
            Self::NetworkTimeout => "networkTimeout",
            Self::LaunchFailed => "launchFailed",
            Self::AgentFailed => "agentFailed",
            Self::Cancelled => "cancelled",
            Self::Ended => "ended",
            Self::StillRunning => "stillRunning",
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
    rearm: Option<String>,
    phase: Phase,
    retries: usize,
    created: Instant,
    waiting_for_network_since: Option<Instant>,
    busy_since: Option<Instant>,
    offline_notice_sent: bool,
    /// A person has been at the pane, so nothing more is typed for them, retries included.
    injection_cancelled: bool,
    /// Set when the shell's startup integration is known to be absent, so no prompt will ever be
    /// announced and waiting would only delay the explanation.
    missing_integration: Option<String>,
    /// Whether a half-typed line may be waiting at the prompt, which must go before the launcher.
    clears_line: bool,
    state: ResumeState,
}

impl RestoreRun {
    pub(crate) fn new(command: String, expected_directory: Option<PathBuf>, token: String) -> Self {
        Self {
            command,
            expected_directory,
            token,
            rearm: None,
            phase: Phase::AwaitingPrompt,
            retries: 0,
            created: Instant::now(),
            waiting_for_network_since: None,
            busy_since: None,
            offline_notice_sent: false,
            injection_cancelled: false,
            missing_integration: None,
            clears_line: false,
            state: ResumeState::Waiting,
        }
    }

    pub(crate) fn state(&self) -> ResumeState {
        self.state
    }

    /// The agent's hook reported in this pane. Before the launcher is typed, or between attempts,
    /// a report cannot be from the resume, so only a running or already failed run is changed.
    pub(crate) fn agent_reported(&mut self) {
        match (&self.phase, self.state) {
            (Phase::Running { .. }, _) | (Phase::Finished, ResumeState::Failed(_)) => {
                self.state = ResumeState::Back;
            }
            _ => {}
        }
    }

    fn fail(&mut self, reason: ResumeFailure) {
        self.phase = Phase::Finished;
        self.state = ResumeState::Failed(reason);
    }

    /// Whether its command may still be typed, which then waits for what ran there before.
    pub(crate) fn has_yet_to_start(&self) -> bool {
        matches!(self.phase, Phase::AwaitingPrompt | Phase::Ready | Phase::Backoff { .. })
    }

    /// Nothing is typed, because the agent that ran here before goes on.
    pub(crate) fn blocked_by(&mut self, why: Why) -> Effect {
        self.fail(ResumeFailure::StillRunning);
        let why = match why {
            Why::Goes(Some(process)) => format!("the agent that ran here before (process {process}) could not be ended"),
            Why::Goes(None) => "the agent that ran here before could not be ended".into(),
            Why::Unproven(process) => {
                format!("an agent that may have run here before (process {process}) is still running")
            }
            Why::Unread => "it is not known whether the agent that ran here before is still running".into(),
        };
        Effect::Notice(format!(
            "{why}, so the saved command was not run. Once it has gone, run: {}",
            self.command
        ))
    }

    /// The time it was held back does not count as time without a prompt.
    pub(crate) fn held_back(&mut self) {
        if matches!(self.phase, Phase::AwaitingPrompt) {
            self.created = Instant::now();
        }
    }

    pub(crate) fn with_rearm(mut self, rearm: Option<String>) -> Self {
        self.rearm = rearm;
        self
    }

    pub(crate) fn without_integration(mut self, reason: Option<String>) -> Self {
        self.missing_integration = reason;
        self
    }

    /// For a run asked for at a prompt someone may have typed at.
    pub(crate) fn clearing_line(mut self, clears: bool) -> Self {
        self.clears_line = clears;
        self
    }

    pub(crate) fn is_finished(&self) -> bool {
        matches!(self.phase, Phase::Finished)
    }

    /// Whether `advance` could do anything now. A run that is waiting for a time to pass needs no
    /// shell state, so the server skips the checks it would otherwise make for it.
    pub(crate) fn is_due(&self, now: Instant) -> bool {
        match &self.phase {
            Phase::Running { next_check, .. } => now >= *next_check,
            Phase::Backoff { until } => now >= *until,
            // Due, so the server sees it finished and drops it.
            Phase::AwaitingPrompt | Phase::Ready | Phase::Finished => true,
        }
    }

    /// The saved command changed or was cleared. Nothing more is typed for it. An agent already
    /// running is the person's, and ending the conversation elsewhere does not end it here, so the
    /// launcher stays and its result is still recorded, without a retry.
    pub(crate) fn cancel(&mut self) {
        self.cancel_injection();
    }

    /// Stop anything not yet typed. A launcher already running is the person's to use, and its
    /// outcome is still worth recording, so it is left alone.
    pub(crate) fn cancel_injection(&mut self) {
        self.injection_cancelled = true;
        if matches!(
            self.phase,
            Phase::AwaitingPrompt | Phase::Ready | Phase::Backoff { .. }
        ) {
            if matches!(self.state, ResumeState::Back | ResumeState::Failed(_)) {
                self.phase = Phase::Finished;
            } else {
                self.fail(ResumeFailure::Cancelled);
            }
        }
    }

    pub(crate) fn advance(&mut self, shell: &ShellState<'_>, timing: &RestoreTiming) -> Vec<Effect> {
        let now = Instant::now();
        match &self.phase {
            Phase::AwaitingPrompt => {
                if let Some(reason) = &self.missing_integration {
                    let notice = format!(
                        "{reason}, so the saved command was not run. Run it when ready: {}",
                        self.command
                    );
                    self.fail(ResumeFailure::NoShellIntegration);
                    return vec![Effect::Notice(notice)];
                }
                if shell.prompt_ready {
                    self.phase = Phase::Ready;
                    return self.advance(shell, timing);
                }
                if now.duration_since(self.created) >= timing.prompt_wait {
                    self.fail(ResumeFailure::NoPrompt);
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
            Phase::Running { next_check, .. } if now < *next_check => Vec::new(),
            Phase::Running { started, started_at, files, .. } => {
                let (started, started_at) = (*started, *started_at);
                // The status is read up to a poll interval after it is written. A failure is
                // classified by when the launcher wrote it, so one just inside the early window
                // is still retried.
                let ran_for = |files: &ScriptFiles| {
                    files.ran_for(started_at).unwrap_or_else(|| started.elapsed())
                };
                if let Some(status) = files.read_status() {
                    let elapsed = ran_for(files);
                    files.remove();
                    return self.finish_attempt(status, elapsed, true, timing);
                }
                // A launcher that died, or never started, would otherwise be waited for forever.
                let alive = files.launcher_alive();
                let lost = match alive {
                    Some(alive) => !alive,
                    None => started.elapsed() >= timing.launch_wait,
                };
                if lost {
                    // It may have published its result between the read above and the check.
                    let status = files.read_status().unwrap_or(255);
                    let elapsed = ran_for(files);
                    files.remove();
                    return self.finish_attempt(status, elapsed, alive.is_some(), timing);
                }
                if alive == Some(true) && started.elapsed() >= timing.early_failure_window {
                    self.state = ResumeState::Back;
                }
                if let Phase::Running { next_check, .. } = &mut self.phase {
                    *next_check = now + timing.launcher_poll;
                }
                Vec::new()
            }
            Phase::Backoff { .. } | Phase::Finished => Vec::new(),
        }
    }

    fn finish_attempt(
        &mut self,
        status: i32,
        elapsed: Duration,
        launched: bool,
        timing: &RestoreTiming,
    ) -> Vec<Effect> {
        let outlasted = launched && elapsed >= timing.early_failure_window;
        if status == 0 {
            self.phase = Phase::Finished;
            self.state = if outlasted || self.state == ResumeState::Back {
                ResumeState::Back
            } else {
                ResumeState::Failed(ResumeFailure::Ended)
            };
            return vec![Effect::Completed {
                command: self.command.clone(),
                rearm: self.rearm.clone(),
            }];
        }
        // Someone interrupting the agent is not a failure to retry.
        if elapsed >= timing.early_failure_window || self.injection_cancelled {
            self.phase = Phase::Finished;
            if outlasted {
                self.state = ResumeState::Back;
            } else if self.state != ResumeState::Back {
                self.state = ResumeState::Failed(if self.injection_cancelled {
                    ResumeFailure::Cancelled
                } else {
                    ResumeFailure::LaunchFailed
                });
            }
            return Vec::new();
        }
        match timing.backoff.get(self.retries) {
            Some(delay) => {
                self.phase = Phase::Backoff {
                    until: Instant::now() + *delay,
                };
                self.retries += 1;
                // An agent that reported and then died early is not back while it is retried.
                self.state = ResumeState::Resuming;
                Vec::new()
            }
            None => {
                self.fail(if launched {
                    ResumeFailure::AgentFailed
                } else {
                    ResumeFailure::LaunchFailed
                });
                vec![Effect::Notice(
                    "the agent could not be resumed automatically. The shell is ready.".to_owned(),
                )]
            }
        }
    }

    fn start_or_wait(&mut self, shell: &ShellState<'_>, timing: &RestoreTiming) -> Vec<Effect> {
        let now = Instant::now();
        if !shell.foreground_idle || !shell.input_idle {
            // Something is running in front of the shell, or input is in flight, so typing would
            // go to the wrong place.
            let since = *self.busy_since.get_or_insert(now);
            if now.duration_since(since) >= timing.prompt_wait {
                self.fail(ResumeFailure::PaneBusy);
                return vec![Effect::Notice(
                    "the pane is busy, so the saved command was not run.".to_owned(),
                )];
            }
            return Vec::new();
        }
        self.busy_since = None;
        let mut physical = None;
        if let Some(expected) = self.expected_directory.clone() {
            // Resolved once. The shell's folder is compared with this, and the launcher is given
            // this, so a link retargeted in between cannot make the two disagree.
            let Ok(resolved) = expected.canonicalize() else {
                self.fail(ResumeFailure::FolderMissing);
                return vec![Effect::Notice(format!(
                    "{} cannot be resolved, so the saved command was not run.",
                    expected.display()
                ))];
            };
            if !same_directory(&resolved, process_directory(shell.pid).as_deref()) {
                self.fail(ResumeFailure::WrongFolder);
                return vec![Effect::Notice(format!(
                    "the shell is not in {}, so the saved command was not run.",
                    expected.display()
                ))];
            }
            physical = Some(resolved);
        }
        if !shell.network {
            let since = *self.waiting_for_network_since.get_or_insert(now);
            let waited = now.duration_since(since);
            self.state = ResumeState::WaitingForNetwork;
            if waited >= timing.network_expiry {
                self.fail(ResumeFailure::NetworkTimeout);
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
        self.state = ResumeState::Waiting;
        let Some(directory) = shell.scripts else {
            self.fail(ResumeFailure::LaunchFailed);
            return vec![Effect::Notice(
                "no safe place to start the saved command, so it was not run.".to_owned(),
            )];
        };
        match self.write_launcher(directory, physical.as_deref()) {
            Ok(files) => {
                // Handed to sh as an argument rather than executed, so it needs no execute bit, works
                // from a volume mounted noexec, and cannot hit a "text file busy" race with a fork
                // that still holds the file it was just written through.
                let clear = if self.clears_line { "\x15" } else { "" };
                let line = format!("{clear}/bin/sh {}\n", files.script.display()).into_bytes();
                self.phase = Phase::Running {
                    started: now,
                    started_at: SystemTime::now(),
                    files,
                    next_check: now + timing.launcher_poll,
                };
                self.state = ResumeState::Resuming;
                vec![Effect::Type(line)]
            }
            Err(error) => {
                log_error!("Could not prepare the terminal restore launcher: {error}");
                self.fail(ResumeFailure::LaunchFailed);
                vec![Effect::Notice(
                    "the saved command could not be prepared, so it was not run.".to_owned(),
                )]
            }
        }
    }

    /// The typed line is only the launcher's path, which every shell reads the same way. The
    /// launcher moves into the saved folder, runs the command in the person's own shell, and
    /// leaves the exit status in a file, so nothing shell-specific is typed. That shell's own
    /// startup files can change folders, so the command itself first checks `$PWD`, which every
    /// supported shell keeps, and refuses to run anywhere else.
    fn write_launcher(&self, directory: &Path, folder: Option<&Path>) -> io::Result<ScriptFiles> {
        let stem = directory.join(format!("run-{}-{}", self.token, self.retries));
        let text = stem.to_string_lossy();
        if !safe_path(&text) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "The launcher path cannot be typed without quoting",
            ));
        }
        let files = ScriptFiles {
            script: PathBuf::from(format!("{text}.sh")),
            command: PathBuf::from(format!("{text}.cmd")),
            status: PathBuf::from(format!("{text}.status")),
            pid: PathBuf::from(format!("{text}.pid")),
        };
        files.remove();
        let mut command = self.command.clone();
        let mut change_directory = String::new();
        if let Some(folder) = folder {
            let folder = folder.to_string_lossy();
            // Single quotes mean the same thing in every supported shell as long as the text has
            // no quote or backslash in it.
            if folder.contains(['\'', '\\']) || folder.chars().any(char::is_control) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "The saved folder cannot be checked without quoting",
                ));
            }
            // A separate statement, so it guards the whole saved command and not only its first part.
            // An absolute `pwd`, so no shell resolves it through a PATH the startup files changed,
            // and `$(...)` reads the same in sh, bash, zsh and fish 3.4 or later.
            command = format!("test \"$(/bin/pwd -P)\" = '{folder}' || exit 1; {command}");
            change_directory = format!(
                "cd -P '{folder}' 2>/dev/null || code=1\n\
                 if [ \"$code\" = 0 ] && [ \"$(pwd -P)\" != '{folder}' ]; then code=1; fi\n"
            );
        }
        create_private(&files.command, 0o600, command.as_bytes())?;
        let script = format!(
            "#!/bin/sh\n\
            stem=${{0%.sh}}\n\
            printf '%s' \"$$\" > \"$stem.pid\"\n\
            code=0\n\
            {change_directory}\
            if [ \"$code\" = 0 ]; then\n\
            \x20 command=$(cat \"$stem.cmd\")\n\
            \x20 \"${{SHELL:-/bin/sh}}\" -i -c \"$command\"\n\
            \x20 code=$?\n\
            fi\n\
            rm -f \"$stem.cmd\"\n\
            printf '%s' \"$code\" > \"$stem.status.tmp\" && mv \"$stem.status.tmp\" \"$stem.status\"\n\
            exit \"$code\"\n"
        );
        create_private(&files.script, 0o700, script.as_bytes())?;
        Ok(files)
    }
}

/// Paths typed at a prompt must read the same in every shell without quoting.
pub(crate) fn safe_path(text: &str) -> bool {
    text.bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || b"/._-".contains(&byte))
}

/// The directory for one owner's launchers. It is derived from the owner's endpoint, so another
/// owner never shares it, and its name is built from characters that need no quoting however the
/// socket's own directory is spelled, such as under "Application Support".
pub(crate) fn launcher_directory(owner_endpoint: &Path) -> PathBuf {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(owner_endpoint.as_os_str().as_encoded_bytes());
    // SAFETY: geteuid has no preconditions.
    let account = unsafe { libc::geteuid() };
    PathBuf::from(format!(
        "/private/tmp/myterm-run-{account}-{}",
        hex::encode(&digest[..8])
    ))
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

/// `resolved` is already canonical.
fn same_directory(resolved: &Path, actual: Option<&Path>) -> bool {
    actual
        .and_then(|actual| actual.canonicalize().ok())
        .is_some_and(|actual| actual == resolved)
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
                log_error!("Could not remove a stale terminal restore launcher: {error}");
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

/// The replay sequence a restored shell starts from. Each generation owns a range of 2^32
/// events, and generations only grow, so a cursor from the shell it replaces is always below it.
pub(crate) fn sequence_for_generation(generation: u64) -> u64 {
    generation.saturating_mul(1 << 32)
}

#[cfg(test)]
mod launcher_poll_tests {
    use super::*;

    fn running_run(directory: &Path, timing: &RestoreTiming) -> RestoreRun {
        let mut run = RestoreRun::new("agent --resume".to_owned(), None, "token".to_owned());
        let now = Instant::now();
        run.phase = Phase::Running {
            started: now,
            started_at: SystemTime::now(),
            files: ScriptFiles {
                script: directory.join("run.sh"),
                command: directory.join("run.command"),
                status: directory.join("run.status"),
                pid: directory.join("run.pid"),
            },
            next_check: now + timing.launcher_poll,
        };
        run
    }

    fn shell() -> ShellState<'static> {
        ShellState {
            prompt_ready: true,
            foreground_idle: true,
            input_idle: true,
            pid: std::process::id(),
            network: true,
            scripts: None,
        }
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_running_launcher_is_not_read_again_until_its_poll_interval_passes() -> io::Result<()> {
        let directory = std::env::temp_dir().join(format!("myterm-launcher-poll-{}", std::process::id()));
        fs::create_dir_all(&directory)?;
        let timing = RestoreTiming {
            launcher_poll: Duration::from_millis(300),
            ..RestoreTiming::default()
        };
        let mut run = running_run(&directory, &timing);
        let status = directory.join("run.status");
        fs::write(&status, "0\n")?;

        assert!(!run.is_due(Instant::now()));
        assert!(run.advance(&shell(), &timing).is_empty());
        assert!(status.exists(), "the status file was read before the poll interval passed");

        std::thread::sleep(timing.launcher_poll);
        assert!(run.is_due(Instant::now()));
        let effects = run.advance(&shell(), &timing);
        assert!(matches!(effects.as_slice(), [Effect::Completed { .. }]));
        assert!(!status.exists());
        assert!(run.is_finished());
        let _ = fs::remove_dir_all(&directory);
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_running_launcher_that_has_not_finished_waits_a_full_interval_before_the_next_read() -> io::Result<()> {
        let directory = std::env::temp_dir().join(format!("myterm-launcher-wait-{}", std::process::id()));
        fs::create_dir_all(&directory)?;
        let timing = RestoreTiming {
            launcher_poll: Duration::from_millis(200),
            ..RestoreTiming::default()
        };
        let mut run = running_run(&directory, &timing);
        // A live launcher: this test process stands in for it.
        fs::write(directory.join("run.pid"), format!("{}\n", std::process::id()))?;

        std::thread::sleep(timing.launcher_poll);
        assert!(run.advance(&shell(), &timing).is_empty());
        assert!(!run.is_due(Instant::now()), "a check that found nothing did not wait for the next interval");
        let _ = fs::remove_dir_all(&directory);
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_failure_is_classified_by_when_the_launcher_wrote_it_not_when_it_was_read() -> io::Result<()> {
        let directory = std::env::temp_dir().join(format!("myterm-launcher-written-{}", std::process::id()));
        fs::create_dir_all(&directory)?;
        let timing = RestoreTiming {
            launcher_poll: Duration::ZERO,
            ..RestoreTiming::default()
        };
        for (ran_for, retried) in [(Duration::from_secs(29), true), (Duration::from_secs(31), false)] {
            let mut run = running_run(&directory, &timing);
            // Read well after the early window, as a slow poll would.
            let read_after = timing.early_failure_window + Duration::from_secs(5);
            let started_at = SystemTime::now() - read_after;
            if let Phase::Running { started, started_at: at, .. } = &mut run.phase {
                *started = Instant::now() - read_after; // not-a-wait: sets the start time by hand
                *at = started_at;
            }
            let status = directory.join("run.status");
            fs::write(&status, "1\n")?;
            fs::File::options().write(true).open(&status)?.set_modified(started_at + ran_for)?;

            assert!(run.advance(&shell(), &timing).is_empty());
            assert_eq!(!run.is_finished(), retried, "a failure after {ran_for:?}");
        }
        let _ = fs::remove_dir_all(&directory);
        Ok(())
    }
}
