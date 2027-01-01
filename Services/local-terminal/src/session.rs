use myterm_terminal_state::{Geometry, DEFAULT_SCROLLBACK};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::ffi::CStr;
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::{
    ffi::{OsStrExt, OsStringExt},
    process::CommandExt,
};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use crate::resume_command::KEY_VARIABLE;
use crate::shell_integration::ShellIntegration;

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct LaunchOptions {
    #[serde(skip_serializing_if = "Option::is_none")]
    shell: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cwd: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    arguments: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    columns: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    rows: Option<u16>,
    #[serde(rename = "cellWidth", skip_serializing_if = "Option::is_none")]
    cell_width: Option<u16>,
    #[serde(rename = "cellHeight", skip_serializing_if = "Option::is_none")]
    cell_height: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    scrollback: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    environment: Option<BTreeMap<String, String>>,
    /// Text the terminal starts with, above what the shell writes.
    #[serde(skip_serializing_if = "Option::is_none")]
    history: Option<String>,
    /// The pane's identifier and MyTerm's own shell files, set by the server itself.
    #[serde(skip)]
    integration: Option<(String, ShellIntegration)>,
    /// The startup token of a shell that is to have this server's own environment.
    #[serde(skip)]
    startup_token: Option<String>,
}

impl LaunchOptions {
    pub fn parse(payload: &[u8]) -> io::Result<Self> {
        if payload.is_empty() {
            return Ok(Self::default());
        }
        let options: Self = serde_json::from_slice(payload).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid terminal launch settings",
            )
        })?;
        for path in [&options.shell, &options.cwd].into_iter().flatten() {
            if !path.is_absolute() || path.as_os_str().as_bytes().contains(&0) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Terminal shell and working directory must use absolute paths",
                ));
            }
        }
        if options.arguments.as_ref().is_some_and(|arguments| {
            arguments.len() > 128 || arguments.iter().any(|argument| argument.contains('\0'))
        }) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid terminal shell arguments",
            ));
        }
        if options.environment.as_ref().is_some_and(|environment| {
            environment.len() > 256
                || environment.iter().any(|(key, value)| {
                    key.is_empty() || key.contains(['=', '\0']) || value.contains('\0')
                })
        }) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid terminal environment",
            ));
        }
        options.geometry()?;
        Ok(options)
    }

    /// Settings that start an equivalent shell later. The startup token belongs to the client
    /// that launched the first shell and its readiness handshake, so a restored shell must not
    /// claim it.
    pub fn for_restore(&self) -> Self {
        let mut options = self.clone();
        options.history = None;
        if let Some(environment) = &mut options.environment {
            let keeps_bash_env = managed_bash_env(environment);
            environment.retain(|name, _| restorable_variable(name) || (keeps_bash_env && name == "BASH_ENV"));
        }
        options
    }

    /// Ask the shell's startup integration to announce its first prompt with this token.
    pub fn with_startup_token(mut self, token: &str) -> Self {
        let Some(environment) = &mut self.environment else {
            self.startup_token = Some(token.into());
            return self;
        };
        environment.insert("MYTERM_STARTUP_TOKEN".into(), token.into());
        // The owner replaces this with its own process ID when it starts the shell.
        environment.insert("MYTERM_STARTUP_PARENT_PID".into(), "0".into());
        self
    }

    /// Settings read back from disk are as untrusted as a client's launch request.
    pub fn revalidated(&self) -> io::Result<Self> {
        let payload = serde_json::to_vec(self).map_err(io::Error::other)?;
        Self::parse(&payload)
    }

    pub fn take_history(&mut self) -> Option<String> {
        self.history.take()
    }

    pub fn set_geometry(&mut self, geometry: Geometry) {
        self.columns = Some(geometry.columns);
        self.rows = Some(geometry.rows);
        self.cell_width = Some(geometry.cell_width);
        self.cell_height = Some(geometry.cell_height);
    }

    pub fn shell_path(&self) -> Option<&std::path::Path> {
        self.shell.as_deref()
    }

    pub fn arguments(&self) -> &[String] {
        self.arguments.as_deref().unwrap_or(&[])
    }

    /// Agent hooks and the shell's reports come only from a shell that says which pane it is. The
    /// app on this computer says so itself and brings its own files; a client on another device
    /// cannot know where they are here.
    pub(crate) fn with_integration(mut self, pane: String, integration: &ShellIntegration) -> Self {
        self.integration = Some((pane, integration.clone()));
        self
    }

    /// Whether the client that asked for this shell brought no integration, so the server adds it.
    pub fn needs_integration(&self) -> bool {
        self.environment_value("MYTERM_PANE_ID").is_none()
    }

    pub fn environment_value(&self, name: &str) -> Option<&str> {
        self.environment.as_ref()?.get(name).map(String::as_str)
    }

    pub fn working_directory(&self) -> Option<&std::path::Path> {
        self.cwd.as_deref()
    }

    pub fn set_working_directory(&mut self, directory: PathBuf) {
        self.cwd = Some(directory);
    }

    pub fn readiness_marker(&self) -> Option<Vec<u8>> {
        let token = self
            .startup_token
            .as_deref()
            .or_else(|| self.environment_value("MYTERM_STARTUP_TOKEN"))?;
        if token.len() != 36
            || !token
                .bytes()
                .all(|byte| byte.is_ascii_hexdigit() || byte == b'-')
        {
            return None;
        }
        Some(format!("\x1b]7338;{token}\x07").into_bytes())
    }

    pub fn checkpoint_settings(&self, enabled: bool) -> io::Result<Option<(Geometry, usize)>> {
        if !enabled {
            if self.history.is_some() || self.cell_width.is_some() || self.cell_height.is_some() || self.scrollback.is_some()
            {
                return Err(io::Error::other(
                    "Terminal checkpoint settings require checkpoint launch",
                ));
            }
            return Ok(None);
        }
        let (columns, rows) = self.geometry()?;
        let (Some(cell_width), Some(cell_height)) = (self.cell_width, self.cell_height) else {
            return Err(io::Error::other(
                "Measured terminal cell geometry is required",
            ));
        };
        let geometry = Geometry {
            columns,
            rows,
            cell_width,
            cell_height,
        };
        geometry.validate()?;
        Ok(Some((
            geometry,
            self.scrollback.unwrap_or(DEFAULT_SCROLLBACK),
        )))
    }

    fn geometry(&self) -> io::Result<(u16, u16)> {
        match (self.columns, self.rows) {
            (None, None) => Ok((80, 24)),
            (Some(columns), Some(rows)) if columns > 0 && rows > 0 => Ok((columns, rows)),
            _ => Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Both initial terminal dimensions must be nonzero",
            )),
        }
    }
}

