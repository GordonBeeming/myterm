use myterm_terminal_state::{Geometry, DEFAULT_SCROLLBACK};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::ffi::CStr;
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::{ffi::OsStrExt, process::CommandExt};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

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
        if let Some(environment) = &mut options.environment {
            let keeps_bash_env = managed_bash_env(environment);
            environment.retain(|name, _| restorable_variable(name) || (keeps_bash_env && name == "BASH_ENV"));
        }
        options
    }

    /// Ask the shell's startup integration to announce its first prompt with this token.
    pub fn with_startup_token(mut self, token: &str) -> Self {
        let environment = self.environment.get_or_insert_with(BTreeMap::new);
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

    pub fn shell_path(&self) -> Option<&std::path::Path> {
        self.shell.as_deref()
    }

    pub fn arguments(&self) -> &[String] {
        self.arguments.as_deref().unwrap_or(&[])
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
        let token = self.environment.as_ref()?.get("MYTERM_STARTUP_TOKEN")?;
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
            if self.cell_width.is_some() || self.cell_height.is_some() || self.scrollback.is_some()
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
    pub fn with_file_limit(mut self, limit: libc::rlimit) -> Self {
        self.file_limit = Some(limit);
        self
    }

    pub fn executable(&self) -> &std::path::Path {
        &self.executable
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
        if let Some(arguments) = options.arguments {
            command.args(arguments);
        } else {
            if self.login {
                command.arg("-l");
            }
            command.arg("-i");
        }
        if let Some(directory) = options.cwd.as_ref().or(self.directory.as_ref()) {
            command.current_dir(directory);
        }
        command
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
        Ok(Session { master, child })
    }
}

pub struct Session {
    pub master: File,
    pub child: Child,
}

impl Session {
    pub fn begin_stop(self) -> StoppingShell {
        let Session { master, child } = self;
        // Closing the controlling PTY hangs up its foreground job, which can use
        // a different group from the shell. Signal only the shell's own group.
        drop(master);
        StoppingShell::new(child)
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

pub struct StoppingShell {
    child: Child,
    deadline: Instant,
    wait_error_logged: bool,
    kill_error_logged: bool,
    kill_sent: bool,
}

impl StoppingShell {
    fn new(mut child: Child) -> Self {
        let deadline = Instant::now() + Duration::from_millis(250);
        let result = child.try_wait().and_then(|status| {
            if status.is_some() {
                return Ok(());
            }
            signal_group(shell_group(&child)?, libc::SIGHUP)
        });
        if let Err(error) = result {
            eprintln!("Could not hang up local terminal shell: {error}");
        }
        Self {
            child,
            deadline,
            wait_error_logged: false,
            kill_error_logged: false,
            kill_sent: false,
        }
    }

    pub fn reaped(&mut self) -> bool {
        match self.child.try_wait() {
            Ok(Some(_)) => return true,
            // The kernel no longer has a waitable child. Its PID can be reused.
            Err(error) if error.raw_os_error() == Some(libc::ECHILD) => return true,
            Err(error) => {
                if !self.wait_error_logged {
                    eprintln!(
                        "Could not wait for local terminal shell {}: {error}",
                        self.child.id()
                    );
                    self.wait_error_logged = true;
                }
                return false;
            }
            Ok(None) => {}
        }
        if !self.kill_sent && Instant::now() >= self.deadline {
            // An unreaped child pins its PID so the signal cannot hit a reused group.
            let result = shell_group(&self.child)
                .and_then(|group| signal_group(group, libc::SIGKILL))
                .or_else(|_| self.child.kill());
            match result {
                Ok(()) => self.kill_sent = true,
                Err(error) => {
                    if !self.kill_error_logged {
                        eprintln!(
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
