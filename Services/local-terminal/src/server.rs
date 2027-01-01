use crate::checkpoint_stream::{
    LiveTerminalState, SnapshotDelivery, REPLAY_GAP, REPLAY_GEOMETRY, REPLAY_OUTPUT,
};
use crate::leftover::{self, Before, Known, Leaving, Leftover, Shells, BY_OWNER};
use crate::ledger::Seen;
use crate::line::WholeLine;
use crate::permissions;
use crate::restore::{
    self, Adoption, Effect, NotKept, RestoreRun, RestoreStore, RestoreTiming, ResumeFailure, ResumeState,
    SavedSession, ShellState,
};
use crate::launch_options::without_missing_plugins;
use crate::resume_command::{self, Report, ResumeCommand, Unresumable};
use crate::screen::SavedScreen;
use crate::shell_integration::ShellIntegration;
use crate::session::{check, LaunchOptions, Session, SessionTable, Shell, StoppingShell};
use crate::socket::PeerEvents;
#[cfg(test)]
use crate::socket::Socket;
use myterm_terminal_state::{Geometry, MAXIMUM_CHECKPOINT_BYTES};
use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
#[cfg(test)]
use std::path::Path;
use std::time::{Duration, Instant};

const MAX_SESSIONS: usize = 128;
/// How often the agents of all sessions are looked at, which reads a little of each process.
const FOLLOW_AGENTS: Duration = Duration::from_millis(500);
pub(crate) const MAX_CONNECTIONS: usize = 256;
const FD_HEADROOM: usize = 32;
/// Enough open files for a full server: a PTY for each session, a socket and a kqueue for
/// each connection, and the headroom the descriptor budget keeps back.
pub(crate) const FILE_LIMIT: libc::rlim_t = (MAX_SESSIONS
    + 2 * MAX_CONNECTIONS
    + FD_HEADROOM
    // What a frontend holds back for its relay lanes, so that terminals keep their number.
    + 4 * crate::relay_ingress::MAX_RELAY_LANES
    + 16) as libc::rlim_t;
const ACCEPT_BACKOFF: Duration = Duration::from_millis(250);
const MAX_USED_IDENTIFIERS: usize = 65_536;
pub(crate) const MAX_FRAME: usize = 65_536;
const MAX_QUEUE: usize = 256 * 1024;
const MAX_SNAPSHOT_BYTES: usize = 2 * MAXIMUM_CHECKPOINT_BYTES;
const MAX_PENDING_REPLIES: usize = 256 * 1024;
const CHECKPOINT_TIMEOUT: Duration = Duration::from_secs(15);
const CONTROL_RESERVE: usize = 512;
const READ_SIZE: usize = 16 * 1024;
pub(crate) const HEADER_SIZE: usize = 5;
const INPUT_CLOSE_DRAIN: Duration = Duration::from_secs(3);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
const START: u8 = 1;
const ATTACH: u8 = 2;
const INPUT: u8 = 3;
const RESIZE: u8 = 4;
const LAUNCH: u8 = 5;
const VIEW_ATTACH: u8 = 6;
const TAKE_CONTROL: u8 = 7;
const RELEASE_CONTROL: u8 = 8;
const STOP: u8 = 9;
const DETACH: u8 = 10;
const CHECKPOINT_LAUNCH: u8 = 11;
const CHECKPOINT_ATTACH: u8 = 12;
const CHECKPOINT_APPLIED: u8 = 13;
const STOP_SESSION: u8 = 14;
const QUERY_CONTROL: u8 = 15;
const CAPABILITIES: u8 = 16;
const REPLAY_LAUNCH: u8 = 17;
const REPLAY_ATTACH: u8 = 18;
const RESUME: u8 = 19;
const LIST_SESSIONS: u8 = 20;
const SESSION_DETAILS: u8 = 50;
const PERMISSION_STATUS: u8 = 22;
const RESTART_SERVER: u8 = 23;
const SET_RESTORE: u8 = 21;
/// Only a frontend sends this, to the owner that is to bring back a session another one let go.
pub(crate) const ADOPT: u8 = 51;
/// Only a frontend sends this, with the sessions it wants to know it of. No client can, because the
/// frontend answers this kind itself.
pub(crate) const LINES: u8 = 52;
/// Said instead of "no such session" while saved panes are waiting to be restored.
pub(crate) const NO_SESSION: &str = "No live terminal session matches this identifier";
pub(crate) const RESTORE_UNAVAILABLE: &str = "Terminal restore is unavailable. Try again shortly.";
const REPLAY_CAPABILITY: &[u8] = b"terminal-replay-v1";
pub(crate) fn valid_relay_request(kind: u8, payload: &[u8], client: &[u8; 16]) -> bool {
    match (kind, payload.len()) {
        (VIEW_ATTACH | CHECKPOINT_ATTACH | REPLAY_ATTACH | QUERY_CONTROL, 32) | (RESUME, 40) => {
            &payload[16..32] == client && client.iter().any(|byte| *byte != 0)
        }
        // The restart is the caller's own request, so it carries the id the relay vouched for.
        // A launch or a stop names the client it is for, which must be the one the relay vouched
        // for, as for an attach.
        (LAUNCH | CHECKPOINT_LAUNCH | REPLAY_LAUNCH, 32..) | (STOP_SESSION, 56) => {
            &payload[16..32] == client && client.iter().any(|byte| *byte != 0)
        }
        (SESSION_DETAILS, 0 | 16) => true,
        (RESTART_SERVER, length) if length > 16 => {
            &payload[..16] == client && client.iter().any(|byte| *byte != 0)
        }
        (CAPABILITIES, _) => payload == REPLAY_CAPABILITY,
        (LIST_SESSIONS, 0 | 16)
        | (RESIZE, 4 | 8)
        | (TAKE_CONTROL | RELEASE_CONTROL, 24)
        | (DETACH, 0)
        | (CHECKPOINT_APPLIED, 8) => true,
        (INPUT, length) => length > 0,
        _ => false,
    }
}

const READY: u8 = 0x81;
const OUTPUT: u8 = 0x82;
const END: u8 = 0x83;
const CONTROL: u8 = 0x84;
const CONTROL_REJECTED: u8 = 0x85;
const GEOMETRY: u8 = 0x88;
const CAPABILITIES_REPLY: u8 = 0x89;
const SESSION_LIST: u8 = 0x8a;
const RESTART_STATUS: u8 = 0x8d;
const PERMISSION_STATUS_REPLY: u8 = 0x90;
const OUTPUT_BEHIND: u8 = 0x91;
pub(crate) const ADOPTED: u8 = 0x92;
pub(crate) const LINES_REPLY: u8 = 0x94;
const SEQUENCED_VIEW_FLAG: u8 = 0x02;
const SESSION_PAGE_SIZE: usize = 128;
const SESSION_DETAILS_REPLY: u8 = 0xa0;
/// Leaves room in a frame for the reply around the entries.
const SESSION_DETAILS_LIMIT: usize = MAX_FRAME - 64;
const SEQUENCE_SIZE: usize = 8;
const GEOMETRY_FRAME_SIZE: usize = HEADER_SIZE + 4;
const CONTROL_FRAME_SIZE: usize = HEADER_SIZE + 25;

type Identifier = [u8; 16];
const NO_OWNER: Identifier = [0; 16];

/// Whether what was typed in a session and not sent would be lost with it.
#[derive(serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SessionLine {
    pub id: Identifier,
    /// Of the shell, when it is in front.
    pub empty_prompt: bool,
    /// Of the agent, when one is.
    pub empty_agent: bool,
    /// The shell said that it began something, and not that it is back.
    #[serde(default)]
    pub running: bool,
    /// The session the agent reports for.
    pub agent: Option<String>,
}

/// How long a server that ends waits for shells it has killed.
const KILLED_SHELL_LIMIT: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 10 });

pub struct Server {
    #[cfg(test)]
    socket: Option<TestSocket>,
    shell: Shell,
    sessions: HashMap<Identifier, ManagedSession>,
    used_identifiers: HashMap<Identifier, Option<EndedSession>>,
    connections: BTreeMap<RawFd, Connection>,
    stopping_shells: Vec<StoppingShell>,
    descriptor_budget: usize,
    accept_retry_at: Option<Instant>,
    restore: Option<RestoreState>,
    restore_timing: RestoreTiming,
    agents_followed: Instant,
    network_available: Box<dyn Fn() -> bool + Send>,
    network_checked: Option<(Instant, bool)>,
    /// Saved panes that could not be restored yet. Clients are told to wait, not that the shell
    /// is gone, so none of them starts a replacement for a conversation that will return.
    unavailable: std::collections::HashSet<Identifier>,
    session_limit: usize,
    /// Resumes whose session is not running: never restored, or gone since. A restart is still
    /// owed an answer for them.
    lost_resumes: BTreeMap<Identifier, ResumeState>,
    restore_retry_at: Option<Instant>,
    run_directory: Option<std::path::PathBuf>,
    /// For the shells that a client on another device asks for.
    integration: Option<ShellIntegration>,
    restart: RestartPhase,
    restart_grace: Duration,
    /// When the agents were first seen all idle while a restart waits, so a report that has not
    /// been read yet cannot start it.
    restart_idle_since: Option<Instant>,
    /// Why the last restart was withdrawn, until the next request for one.
    restart_error: Option<String>,
}

/// A restart waits only in memory: an owner that goes away has restarted in effect.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum RestartPhase {
    #[default]
    None,
    /// Agents are still working, or asking for input, and a restart would interrupt them.
    Waiting,
    /// Due. The owner loop stops the shells and exits.
    Restarting,
}

impl RestartPhase {
    fn name(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Waiting => "waiting",
            Self::Restarting => "restarting",
        }
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct RestartRequest {
    action: String,
    /// The owner the client believes it is talking to. A request meant for an owner that has since
    /// restarted must not restart its replacement.
    #[serde(default, rename = "ownerPid")]
    owner_pid: Option<u32>,
}

/// What a restart did to the shells, for the owner's log.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct RestartReport {
    pub busy_agents: usize,
    pub stopped: usize,
    pub forced: usize,
    pub abandoned: usize,
}

/// How long shells get to leave after a hangup before a restart kills them. Longer than a
/// normal stop, because agents save their conversation on the way out.
const RESTART_SHELL_GRACE: Duration = Duration::from_secs(10);
const RESTART_REQUEST_LIMIT: usize = 16 + 1024;
/// Agents must stay idle this long before a waiting restart goes ahead. Requests are read before
/// terminal output in a pass, and a turn that just began can still be in the pipe.
const RESTART_IDLE_HOLD: Duration = Duration::from_secs(1);
/// How long queued replies get to reach their clients before the shells are stopped.
const RESTART_REPLY_FLUSH: Duration = Duration::from_secs(1);

struct RestoreState {
    store: RestoreStore,
    saved: BTreeMap<Identifier, SavedSession>,
    forgotten: Vec<Identifier>,
    dirty: bool,
    next_generation: u64,
    last_age_refresh: Instant,
    /// As it is on disk, or was tried to be.
    not_kept: NotKept,
    /// The shells of each session as they are on disk, with the ones it had before for as long as
    /// something may be left of them.
    shells: Shells,
    /// The same of sessions that are not here yet, and of which something goes on.
    carried: Shells,
    /// Where an earlier build kept its specs, which only survived the owner, not a restart.
    legacy: Option<RestoreStore>,
}


struct EndedSession {
    reason: String,
    final_sequence: Option<u64>,
}

#[cfg(test)]
struct TestSocket {
    socket: Socket,
    authenticate: Box<dyn Fn(&UnixStream) -> io::Result<()> + Send>,
}

impl Server {
    #[cfg(test)]
    pub fn bind(
        path: &Path,
        authenticate: impl Fn(&UnixStream) -> io::Result<()> + Send + 'static,
        shell: Shell,
    ) -> io::Result<Self> {
        let mut server = Self::new(shell)?;
        server.socket = Some(TestSocket {
            socket: Socket::bind(path)?,
            authenticate: Box::new(authenticate),
        });
        Ok(server)
    }

    pub fn new(shell: Shell) -> io::Result<Self> {
        Ok(Self {
            descriptor_budget: descriptor_budget()?,
            #[cfg(test)]
            socket: None,
            shell,
            sessions: HashMap::new(),
            used_identifiers: HashMap::new(),
            connections: BTreeMap::new(),
            stopping_shells: Vec::new(),
            accept_retry_at: None,
            restore: None,
            restore_timing: RestoreTiming::default(),
            agents_followed: Instant::now(),
            network_available: Box::new(restore::network_available),
            network_checked: None,
            unavailable: std::collections::HashSet::new(),
            session_limit: MAX_SESSIONS,
            lost_resumes: BTreeMap::new(),
            restore_retry_at: None,
            run_directory: None,
            integration: None,
            restart: RestartPhase::None,
            restart_grace: RESTART_SHELL_GRACE,
            restart_idle_since: None,
            restart_error: None,
        })
    }

    #[cfg(test)]
    pub fn with_restart_grace(mut self, grace: Duration) -> Self {
        self.restart_grace = grace;
        self
    }

    #[cfg(test)]
    pub fn fail_next_restore_loads(&self, count: u32) {
        if let Some(restore) = &self.restore {
            restore.store.fail_next_loads(count);
        }
    }

    #[cfg(test)]
    pub fn with_session_limit(mut self, limit: usize) -> Self {
        self.session_limit = limit;
        self
    }

    #[cfg(test)]
    pub fn with_restore_timing(mut self, timing: RestoreTiming) -> Self {
        self.restore_timing = timing;
        self
    }

    #[cfg(test)]
    pub fn with_network_check(mut self, check: impl Fn() -> bool + Send + 'static) -> Self {
        self.network_available = Box::new(check);
        self
    }

    /// Keep launch specs on disk so the shells can be brought back after the owner is lost.
    pub fn with_restore_store(mut self, path: std::path::PathBuf) -> Self {
        self.restore = Some(RestoreState {
            store: RestoreStore::new(path),
            saved: BTreeMap::new(),
            forgotten: Vec::new(),
            dirty: false,
            next_generation: 1,
            last_age_refresh: Instant::now(),
            not_kept: NotKept::new(),
            shells: Shells::new(),
            carried: Shells::new(),
            legacy: None,
        });
        self
    }