/// A saved launch is read back long after the app that built it is gone, and sits on disk. Keep
/// the variables a shell needs to look and behave the same, and leave out anything that could be
/// a credential. The app's own environment is passed through wholesale at launch, so the safe
/// default is to forget what is not known to be harmless.
/// `BASH_ENV` points at MyTerm's own shim, which sources the person's real one and routes `open`.
/// It is kept only when it really is that file: in the resource directory the same environment
/// names, and carrying the shim's identity line. Any other value is not MyTerm's to restore.
fn managed_bash_env(environment: &BTreeMap<String, String>) -> bool {
    use std::io::{BufRead, BufReader};
    let (Some(value), Some(resources)) = (environment.get("BASH_ENV"), environment.get("MYTERM_RESOURCE_DIR"))
    else {
        return false;
    };
    let (shim, resources) = (std::path::Path::new(value), std::path::Path::new(resources));
    if !shim.is_absolute() || shim.file_name().and_then(|name| name.to_str()) != Some("myterm-bash-env") {
        return false;
    }
    if shim.parent() != Some(resources) {
        return false;
    }
    let Ok(file) = File::open(shim) else {
        return false;
    };
    let mut first = String::new();
    BufReader::new(file).read_line(&mut first).is_ok() && first.trim_end() == "# MyTerm BASH_ENV shim"
}

fn restorable_variable(name: &str) -> bool {
    // Exact names only. A prefix would also admit whatever else the app's own environment holds.
    const EXACT: &[&str] = &[
        "PATH",
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "LANG",
        "TMPDIR",
        "ZDOTDIR",
        "COLORTERM",
        "TERM",
        "TERM_PROGRAM",
        "TERM_PROGRAM_VERSION",
        "LC_ALL",
        "LC_COLLATE",
        "LC_CTYPE",
        "LC_MESSAGES",
        "LC_MONETARY",
        "LC_NUMERIC",
        "LC_TIME",
        "LC_ADDRESS",
        "LC_IDENTIFICATION",
        "LC_MEASUREMENT",
        "LC_NAME",
        "LC_PAPER",
        "LC_TELEPHONE",
        "EDITOR",
        "VISUAL",
        "PAGER",
        "BROWSER",
        "MYTERM_WORKSPACE_ID",
        "MYTERM_TAB_ID",
        "MYTERM_PANE_ID",
        "MYTERM_RESUME_AGENTS",
        "MYTERM_RESOURCE_DIR",
        "MYTERM_ORIGINAL_ZDOTDIR",
        "MYTERM_ORIGINAL_BASH_ENV",
        "MYTERM_PERSISTENT_SCROLLBACK_LINES",
        "MYTERM_PERSISTENT_IMAGE_GEOMETRY",
        "MYTERM_OPEN_SHIM",
        "MYTERM_APPLICATION_SUPPORT_DIRECTORY",
    ];
    #[cfg(test)]
    const TESTING: &[&str] = &[
        "ENV",
        "MYTERM_TEST",
        "MYTERM_TEST_CD",
        "MYTERM_TEST_FLAG",
        "MYTERM_TEST_AFTER_FLAG_CD",
    ];
    #[cfg(not(test))]
    const TESTING: &[&str] = &[];
    const SECRET_WORDS: &[&str] = &["TOKEN", "SECRET", "PASSWORD", "PASSWD", "KEY", "CREDENTIAL"];
    if SECRET_WORDS.iter().any(|word| name.contains(word)) {
        return false;
    }
    EXACT.contains(&name) || TESTING.contains(&name)
}

