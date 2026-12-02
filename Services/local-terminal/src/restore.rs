//! Durable launch specs for terminal sessions.
//!
//! A reboot kills every shell and the session owner with them. The specs on disk let the next
//! owner bring each shell back in its folder without waiting for a client to ask.

use crate::session::LaunchOptions;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;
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
    /// Typed into the restored shell once, after it has had time to draw its prompt.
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

    /// The settings for the replacement shell, or `None` when the folder it belongs in is gone.
    /// Starting somewhere else would run an agent's resume command outside its conversation.
    pub(crate) fn restart_options(&self) -> io::Result<Option<LaunchOptions>> {
        let mut options = self.options.revalidated()?;
        if let Some(directory) = &self.directory {
            options.set_working_directory(directory.clone());
        }
        match options.working_directory() {
            Some(directory) if !directory.is_dir() => Ok(None),
            _ => Ok(Some(options)),
        }
    }
}

/// The command is typed into a shell, so a control character could end the line early or
/// smuggle in a second command.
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

    /// Replace the file in one rename so a crash mid-write leaves the previous state intact.
    pub(crate) fn save(&self, sessions: &BTreeMap<Identifier, SavedSession>) -> io::Result<()> {
        let document = Document {
            version: FORMAT_VERSION,
            sessions: sessions.values().cloned().collect(),
        };
        let bytes = serde_json::to_vec(&document).map_err(io::Error::other)?;
        let temporary = self.path.with_extension("tmp");
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&temporary)?;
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

/// Every wait and window in a restore, so tests can run them in milliseconds.
#[derive(Clone)]
pub struct RestoreTiming {
    /// How long a shell must be silent before it is treated as sitting at its prompt.
    pub quiet: Duration,
    /// Stops waiting for that silence, for shells that print continuously.
    pub shell_deadline: Duration,
    /// A resume that fails sooner than this is assumed to have hit a service that was not ready.
    /// One that ran longer may have been left on purpose.
    pub early_failure_window: Duration,
    /// One retry per entry. The list's length is the retry limit.
    pub backoff: Vec<Duration>,
    /// How long to hold the resume for the network before telling the person it is waiting.
    pub network_wait_cap: Duration,
    pub network_poll: Duration,
}

impl Default for RestoreTiming {
    fn default() -> Self {
        Self {
            quiet: Duration::from_millis(400),
            shell_deadline: Duration::from_secs(6),
            early_failure_window: Duration::from_secs(30),
            backoff: vec![
                Duration::from_secs(5),
                Duration::from_secs(15),
                Duration::from_secs(45),
            ],
            network_wait_cap: Duration::from_secs(120),
            network_poll: Duration::from_secs(1),
        }
    }
}

enum Phase {
    Waiting,
    Running { started: Instant },
    Backoff { until: Instant },
    Finished,
}

/// One restored shell's resume command: held for the network, typed once, and retried while it
/// keeps failing early. It lives with the shell, so a client never has to be attached.
pub(crate) struct RestoreRun {
    command: String,
    phase: Phase,
    retries: usize,
    spawned: Instant,
    last_output: Option<Instant>,
    waiting_for_network_since: Option<Instant>,
    offline_notice_sent: bool,
    marker: Vec<u8>,
    tail: Vec<u8>,
}

const MARKER_TAIL: usize = 1024;

impl RestoreRun {
    pub(crate) fn new(command: String) -> Self {
        Self {
            command,
            phase: Phase::Waiting,
            retries: 0,
            spawned: Instant::now(),
            last_output: None,
            waiting_for_network_since: None,
            offline_notice_sent: false,
            marker: Vec::new(),
            tail: Vec::new(),
        }
    }

    /// Input to type when the attempt that was running has ended, if it failed for good.
    pub(crate) fn observe_output(
        &mut self,
        bytes: &[u8],
        timing: &RestoreTiming,
    ) -> Option<Vec<u8>> {
        self.last_output = Some(Instant::now());
        let Phase::Running { started } = self.phase else {
            return None;
        };
        self.tail.extend_from_slice(bytes);
        if self.tail.len() > MARKER_TAIL {
            self.tail.drain(..self.tail.len() - MARKER_TAIL);
        }
        let at = self
            .tail
            .windows(self.marker.len())
            .position(|window| window == self.marker)?;
        let rest = &self.tail[at + self.marker.len()..];
        let end = rest.iter().position(|byte| *byte == 0x07)?;
        let status: i32 = std::str::from_utf8(&rest[..end]).ok()?.parse().ok()?;
        self.tail.clear();
        if status == 0 || started.elapsed() >= timing.early_failure_window {
            self.phase = Phase::Finished;
            return None;
        }
        match timing.backoff.get(self.retries) {
            Some(delay) => {
                self.phase = Phase::Backoff {
                    until: Instant::now() + *delay,
                };
                self.retries += 1;
                None
            }
            None => {
                self.phase = Phase::Finished;
                Some(notice(
                    "the agent could not be resumed automatically. The shell is ready.",
                ))
            }
        }
    }

    /// Input to type now, if any.
    pub(crate) fn advance(
        &mut self,
        token: &str,
        network: bool,
        timing: &RestoreTiming,
    ) -> Option<Vec<u8>> {
        let now = Instant::now();
        match self.phase {
            Phase::Waiting => {
                let at_prompt = self
                    .last_output
                    .is_some_and(|last| now.duration_since(last) >= timing.quiet)
                    || now.duration_since(self.spawned) >= timing.shell_deadline;
                if !at_prompt {
                    return None;
                }
                self.start_or_wait(token, network, timing)
            }
            Phase::Backoff { until } if now >= until => {
                self.start_or_wait(token, network, timing)
            }
            _ => None,
        }
    }

    pub(crate) fn is_finished(&self) -> bool {
        matches!(self.phase, Phase::Finished)
    }

    pub(crate) fn needs_network(&self) -> bool {
        matches!(self.phase, Phase::Waiting | Phase::Backoff { .. })
    }

    fn start_or_wait(
        &mut self,
        token: &str,
        network: bool,
        timing: &RestoreTiming,
    ) -> Option<Vec<u8>> {
        let now = Instant::now();
        if !network {
            let since = *self.waiting_for_network_since.get_or_insert(now);
            if !self.offline_notice_sent && now.duration_since(since) >= timing.network_wait_cap {
                self.offline_notice_sent = true;
                return Some(notice(
                    "waiting for the network. The agent will resume when it is back.",
                ));
            }
            return None;
        }
        self.marker = format!("\x1b]7339;{token}-{};", self.retries).into_bytes();
        self.tail.clear();
        self.phase = Phase::Running { started: now };
        // The marker reports the command's own exit status without needing a shell hook. It is
        // printed from an escape in the format string, so the echoed text never matches it.
        Some(
            format!(
                "{}; printf '\\033]7339;{token}-{};%s\\007' \"$?\"\n",
                self.command, self.retries
            )
            .into_bytes(),
        )
    }
}

/// A line typed at the prompt so the person sees why nothing is running.
fn notice(message: &str) -> Vec<u8> {
    format!("printf '\\r\\nMyTerm: {message}\\r\\n'\n").into_bytes()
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