    /// Goes on with the saved panes under another name. It is one rename, so no pane is ever in
    /// both files, whenever this process ends. Nothing may be saved under the other name.
    pub fn keep_saved_sessions_in(&mut self, path: std::path::PathBuf) -> io::Result<()> {
        if !self.unavailable.is_empty() {
            return Err(io::Error::other("Saved terminal sessions are still waited for"));
        }
        if let Some(restore) = &mut self.restore {
            restore.dirty = true;
        }
        self.persist_now()?;
        let Some(restore) = &mut self.restore else {
            return Err(io::Error::other("This owner saves no terminal sessions"));
        };
        // Written under the new name first. Whoever reads them reads every name.
        leftover::save(&path, BY_OWNER, &restore.shells)?;
        let before = restore.store.path().to_owned();
        std::fs::rename(&before, &path)?;
        restore.store = RestoreStore::new(path);
        if let Err(error) = std::fs::remove_file(leftover::path(&before, BY_OWNER)) {
            log_error!("Could not remove an earlier list of shells: {error}");
        }
        if let Some(directory) = restore.store.path().parent() {
            // The name is in use by now, and every later save writes the folder out again.
            if let Err(error) = std::fs::File::open(directory).and_then(|directory| directory.sync_all()) {
                log_error!("Could not write out the folder of the saved terminal sessions: {error}");
            }
        }
        Ok(())
    }

    /// Specs saved beside the socket by an earlier build are moved to the durable store once.
    pub fn with_legacy_restore_file(mut self, path: std::path::PathBuf) -> Self {
        if let Some(restore) = &mut self.restore {
            restore.legacy = Some(RestoreStore::new(path));
        }
        self
    }

    /// Where resume launchers are written. The path is typed at a prompt, so it must need no
    /// quoting; a directory that does leaves the resume unrun, with a notice.
    pub fn with_run_directory(mut self, directory: std::path::PathBuf) -> Self {
        // The directory is this owner's alone, and other accounts must not be able to place a
        // launcher in it.
        match restore::private_directory(&directory) {
            Ok(()) => {
                restore::remove_stale_launchers(&directory);
                let home = self.shell.home().map(Into::into);
                match ShellIntegration::install(&ShellIntegration::parent(&directory), home) {
                    Ok(integration) => self.integration = Some(integration),
                    Err(error) => log_error!(
                        "Shells started from other devices have no agent status and resume nothing: {error}"
                    ),
                }
                self.run_directory = Some(directory);
            }
            Err(error) => log_error!("Resume launchers are unavailable: {error}"),
        }
        self
    }

    fn with_integration(&self, options: LaunchOptions, id: Identifier) -> LaunchOptions {
        match &self.integration {
            Some(integration) => options.with_integration(session_text(id), integration),
            None => options,
        }
    }

    /// Start a shell for every saved spec whose shell is gone. Runs once, before clients are
    /// accepted, so a client that attaches afterwards finds the shell already running.
    pub fn restore_saved_sessions(&mut self) {
        let Some(restore) = &mut self.restore else {
            return;
        };
        let mut migrated = false;
        let (mut generation, mut specs) = match restore.store.load() {
            Ok(loaded) => loaded,
            Err(error) => {
                log_error!("Could not read saved terminal sessions: {error}");
                if self.unavailable.is_empty() {
                    if let Err(error) = restore.store.quarantine() {
                        log_error!("Could not set aside unreadable terminal restore state: {error}");
                    }
                } else {
                    // Panes are waiting on this file. Setting it aside would lose them, so the
                    // read is tried again, and they stay unavailable meanwhile.
                    self.restore_retry_at = Some(Instant::now() + self.restore_timing.restore_retry);
                }
                return;
            }
        };
        restore.next_generation = generation;
        restore.not_kept = restore.store.load_not_kept().unwrap_or_else(|error| {
            log_error!("Could not read what resumed agents lose: {error}");
            NotKept::new()
        });
        if !restore.store.exists() {
            if let Some(legacy) = &restore.legacy {
                match legacy.load() {
                    Ok((older_generation, older)) => {
                        migrated = !older.is_empty();
                        specs = older;
                        // Ranges the earlier build handed out stay spent.
                        generation = generation.max(older_generation);
                        restore.next_generation = generation;
                    }
                    Err(error) => log_error!("Could not read earlier saved terminal sessions: {error}"),
                }
            }
        }
        let before = self.shells_before();
        let Some(restore) = &mut self.restore else {
            return;
        };
        for (session, earlier) in leftover::with_something_left(&before.shells) {
            restore.carried.entry(session).or_default().add(&earlier);
        }
        if before.incomplete {
            // Kept with each session, because this owner's own list is written again after this.
            for id in specs.iter().filter_map(|spec| spec.session().ok()) {
                restore.carried.entry(leftover::key(&id)).or_default().add(&Before::unread());
            }
        }
        // Panes the app closed while this owner was not running must stay closed. The markers
        // stay until the specs without them are saved, so a crash cannot undo the close.
        let closed = restore.store.closed_ids();
        specs.retain(|spec| spec.session().is_ok_and(|id| !closed.contains(&id)));
        // A pane kept from an earlier failed attempt, closed since, must not be written back.
        for id in &closed {
            restore.saved.remove(id);
            self.unavailable.remove(id);
        }
        // Whatever this attempt does not start or keep waiting is dropped, so a pane that expired
        // while it waited cannot be written back from an earlier attempt's copy.
        for spec in &specs {
            if let Ok(id) = spec.session() {
                if !self.sessions.contains_key(&id) {
                    restore.saved.remove(&id);
                }
            }
        }
        // What was on disk, kept so a restore that cannot be saved leaves it exactly as it was.
        let originals = specs.clone();
        // Specs that are expired or cannot start are dropped by the rewrite that follows.
        restore.dirty = true;
        let mut restored = Vec::new();
        let mut waiting_for_room = Vec::new();
        for spec in specs {
            let id = spec.session().ok();
            // A pane that has to wait for room is neither dropped from the saved state nor
            // reported missing, and the retry stays armed until it has had its turn.
            if let Some(id) = id {
                let startable = !spec.is_expired()
                    && !self.sessions.contains_key(&id)
                    && !self.used_identifiers.contains_key(&id);
                if startable && self.sessions.len() + self.stopping_shells.len() >= self.session_limit {
                    waiting_for_room.push(id);
                    if let Some(restore) = &mut self.restore {
                        restore.saved.insert(id, spec);
                    }
                    continue;
                }
            }
            // A shell that was already live, such as a pane opened since the last attempt, is not
            // this attempt's to stop or to roll back.
            let existed = id.is_some_and(|id| self.sessions.contains_key(&id));
            let resumes = spec.command().is_some();
            if let Err(error) = self.restore_one(spec, None, &before) {
                log_error!("Could not restore a saved terminal session: {error}");
                if let Some(id) = id.filter(|_| resumes) {
                    self.lose_resume(id, ResumeState::Failed(ResumeFailure::LaunchFailed));
                }
            }
            if !existed {
                restored.extend(id.filter(|id| self.sessions.contains_key(id)));
            }
        }
        // The generations just handed out must be on disk before any client can attach to the
        // ranges they own. A failure is tried again on a later turn of the event loop, never by
        // waiting here.
        match self.persist_now() {
            Ok(()) => {
                self.unavailable = waiting_for_room.iter().copied().collect();
                self.restore_retry_at = (!waiting_for_room.is_empty())
                    .then(|| Instant::now() + self.restore_timing.restore_retry);
                if let Some(restore) = &self.restore {
                    restore.store.remove_closed(&closed);
                    if migrated {
                        if let Some(legacy) = &restore.legacy {
                            if let Err(error) = std::fs::remove_file(legacy.path()) {
                                log_error!("Could not remove earlier saved terminal sessions: {error}");
                            }
                        }
                    }
                }
            }
            Err(error) => {
                log_error!("Could not save restored terminal sessions, so none are served yet: {error}");
                for id in &restored {
                    if let Some(session) = self.sessions.remove(id) {
                        self.stopping_shells.push(session.pty.begin_stop());
                    }
                    self.used_identifiers.remove(id);
                }
                // Back to what the disk holds, so nothing half-restored is ever written, and
                // clients are told the panes are coming back instead of that they are gone.
                if let Some(restore) = &mut self.restore {
                    restore.next_generation = generation;
                    for spec in originals {
                        let Ok(id) = spec.session() else { continue };
                        // Panes that are live right now keep their own saved state, including
                        // anything changed since the file was read.
                        if !self.sessions.contains_key(&id) {
                            self.unavailable.insert(id);
                            restore.saved.insert(id, spec);
                        }
                    }
                }
                self.restore_retry_at = Some(Instant::now() + self.restore_timing.restore_retry);
            }
        }
    }

    /// The age limit is meant to find abandoned panes. A pane that is still running is not one, so
    /// its saved age follows the session for as long as it lives, however long the owner has been up.
    fn refresh_saved_ages(&mut self) {
        let Some(restore) = &mut self.restore else {
            return;
        };
        if restore.last_age_refresh.elapsed() < self.restore_timing.age_refresh {
            return;
        }
        restore.last_age_refresh = Instant::now();
        for id in self.sessions.keys() {
            if let Some(spec) = restore.saved.get_mut(id) {
                spec.touch();
                restore.dirty = true;
            }
        }
    }

    fn retry_restore_if_due(&mut self) {
        if self.restore_retry_at.is_some_and(|at| Instant::now() >= at) {
            self.restore_retry_at = None;
            self.restore_saved_sessions();
        }
    }

    fn restore_one(
        &mut self,
        mut spec: SavedSession,
        screen: Option<SavedScreen>,
        before: &Known,
    ) -> io::Result<()> {
        let id = spec.session()?;
        let client = spec.client()?;
        if spec.is_expired()
            || self.sessions.contains_key(&id)
            || self.used_identifiers.contains_key(&id)
        {
            return Ok(());
        }
        if self.sessions.len() + self.stopping_shells.len() >= self.session_limit {
            return Err(io::Error::other("Local terminal session limit reached"));
        }
        if let Some(screen) = screen.as_ref().filter(|_| spec.checkpoint()) {
            spec.set_geometry(screen.geometry);
        }
        let Some(options) = spec.restart_options()? else {
            // The folder is gone, so neither a bare shell nor a resumed conversation belongs
            // there. Leaving the pane to its client keeps the choice with the person.
            if spec.command().is_some() {
                self.lose_resume(id, ResumeState::Failed(ResumeFailure::FolderMissing));
            }
            return Ok(());
        };
        // The shell's startup integration announces its first prompt with this token. That
        // announcement is the only proof the shell is ready for input.
        spec.sanitize();
        let mut not_kept = self
            .restore
            .as_ref()
            .and_then(|restore| restore.not_kept.get(&hex_token(&id)).cloned())
            .unwrap_or_default();
        let (without, missing) =
            spec.command().map(without_missing_plugins).unwrap_or_default();
        if missing {
            not_kept.insert(Unresumable::PluginMissing.code().to_owned());
            let directory = spec.directory();
            spec.set_restore(Some(without), directory, None);
        }
        let generation = match &mut self.restore {
            Some(restore) => {
                let generation = restore.next_generation;
                restore.next_generation += 1;
                generation
            }
            None => 1,
        };
        let options = options.with_startup_token(&startup_token());
        let readiness = options.readiness_marker().map(ShellReadiness::new);
        let mut state = options
            .checkpoint_settings(spec.checkpoint())?
            .map(|(geometry, scrollback)| {
                LiveTerminalState::starting_after(
                    geometry,
                    scrollback,
                    restore::sequence_for_generation(generation),
                )
            })
            .transpose()?;
        if let (Some(state), Some(screen)) = (&mut state, &screen) {
            state.show(&screen.output)?;
        }
        let resume_off = resume_off(&options);
        let pane = pane_of(&options, id);
        let pty = self.shell.start(self.with_integration(options, id))?;
        let missing = spec.missing_integration_with(self.shell.executable(), self.integration.as_ref());
        let restore_run = spec.command().map(|command| {
            RestoreRun::new(command.to_owned(), spec.expected_directory(), hex_token(&id))
                .with_rearm(spec.command_rearm())
                .without_integration(missing)
        });
        // A retry after a failed save restores again, so an earlier answer no longer applies.
        self.lost_resumes.remove(&id);
        let resume = restore_run.as_ref().map(RestoreRun::state);
        let leftover = self.leftover_of(&id, pane, before, before.incomplete);
        self.sessions.insert(
            id,
            ManagedSession {
                shell: seen_shell(&pty),
                leftover,
                resume,
                last_output: Instant::now(),
                line: WholeLine::default(),
                controller: Controller::new(Some(client)),
                pending_input: VecDeque::new(),
                reply_overflow_logged: false,
                state,
                readiness,
                agent: AgentActivityScanner::proving(pty.report_key.clone()),
                resume_command: ResumeCommand::new(resume_off, not_kept),
                pty,
                restore_ran: restore_run.is_some(),
                restore_run,
                restore_revision: 0,
                injection: VecDeque::new(),
                injection_partial: false,
                user_input_seen: false,
            },
        );
        self.used_identifiers.insert(id, None);
        spec.touch();
        if let Some(restore) = &mut self.restore {
            restore.saved.insert(id, spec);
        }
        Ok(())
    }

    /// Write changes made since the last call. Shutdown is when shells die in bulk, and those
    /// endings are not decisions to forget the sessions, so a stopping owner drops them.
    pub fn persist_restore_state(&mut self, owner_running: bool) {
        if !owner_running {
            if let Some(restore) = &mut self.restore {
                restore.forgotten.clear();
            }
        }
        if let Err(error) = self.persist_now() {
            log_error!("Could not save terminal restore state: {error}");
        }
    }

    /// Changes that a client is told about must be on disk first, so an acknowledgement is never
    /// followed by a restart that undoes it.
    fn persist_now(&mut self) -> io::Result<()> {
        let Some(restore) = &mut self.restore else {
            return Ok(());
        };
        for id in std::mem::take(&mut restore.forgotten) {
            restore.dirty |= restore.saved.remove(&id).is_some();
        }
        if restore.dirty {
            Self::save_shells(&self.sessions, restore)?;
            restore.store.save(restore.next_generation, &restore.saved)?;
            restore.dirty = false;
        }
        Ok(())
    }

    /// Before the sessions themselves, so that no saved command is ever without the shell it may
    /// run in.
    fn save_shells(
        sessions: &HashMap<Identifier, ManagedSession>,
        restore: &mut RestoreState,
    ) -> io::Result<()> {
        let mut shells = restore.carried.clone();
        for (id, session) in sessions {
            let mut before = session.leftover.as_ref().map(Leftover::before).cloned().unwrap_or_default();
            if let Some(shell) = session.shell {
                before.see(shell);
            }
            shells.insert(leftover::key(id), before);
        }
        if shells != restore.shells {
            leftover::save(restore.store.path(), BY_OWNER, &shells)?;
            restore.shells = shells;
        }
        Ok(())
    }

    /// What the session ran in before, whoever had it then.
    fn leftover_of(&self, id: &Identifier, pane: String, known: &Known, incomplete: bool) -> Option<Leftover> {
        let key = leftover::key(id);
        let carried = self.restore.as_ref().and_then(|restore| restore.carried.get(&key));
        let mut before = if incomplete { Before::unread() } else { Before::default() };
        known.shells.get(&key).into_iter().chain(carried).for_each(|each| before.add(each));
        Leftover::of(before, pane)
    }