/// The open-file limit this process started with, kept once the server raises its own.
static CHILD_FILE_LIMIT: OnceLock<libc::rlimit> = OnceLock::new();

/// Raises this process's soft open-file limit to `target`, or as close as the hard limit
/// allows. The descriptor budget follows the soft limit, so this sets how many sessions and
/// connections the server can admit.
pub fn raise_file_limit(target: libc::rlim_t) -> io::Result<()> {
    let mut limit = std::mem::MaybeUninit::<libc::rlimit>::uninit();
    check(unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, limit.as_mut_ptr()) })?;
    let limit = unsafe { limit.assume_init() };
    let _ = CHILD_FILE_LIMIT.set(limit);
    if limit.rlim_cur >= target {
        return Ok(());
    }
    let raised = libc::rlimit {
        rlim_cur: target.min(limit.rlim_max),
        rlim_max: limit.rlim_max,
    };
    check(unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &raised) })
}

/// The limit a child process gets: the one this process started with, so the shells and
/// tools a pane runs see the same limit as in any other terminal.
pub fn child_file_limit() -> Option<libc::rlimit> {
    CHILD_FILE_LIMIT.get().copied()
}

/// Gives a forked child its file limit. Async-signal-safe, for use between fork and exec.
pub fn apply_child_file_limit(limit: Option<libc::rlimit>) -> io::Result<()> {
    match limit {
        Some(limit) => check(unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &limit) }),
        None => Ok(()),
    }
}

pub struct Shell {
    executable: PathBuf,
    directory: Option<PathBuf>,
    login: bool,
    file_limit: Option<libc::rlimit>,
}

impl Shell {
    pub fn for_user() -> io::Result<Self> {
        let uid = unsafe { libc::geteuid() };
        let mut buffer = vec![0; 16_384];
        let mut entry = std::mem::MaybeUninit::<libc::passwd>::uninit();
        let mut result = std::ptr::null_mut();
        let status = unsafe {
            libc::getpwuid_r(
                uid,
                entry.as_mut_ptr(),
                buffer.as_mut_ptr(),
                buffer.len(),
                &mut result,
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status));
        }
        if result.is_null() {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                "Local terminal account is missing",
            ));
        }
        let entry = unsafe { entry.assume_init() };
        let mut executable = password_path(entry.pw_shell)?;
        if executable.as_os_str().is_empty() {
            executable = "/bin/sh".into();
        }
        let directory = password_path(entry.pw_dir)?;
        if !executable.is_absolute() || !directory.is_absolute() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Login shell and home directory must use absolute paths",
            ));
        }
        Ok(Self {
            executable,
            directory: Some(directory),
            login: true,
            file_limit: child_file_limit(),
        })
    }

    #[cfg(test)]
    pub fn for_test() -> Self {
        Self {
            executable: "/bin/sh".into(),
            directory: None,
            login: false,
            file_limit: None,
        }
    }

    #[cfg(test)]
    pub fn for_test_account(shell: PathBuf, home: PathBuf) -> Self {
        Self {
            executable: shell,
            directory: Some(home),
            login: true,
            file_limit: None,
        }
    }

    #[cfg(test)]
    pub fn with_file_limit(mut self, limit: libc::rlimit) -> Self {
        self.file_limit = Some(limit);
        self
    }

    pub fn executable(&self) -> &std::path::Path {
        &self.executable
    }

    /// The account's home folder.
    pub fn home(&self) -> Option<&std::path::Path> {
        self.directory.as_deref()
    }

    pub fn start(&self, mut options: LaunchOptions) -> io::Result<Session> {
        let mut master_fd = -1;
        let mut slave_fd = -1;
        let (columns, rows) = options.geometry()?;
        let mut size = window_size(
            columns,
            rows,
            options
                .cell_width
                .map_or(Some(0), |width| width.checked_mul(columns))
                .ok_or_else(|| io::Error::other("Terminal pixel width is too large"))?,
            options
                .cell_height
                .map_or(Some(0), |height| height.checked_mul(rows))
                .ok_or_else(|| io::Error::other("Terminal pixel height is too large"))?,
        );
        // openpty creates both descriptors on success. Ownership moves to the Files below.
        if unsafe {
            libc::openpty(
                &mut master_fd,
                &mut slave_fd,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                &mut size,
            )
        } == -1
        {
            return Err(io::Error::last_os_error());
        }
        let master = unsafe { File::from_raw_fd(master_fd) };
        let slave = unsafe { File::from_raw_fd(slave_fd) };
        check(unsafe { libc::fcntl(master_fd, libc::F_SETFD, libc::FD_CLOEXEC) })?;
        check(unsafe { libc::fcntl(slave_fd, libc::F_SETFD, libc::FD_CLOEXEC) })?;
        check(unsafe { libc::fcntl(master_fd, libc::F_SETFL, libc::O_NONBLOCK) })?;

        let executable = options.shell.as_ref().unwrap_or(&self.executable);
        let mut command = Command::new(executable);
        let integration = options
            .integration
            .take()
            .filter(|_| options.needs_integration())
            .map(|(pane, integration)| {
                let inherited = |name: &str| match (&options.environment, &self.directory) {
                    (Some(environment), home) => environment
                        .get(name)
                        .map(Into::into)
                        .or_else(|| home.as_ref().filter(|_| name == "HOME").map(Into::into)),
                    (None, Some(home)) if name == "HOME" => Some(home.into()),
                    (None, _) => std::env::var_os(name),
                };
                let additions = integration.prepare(executable, inherited).unwrap_or_else(|error| {
                    log_error!("A shell starts without MyTerm's start-up files: {error}");
                    Default::default()
                });
                (pane, integration, additions)
            });
        if let Some(mut environment) = options.environment.take() {
            if let Some(parent) = environment.get_mut("MYTERM_STARTUP_PARENT_PID") {
                *parent = std::process::id().to_string();
            }
            environment
                .entry("TERM".into())
                .or_insert_with(|| "xterm-256color".into());
            command.env_clear();
            if let Some(home) = &self.directory {
                command.env("HOME", home);
            }
            command.envs(environment);
        } else {
            command.env("TERM", "xterm-256color");
            if let Some(home) = &self.directory {
                command.env("HOME", home);
            }
        }
        if let Some(token) = options.startup_token {
            command
                .env("MYTERM_STARTUP_TOKEN", token)
                .env("MYTERM_STARTUP_PARENT_PID", std::process::id().to_string());
        }
        let mut added_arguments = Vec::new();
        if let Some((pane, integration, additions)) = integration {
            command
                .env("MYTERM_PANE_ID", pane)
                .env("MYTERM_RESOURCE_DIR", integration.resources());
            for (name, value) in additions.environment {
                match value {
                    Some(value) => command.env(name, value),
                    None => command.env_remove(name),
                };
            }
            added_arguments = additions.arguments;
        }
        if let Some(arguments) = options.arguments {
            command.args(arguments);
        } else {
            if self.login {
                command.arg("-l");
            }
            command.arg("-i");
        }
        command.args(added_arguments);
        if let Some(directory) = options.cwd.as_ref().or(self.directory.as_ref()) {
            command.current_dir(directory);
        }
        let report_key = hex::encode(rand::random::<[u8; 32]>());
        command
            .env(KEY_VARIABLE, &report_key)
            .env("SHELL", executable)
            .stdin(Stdio::from(slave.try_clone()?))
            .stdout(Stdio::from(slave.try_clone()?))
            .stderr(Stdio::from(slave));
        // The child needs its own session and controlling terminal for shell job control.
        // Between fork and exec this closure uses only async-signal-safe system operations.
        let file_limit = self.file_limit;
        unsafe {
            command.pre_exec(move || {
                apply_child_file_limit(file_limit)?;
                // What the server was told to ignore, as a script's background job is for Ctrl-C,
                // would stay ignored in everything that runs in this terminal.
                for signal in 1..libc::SIGUSR2 + 1 {
                    // It fails for the two that cannot be ignored.
                    libc::signal(signal, libc::SIG_DFL);
                }
                check(libc::setsid())?;
                check(libc::ioctl(libc::STDIN_FILENO, libc::TIOCSCTTY.into(), 0))?;
                #[cfg(target_os = "macos")]
                {
                    // XNU can discard unread output when a fast child closes its last
                    // slave descriptor. A controlling-terminal reference makes exit
                    // drain that output while the owner polls the nonblocking master.
                    let tty = libc::open(c"/dev/tty".as_ptr(), libc::O_RDWR | libc::O_CLOEXEC);
                    if tty >= 0 {
                        libc::close(tty);
                    }
                }
                Ok(())
            });
        }
        let child = command.spawn()?;
        Ok(Session {
            master,
            child,
            report_key,
            image: None,
            image_taken: false,
        })
    }
}