    /// The shells that every owner of this folder wrote down.
    fn shells_before(&self) -> Known {
        let directory = self.restore.as_ref().and_then(|restore| restore.store.path().parent());
        directory.map_or_else(Known::default, leftover::load)
    }

    /// For endings that the owner only observes, such as a shell exiting. They are queued, so a
    /// shutdown that kills every shell can drop them without forgetting any pane.
    fn forget_saved_session(&mut self, id: Identifier) {
        if let Some(restore) = &mut self.restore {
            restore.forgotten.push(id);
        }
    }

    /// For endings a client asked for. Nothing queued, nothing a shutdown can undo.
    fn remove_saved_session(&mut self, id: Identifier) {
        if let Some(restore) = &mut self.restore {
            restore.dirty |= restore.saved.remove(&id).is_some();
        }
    }

    fn network_satisfied(&mut self) -> bool {
        let poll = self.restore_timing.network_poll;
        if let Some((at, value)) = self.network_checked {
            if at.elapsed() < poll {
                return value;
            }
        }
        let value = (self.network_available)();
        self.network_checked = Some((Instant::now(), value));
        value
    }

    /// Keeps the command of each agent that no app speaks for.
    fn follow_agents(&mut self) {
        let Some(restore) = &mut self.restore else {
            return;
        };
        if self.agents_followed.elapsed() < FOLLOW_AGENTS {
            return;
        }
        self.agents_followed = Instant::now();
        for (id, session) in &mut self.sessions {
            if let Some(saved) = restore.saved.get_mut(id) {
                let resuming = session.restore_run.is_some();
                restore.dirty |= session.resume_command.follow(saved, resuming);
            }
        }
        let not_kept: NotKept = self
            .sessions
            .iter()
            .map(|(id, session)| (hex_token(id), session.resume_command.to_remember()))
            .filter(|(_, codes)| !codes.is_empty())
            .collect();
        if not_kept != restore.not_kept {
            if let Err(error) = restore.store.save_not_kept(&not_kept) {
                log_error!("Could not save what resumed agents lose: {error}");
            }
            restore.not_kept = not_kept;
        }
    }

    fn advance_restore_runs(&mut self) {
        self.follow_agents();
        let now = Instant::now();
        let due: Vec<Identifier> = self
            .sessions
            .iter()
            .filter(|(_, session)| session.restore_run.as_ref().is_some_and(|run| run.is_due(now)))
            .map(|(id, _)| *id)
            .collect();
        if due.is_empty() {
            return;
        }
        let network = self.network_satisfied();
        let timing = self.restore_timing.clone();
        let scripts = self.run_directory.clone();
        let mut table = None;
        for id in due {
            let Some(mut session) = self.sessions.remove(&id) else {
                continue;
            };
            let mut notices = Vec::new();
            let mut held_back = false;
            if let (Some(run), Some(leftover)) = (&mut session.restore_run, &mut session.leftover) {
                if run.has_yet_to_start() {
                    match leftover.advance(&mut table) {
                        Leaving::Gone => {
                            session.leftover = None;
                            if let Some(restore) = &mut self.restore {
                                restore.carried.remove(&leftover::key(&id));
                                restore.dirty = true;
                            }
                        }
                        Leaving::Wait => {
                            run.held_back();
                            held_back = true;
                        }
                        Leaving::Stays(why) => {
                            if let Effect::Notice(text) = run.blocked_by(why) {
                                notices.push(text);
                            }
                        }
                    }
                }
            }
            let mut completed = None;
            let mut drop_injection = false;
            let foreground_idle = shell_is_foreground(&session);
            let input_idle = session.pending_input.is_empty() && session.injection.is_empty();
            if let Some(run) = session.restore_run.as_mut().filter(|_| !held_back) {
                let shell = ShellState {
                    prompt_ready: session
                        .readiness
                        .as_ref()
                        .is_some_and(ShellReadiness::complete),
                    foreground_idle,
                    input_idle,
                    pid: session.pty.child.id(),
                    network,
                    scripts: scripts.as_deref(),
                };
                for effect in run.advance(&shell, &timing) {
                    match effect {
                        Effect::Type(bytes) => {
                            // Written at once, in the step that checked the pane, so nothing a
                            // person types can slip in between the check and the line.
                            let total = bytes.len();
                            session.injection.extend(bytes);
                            if let Err(error) = flush(&mut session.injection, &mut session.pty.master) {
                                log_error!("Could not type the saved command: {error}");
                                drop_injection = true;
                            } else {
                                session.injection_partial =
                                    !session.injection.is_empty() && session.injection.len() < total;
                            }
                        }
                        Effect::Notice(text) => notices.push(text),
                        Effect::Completed { command, rearm } => completed = Some((command, rearm)),
                    }
                }
            }
            session.record_resume(id);
            if session
                .restore_run
                .as_ref()
                .is_some_and(RestoreRun::is_finished)
            {
                session.restore_run = None;
            }
            if drop_injection {
                session.cancel_injection_buffer();
            }
            // A notice is output the pane draws, not input the shell reads, so it can never end
            // up as text in whatever program is in front.
            for text in notices {
                let line = format!("\r\n\x1b[33mMyTerm: {text}\x1b[0m\r\n");
                if let Err(error) = self.publish_output(id, &mut session, line.as_bytes()) {
                    log_error!("Could not show a terminal restore notice: {error}");
                }
            }
            if let Some((command, rearm)) = completed {
                // The agent finished on its own, so a later restart has nothing to resume. What
                // finished is the run that was launched, not whatever is saved by now.
                if let Some(restore) = &mut self.restore {
                    if let Some(spec) = restore.saved.get_mut(&id) {
                        spec.complete_run(&command, rearm.as_deref());
                        restore.dirty = true;
                    }
                }
            }
            self.sessions.insert(id, session);
        }
    }

    /// Bring back a session that has stopped in another owner. The answer means that it is on disk
    /// here, so the sender may forget it. A repeat is answered the same and starts nothing.
    fn adopt_request(&mut self, client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        let Adoption {
            mut record,
            after_generation,
            screen,
        } = Adoption::decode(payload)?;
        let id = record.session()?;
        let known = self.sessions.contains_key(&id)
            || self.used_identifiers.contains_key(&id)
            || self.unavailable.contains(&id);
        if !known {
            let restore = self
                .restore
                .as_mut()
                .ok_or_else(|| io::Error::other("This server does not save terminal sessions"))?;
            // Its shell has been stopped, so it comes back without its screen rather than not at
            // all.
            let screen = restore.store.path().parent().filter(|_| screen).and_then(|directory| {
                SavedScreen::load(directory, &id)
                    .inspect_err(|error| log_error!("A session comes back without its screen: {error}"))
                    .ok()
            });
            // A client may hold a position in the output of the shell this one replaces.
            restore.next_generation = restore.next_generation.max(after_generation);
            // It ran until a moment ago, whatever age its record has.
            record.touch();
            let before = self.shells_before();
            self.restore_one(record, screen, &before)?;
            if let Some(restore) = &mut self.restore {
                restore.dirty = true;
            }
            if !self.sessions.contains_key(&id) {
                return Err(io::Error::other("The folder of the terminal session is gone"));
            }
        }
        if let Err(error) = self.persist_now() {
            if !known {
                self.remove_saved_session(id);
                self.used_identifiers.remove(&id);
                if let Some(session) = self.sessions.remove(&id) {
                    self.stopping_shells.push(session.pty.begin_stop());
                }
            }
            return Err(error);
        }
        client.queue(ADOPTED, &id);
        Ok(())
    }

    fn set_restore_request(&mut self, client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        let invalid = || io::Error::other("A session, client and restore settings are required");
        let (identity, settings) = payload.split_first_chunk::<32>().ok_or_else(invalid)?;
        let (attachment, _) = Attachment::parse(VIEW_ATTACH, identity)?;
        let mut settings: RestoreSettings = serde_json::from_slice(settings)
            .map_err(|_| io::Error::other("Invalid terminal restore settings"))?;
        if settings
            .command
            .as_deref()
            .is_some_and(|command| command.is_empty() || !restore::valid_command(command))
            || settings
                .directory
                .as_ref()
                .is_some_and(|directory| !directory.is_absolute())
        {
            return Err(io::Error::other("Invalid terminal restore settings"));
        }
        // A pane whose restore could not be saved yet is coming back, not gone, so the client
        // keeps retrying instead of forgetting the command.
        if self.unavailable.contains(&attachment.session) {
            return Err(io::Error::other(RESTORE_UNAVAILABLE));
        }
        let session = self
            .sessions
            .get_mut(&attachment.session)
            .filter(|session| !session.controller.is_legacy())
            .ok_or_else(|| io::Error::other(NO_SESSION))?;
        if !session.controller.permits(attachment.client) {
            return Err(io::Error::other(
                "Terminal control changed. Refresh and try again.",
            ));
        }
        let restore = self
            .restore
            .as_mut()
            .ok_or_else(|| io::Error::other("This server does not save terminal sessions"))?;
        let spec = restore
            .saved
            .get_mut(&attachment.session)
            .ok_or_else(|| io::Error::other(NO_SESSION))?;
        // An older request that arrives late must not undo a newer one, such as a clear.
        if settings.revision < session.restore_revision {
            client.end("Terminal restore saved");
            return Ok(());
        }
        // Everything this request changes is undone if it cannot be saved, so a request the client
        // was told failed leaves nothing behind for the periodic writer to persist later.
        let backup = spec.clone();
        let resuming = session.restore_run.is_some();
        settings.command =
            settings.command.map(|command| session.resume_command.full(command, spec, resuming));
        if session.resume_command.outlasts(settings.command.as_deref(), spec, resuming) {
            session.restore_revision = settings.revision;
            client.end("Terminal restore saved");
            return Ok(());
        }
        if spec.already_completed(settings.command.as_deref(), settings.rearm.as_deref()) {
            // This command already ran to a clean finish, and the client may not have heard.
            // The reply says it is on disk, so it is made so first.
            self.persist_now()?;
            if let Some(session) = self.sessions.get_mut(&attachment.session) {
                session.restore_revision = settings.revision;
            }
            client.end("Terminal restore completed");
            return Ok(());
        }
        let command_changed = spec.command() != settings.command.as_deref();
        let command = settings.command.clone();
        let rearm = ResumeCommand::name_for_app(settings.command.as_deref(), settings.rearm, spec);
        spec.set_restore(settings.command, settings.directory, rearm);
        let given = command.clone();
        restore.dirty = true;
        // Staged: the run is armed only once the request is on disk. It carries the identity the
        // saved command now has, which a request without one inherits from the earlier save.
        let mut staged = None;
        if let (true, Some(command)) = (settings.run, command) {
            // A person already working in the pane has moved on from where this would type, unless
            // they are the one asking. Their request names a new run, so a repeat of it whose first
            // reply was lost starts nothing.
            let retry = settings.retry
                && session.restore_run.is_none()
                && spec.command_rearm().is_some()
                && spec.command_rearm() != backup.command_rearm();
            if retry || (!session.restore_ran && !session.user_input_seen) {
                let missing = spec.missing_integration_with(self.shell.executable(), self.integration.as_ref());
                staged = Some(
                    RestoreRun::new(command, spec.expected_directory(), hex_token(&attachment.session))
                        .with_rearm(spec.command_rearm())
                        .clearing_line(retry)
                        .without_integration(missing),
                );
            }
        }
        if let Err(error) = self.persist_now() {
            if let Some(restore) = &mut self.restore {
                restore.saved.insert(attachment.session, backup);
                restore.dirty = true;
            }
            return Err(error);
        }
        if let Some(session) = self.sessions.get_mut(&attachment.session) {
            session.restore_revision = settings.revision;
            session.resume_command.app_saved(given.as_deref(), &backup);
            if command_changed {
                session.cancel_injection_buffer();
                if let Some(run) = &mut session.restore_run {
                    // Nothing more is typed for the old command, but an agent it already started
                    // keeps being tracked.
                    run.cancel();
                    session.record_resume(attachment.session);
                    if session
                        .restore_run
                        .as_ref()
                        .is_some_and(RestoreRun::is_finished)
                    {
                        session.restore_run = None;
                    }
                }
            }
            if let Some(run) = staged {
                session.restore_ran = true;
                session.restore_run = Some(run);
                session.record_resume(attachment.session);
            }
        }
        client.end("Terminal restore saved");
        Ok(())
    }

    #[cfg(test)]
    pub fn step(&mut self, wait: libc::c_int) -> io::Result<()> {
        self.step_with_control(wait, [None; 3])?;
        self.persist_restore_state(true);
        Ok(())
    }

    pub fn step_with_control(
        &mut self,
        wait: libc::c_int,
        controls: [Option<RawFd>; 3],
    ) -> io::Result<[i16; 3]> {
        #[cfg(test)]
        let listener = self.test_listener();
        #[cfg(not(test))]
        let listener = -1;
        let mut descriptors = vec![
            poll_descriptor(listener, libc::POLLIN),
            poll_descriptor(controls[0].unwrap_or(-1), libc::POLLIN),
            poll_descriptor(controls[1].unwrap_or(-1), libc::POLLIN),
            poll_descriptor(controls[2].unwrap_or(-1), libc::POLLIN),
        ];
        let connections: Vec<_> = self.connections.keys().copied().collect();
        descriptors.extend(self.connections.values().map(Connection::poll_descriptor));
        let session_offset = descriptors.len();
        let sessions: Vec<_> = self.sessions.keys().copied().collect();
        for id in &sessions {
            let session = &self.sessions[id];
            let mut events = 0;
            if self.output_capacity(*id, session) > 0 {
                events |= libc::POLLIN;
            }
            if !session.pending_input.is_empty() || !session.injection.is_empty() {
                events |= libc::POLLOUT;
            }
            // Darwin can report a hangup repeatedly even when no events are requested.
            let fd = if events == 0 {
                -1
            } else {
                session.pty.master.as_raw_fd()
            };
            descriptors.push(poll_descriptor(fd, events));
        }

        if let Err(error) = check(unsafe {
            libc::poll(
                descriptors.as_mut_ptr(),
                descriptors.len() as libc::nfds_t,
                wait,
            )
        }) {
            if error.kind() == io::ErrorKind::Interrupted {
                return Ok([0; 3]);
            }
            return Err(error);
        }

        // Process the frontend lease before servicing any borrowed sockets.
        let controls = [1, 2, 3].map(|index| descriptors[index].revents);
        if controls != [0; 3] {
            return Ok(controls);
        }
        for (fd, descriptor) in connections.into_iter().zip(&descriptors[4..session_offset]) {
            if let Some(mut client) = self.connections.remove(&fd) {
                match self.update_connection(&mut client, descriptor.revents) {
                    Ok(true) => {
                        self.connections.insert(fd, client);
                    }
                    Ok(false) => {}
                    Err(error) => log_error!("Local terminal client disconnected: {error}"),
                }
            }
        }
        self.publish_control();
        for (id, descriptor) in sessions.into_iter().zip(&descriptors[session_offset..]) {
            if let Some(mut session) = self.sessions.remove(&id) {
                match self.update_session(id, &mut session, descriptor.revents) {
                    Ok(true) => {
                        self.sessions.insert(id, session);
                    }
                    Ok(false) => {}
                    Err(error) => {
                        log_error!("Local terminal session {id:x?} failed: {error}");
                        self.keep_resume(id, session.resume, ResumeFailure::Ended);
                        self.finish_session(id, "Terminal session failed", None);
                        self.stopping_shells.push(session.pty.begin_stop());
                    }
                }
            }
        }
        self.advance_restart();
        self.advance_restore_runs();
        self.retry_restore_if_due();
        self.refresh_saved_ages();
        reap_shells(&mut self.stopping_shells);

        #[cfg(test)]
        self.accept_test_client(descriptors[0].revents)?;
        Ok([0; 3])
    }