impl Session {
    /// The program in front of the shell, or the one the shell was replaced with. Nil at a
    /// prompt, where closing the terminal interrupts nothing.
    pub fn foreground_process_name(&self) -> Option<String> {
        // SAFETY: the descriptor is the session's own open terminal.
        let foreground = unsafe { libc::tcgetpgrp(self.master.as_raw_fd()) };
        let process = u32::try_from(foreground).ok().filter(|pid| *pid > 0)?;
        if process == self.child.id() && !self.image_changed() {
            return None;
        }
        process_name(process)
    }
}

#[cfg(target_os = "macos")]
fn process_name(process: u32) -> Option<String> {
    let mut name = [0_u8; 256];
    // SAFETY: the buffer is writable for the length given with it.
    let length = unsafe {
        libc::proc_name(
            i32::try_from(process).ok()?,
            name.as_mut_ptr().cast(),
            u32::try_from(name.len()).ok()?,
        )
    };
    let length = usize::try_from(length).ok().filter(|length| *length > 0)?;
    Some(String::from_utf8_lossy(name.get(..length)?).into_owned())
}

#[cfg(not(target_os = "macos"))]
fn process_name(process: u32) -> Option<String> {
    let name = std::fs::read_to_string(format!("/proc/{process}/comm")).ok()?;
    Some(name.trim_end().to_owned()).filter(|name| !name.is_empty())
}

pub struct Session {
    pub master: File,
    pub child: Child,
    /// What a hook in this shell proves its reports with.
    pub report_key: String,
    /// The program the shell runs once it is up. An agent started with `exec` replaces the shell
    /// in its process, and keeps its group, so the process looks the same from outside but this
    /// differs.
    image: Option<PathBuf>,
    image_taken: bool,
}

impl Session {
    pub fn begin_stop(self) -> StoppingShell {
        self.begin_stop_with_grace(SHELL_STOP_GRACE)
    }

    /// Note which program the shell runs. Called when the shell announces its first prompt, not
    /// at launch: some shells start as one program and settle into another, and a startup file
    /// may `exec` something else before any output. A shell that never announces a prompt has no
    /// baseline, and is judged by the terminal's foreground group alone.
    pub fn settle_image(&mut self) {
        if !self.image_taken {
            self.image_taken = true;
            self.image = executable_path(self.child.id() as libc::pid_t);
        }
    }

    /// Whether the shell's process now runs another program than the one it started as.
    pub fn image_changed(&self) -> bool {
        match (&self.image, executable_path(self.child.id() as libc::pid_t)) {
            (Some(started), Some(now)) => *started != now,
            _ => false,
        }
    }

    /// Like `begin_stop`, but waits `grace` for the shell to leave before it is killed.
    pub fn begin_stop_with_grace(self, grace: Duration) -> StoppingShell {
        let Session { master, child, .. } = self;
        // Closing the controlling PTY hangs up its foreground job, which can use
        // a different group from the shell. Signal only the shell's own group.
        drop(master);
        StoppingShell::new(child, grace, None)
    }

    /// Like `begin_stop_with_grace`, but hangs up and then kills every process of the shell's
    /// session. Background jobs have groups of their own, so signalling the shell's group leaves
    /// them running past a restart.
    pub fn begin_session_stop(self, grace: Duration, table: &SessionTable) -> StoppingShell {
        let Session { master, child, .. } = self;
        drop(master);
        StoppingShell::new(child, grace, Some(table))
    }

    pub fn resize(&self, columns: u16, rows: u16) -> io::Result<()> {
        self.resize_with_pixels(columns, rows, 0, 0)
    }

    pub fn resize_with_pixels(
        &self,
        columns: u16,
        rows: u16,
        width: u16,
        height: u16,
    ) -> io::Result<()> {
        if columns == 0 || rows == 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Terminal dimensions must be nonzero",
            ));
        }
        let size = window_size(columns, rows, width, height);
        check(unsafe { libc::ioctl(self.master.as_raw_fd(), libc::TIOCSWINSZ, &size) })
    }
}

/// A shell that was hung up and has not left by now is killed.
const SHELL_STOP_GRACE: Duration = Duration::from_millis(250);

pub struct StoppingShell {
    child: Child,
    deadline: Instant,
    wait_error_logged: bool,
    kill_error_logged: bool,
    killed_at: Option<Instant>,
    /// Stands for one that the kernel does not finish.
    #[cfg(test)]
    pub(crate) never_reaped: bool,
    /// Every process in the shell's session is stopped, not only its group.
    pub(crate) whole_session: bool,
    child_gone: bool,
    killed: usize,
    /// Processes already signalled, so each is hung up once and counted once when killed.
    hung_up: std::collections::HashSet<libc::pid_t>,
    killed_pids: std::collections::HashSet<libc::pid_t>,
}

impl StoppingShell {
    fn new(mut child: Child, grace: Duration, session: Option<&SessionTable>) -> Self {
        let deadline = Instant::now() + grace;
        let result = child.try_wait().and_then(|status| {
            if status.is_some() {
                return Ok(());
            }
            signal_group(shell_group(&child)?, libc::SIGHUP)
        });
        if let Err(error) = result {
            log_error!("Could not hang up local terminal shell: {error}");
        }
        let mut shell = Self {
            child,
            deadline,
            wait_error_logged: false,
            kill_error_logged: false,
            killed_at: None,
            #[cfg(test)]
            never_reaped: false,
            whole_session: session.is_some(),
            child_gone: false,
            killed: 0,
            hung_up: std::collections::HashSet::new(),
            killed_pids: std::collections::HashSet::new(),
        };
        if let Some(table) = session {
            shell.signal_session(table);
        }
        shell
    }

    /// How many processes had to be killed because they did not leave when hung up.
    pub fn killed_count(&self) -> usize {
        self.killed
    }

    /// Where a stop stands. A whole-session stop reads the process table it is given, so that
    /// many shells cost one scan; any other stop waits for its shell alone.
    pub fn advance(&mut self, table: &SessionTable) -> bool {
        if self.whole_session {
            self.session_reaped(table)
        } else {
            self.reaped()
        }
    }

    pub fn id(&self) -> u32 {
        self.child.id()
    }

    /// Whether the shell was killed that long ago. It runs nothing after that, even if the kernel
    /// has not finished with it.
    pub fn killed_for(&self, time: Duration) -> bool {
        self.killed_at.is_some_and(|at| at.elapsed() >= time)
    }

    /// Whether the shell ended and the kernel keeps it all the same. It would have been collected
    /// long before, and it can run nothing, so it is left behind.
    fn is_kept(&self) -> bool {
        self.deadline.elapsed() >= myterm_server::process_end::COLLECTED
            && libc::pid_t::try_from(self.child.id())
                .is_ok_and(myterm_server::process_end::has_ended)
    }

    pub fn reaped(&mut self) -> bool {
        #[cfg(test)]
        let stays = self.never_reaped;
        #[cfg(not(test))]
        let stays = false;
        match if stays { Ok(None) } else { self.child.try_wait() } {
            Ok(Some(_)) => return true,
            // The kernel no longer has a waitable child. Its PID can be reused.
            Err(error) if error.raw_os_error() == Some(libc::ECHILD) => return true,
            Err(error) => {
                if !self.wait_error_logged {
                    log_error!(
                        "Could not wait for local terminal shell {}: {error}",
                        self.child.id()
                    );
                    self.wait_error_logged = true;
                }
                return false;
            }
            Ok(None) if self.is_kept() => return true,
            Ok(None) => {}
        }
        if self.killed_at.is_none() && Instant::now() >= self.deadline {
            // An unreaped child pins its PID so the signal cannot hit a reused group.
            let group = shell_group(&self.child).and_then(|group| signal_group(group, libc::SIGKILL));
            let result = match self.child.kill() {
                // It is on its way out, and only its parent is still to hear of it.
                Err(error) if error.raw_os_error() == Some(libc::ESRCH) => Ok(()),
                // Either of them reaches the shell.
                result => result.or(group),
            };
            match result {
                Ok(()) => {
                    self.killed_at = Some(Instant::now());
                    self.killed = 1;
                }
                Err(error) => {
                    if !self.kill_error_logged {
                        log_error!(
                            "Could not kill local terminal shell {}: {error}",
                            self.child.id()
                        );
                        self.kill_error_logged = true;
                    }
                    self.deadline = Instant::now() + Duration::from_secs(1);
                }
            }
        }
        false
    }
}