    #[cfg(test)]
    fn test_listener(&self) -> RawFd {
        if !self.accepts_connections() {
            return -1;
        }
        self.socket
            .as_ref()
            .map_or(-1, |test| test.socket.listener.as_raw_fd())
    }

    #[cfg(test)]
    fn accept_test_client(&mut self, events: i16) -> io::Result<()> {
        if events & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
            return Err(io::Error::other("Local terminal listener failed"));
        }
        if events & libc::POLLIN != 0 {
            if let Some(test) = &self.socket {
                match test.socket.listener.accept() {
                    Ok((stream, _)) => {
                        if let Err(error) = (test.authenticate)(&stream) {
                            log_error!("Rejected local terminal peer: {error}");
                            send_rejection(stream, "Untrusted local terminal client");
                        } else {
                            self.admit(stream, std::process::id());
                        }
                    }
                    Err(error) => self.accept_error(error)?,
                }
            }
        }
        Ok(())
    }

    pub fn is_idle(&self) -> bool {
        self.sessions.is_empty() && self.stopping_shells.is_empty() && self.connections.is_empty()
    }

    pub fn disconnect_clients(&mut self) {
        self.connections.clear();
    }

    pub fn accepts_connections(&self) -> bool {
        self.accept_retry_at
            .is_none_or(|retry| Instant::now() >= retry)
    }

    pub fn defer_accept(&mut self) {
        self.accept_retry_at = Some(Instant::now() + ACCEPT_BACKOFF);
    }

    pub fn admit(&mut self, stream: UnixStream, server_pid: u32) {
        if let Err(error) = stream.set_nonblocking(true) {
            log_error!("Could not configure local terminal client socket: {error}");
            return;
        }
        if !self.can_admit(self.sessions.len(), self.connections.len() + 1) {
            send_rejection(stream, "Local terminal connection limit reached");
            return;
        }
        let fd = stream.as_raw_fd();
        match Connection::new(stream, server_pid) {
            Ok(client) => {
                self.accept_retry_at = None;
                self.connections.insert(fd, client);
            }
            Err(error) if descriptor_exhausted(&error) => {
                // The descriptor budget normally reserves space for this queue.
                // A lower kernel limit may still reject the connection.
                self.defer_accept();
                log_error!("Local terminal listener is temporarily out of descriptors: {error}");
            }
            Err(error) => log_error!("Could not initialize local terminal client: {error}"),
        }
    }

    #[cfg(test)]
    fn accept_error(&mut self, error: io::Error) -> io::Result<()> {
        if descriptor_exhausted(&error) {
            if self.accept_retry_at.is_none() {
                log_error!("Local terminal listener is temporarily out of descriptors: {error}");
            }
            self.defer_accept();
            return Ok(());
        }
        if retryable(&error) || error.kind() == io::ErrorKind::ConnectionAborted {
            return Ok(());
        }
        Err(error)
    }

    fn can_admit(&self, sessions: usize, connections: usize) -> bool {
        connections <= MAX_CONNECTIONS && sessions + 2 * connections <= self.descriptor_budget
    }

    fn update_connection(&mut self, client: &mut Connection, events: i16) -> io::Result<bool> {
        if events & (libc::POLLERR | libc::POLLNVAL) != 0 {
            return Ok(false);
        }
        if client.input_blocked && client.peer_events.closed()? {
            // A retiring frontend half-closes its writer after forwarding its
            // last frame. Backpressure must not drop those buffered frames.
            client
                .input_close_deadline
                .get_or_insert(Instant::now() + INPUT_CLOSE_DRAIN);
        }
        if client
            .input_close_deadline
            .is_some_and(|deadline| Instant::now() >= deadline)
        {
            return Ok(false);
        }
        if client
            .checkpoint_ack
            .is_some_and(|(_, deadline)| Instant::now() >= deadline)
        {
            return Ok(false);
        }
        Self::finish_permission_check(client);
        if client.closing.is_none() {
            if client.handshake_expired() {
                return Ok(false);
            }
            self.parse_messages(client);
            if !client.input_blocked
                && client.closing.is_none()
                && events & (libc::POLLIN | libc::POLLHUP) != 0
            {
                let mut bytes = [0; READ_SIZE];
                match client.stream.read(&mut bytes) {
                    Ok(0) => {
                        client.closing = Some(
                            client
                                .input_close_deadline
                                .unwrap_or_else(|| Instant::now() + INPUT_CLOSE_DRAIN),
                        );
                    }
                    Ok(count) => client.incoming.extend_from_slice(&bytes[..count]),
                    Err(error) if retryable(&error) => {}
                    Err(error) => return Err(error),
                }
                if client.handshake_expired() {
                    return Ok(false);
                }
                self.parse_messages(client);
            }
        }

        client.flush()?;
        if client.outgoing.len() < GEOMETRY_FRAME_SIZE {
            client.tail_geometry = false;
        }
        if let Some(deadline) = client.closing {
            return Ok(client.has_pending_frames() && Instant::now() < deadline);
        }
        Ok(!client.handshake_expired())
    }

    fn parse_messages(&mut self, client: &mut Connection) {
        let mut incoming = std::mem::take(&mut client.incoming);
        let mut consumed = 0;
        client.input_blocked = false;
        while client.closing.is_none() {
            let Some(header) = incoming[consumed..].first_chunk::<HEADER_SIZE>() else {
                break;
            };
            let [kind, a, b, c, d] = *header;
            let length = u32::from_be_bytes([a, b, c, d]) as usize;
            if length > MAX_FRAME {
                client.end("Local terminal frame is too large");
                break;
            }
            let start = consumed + HEADER_SIZE;
            let end = start + length;
            let Some(payload) = incoming.get(start..end) else {
                break;
            };
            // An operation can generate an acknowledgement. Pause before
            // dispatch so the grant and its response cannot get separated.
            let reply_size = if kind == LIST_SESSIONS {
                HEADER_SIZE + 1 + 16 * SESSION_PAGE_SIZE
            } else if matches!(kind, RESTART_SERVER | SESSION_DETAILS | LINES) {
                HEADER_SIZE + MAX_FRAME
            } else {
                CONTROL_FRAME_SIZE
            };
            if !client.can_queue(reply_size) || self.waiting_for_pty(client, kind, length) {
                client.input_blocked = true;
                break;
            }
            consumed = end;
            let result = match client.attachment {
                Some(attachment) => self.handle_message(client, attachment, kind, payload),
                None if kind == STOP_SESSION => self.stop_session_request(client, payload),
                None if kind == SET_RESTORE => self.set_restore_request(client, payload),
                None if kind == ADOPT => self.adopt_request(client, payload),
                None if kind == LINES => self.lines(client, payload),
                None => self.open_attachment(client, kind, payload),
            };
            if let Err(error) = result {
                client.end(&error.to_string());
            }
        }
        incoming.drain(..consumed);
        client.incoming = incoming;
    }

    fn waiting_for_pty(&self, client: &Connection, kind: u8, length: usize) -> bool {
        let Some(attachment) = client.attachment else {
            return false;
        };
        let Some(session) = self.sessions.get(&attachment.session) else {
            return false;
        };
        if !session.controller.permits(attachment.client) {
            return false;
        }
        match kind {
            INPUT => length > MAX_QUEUE.saturating_sub(session.pending_input.len()),
            RESIZE => !session.pending_input.is_empty(),
            _ => false,
        }
    }

    fn open_attachment(
        &mut self,
        client: &mut Connection,
        kind: u8,
        payload: &[u8],
    ) -> io::Result<()> {
        if kind == QUERY_CONTROL {
            return self.query_control(client, payload);
        }
        if kind == LIST_SESSIONS {
            return self.list_sessions(client, payload);
        }
        if kind == PERMISSION_STATUS {
            return Self::permission_status(client, payload);
        }
        if kind == SESSION_DETAILS {
            return self.session_details(client, payload);
        }
        if kind == RESTART_SERVER {
            return self.restart_request(client, payload);
        }
        if kind == CAPABILITIES {
            if payload != REPLAY_CAPABILITY {
                return Err(io::Error::other("Incompatible terminal replay capability"));
            }
            client.replay_negotiated = true;
            client.queue(CAPABILITIES_REPLY, REPLAY_CAPABILITY);
            return Ok(());
        }
        let (wire_kind, after, payload) = match kind {
            REPLAY_ATTACH if client.sequenced_view_negotiated => (CHECKPOINT_ATTACH, None, payload),
            REPLAY_LAUNCH | REPLAY_ATTACH | RESUME if !client.replay_negotiated => {
                return Err(io::Error::other(
                    "Negotiate terminal replay before attaching",
                ));
            }
            REPLAY_LAUNCH => (CHECKPOINT_LAUNCH, None, payload),
            REPLAY_ATTACH => (CHECKPOINT_ATTACH, None, payload),
            RESUME if payload.len() == 32 + SEQUENCE_SIZE => {
                let (ids, tail) = payload.split_at(32);
                let sequence = tail
                    .try_into()
                    .map_err(|_| io::Error::other("Invalid terminal replay sequence"))?;
                (CHECKPOINT_ATTACH, Some(u64::from_be_bytes(sequence)), ids)
            }
            RESUME => return Err(io::Error::other("Invalid terminal resume request")),
            _ => (kind, None, payload),
        };
        let replay = matches!(kind, REPLAY_LAUNCH | REPLAY_ATTACH | RESUME);
        let (attachment, launch) = Attachment::parse(wire_kind, payload)?;
        let id = attachment.session;
        if self.unavailable.contains(&id) {
            return Err(io::Error::other(RESTORE_UNAVAILABLE));
        }
        // Reserve a separate command socket even when the workspace fills its
        // attachment budget and the controller's input queue is stalled.
        if !self.can_admit(
            self.sessions.len() + usize::from(launch.is_some()),
            self.connections.len() + 2,
        ) {
            return Err(io::Error::other("Local terminal descriptor budget reached"));
        }
        let initial_snapshot = if let Some(mut options) = launch {
            if self.sessions.contains_key(&id) {
                return Err(io::Error::other(
                    "A terminal session with this identifier is already running",
                ));
            }
            if self.used_identifiers.contains_key(&id) {
                return Err(io::Error::other(
                    "This terminal session identifier has already ended",
                ));
            }
            if self.sessions.len() + self.stopping_shells.len() >= self.session_limit {
                return Err(io::Error::other("Local terminal session limit reached"));
            }
            if self.used_identifiers.len() >= MAX_USED_IDENTIFIERS {
                return Err(io::Error::other(
                    "Local terminal lifetime launch limit reached",
                ));
            }
            let mut state = options
                .checkpoint_settings(attachment.checkpoint)?
                .map(|(geometry, scrollback)| LiveTerminalState::new(geometry, scrollback))
                .transpose()?;
            if let (Some(state), Some(history)) = (&mut state, options.take_history()) {
                state.show(&myterm_terminal_state::from_text(&history))?;
            }
            let snapshot = state
                .as_ref()
                .map(|terminal| self.prepare_snapshot(terminal))
                .transpose()?;
            let readiness = options.readiness_marker().map(ShellReadiness::new);
            let saved = attachment
                .client
                .map(|client| SavedSession::new(id, client, attachment.checkpoint, &options));
            let resume_off = resume_off(&options);
            let pane = pane_of(&options, id);
            let pty = self.shell.start(self.with_integration(options, id)).map_err(|error| {
                log_error!("Could not start local terminal shell {id:x?}: {error}");
                io::Error::other("Could not start terminal shell. Check the configured shell and working directory.")
            })?;
            // A pane reopened in place of one that could not be restored keeps its answer, so a
            // resume typed there by hand can still clear it.
            let resume = self.lost_resumes.remove(&id);
            let before = self.shells_before();
            // No command is run here for a client, so there is nothing to hold back.
            let leftover = self.leftover_of(&id, pane, &before, false);
            self.sessions.insert(
                id,
                ManagedSession {
                    shell: seen_shell(&pty),
                    leftover,
                    resume,
                    last_output: Instant::now(),
                    line: WholeLine::default(),
                    controller: Controller::new(attachment.client),
                    pending_input: VecDeque::new(),
                    reply_overflow_logged: false,
                    state,
                    readiness,
                    agent: AgentActivityScanner::proving(pty.report_key.clone()),
                    resume_command: ResumeCommand::new(resume_off, BTreeSet::new()),
                    pty,
                    restore_run: None,
                    restore_ran: false,
                    restore_revision: 0,
                    injection: VecDeque::new(),
                    injection_partial: false,
                    user_input_seen: false,
                },
            );
            self.used_identifiers.insert(id, None);
            if let (Some(restore), Some(saved)) = (&mut self.restore, saved) {
                restore.saved.insert(id, saved);
                restore.dirty = true;
            }
            snapshot
        } else {
            None
        };
        if let Some(after) = after {
            if let Some(Some(ended)) = self.used_identifiers.get(&id) {
                // The owner retains exit metadata, but releases the output ring with the PTY.
                return Err(io::Error::other(if ended.final_sequence == Some(after) {
                    ended.reason.as_str()
                } else {
                    REPLAY_GAP
                }));
            }
        }
        let session = self
            .sessions
            .get(&id)
            .filter(|session| {
                session.controller.is_legacy() == attachment.client.is_none()
                    && session.state.is_some() == attachment.checkpoint
            })
            .ok_or_else(|| {
                io::Error::other(if after.is_some() {
                    REPLAY_GAP
                } else {
                    NO_SESSION
                })
            })?;
        let replay_frames = if let Some(after) = after {
            let mut frames = VecDeque::new();
            let state = session
                .state
                .as_ref()
                .ok_or_else(|| io::Error::other(REPLAY_GAP))?;
            let sequence = state.queue_replay(after, &mut frames)?;
            Some((sequence, frames))
        } else {
            None
        };
        let snapshot = if replay_frames.is_some() {
            None
        } else if let Some(snapshot) = initial_snapshot {
            Some(snapshot)
        } else {
            session
                .state
                .as_ref()
                .map(|terminal| self.prepare_snapshot(terminal))
                .transpose()?
        };
        let synchronizing = replay_frames.is_some() || snapshot.is_some();
        // A candidate that cannot finish synchronizing must not take down the
        // existing channel. A newer candidate can replace an unfinished one.
        self.connections.retain(|_, active| {
            active.closing.is_some()
                || active.attachment != Some(attachment)
                || (synchronizing && active.checkpoint_ack.is_none())
        });
        client.attachment = Some(attachment);
        client.sequenced = replay;
        let mut identity = [0; 9];
        identity[..4].copy_from_slice(&client.server_pid.to_be_bytes());
        identity[4..8].copy_from_slice(&session.pty.child.id().to_be_bytes());
        identity[8] = u8::from(attachment.checkpoint);
        if replay
            && session
                .readiness
                .as_ref()
                .is_some_and(ShellReadiness::complete)
        {
            identity[8] |= 2;
        }
        client.queue(READY, &identity[..8 + usize::from(attachment.checkpoint)]);
        if attachment.client.is_some() {
            client.control(CONTROL, self.control_state(attachment, Some(client)));
        }
        if let Some((sequence, mut frames)) = replay_frames {
            let mut delivery = std::mem::take(&mut client.outgoing);
            delivery.append(&mut frames);
            client.replay = delivery;
            client.checkpoint_ack = Some((sequence, Instant::now() + CHECKPOINT_TIMEOUT));
        }
        if let Some((sequence, bytes)) = snapshot {
            client.snapshot = Some(SnapshotDelivery::new(
                sequence,
                bytes,
                std::mem::take(&mut client.outgoing),
            ));
            client.checkpoint_ack = Some((sequence, Instant::now() + CHECKPOINT_TIMEOUT));
        }
        Ok(())
    }

    fn query_control(&self, client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        let (mut attachment, _) = Attachment::parse(VIEW_ATTACH, payload)?;
        if self.unavailable.contains(&attachment.session) {
            return Err(io::Error::other(RESTORE_UNAVAILABLE));
        }
        let session = self
            .sessions
            .get(&attachment.session)
            .filter(|session| !session.controller.is_legacy())
            .ok_or_else(|| io::Error::other(NO_SESSION))?;
        attachment.checkpoint = session.state.is_some();
        client.control(CONTROL, self.control_state(attachment, None));
        client.end("Local terminal control status sent");
        Ok(())
    }

    /// Report the privacy grant of the identity that launches shells. A request also asks macOS
    /// to prompt, then answers with the state before the person has responded.
    ///
    /// The check runs on a worker and the reply is queued by `finish_permission_check` on a
    /// later pass, so terminals keep being serviced while macOS answers.
    fn permission_status(client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        let request = permissions::Request::parse(payload)?;
        if client.pending_permission.is_some() {
            return Err(io::Error::other("A permission request is already pending"));
        }
        client.pending_permission = Some(permissions::PendingCheck::start(request)?);
        Ok(())
    }

    /// Ask for the whole server to restart, or look at a request already made. Every valid
    /// action answers with the state after it, so a client can poll with `status`.
    fn restart_request(&mut self, client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        const INVALID: &str = "Invalid restart request";
        if payload.len() <= 16 || payload.len() > RESTART_REQUEST_LIMIT {
            return Err(io::Error::other(INVALID));
        }
        let (requester, body) = payload.split_at(16);
        let request: RestartRequest =
            serde_json::from_slice(body).map_err(|_| io::Error::other(INVALID))?;
        let action = request.action.as_str();
        if !matches!(action, "whenIdle" | "now" | "cancel" | "status") {
            return Err(io::Error::other("Unknown restart action"));
        }
        if request.owner_pid.is_some_and(|pid| pid != std::process::id()) {
            let mut status = self.restart_status();
            status["error"] = serde_json::Value::from("The local server already restarted.");
            let bytes = serde_json::to_vec(&status).map_err(io::Error::other)?;
            client.queue(RESTART_STATUS, &bytes);
            return Ok(());
        }
        // A status poll runs every second, so only requests that change something are logged.
        if action != "status" {
            log_error!(
                "Restart request: {action} from client {}",
                hex::encode(requester)
            );
        }
        self.restart = match (action, self.restart) {
            // Once the restart is due it runs to completion.
            (_, RestartPhase::Restarting) => RestartPhase::Restarting,
            ("now", _) => RestartPhase::Restarting,
            ("whenIdle", _) => RestartPhase::Waiting,
            ("cancel", _) => RestartPhase::None,
            (_, phase) => phase,
        };
        if matches!(action, "whenIdle" | "now") {
            self.restart_error = None;
        }
        if self.restart != RestartPhase::Waiting {
            self.restart_idle_since = None;
        }
        // Only the intent is recorded. Whether the agents are idle is decided after the output
        // that is already waiting has been read, in `advance_restart`.
        let bytes = serde_json::to_vec(&self.restart_status()).map_err(io::Error::other)?;
        client.queue(RESTART_STATUS, &bytes);
        Ok(())
    }

    fn restart_status(&self) -> serde_json::Value {
        let agents = self
            .busy_sessions()
            .map(|(id, session)| AgentEntry {
                session: *id,
                awaiting_input: session.agent.state == Some(AgentState::AwaitingInput),
                for_seconds: session
                    .agent
                    .since
                    .map_or(0, |since| since.elapsed().as_secs()),
                quiet_seconds: session.last_output.elapsed().as_secs(),
                resumable: self
                    .restore
                    .as_ref()
                    .and_then(|restore| restore.saved.get(id))
                    .is_some_and(|spec| spec.command().is_some()),
            })
            .collect();
        status_reply(
            self.restart.name(),
            std::process::id(),
            self.restart_error.as_deref(),
            agents,
            self.resume_entries(),
            &self
                .sessions
                .iter()
                .map(|(id, session)| (*id, session.resume_command.not_kept()))
                .filter(|(_, codes)| !codes.is_empty())
                .collect(),
        )
    }

    /// One entry per session this owner tried to resume.
    fn resume_entries(&self) -> Vec<(Identifier, ResumeState)> {
        let mut entries: BTreeMap<Identifier, ResumeState> = self.lost_resumes.clone();
        // A pane waiting to be restored is coming back, whatever an earlier attempt said.
        if let Some(restore) = &self.restore {
            for id in &self.unavailable {
                if restore
                    .saved
                    .get(id)
                    .is_some_and(|spec| spec.command().is_some())
                {
                    entries.insert(*id, ResumeState::Waiting);
                }
            }
        }
        for (id, session) in &self.sessions {
            if let Some(state) = session.resume {
                entries.insert(*id, state);
            }
        }
        entries.into_iter().collect()
    }

    fn lose_resume(&mut self, id: Identifier, state: ResumeState) {
        if self.lost_resumes.insert(id, state) != Some(state) {
            log_resume_failure(id, state);
        }
    }

    /// A session that is going away takes its answer with it unless it is kept here.
    fn keep_resume(&mut self, id: Identifier, resume: Option<ResumeState>, reason: ResumeFailure) {
        let state = match resume {
            None => return,
            Some(state @ (ResumeState::Back | ResumeState::Failed(_))) => {
                self.lost_resumes.insert(id, state);
                return;
            }
            Some(_) => ResumeState::Failed(reason),
        };
        self.lose_resume(id, state);
    }

    /// Agents that a restart would interrupt: working, or asking for input that only a person can
    /// give. A shell that ended is no longer a session, and one that never reported is idle. An
    /// agent that was killed never reports again, but the shell has its prompt back, which an
    /// agent still running would not allow.
    pub fn busy_agents(&self) -> usize {
        self.busy_sessions().count()
    }

    fn busy_sessions(&self) -> impl Iterator<Item = (&Identifier, &ManagedSession)> {
        self.sessions
            .iter()
            .filter(|(_, session)| session.agent.is_busy() && agent_may_be_running(session))
    }

    /// A pane whose output is not being read has reports that no one has seen yet, so nothing can
    /// be said about it.
    fn has_unread_output(&self) -> bool {
        self.sessions
            .iter()
            .any(|(id, session)| self.output_capacity(*id, session) == 0)
    }

    fn advance_restart(&mut self) {
        if self.restart != RestartPhase::Waiting
            || self.busy_agents() > 0
            || self.has_unread_output()
        {
            self.restart_idle_since = None;
            return;
        }
        let since = *self.restart_idle_since.get_or_insert_with(Instant::now);
        if since.elapsed() >= RESTART_IDLE_HOLD {
            self.restart = RestartPhase::Restarting;
            self.restart_idle_since = None;
        }
    }

    /// Whether the owner should now stop its shells and exit.
    pub fn restart_due(&self) -> bool {
        self.restart == RestartPhase::Restarting
    }

    /// Put what the next owner needs on disk before any shell stops. A failure leaves the shells
    /// running and the restart withdrawn, because stopping them without it would lose the panes.
    pub fn prepare_restart(&mut self) -> io::Result<()> {
        let saved = self.persist_now();
        if saved.is_err() {
            self.abandon_restart("The restart was cancelled because the terminal sessions could not be saved.");
        }
        saved
    }

    /// Withdraw a due restart that could not go ahead, and say why until it is asked for again.
    pub fn abandon_restart(&mut self, error: &str) {
        self.restart = RestartPhase::None;
        self.restart_idle_since = None;
        self.restart_error = Some(error.to_owned());
    }

    /// Give queued replies a moment to reach their clients, which will not be served again.
    fn flush_replies(&mut self) {
        let deadline = Instant::now() + RESTART_REPLY_FLUSH;
        loop {
            self.connections.retain(|_, client| match client.flush() {
                Ok(()) => true,
                Err(error) => {
                    log_error!("Local terminal client disconnected: {error}");
                    false
                }
            });
            let pending = self.connections.values().any(Connection::has_pending_frames);
            if !pending || Instant::now() >= deadline {
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    /// Hang up every shell and wait for it to leave, killing the ones that stay past the grace
    /// period. The saved specs are untouched: these endings are the restart, not decisions to
    /// forget a pane, and clients are not told the sessions ended.
    pub fn stop_for_restart(&mut self) -> RestartReport {
        let busy_agents = self.busy_agents();
        self.flush_replies();
        let grace = self.restart_grace;
        let mut shells = std::mem::take(&mut self.stopping_shells);
        let table = SessionTable::scan();
        shells.extend(
            self.sessions
                .drain()
                .map(|(_, session)| session.pty.begin_session_stop(grace, &table)),
        );
        let stopped = shells.len();
        let mut forced = 0;
        // A shell that survives its own kill is not worth holding the restart for.
        let deadline = Instant::now() + grace + Duration::from_secs(5);
        while !shells.is_empty() && Instant::now() < deadline {
            // One look at the machine serves every shell, however many there are.
            let table = SessionTable::scan();
            shells.retain_mut(|shell| {
                let gone = shell.advance(&table);
                if gone {
                    forced += shell.killed_count();
                }
                !gone
            });
            if !shells.is_empty() {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        RestartReport {
            busy_agents,
            stopped,
            forced,
            abandoned: shells.len(),
        }
    }

    fn finish_permission_check(client: &mut Connection) {
        let Some(pending) = client.pending_permission.as_mut() else {
            return;
        };
        if let Some(state) = pending.poll() {
            let permission = pending.permission();
            client.pending_permission = None;
            client.queue(
                PERMISSION_STATUS_REPLY,
                &permissions::reply(permission, state),
            );
        }
    }

    fn list_sessions(&self, client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        // An explicit zero cursor asks for the sequenced viewer capability when listing the
        // first page. Every nonlegacy session ID is nonzero, so older owners still return the
        // same inventory. An empty request keeps the original response for existing clients.
        let requests_sequenced_view = payload == NO_OWNER;
        let after = if payload.is_empty() {
            None
        } else {
            let cursor: Identifier = payload
                .try_into()
                .map_err(|_| io::Error::other("Invalid session inventory cursor"))?;
            Some(cursor)
        };
        let mut matching: Vec<_> = self
            .sessions
            .iter()
            .filter_map(|(id, session)| {
                (!session.controller.is_legacy() && after.is_none_or(|cursor| *id > cursor))
                    .then_some(*id)
            })
            .collect();
        matching.sort_unstable();
        let mut reply = Vec::with_capacity(1 + 16 * matching.len().min(SESSION_PAGE_SIZE));
        let mut flags = u8::from(matching.len() > SESSION_PAGE_SIZE);
        if requests_sequenced_view {
            client.sequenced_view_negotiated = true;
            flags |= SEQUENCED_VIEW_FLAG;
        }
        reply.push(flags);
        for id in matching.into_iter().take(SESSION_PAGE_SIZE) {
            reply.extend_from_slice(&id);
        }
        client.queue(SESSION_LIST, &reply);
        Ok(())
    }

    /// The sessions with what a client needs to show them, after the cursor and as many as fit
    /// one frame.
    fn session_details(&self, client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        let after: Option<Identifier> = if payload.is_empty() {
            None
        } else {
            Some(
                payload
                    .try_into()
                    .map_err(|_| io::Error::other("Invalid session inventory cursor"))?,
            )
        };
        let mut matching: Vec<Identifier> = self
            .sessions
            .iter()
            .filter(|(_, session)| !session.controller.is_legacy())
            .map(|(id, _)| *id)
            .chain(self.unavailable.iter().copied())
            .filter(|id| after.is_none_or(|cursor| *id > cursor))
            .collect();
        matching.sort_unstable();
        matching.dedup();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(io::Error::other)?;
        let mut entries = Vec::new();
        let mut size = 0;
        let mut more = false;
        for id in matching {
            let entry = self.session_entry(id, now).to_string();
            if size + entry.len() + 1 > SESSION_DETAILS_LIMIT {
                more = true;
                break;
            }
            size += entry.len() + 1;
            entries.push(entry);
        }
        let reply = format!("{{\"sessions\":[{}],\"more\":{more}}}", entries.join(","));
        client.queue(SESSION_DETAILS_REPLY, reply.as_bytes());
        Ok(())
    }

    fn lines(&self, client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        // Stands in for an owner of a release that does not know the request.
        #[cfg(test)]
        if std::env::var_os("MYTERM_TEST_TELLS_NO_LINES").is_some() {
            return Err(io::Error::other("Start or attach to a terminal session first"));
        }
        let (ids, []) = payload.as_chunks::<16>() else {
            return Err(io::Error::other("The sessions to tell of are required"));
        };
        let lines: Vec<SessionLine> = ids
            .iter()
            .filter_map(|id| {
                let line = &self.sessions.get(id)?.line;
                Some(SessionLine {
                    id: *id,
                    empty_prompt: line.is_empty(false),
                    empty_agent: line.is_empty(true),
                    running: line.is_running(),
                    // What a program prints can be anything. The names agents give are short.
                    agent: line.agent().filter(|agent| agent.len() <= 64).map(str::to_owned),
                })
            })
            .collect();
        let reply = serde_json::to_vec(&lines)?;
        if reply.len() > MAX_FRAME {
            return Err(io::Error::other("Too many sessions were asked about at once"));
        }
        client.queue(LINES_REPLY, &reply);
        Ok(())
    }

    /// Whether the agent there comes back by itself, or why not.
    fn agent_resume(&self, id: Identifier, agent_is_there: bool) -> Option<&'static str> {
        let session = self.sessions.get(&id)?;
        let saved = self.restore.as_ref().and_then(|restore| restore.saved.get(&id));
        if saved.is_some_and(|saved| saved.command().is_some()) {
            return Some(session.resume_command.would_lose().unwrap_or("ready"));
        }
        // Without hooks, or with ones from before they proved what they say.
        let unproven = || {
            // SAFETY: the descriptor is the session's own open terminal.
            let foreground = unsafe { libc::tcgetpgrp(session.pty.master.as_raw_fd()) };
            let there = if agent_is_there {
                agent_may_be_running(session)
            } else {
                !shell_is_foreground(session) && resume_command::is_agent(foreground)
            };
            there.then_some("noReport")
        };
        session.resume_command.reason().or_else(unproven)
    }

    fn session_entry(&self, id: Identifier, now: Duration) -> serde_json::Value {
        let session = self.sessions.get(&id);
        let agent = session.map(|session| &session.agent);
        let agent_state = agent.and_then(|agent| match agent.state? {
            AgentState::Working => Some("working"),
            AgentState::AwaitingInput => Some("awaitingInput"),
            AgentState::Ready => Some("idle"),
            AgentState::Finished => Some("finished"),
            AgentState::Exited => None,
        });
        let agent_since = agent_state
            .and(agent)
            .and_then(|agent| agent.since_date)
            .and_then(|at| at.duration_since(std::time::UNIX_EPOCH).ok());
        let changed = session.map(|session| {
            session
                .agent
                .since
                .map_or(session.last_output, |since| since.max(session.last_output))
        });
        let not_kept = session.map(|session| session.resume_command.not_kept()).filter(|codes| !codes.is_empty());
        let mut entry = serde_json::json!({
            "id": session_text(id),
            "running": session.is_some(),
            "title": agent.and_then(|agent| agent.title.as_deref()),
            "directory": session
                .and_then(|session| crate::restore::process_directory(session.pty.child.id()))
                .map(|directory| directory.to_string_lossy().into_owned()),
            "agent": agent_state.and_then(|_| agent.and_then(|agent| agent.name.as_deref())),
            "agentState": agent_state,
            "agentResume": self.agent_resume(id, agent_state.is_some()),
            "process": session.and_then(|session| session.pty.foreground_process_name()),
            "changedAt": changed.map(|changed| {
                u64::try_from(now.saturating_sub(changed.elapsed()).as_millis()).unwrap_or(u64::MAX)
            }),
            "agentSince": agent_since.map(|since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX)),
        });
        if let Some(codes) = not_kept {
            entry["agentNotKept"] = serde_json::json!(codes);
        }
        entry
    }

    fn prepare_snapshot(&self, terminal: &LiveTerminalState) -> io::Result<(u64, Vec<u8>)> {
        let retained: usize = self
            .connections
            .values()
            .filter_map(|client| client.snapshot.as_ref())
            .map(SnapshotDelivery::retained_bytes)
            .sum();
        let snapshot = terminal.snapshot()?;
        if snapshot.1.len() > MAX_SNAPSHOT_BYTES.saturating_sub(retained) {
            return Err(io::Error::other(
                "Local terminal checkpoint delivery is busy. Try reattaching.",
            ));
        }
        Ok(snapshot)
    }

    fn stop_session_request(&mut self, client: &mut Connection, payload: &[u8]) -> io::Result<()> {
        let invalid = || io::Error::other("A session, client and expected controller are required");
        let (identity, expected) = payload.split_first_chunk::<32>().ok_or_else(invalid)?;
        let (attachment, _) = Attachment::parse(VIEW_ATTACH, identity)?;
        if self.unavailable.contains(&attachment.session) {
            return Err(io::Error::other(RESTORE_UNAVAILABLE));
        }
        let session = self
            .sessions
            .get(&attachment.session)
            .filter(|session| !session.controller.is_legacy())
            .ok_or_else(|| io::Error::other(NO_SESSION))?;
        if expected.len() != 24 {
            return Err(invalid());
        }
        if !session.controller.permits(attachment.client)
            || expected != session.controller.identified_revision()
        {
            return Err(io::Error::other(
                "Terminal control changed. Refresh and try again.",
            ));
        }
        self.stop_session(client, attachment.session);
        Ok(())
    }

    fn stop_session(&mut self, client: &mut Connection, id: Identifier) {
        // The removal is made durable first. If it cannot be, the shell is left running and the
        // stop can be asked for again, instead of a pane that is half stopped and would come back
        // after an owner restart.
        let backup = self.restore.as_ref().and_then(|restore| restore.saved.get(&id).cloned());
        self.remove_saved_session(id);
        if let Err(error) = self.persist_now() {
            log_error!("Could not save terminal restore state: {error}");
            if let (Some(restore), Some(spec)) = (&mut self.restore, backup) {
                restore.saved.insert(id, spec);
            }
            client.end("Could not save the stopped terminal session. Try again.");
            return;
        }
        let mut final_sequence = None;
        if let Some(session) = self.sessions.remove(&id) {
            final_sequence = session.state.as_ref().map(LiveTerminalState::sequence);
            self.keep_resume(id, session.resume, ResumeFailure::Cancelled);
            self.stopping_shells.push(session.pty.begin_stop());
        }
        self.finish_session(id, "Terminal session stopped", final_sequence);
        client.end("Terminal session stopped");
    }

    fn handle_message(
        &mut self,
        client: &mut Connection,
        attachment: Attachment,
        kind: u8,
        payload: &[u8],
    ) -> io::Result<()> {
        if let Some((sequence, _)) = client.checkpoint_ack {
            if kind == CHECKPOINT_APPLIED
                && client.snapshot.is_none()
                && client.replay.is_empty()
                && payload == sequence.to_be_bytes()
            {
                // Switch sockets before accepting input from the replacement.
                // Input the owner already accepted stays queued on the session.
                self.connections.retain(|_, active| {
                    active.closing.is_some() || active.attachment != Some(attachment)
                });
                client.checkpoint_ack = None;
                return Ok(());
            }
            // Leave attached stops with the live channel while its replacement synchronizes.
            let standalone_stop = kind == STOP
                && !self.connections.values().any(|active| {
                    active.closing.is_none()
                        && active.attachment == Some(attachment)
                        && active.checkpoint_ack.is_none()
                });
            if kind != DETACH && !standalone_stop {
                return Err(io::Error::other(
                    "Apply the terminal checkpoint before sending requests",
                ));
            }
        }
        let id = attachment.session;
        let session = self
            .sessions
            .get_mut(&id)
            .ok_or_else(|| io::Error::other("Terminal session is unavailable"))?;
        let is_controller = session.controller.permits(attachment.client);
        match (kind, payload, attachment.client) {
            (DETACH, [], Some(_)) => client.end("Detached from local terminal session"),
            (INPUT | RESIZE | STOP, _, Some(_)) if !is_controller => {
                client.control(
                    CONTROL_REJECTED,
                    self.control_state(attachment, Some(client)),
                );
            }
            (STOP, [], Some(_)) => self.stop_session(client, id),
            (INPUT, _, _) => {
                // Any keystroke, arrow keys included, means a person is at the pane. The terminal's
                // own replies to queries come from the server for checkpoint sessions, so none of
                // this input needs excusing.
                session.user_input_seen = true;
                session.line.sent(payload);
                session.cancel_injection_buffer();
                if let Some(run) = &mut session.restore_run {
                    run.cancel_injection();
                }
                session.record_resume(id);
                session.pending_input.extend(payload);
            }
            (RESIZE, [a, b, c, d], _) if !attachment.checkpoint => {
                session
                    .pty
                    .resize(u16::from_be_bytes([*a, *b]), u16::from_be_bytes([*c, *d]))?;
                if attachment.client.is_some() {
                    client.geometry(payload);
                    for viewer in self.active_attachments(id) {
                        viewer.geometry(payload);
                    }
                }
            }
            (RESIZE, [a, b, c, d, e, f, g, h], _) if attachment.checkpoint => {
                let geometry = Geometry {
                    columns: u16::from_be_bytes([*a, *b]),
                    rows: u16::from_be_bytes([*c, *d]),
                    cell_width: u16::from_be_bytes([*e, *f]),
                    cell_height: u16::from_be_bytes([*g, *h]),
                };
                geometry.validate()?;
                let state = session
                    .state
                    .as_mut()
                    .ok_or_else(|| io::Error::other("Terminal state is unavailable"))?;
                session.pty.resize_with_pixels(
                    geometry.columns,
                    geometry.rows,
                    geometry.columns * geometry.cell_width,
                    geometry.rows * geometry.cell_height,
                )?;
                state.resize(geometry, payload)?;
                let sequenced = state
                    .last_event()
                    .ok_or_else(|| io::Error::other(REPLAY_GAP))?
                    .to_vec();
                client.queue_checkpoint_geometry(payload, &sequenced);
                for viewer in self.active_attachments(id) {
                    viewer.queue_checkpoint_geometry(payload, &sequenced);
                }
            }
            (TAKE_CONTROL | RELEASE_CONTROL, _, Some(requester)) => {
                let expected: [u8; 24] = payload.try_into().map_err(|_| {
                    io::Error::other("A terminal controller identity and revision are required")
                })?;
                let accepted = session.controller.change(kind, requester, expected)?;
                if accepted {
                    // Whoever takes control did not ask for the saved command to be typed, and
                    // starts their own sequence of requests.
                    session.restore_revision = 0;
                    session.cancel_injection_buffer();
                    if let Some(run) = &mut session.restore_run {
                        run.cancel_injection();
                    }
                    session.record_resume(id);
                }
                let response = if accepted { CONTROL } else { CONTROL_REJECTED };
                client.control(response, self.control_state(attachment, Some(client)));
            }
            _ => return Err(io::Error::other("Invalid terminal message")),
        }
        Ok(())
    }

    fn control_state(&self, attachment: Attachment, current: Option<&Connection>) -> [u8; 25] {
        let Some(session) = self.sessions.get(&attachment.session) else {
            return [0; 25];
        };
        let controller = &session.controller;
        let target = Attachment {
            session: attachment.session,
            client: controller.owner,
            checkpoint: attachment.checkpoint,
        };
        let connected = controller.owner.is_some()
            && current
                .into_iter()
                .chain(self.connections.values())
                .any(|client| client.closing.is_none() && client.attachment == Some(target));
        let mut state = [0; 25];
        state[..24].copy_from_slice(&controller.identified_revision());
        state[24] = u8::from(connected);
        state
    }

    fn publish_control(&mut self) {
        let mut changes = Vec::new();
        for (fd, client) in &self.connections {
            if let Some(attachment) = client.attachment.filter(|active| active.client.is_some()) {
                if client.closing.is_none() {
                    let state = self.control_state(attachment, None);
                    if client.observed_control != Some(state) {
                        changes.push((*fd, state));
                    }
                }
            }
        }
        for (fd, state) in changes {
            if let Some(client) = self.connections.get_mut(&fd) {
                client.control(CONTROL, state);
            }
        }
    }

    fn update_session(
        &mut self,
        id: Identifier,
        session: &mut ManagedSession,
        events: i16,
    ) -> io::Result<bool> {
        let status = session.pty.child.try_wait()?;
        if events & libc::POLLNVAL != 0 {
            return Err(io::Error::other("Terminal PTY descriptor is unavailable"));
        }
        if status.is_none() && events & libc::POLLOUT != 0 && events & libc::POLLHUP == 0 {
            // The injection only goes out ahead of nothing the person typed: their input cancels
            // it, so the two never interleave.
            if session.pending_input.is_empty() {
                flush(&mut session.injection, &mut session.pty.master)?;
                if session.injection.is_empty() {
                    session.injection_partial = false;
                }
            }
            flush(&mut session.pending_input, &mut session.pty.master)?;
            if session.pending_input.is_empty() {
                session.reply_overflow_logged = false;
            }
        }
        if events & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 || status.is_some() {
            let drained = self.read_output(id, session)?;
            if let Some(status) = status.filter(|_| drained) {
                let final_sequence = session.state.as_ref().map(LiveTerminalState::sequence);
                self.keep_resume(id, session.resume, ResumeFailure::Ended);
                self.finish_session(
                    id,
                    &format!("Terminal shell ended ({status})"),
                    final_sequence,
                );
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// Show `packet` in the pane: advance the terminal state and queue it for every attached client.
    fn publish_output(
        &mut self,
        id: Identifier,
        session: &mut ManagedSession,
        packet: &[u8],
    ) -> io::Result<()> {
            if let Some(state) = &mut session.state {
                let budget = (MAX_QUEUE + MAX_PENDING_REPLIES)
                    .saturating_sub(session.pending_input.len());
                let replies = state.advance(packet, budget)?;
                session.pending_input.extend(replies.bytes);
                if replies.overflow && !session.reply_overflow_logged {
                    // Pausing reads here can deadlock a process writing queries
                    // before it reads replies. Keep the display current and
                    // report deliberate loss of replies past the hard bound.
                    log_error!("Local terminal session {id:x?} exceeded its reply budget; some query replies were dropped");
                    session.reply_overflow_logged = true;
                }
            }
            let sequenced = session
                .state
                .as_ref()
                .and_then(LiveTerminalState::last_event);
            for client in self.active_attachments(id) {
                let (kind, packet) = if client.sequenced {
                    (
                        REPLAY_OUTPUT,
                        sequenced.ok_or_else(|| io::Error::other(REPLAY_GAP))?,
                    )
                } else {
                    (OUTPUT, packet)
                };
                let reserve = if client
                    .attachment
                    .is_some_and(|active| active.client.is_some())
                {
                    CONTROL_RESERVE
                } else {
                    0
                };
                if client.outgoing.len() + HEADER_SIZE + packet.len() <= MAX_QUEUE - reserve
                {
                    client.queue(kind, packet);
                } else {
                    client.end_output_behind();
                }
            }

        Ok(())
    }

    fn read_output(&mut self, id: Identifier, session: &mut ManagedSession) -> io::Result<bool> {
        let mut bytes = [0; READ_SIZE];
        for _ in 0..4 {
            let capacity = self.output_capacity(id, session);
            if capacity == 0 {
                return Ok(false);
            }
            match session.pty.master.read(&mut bytes[..capacity]) {
                Ok(0) => return Ok(true),
                Ok(count) => {
                    if let Some(readiness) = &mut session.readiness {
                        readiness.observe(&bytes[..count]);
                        // The first prompt is the shell, whatever its startup files did before.
                        if readiness.complete() {
                            session.pty.settle_image();
                        }
                    }
                    session.last_output = Instant::now();
                    session.line.printed(&bytes[..count]);
                    if session.agent.observe(&bytes[..count]) {
                        session.agent_reported(id);
                    }
                    if let Some(report) = session.agent.proven.take() {
                        // SAFETY: the descriptor is the session's own open terminal.
                        let foreground = unsafe { libc::tcgetpgrp(session.pty.master.as_raw_fd()) };
                        session.resume_command.reported(&report, session.pty.child.id(), foreground);
                    }
                    self.publish_output(id, session, &bytes[..count])?;
                }
                // Some Unix PTYs report EIO when the last slave descriptor closes.
                Err(error)
                    if error.kind() == io::ErrorKind::WouldBlock
                        || error.raw_os_error() == Some(libc::EIO) =>
                {
                    return Ok(true)
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
        Ok(false)
    }

    fn output_capacity(&self, id: Identifier, session: &ManagedSession) -> usize {
        self.connections
            .values()
            .filter(|client| {
                client.closing.is_none()
                    && client.attachment.is_some_and(|attachment| {
                        attachment.session == id && session.controller.permits(attachment.client)
                    })
            })
            // An unfinished replacement cannot pace a live controller's PTY.
            .min_by_key(|client| client.checkpoint_ack.is_some())
            .map_or(READ_SIZE, |client| {
                let ceiling = if session.controller.is_legacy() {
                    MAX_QUEUE
                } else {
                    MAX_QUEUE - CONTROL_RESERVE
                };
                READ_SIZE.min(ceiling.saturating_sub(
                    client.outgoing.len()
                        + HEADER_SIZE
                        + usize::from(client.sequenced) * SEQUENCE_SIZE,
                ))
            })
    }

    fn active_attachments(&mut self, id: Identifier) -> impl Iterator<Item = &mut Connection> {
        self.connections.values_mut().filter(move |client| {
            client.closing.is_none() && client.attachment.is_some_and(|active| active.session == id)
        })
    }

    fn finish_session(&mut self, id: Identifier, message: &str, final_sequence: Option<u64>) {
        self.forget_saved_session(id);
        if let Some(ended) = self.used_identifiers.get_mut(&id) {
            *ended = Some(EndedSession {
                reason: message.to_owned(),
                final_sequence,
            });
        }
        for client in self.active_attachments(id) {
            client.end(message);
        }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stopping_shells.extend(
            self.sessions
                .drain()
                .map(|(_, session)| session.pty.begin_stop()),
        );
        while !self.stopping_shells.is_empty() {
            reap_shells(&mut self.stopping_shells);
            // The kernel can keep a killed process for hours. An owner that waited for it would hold
            // the lock on its saved sessions, and no other could take its place.
            if self.stopping_shells.iter().all(|shell| shell.killed_for(KILLED_SHELL_LIMIT)) {
                for shell in &self.stopping_shells {
                    log_error!("Leaving without local terminal shell {}, which was killed and is still there.", shell.id());
                }
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

pub(crate) fn descriptor_budget() -> io::Result<usize> {
    let mut limit = std::mem::MaybeUninit::<libc::rlimit>::uninit();
    check(unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, limit.as_mut_ptr()) })?;
    let limit = unsafe { limit.assume_init() };
    Ok(usize::try_from(limit.rlim_cur)
        .unwrap_or(usize::MAX)
        .saturating_sub(FD_HEADROOM))
}

fn descriptor_exhausted(error: &io::Error) -> bool {
    matches!(error.raw_os_error(), Some(libc::EMFILE | libc::ENFILE))
}

fn reap_shells(shells: &mut Vec<StoppingShell>) {
    shells.retain_mut(|shell| !shell.reaped());
}

/// Entries in each list of a restart status, chosen so both full lists and the rest of the
/// reply stay under `MAX_FRAME`. The totals say when a list was cut.
pub(crate) const MAX_STATUS_ENTRIES: usize = 200;

struct AgentEntry {
    session: Identifier,
    awaiting_input: bool,
    for_seconds: u64,
    quiet_seconds: u64,
    resumable: bool,
}

fn status_reply(
    state: &str,
    owner_pid: u32,
    error: Option<&str>,
    mut agents: Vec<AgentEntry>,
    mut resumes: Vec<(Identifier, ResumeState)>,
    not_kept: &BTreeMap<Identifier, &BTreeSet<String>>,
) -> serde_json::Value {
    let (agents_total, resumes_total) = (agents.len(), resumes.len());
    // What a person has to act on is kept when a list is cut: the longest waits, then failures,
    // and an agent that lost something before one that did not.
    agents.sort_by_key(|agent| (std::cmp::Reverse(agent.for_seconds), agent.session));
    resumes.sort_by_key(|(id, state)| {
        let order = match state {
            ResumeState::Failed(_) => 0,
            ResumeState::Back if not_kept.contains_key(id) => 2,
            ResumeState::Back => 3,
            _ => 1,
        };
        (order, *id)
    });
    let agents: Vec<_> = agents
        .iter()
        .take(MAX_STATUS_ENTRIES)
        .map(|agent| {
            serde_json::json!({
                "session": session_text(agent.session),
                "activity": if agent.awaiting_input { "awaitingInput" } else { "working" },
                "forSeconds": agent.for_seconds,
                "quietSeconds": agent.quiet_seconds,
                "resumable": agent.resumable,
            })
        })
        .collect();
    let resumes: Vec<_> = resumes
        .iter()
        .take(MAX_STATUS_ENTRIES)
        .map(|(id, state)| {
            let mut entry = serde_json::json!({
                "session": session_text(*id),
                "state": state.name(),
            });
            if let ResumeState::Failed(reason) = state {
                entry["reason"] = serde_json::Value::from(reason.code());
            }
            // Only once it is back: until then nothing has been lost, and a full list of entries
            // that carry both this and a longer state would not fit a frame.
            if let (ResumeState::Back, Some(codes)) = (state, not_kept.get(id)) {
                entry["notKept"] = serde_json::json!(codes);
            }
            entry
        })
        .collect();
    let mut status = serde_json::json!({
        "state": state,
        "busy": agents_total,
        "ownerPid": owner_pid,
        "agentsTotal": agents_total,
        "agents": agents,
        "resumesTotal": resumes_total,
        "resumes": resumes,
        // What is with other owners is added by the frontend, which is the one to know. Without
        // any, this tells the answer from that of a release that has no such list.
        "held": [],
        "heldTotal": 0,
    });
    if let Some(error) = error {
        status["error"] = serde_json::Value::from(error);
    }
    status
}

/// The session identifier as the app writes a UUID, lowercase and hyphenated.
pub(crate) fn session_text(id: Identifier) -> String {
    let text = hex::encode(id);
    format!(
        "{}-{}-{}-{}-{}",
        &text[..8],
        &text[8..12],
        &text[12..16],
        &text[16..20],
        &text[20..]
    )
}

fn log_resume_failure(id: Identifier, state: ResumeState) {
    if let ResumeState::Failed(reason) = state {
        log_error!(
            "Terminal restore resume failed: session {} code {}",
            session_text(id),
            reason.code()
        );
    }
}

struct ManagedSession {
    pty: Session,
    shell: Option<Seen>,
    /// What the session ran in before, until nothing is left of it. No command is typed until then.
    leftover: Option<Leftover>,
    controller: Controller,
    pending_input: VecDeque<u8>,
    reply_overflow_logged: bool,
    state: Option<LiveTerminalState>,
    readiness: Option<ShellReadiness>,
    agent: AgentActivityScanner,
    resume_command: ResumeCommand,
    restore_run: Option<RestoreRun>,
    /// A resume is typed at most once for each shell, unless a person asks for it again.
    restore_ran: bool,
    restore_revision: u64,
    /// The line that starts a resume, kept apart from the person's own input so that a
    /// cancellation can drop what was not yet written.
    injection: VecDeque<u8>,
    /// Part of the launcher line is already in the shell, so a cancellation must clear it.
    injection_partial: bool,
    /// A person has typed in this pane, so the shell may no longer be where a saved command
    /// expects it.
    user_input_seen: bool,
    /// Where this session's resume stands. It outlives `restore_run`.
    resume: Option<ResumeState>,
    last_output: Instant,
    line: WholeLine,
}

/// What the shell has as its pane's id, as `with_integration` leaves it.
fn pane_of(options: &LaunchOptions, id: Identifier) -> String {
    options.environment_value("MYTERM_PANE_ID").map_or_else(|| session_text(id), str::to_owned)
}

fn seen_shell(pty: &Session) -> Option<Seen> {
    libc::pid_t::try_from(pty.child.id()).ok().and_then(Seen::now)
}

impl ManagedSession {
    fn set_resume(&mut self, id: Identifier, state: ResumeState) {
        if self.resume != Some(state) {
            self.resume = Some(state);
            log_resume_failure(id, state);
        }
    }

    /// Call after anything that can move the run on.
    fn record_resume(&mut self, id: Identifier) {
        if let Some(state) = self.restore_run.as_ref().map(RestoreRun::state) {
            self.set_resume(id, state);
        }
    }

    /// A report is also how a resume a person typed later, after a failure, is seen.
    fn agent_reported(&mut self, id: Identifier) {
        if let Some(run) = &mut self.restore_run {
            run.agent_reported();
            self.record_resume(id);
        } else if matches!(self.resume, Some(ResumeState::Failed(_))) {
            self.set_resume(id, ResumeState::Back);
        }
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct RestoreSettings {
    command: Option<String>,
    directory: Option<std::path::PathBuf>,
    /// Run the command now instead of waiting for a restart.
    #[serde(default)]
    run: bool,
    /// With `run`, a person asked for a resume that already ran, or that they typed ahead of.
    #[serde(default)]
    retry: bool,
    /// Orders requests from one client, so a late one cannot undo a newer one.
    #[serde(default)]
    revision: u64,
    /// The command came from a decision the person just made, not from what the app remembers.
    #[serde(default)]
    rearm: Option<String>,
}

/// What an agent last reported through its hook.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AgentState {
    Ready,
    Working,
    Finished,
    AwaitingInput,
    Exited,
}

impl AgentState {
    /// The names are the ones `AgentActivityMarker` accepts, so the same hook feeds both.
    fn named(name: &str) -> Option<Self> {
        match name {
            "ready" | "started" | "session_start" | "sessionstart" => Some(Self::Ready),
            "working" | "busy" => Some(Self::Working),
            "finished" | "idle" | "stop" => Some(Self::Finished),
            "awaiting_input" | "awaitinginput" | "waiting" | "notification" => {
                Some(Self::AwaitingInput)
            }
            "exited" | "session_end" | "sessionend" => Some(Self::Exited),
            _ => None,
        }
    }

    fn is_busy(self) -> bool {
        matches!(self, Self::Working | Self::AwaitingInput)
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum ScanPhase {
    #[default]
    Ground,
    Escape,
    Osc,
    OscEscape,
}

/// Follows the agent reports in a pane's output, `ESC ] 7337 ; agent=…;event=… ST`, one byte at
/// a time so a report split across reads is still seen. Everything else in the stream, other
/// escape sequences included, is skipped without being kept.
#[derive(Default)]
struct AgentActivityScanner {
    phase: ScanPhase,
    payload: Vec<u8>,
    /// The sequence is not an agent report, or is too long to be one, so its bytes are dropped.
    skipping: bool,
    state: Option<AgentState>,
    /// Which agent made the last report.
    name: Option<String>,
    /// The window title the pane last set.
    title: Option<String>,
    /// What a report has to be proven with, and the newest that was.
    key: String,
    proven: Option<Report>,
    /// When `state` last changed.
    since: Option<Instant>,
    /// The same moment by the clock. Kept rather than worked out again, so it reads the same each time.
    since_date: Option<std::time::SystemTime>,
    /// A report from a live agent arrived in the bytes being observed.
    reported: bool,
    /// The newest observer sequence applied. A report numbered no higher describes the turn
    /// earlier than what is already known, whatever order the reports arrived in.
    last_sequence: Option<u64>,
}

impl AgentActivityScanner {
    /// `key` is what the hooks of this shell prove their reports with.
    fn proving(key: String) -> Self {
        Self { key, ..Self::default() }
    }

    const PREFIX: &'static [u8] = b"7337;";
    /// The same cap the app puts on a report, so a stream of text cannot become one.
    const MAX_PAYLOAD: usize = 8192;
    const MAX_TITLE: usize = 256;
    const BELL: u8 = 0x07;
    const CANCEL: u8 = 0x18;
    const SUBSTITUTE: u8 = 0x1a;
    const ESCAPE: u8 = 0x1b;

    fn is_busy(&self) -> bool {
        self.state.is_some_and(AgentState::is_busy)
    }

    /// Whether the bytes held a report from an agent that is there to make it.
    fn observe(&mut self, bytes: &[u8]) -> bool {
        self.reported = false;
        for &byte in bytes {
            self.phase = match (self.phase, byte) {
                (ScanPhase::Ground | ScanPhase::Escape, Self::ESCAPE) => ScanPhase::Escape,
                (ScanPhase::Escape, b']') => {
                    self.begin();
                    ScanPhase::Osc
                }
                (ScanPhase::Ground | ScanPhase::Escape, _) => ScanPhase::Ground,
                (ScanPhase::Osc, Self::BELL) => {
                    self.finish();
                    ScanPhase::Ground
                }
                (ScanPhase::Osc, Self::ESCAPE) => ScanPhase::OscEscape,
                (ScanPhase::Osc, Self::CANCEL | Self::SUBSTITUTE) => ScanPhase::Ground,
                (ScanPhase::Osc, _) => {
                    self.collect(byte);
                    ScanPhase::Osc
                }
                (ScanPhase::OscEscape, b'\\') => {
                    self.finish();
                    ScanPhase::Ground
                }
                (ScanPhase::OscEscape, b']') => {
                    self.begin();
                    ScanPhase::Osc
                }
                (ScanPhase::OscEscape, Self::ESCAPE) => ScanPhase::OscEscape,
                (ScanPhase::OscEscape, _) => ScanPhase::Ground,
            };
        }
        self.reported
    }

    fn begin(&mut self) {
        self.payload.clear();
        self.skipping = false;
    }

    fn collect(&mut self, byte: u8) {
        if self.skipping {
            return;
        }
        let kept = self.payload.len();
        let wanted = [Self::PREFIX, b"0;", b"2;"].iter().any(|prefix| {
            let compared = kept.min(prefix.len());
            self.payload[..compared] == prefix[..compared]
                && prefix.get(kept).is_none_or(|expected| *expected == byte)
        });
        if !wanted || kept >= Self::PREFIX.len() + Self::MAX_PAYLOAD {
            self.skipping = true;
            self.payload.clear();
            return;
        }
        self.payload.push(byte);
    }

    fn finish(&mut self) {
        if let Some(title) = self
            .payload
            .strip_prefix(b"0;")
            .or_else(|| self.payload.strip_prefix(b"2;"))
            .filter(|_| !self.skipping)
        {
            let title: String = String::from_utf8_lossy(title)
                .chars()
                .filter(|character| !character.is_control())
                .take(Self::MAX_TITLE)
                .collect();
            self.title = (!title.is_empty()).then_some(title);
        }
        let report = (!self.skipping)
            .then(|| self.payload.strip_prefix(Self::PREFIX))
            .flatten()
            .and_then(|fields| std::str::from_utf8(fields).ok())
            .and_then(|fields| {
                Self::state(fields).map(|report| (report, Self::agent_name(fields)))
            });
        if let Some(((state, sequence), name)) = report {
            let proven = std::str::from_utf8(&self.payload[Self::PREFIX.len()..])
                .ok()
                .and_then(|fields| Report::proven(fields, &self.key));
            self.proven = proven.or(self.proven.take());
            let stale = matches!((sequence, self.last_sequence), (Some(new), Some(last)) if new <= last);
            if !stale {
                if sequence.is_some() {
                    self.last_sequence = sequence;
                }
                // A session that starts again mid-turn, as one does while compacting, reports
                // `ready`. Only the turn ending or the agent leaving ends a busy state.
                if !(state == AgentState::Ready && self.is_busy()) {
                    if self.state != Some(state) {
                        self.since = Some(Instant::now());
                        self.since_date = Some(std::time::SystemTime::now());
                    }
                    self.state = Some(state);
                }
                self.name = name;
                self.reported |= state != AgentState::Exited;
            }
        }
        self.payload.clear();
    }

    fn agent_name(fields: &str) -> Option<String> {
        fields
            .split(';')
            .filter_map(|field| field.split_once('='))
            .find(|(key, _)| key.trim().eq_ignore_ascii_case("agent"))
            .map(|(_, value)| value.trim().chars().take(Self::MAX_TITLE).collect())
    }

    /// A report needs both an agent and an event it knows, as the app requires.
    fn state(fields: &str) -> Option<(AgentState, Option<u64>)> {
        let mut agent = false;
        let mut state = None;
        let mut sequence = None;
        for field in fields.split(';') {
            let Some((key, value)) = field.split_once('=') else {
                continue;
            };
            let (key, value) = (key.trim().to_ascii_lowercase(), value.trim());
            if value.is_empty() {
                continue;
            }
            match key.as_str() {
                "agent" => agent = true,
                "event" => state = AgentState::named(&value.to_ascii_lowercase()),
                // Plain decimal digits only, as the app reads it.
                "seq" => {
                    sequence = (value.len() <= 15
                        && !value.starts_with('0')
                        && value.bytes().all(|byte| byte.is_ascii_digit()))
                    .then(|| value.parse().ok())
                    .flatten();
                }
                _ => {}
            }
        }
        state.filter(|_| agent).map(|state| (state, sequence))
    }
}

struct ShellReadiness {
    marker: Vec<u8>,
    matched: usize,
}

impl ShellReadiness {
    fn new(marker: Vec<u8>) -> Self {
        Self { marker, matched: 0 }
    }

    fn complete(&self) -> bool {
        self.matched == self.marker.len()
    }

    fn observe(&mut self, bytes: &[u8]) {
        if self.complete() {
            return;
        }
        for byte in bytes {
            if *byte == self.marker[self.matched] {
                self.matched += 1;
                if self.complete() {
                    return;
                }
            } else {
                self.matched = usize::from(*byte == self.marker[0]);
            }
        }
    }
}

struct Controller {
    owner: Option<Identifier>,
    revision: u64,
}

impl Controller {
    fn new(owner: Option<Identifier>) -> Self {
        let revision = u64::from(owner.is_some());
        Self { owner, revision }
    }

    fn is_legacy(&self) -> bool {
        self.revision == 0
    }

    fn permits(&self, client: Option<Identifier>) -> bool {
        self.is_legacy() || client.is_some_and(|id| self.owner == Some(id))
    }

    fn identified_revision(&self) -> [u8; 24] {
        let mut state = [0; 24];
        state[..16].copy_from_slice(&self.owner.unwrap_or(NO_OWNER));
        state[16..].copy_from_slice(&self.revision.to_be_bytes());
        state
    }

    fn change(&mut self, kind: u8, requester: Identifier, expected: [u8; 24]) -> io::Result<bool> {
        if expected != self.identified_revision()
            || (kind == RELEASE_CONTROL && self.owner != Some(requester))
        {
            return Ok(false);
        }
        let owner = (kind == TAKE_CONTROL).then_some(requester);
        if self.owner != owner {
            self.revision = self
                .revision
                .checked_add(1)
                .ok_or_else(|| io::Error::other("Terminal controller revision exhausted"))?;
            self.owner = owner;
        }
        Ok(true)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Attachment {
    session: Identifier,
    client: Option<Identifier>,
    checkpoint: bool,
}

impl Attachment {
    fn parse(kind: u8, payload: &[u8]) -> io::Result<(Self, Option<LaunchOptions>)> {
        let invalid =
            || io::Error::other("A terminal session and local client identifier are required");
        match kind {
            START | ATTACH => {
                let session = payload.try_into().map_err(|_| {
                    io::Error::other("A 16-byte terminal session identifier is required")
                })?;
                let launch = (kind == START).then(LaunchOptions::default);
                Ok((
                    Self {
                        session,
                        client: None,
                        checkpoint: false,
                    },
                    launch,
                ))
            }
            LAUNCH | VIEW_ATTACH | CHECKPOINT_LAUNCH | CHECKPOINT_ATTACH => {
                let (session, payload) = payload.split_first_chunk::<16>().ok_or_else(invalid)?;
                let (client, settings) = payload.split_first_chunk::<16>().ok_or_else(invalid)?;
                if *client == NO_OWNER || *session == NO_OWNER {
                    return Err(invalid());
                }
                let launch = if matches!(kind, LAUNCH | CHECKPOINT_LAUNCH) {
                    Some(LaunchOptions::parse(settings)?)
                } else if settings.is_empty() {
                    None
                } else {
                    return Err(io::Error::other(
                        "Unexpected local terminal attachment settings",
                    ));
                };
                Ok((
                    Self {
                        session: *session,
                        client: Some(*client),
                        checkpoint: matches!(kind, CHECKPOINT_LAUNCH | CHECKPOINT_ATTACH),
                    },
                    launch,
                ))
            }
            _ => Err(io::Error::other(
                "Start or attach to a terminal session first",
            )),
        }
    }
}

struct Connection {
    stream: UnixStream,
    server_pid: u32,
    peer_events: PeerEvents,
    incoming: Vec<u8>,
    outgoing: VecDeque<u8>,
    input_blocked: bool,
    input_close_deadline: Option<Instant>,
    attachment: Option<Attachment>,
    observed_control: Option<[u8; 25]>,
    handshake_deadline: Instant,
    snapshot: Option<SnapshotDelivery>,
    replay: VecDeque<u8>,
    replay_negotiated: bool,
    sequenced_view_negotiated: bool,
    sequenced: bool,
    checkpoint_ack: Option<(u64, Instant)>,
    pending_permission: Option<permissions::PendingCheck>,
    closing: Option<Instant>,
    tail_geometry: bool,
}

impl Connection {
    fn new(stream: UnixStream, server_pid: u32) -> io::Result<Self> {
        Ok(Self {
            peer_events: PeerEvents::new(&stream)?,
            stream,
            server_pid,
            incoming: Vec::new(),
            outgoing: VecDeque::new(),
            input_blocked: false,
            input_close_deadline: None,
            attachment: None,
            observed_control: None,
            handshake_deadline: Instant::now() + HANDSHAKE_TIMEOUT,
            snapshot: None,
            replay: VecDeque::new(),
            replay_negotiated: false,
            sequenced_view_negotiated: false,
            sequenced: false,
            checkpoint_ack: None,
            pending_permission: None,
            closing: None,
            tail_geometry: false,
        })
    }

    fn poll_descriptor(&self) -> libc::pollfd {
        let mut events = 0;
        if self.closing.is_none() && !self.input_blocked {
            events |= libc::POLLIN;
        }
        if self.has_pending_frames() {
            events |= libc::POLLOUT;
        }
        poll_descriptor(self.stream.as_raw_fd(), events)
    }

    fn has_pending_frames(&self) -> bool {
        self.snapshot.is_some() || !self.replay.is_empty() || !self.outgoing.is_empty()
    }

    fn flush(&mut self) -> io::Result<()> {
        if let Some(snapshot) = &mut self.snapshot {
            if !snapshot.flush(&mut self.stream)? {
                return Ok(());
            }
            self.snapshot = None;
        }
        flush(&mut self.replay, &mut self.stream)?;
        if !self.replay.is_empty() {
            return Ok(());
        }
        flush(&mut self.outgoing, &mut self.stream)
    }

    fn handshake_expired(&self) -> bool {
        self.attachment.is_none() && Instant::now() >= self.handshake_deadline
    }

    fn queue(&mut self, kind: u8, bytes: &[u8]) {
        queue_frame(&mut self.outgoing, kind, bytes);
        self.tail_geometry = kind == GEOMETRY && bytes.len() == 4;
    }

    fn can_queue(&self, length: usize) -> bool {
        self.outgoing.len() + length <= MAX_QUEUE
    }

    fn geometry(&mut self, geometry: &[u8]) {
        if self.tail_geometry {
            // A completely unsent geometry at the tail has no output or
            // acknowledgement between it and the replacement.
            self.outgoing
                .truncate(self.outgoing.len() - GEOMETRY_FRAME_SIZE);
        }
        self.queue_bounded(GEOMETRY, geometry);
    }

    fn queue_checkpoint_geometry(&mut self, legacy: &[u8], sequenced: &[u8]) {
        if self.sequenced {
            self.queue_bounded(REPLAY_GEOMETRY, sequenced);
        } else {
            self.queue_bounded(GEOMETRY, legacy);
        }
    }

    fn queue_bounded(&mut self, kind: u8, bytes: &[u8]) {
        if self.outgoing.len() + HEADER_SIZE + bytes.len() > MAX_QUEUE {
            self.end_output_behind();
        } else {
            self.queue(kind, bytes);
        }
    }

    fn control(&mut self, kind: u8, state: [u8; 25]) {
        self.queue_bounded(kind, &state);
        self.observed_control = Some(state);
    }

    fn end_output_behind(&mut self) {
        if self.sequenced_view_negotiated && self.sequenced {
            self.close_with_frame(OUTPUT_BEHIND, &[]);
        } else {
            self.end("Local terminal output fell behind. Reattach to continue.");
        }
    }

    fn end(&mut self, message: &str) {
        self.close_with_frame(END, message.as_bytes());
    }

    fn close_with_frame(&mut self, kind: u8, payload: &[u8]) {
        if self.closing.is_none() {
            self.queue(kind, payload);
            self.closing = Some(Instant::now() + HANDSHAKE_TIMEOUT);
        }
    }
}

pub(crate) fn send_rejection(mut stream: UnixStream, message: &str) {
    let mut outgoing = VecDeque::new();
    queue_frame(&mut outgoing, END, message.as_bytes());
    if let Err(error) = flush(&mut outgoing, &mut stream) {
        log_error!("Could not send local terminal rejection: {error}");
    }
}

pub(crate) fn queue_frame(outgoing: &mut VecDeque<u8>, kind: u8, bytes: &[u8]) {
    outgoing.push_back(kind);
    outgoing.extend((bytes.len() as u32).to_be_bytes());
    outgoing.extend(bytes);
}

fn poll_descriptor(fd: RawFd, events: i16) -> libc::pollfd {
    libc::pollfd {
        fd,
        events,
        revents: 0,
    }
}

pub(crate) fn flush(queue: &mut VecDeque<u8>, writer: &mut impl Write) -> io::Result<()> {
    while !queue.is_empty() {
        match writer.write(queue.as_slices().0) {
            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(count) => {
                queue.drain(..count);
            }
            Err(error) if retryable(&error) => break,
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn retryable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

#[cfg(test)]
#[path = "server_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "permission_tests.rs"]
mod permission_tests;
fn hex_token(id: &Identifier) -> String {
    id.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn startup_token() -> String {
    let bytes: [u8; 16] = rand::random();
    let text: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &text[..8],
        &text[8..12],
        &text[12..16],
        &text[16..20],
        &text[20..]
    )
}

impl ManagedSession {
    /// Drops what was not yet written of a typed launcher line. If some of it was written, the
    /// shell holds a fragment, so its line is cleared before anything else is sent, or the next
    /// thing typed would join it. Control-U clears the line in sh, bash, zsh and fish.
    fn cancel_injection_buffer(&mut self) {
        drop_injection(&mut self.pending_input, &mut self.injection, &mut self.injection_partial);
    }
}

pub(crate) fn drop_injection(
    pending_input: &mut VecDeque<u8>,
    injection: &mut VecDeque<u8>,
    partial: &mut bool,
) {
    if *partial && !injection.is_empty() {
        pending_input.push_back(0x15);
    }
    injection.clear();
    *partial = false;
}

/// The app that launched this shell is set not to bring agents back.
fn resume_off(options: &LaunchOptions) -> bool {
    options.environment_value("MYTERM_RESUME_AGENTS") == Some("off")
}

/// Whether the shell, rather than a program it started, owns the terminal right now.
/// An agent that last reported working or waiting is still there when something other than the
/// shell holds the terminal, or when the shell's process now runs another program, as it does when
/// an agent is started with `exec`. A shell with its prompt back means the agent was killed.
fn agent_may_be_running(session: &ManagedSession) -> bool {
    !shell_is_foreground(session) || session.pty.image_changed()
}

fn shell_is_foreground(session: &ManagedSession) -> bool {
    // SAFETY: the descriptor is the session's own open terminal.
    let foreground = unsafe { libc::tcgetpgrp(session.pty.master.as_raw_fd()) };
    // The shell leads its own session, so its process group is its process ID.
    foreground > 0 && foreground as u32 == session.pty.child.id()
}