impl StoppingShell {
    /// Done when the shell is reaped and nothing is left in its session. Until the grace period
    /// ends, processes that appear are hung up; afterwards, every one still there is killed, on
    /// each pass, since a job can start another as it dies.
    fn session_reaped(&mut self, table: &SessionTable) -> bool {
        if !self.child_gone {
            #[cfg(test)]
            let stays = self.never_reaped;
            #[cfg(not(test))]
            let stays = false;
            match if stays { Ok(None) } else { self.child.try_wait() } {
                Ok(Some(_)) => self.child_gone = true,
                // The kernel no longer has a waitable child. Its PID can be reused.
                Err(error) if error.raw_os_error() == Some(libc::ECHILD) => self.child_gone = true,
                Err(error) => {
                    if !self.wait_error_logged {
                        log_error!(
                            "Could not wait for local terminal shell {}: {error}",
                            self.child.id()
                        );
                        self.wait_error_logged = true;
                    }
                    return false;
                }
                Ok(None) if self.is_kept() => self.child_gone = true,
                Ok(None) => {}
            }
        }
        let session = self.child.id() as libc::pid_t;
        if self.child_gone && table.members(session).is_empty() {
            return true;
        }
        self.signal_session(table);
        false
    }

    fn signal_session(&mut self, table: &SessionTable) {
        let session = self.child.id() as libc::pid_t;
        let escalate = Instant::now() >= self.deadline;
        for &pid in table.members(session) {
            if escalate {
                if signal_member(pid, session, libc::SIGKILL) && self.killed_pids.insert(pid) {
                    self.killed += 1;
                }
            } else if self.hung_up.insert(pid) {
                signal_member(pid, session, libc::SIGHUP);
            }
        }
        if escalate {
            // The session id is the shell's pid, which stays unusable for a new process while
            // anything still belongs to the session.
            if let Err(error) = signal_group(session, libc::SIGKILL) {
                if !self.kill_error_logged {
                    log_error!("Could not kill local terminal shell {session}: {error}");
                    self.kill_error_logged = true;
                }
            }
        }
    }
}

/// Signal `pid` only while it still belongs to `session`, so a number that was reused by an
/// unrelated process since the table was read is left alone.
fn signal_member(pid: libc::pid_t, session: libc::pid_t, signal: libc::c_int) -> bool {
    // SAFETY: getsid and kill take no pointers.
    unsafe { libc::getsid(pid) == session && libc::kill(pid, signal) == 0 }
}

/// The processes of this machine grouped by session, read once for as many shells as need it.
#[derive(Default)]
pub struct SessionTable {
    sessions: std::collections::HashMap<libc::pid_t, Vec<libc::pid_t>>,
}

impl SessionTable {
    pub fn scan() -> Self {
        let mut sessions: std::collections::HashMap<libc::pid_t, Vec<libc::pid_t>> =
            std::collections::HashMap::new();
        for pid in all_pids() {
            // A process that left since the listing, or belongs to another account, has no
            // session to report.
            let session = unsafe { libc::getsid(pid) };
            if session > 0 {
                sessions.entry(session).or_default().push(pid);
            }
        }
        Self { sessions }
    }

    fn members(&self, session: libc::pid_t) -> &[libc::pid_t] {
        self.sessions.get(&session).map_or(&[], Vec::as_slice)
    }
}

/// Every process id. A listing that fills the buffer may be cut short, so it is read again with
/// room to spare until it fits.
#[cfg(target_os = "macos")]
fn all_pids() -> Vec<libc::pid_t> {
    // SAFETY: a null buffer only asks how many processes there are.
    let wanted = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    let Ok(mut capacity) = usize::try_from(wanted) else {
        return Vec::new();
    };
    // Processes can start between the calls, so there is always room for more.
    capacity += 64;
    for _ in 0..8 {
        let mut pids = vec![0 as libc::pid_t; capacity];
        let size = libc::c_int::try_from(pids.len() * std::mem::size_of::<libc::pid_t>())
            .unwrap_or(libc::c_int::MAX);
        // SAFETY: the buffer is `size` bytes long.
        let count = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), size) };
        let Ok(count) = usize::try_from(count) else {
            return Vec::new();
        };
        if count < pids.len() {
            pids.truncate(count);
            pids.retain(|&pid| pid > 0);
            return pids;
        }
        capacity *= 2;
    }
    log_error!("The process list kept growing; some processes may be missing from it.");
    Vec::new()
}

#[cfg(not(target_os = "macos"))]
fn all_pids() -> Vec<libc::pid_t> {
    Vec::new()
}

/// The program a process runs, if the system will say.
#[cfg(target_os = "macos")]
pub(crate) fn executable_path(pid: libc::pid_t) -> Option<PathBuf> {
    let mut buffer = vec![0u8; 4096];
    // SAFETY: the buffer is as long as the size passed with it.
    let length = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    let length = usize::try_from(length).ok().filter(|length| *length > 0)?;
    buffer.truncate(length);
    Some(PathBuf::from(std::ffi::OsString::from_vec(buffer)))
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn executable_path(_pid: libc::pid_t) -> Option<PathBuf> {
    None
}

fn shell_group(child: &Child) -> io::Result<libc::pid_t> {
    libc::pid_t::try_from(child.id())
        .map_err(|_| io::Error::other("Invalid terminal shell process group"))
}

fn signal_group(group: libc::pid_t, signal: libc::c_int) -> io::Result<()> {
    match check(unsafe { libc::kill(-group, signal) }) {
        Err(error) if error.raw_os_error() == Some(libc::ESRCH) => Ok(()),
        result => result,
    }
}

fn password_path(value: *const libc::c_char) -> io::Result<PathBuf> {
    if value.is_null() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Incomplete local terminal account",
        ));
    }
    // The caller keeps the getpwuid_r buffer alive until this path has been copied.
    let path = unsafe { CStr::from_ptr(value) }.to_bytes();
    Ok(std::ffi::OsStr::from_bytes(path).into())
}

fn window_size(columns: u16, rows: u16, width: u16, height: u16) -> libc::winsize {
    libc::winsize {
        ws_row: rows,
        ws_col: columns,
        ws_xpixel: width,
        ws_ypixel: height,
    }
}

pub fn check(result: libc::c_int) -> io::Result<()> {
    if result == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(test)]
mod hook_environment_tests {
    use super::*;
    use std::io::{Read, Write};

    fn read_until(master: &mut File, wanted: &str) -> String {
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut seen = String::new();
        let mut buffer = [0; 4096];
        while !seen.contains(wanted) && Instant::now() < deadline {
            match master.read(&mut buffer) {
                Ok(length) => seen.push_str(&String::from_utf8_lossy(&buffer[..length])),
                Err(_) => std::thread::sleep(Duration::from_millis(10)),
            }
        }
        seen
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_shell_started_for_another_device_says_which_pane_it_is() -> io::Result<()> {
        let parent = std::env::temp_dir().join(format!("myterm-pane-{}", std::process::id()));
        let integration = ShellIntegration::install(&parent, None)?;
        let wanted = format!("<pane-7 {}>", integration.resources().display());
        let options = LaunchOptions::default().with_integration("pane-7".into(), &integration);
        let mut session = Shell::for_test().start(options)?;
        session
            .master
            .write_all(b"echo \"<$MYTERM_PANE_ID $MYTERM_RESOURCE_DIR>\"\n")?;
        let seen = read_until(&mut session.master, &wanted).replace("\r\n", "");
        assert!(seen.contains(&wanted), "{seen}");

        // A client that names its own pane keeps it.
        let options = LaunchOptions::parse(br#"{"environment":{"MYTERM_PANE_ID":"its-own"}}"#)?
            .with_integration("pane-7".into(), &integration);
        let mut session = Shell::for_test().start(options)?;
        session.master.write_all(b"echo \"<$MYTERM_PANE_ID>\"\n")?;
        let seen = read_until(&mut session.master, "<its-own>");
        assert!(seen.contains("<its-own>"), "{seen}");
        std::fs::remove_dir_all(parent)
    }

    /// A script that starts the server in the background has it ignore Ctrl-C.
    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn ctrl_c_reaches_a_program_when_the_server_ignores_it() -> io::Result<()> {
        // SAFETY: the disposition is put back at once, and nothing interrupts the tests.
        let before = unsafe { libc::signal(libc::SIGINT, libc::SIG_IGN) };
        let started = Shell::for_test().start(LaunchOptions::default());
        unsafe { libc::signal(libc::SIGINT, before) };
        let mut session = started?;
        session.master.write_all(b"sh -c 'echo up-$((1+1)); sleep 3; echo over-$((1+1))'\n")?;
        read_until(&mut session.master, "up-2\r\n");
        session.master.write_all(&[3])?;
        let seen = read_until(&mut session.master, "over-2");
        assert!(!seen.contains("over-2"), "{seen}");
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn the_program_in_front_of_the_shell_is_named_and_a_prompt_is_not() -> io::Result<()> {
        let mut session = Shell::for_test().start(LaunchOptions::default())?;
        session.master.write_all(b"echo ready\n")?;
        read_until(&mut session.master, "ready\r\n");
        assert_eq!(session.foreground_process_name(), None);
        session.master.write_all(b"sleep 30\n")?;
        let deadline = Instant::now() + Duration::from_secs(10);
        while session.foreground_process_name().as_deref() != Some("sleep") {
            assert!(Instant::now() < deadline, "{:?}", session.foreground_process_name());
            let mut buffer = [0; 1024];
            let _ = session.master.read(&mut buffer);
            std::thread::sleep(Duration::from_millis(10));
        }
        // SAFETY: the job started by this test, in its own shell's terminal.
        unsafe { libc::kill(-libc::tcgetpgrp(session.master.as_raw_fd()), libc::SIGKILL) };
        Ok(())
    }
}
