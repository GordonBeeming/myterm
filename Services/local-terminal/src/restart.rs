//! A server restart takes down the session owner as well as the frontend. The owner leaves a
//! marker so the frontend that outlives it can tell a requested restart from a crash, and so a
//! frontend that must not start owners on its own knows it may start this one.

use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// `EX_TEMPFAIL`. A service manager that restarts only failed jobs treats it as "start me again".
pub const RESTART_EXIT_CODE: u8 = 75;
const MARKER_NAME: &str = "restart-requested";
/// Long enough for a frontend to notice the owner is gone and bring up its replacement, short
/// enough that a marker left behind by a crash cannot authorize an unrelated start later.
const MARKER_MAX_AGE: Duration = Duration::from_secs(120);
/// A clock set back a little between writer and reader must not make a fresh marker look forged.
const MARKER_CLOCK_SKEW: Duration = Duration::from_secs(5);
const MARKER_READ_LIMIT: u64 = 64;

/// Why a server process stopped running its loop.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Exit {
    Finished,
    /// The server was asked to restart. The process exits with [`RESTART_EXIT_CODE`].
    RestartRequested,
    /// A helper is reloading the service from its definition. The process exits cleanly, so that
    /// a supervisor that restarts failed jobs does not start it from the old definition first.
    Reloading,
}

/// One marker for each owner endpoint, so two instances in a directory cannot spend each other's.
pub fn marker_path(owner: &Path) -> PathBuf {
    let name = owner
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    let instance = name.strip_prefix(".o.").unwrap_or(&name);
    owner.with_file_name(format!("{MARKER_NAME}.{instance}"))
}

/// Record a restart request beside the owner socket. Written to a private temporary name and
/// renamed into place, so a reader never sees half a marker and a planted link is replaced
/// rather than followed.
pub fn write_marker(owner: &Path) -> io::Result<()> {
    write_marker_as(owner, std::process::id())
}

pub(crate) fn write_marker_as(owner: &Path, pid: u32) -> io::Result<()> {
    let marker = marker_path(owner);
    let temporary = marker.with_file_name(format!(
        ".{}.tmp",
        marker.file_name().unwrap_or_default().to_string_lossy()
    ));
    match fs::remove_file(&temporary) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let issued = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(io::Error::other)?
        .as_secs();
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(&temporary)?;
    let result = writeln!(file, "{pid} {issued}")
        .and_then(|()| file.sync_all())
        .and_then(|()| fs::rename(&temporary, &marker));
    if result.is_err() {
        // The temporary name is ours alone, so removing it cannot lose anyone's data.
        let _ = fs::remove_file(&temporary);
    }
    result
}

/// What a frontend that finds no owner may conclude from the marker.
#[derive(Debug, PartialEq, Eq)]
pub enum PreviousOwner {
    /// No fresh marker of this account: nobody asked for a restart.
    NotRestarting,
    /// The owner that asked for the restart has not finished leaving.
    Leaving,
    Gone,
}

/// The marker's owner pid, when a restart was requested recently by this account. Anything else
/// about the file, such as a link, another owner or loose permissions, means it is not ours.
fn fresh_marker_pid(owner: &Path) -> Option<u32> {
    match read_marker(owner) {
        Ok(pid) => pid,
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(error) => {
            log_error!("Ignoring the restart marker: {error}");
            None
        }
    }
}

/// Whether the owner whose lease just dropped, `pid`, is the one that asked for the restart.
pub fn marker_is_from(owner: &Path, pid: u32) -> bool {
    fresh_marker_pid(owner) == Some(pid)
}

pub fn previous_owner(owner: &Path) -> PreviousOwner {
    match fresh_marker_pid(owner) {
        None => PreviousOwner::NotRestarting,
        Some(pid) if process_exists(pid) => PreviousOwner::Leaving,
        Some(_) => PreviousOwner::Gone,
    }
}

fn process_exists(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else {
        return false;
    };
    // SAFETY: signal 0 only checks that the process exists.
    let result = unsafe { libc::kill(pid, 0) };
    result == 0 || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

fn read_marker(owner: &Path) -> io::Result<Option<u32>> {
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(marker_path(owner))?;
    let metadata = file.metadata()?;
    if !metadata.is_file()
        || metadata.uid() != unsafe { libc::geteuid() }
        || metadata.mode() & 0o077 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "the marker is not a private file owned by this account",
        ));
    }
    let mut text = String::new();
    (&mut file).take(MARKER_READ_LIMIT).read_to_string(&mut text)?;
    let (pid, issued) = parse_marker(&text).ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidData, "the marker is not readable")
    })?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(io::Error::other)?;
    let issued = Duration::from_secs(issued);
    let fresh = issued <= now + MARKER_CLOCK_SKEW && now.saturating_sub(issued) <= MARKER_MAX_AGE;
    Ok(fresh.then_some(pid))
}

/// The marker holds the owner's pid and the time it was written, in seconds.
fn parse_marker(text: &str) -> Option<(u32, u64)> {
    let mut fields = text.split_whitespace();
    let pid = fields.next()?.parse().ok()?;
    let issued = fields.next()?.parse().ok()?;
    fields.next().is_none().then_some((pid, issued))
}

/// Used once the replacement owner answers, so the permission to start it is spent.
pub fn remove_marker(owner: &Path) {
    match fs::remove_file(marker_path(owner)) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => log_error!("Could not remove the restart marker: {error}"),
    }
}

/// Brings a service back under the program that supervises it, from the definition on disk.
pub trait ServiceRestarter {
    /// Starts the reload and returns. The caller is the job being reloaded and is about to exit.
    fn restart(&self) -> io::Result<()>;
}

/// Reloads a launchd job from its own property list. `kickstart -k` and a `KeepAlive` restart
/// both reuse the definition launchd loaded earlier, so a changed one, such as a new priority
/// class for the shells, would never reach the processes this job starts.
pub struct Launchd {
    label: String,
    /// Where the helper's account of the reload goes when the job has no stderr path of its own.
    fallback_log: PathBuf,
}

/// What `launchctl print` says about a loaded job.
#[derive(Debug, PartialEq, Eq)]
struct LoadedJob {
    definition: PathBuf,
    pid: Option<u32>,
    stderr: Option<PathBuf>,
}

impl Launchd {
    /// The job this process runs under, if it runs under one. Interactive shells carry launchd
    /// names of their own that are not jobs a restart can target.
    pub fn from_environment(fallback_log: PathBuf) -> Option<Self> {
        let label = std::env::var("XPC_SERVICE_NAME").ok()?;
        Self::for_label(&label, fallback_log)
    }

    fn for_label(label: &str, fallback_log: PathBuf) -> Option<Self> {
        let usable = !label.is_empty()
            && label != "0"
            && !label.starts_with("application.")
            && !label.contains('/');
        usable.then(|| Self {
            label: label.to_owned(),
            fallback_log,
        })
    }

    fn domain() -> String {
        format!("gui/{}", unsafe { libc::getuid() })
    }

    fn target(&self) -> String {
        format!("{}/{}", Self::domain(), self.label)
    }

    /// The job this process is, as launchd has it loaded. Only jobs in the user's login domain can
    /// be reloaded from here, and only this process's own job: the name comes from the
    /// environment, which a child can inherit from a job it is not.
    fn loaded_job(&self) -> io::Result<LoadedJob> {
        let output = Command::new("/bin/launchctl")
            .args(["print", &self.target()])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()?;
        if !output.status.success() {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                format!("{} is not a job in the login domain", self.label),
            ));
        }
        let job = parse_loaded_job(&String::from_utf8_lossy(&output.stdout)).ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::NotFound,
                "launchctl did not report where the job's definition is",
            )
        })?;
        if job.pid != Some(std::process::id()) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("{} is not the job this process runs as", self.label),
            ));
        }
        // The job is unloaded before it is loaded again, so a definition that cannot be read, or
        // that launchd would refuse, would leave nothing running.
        fs::File::open(&job.definition).map_err(|error| {
            io::Error::new(
                error.kind(),
                format!("the job's definition {} is unreadable: {error}", job.definition.display()),
            )
        })?;
        lint_definition(Path::new("/usr/bin/plutil"), &job.definition)?;
        Ok(job)
    }
}

/// Ask `plutil` whether the definition is a well-formed property list.
fn lint_definition(plutil: &Path, definition: &Path) -> io::Result<()> {
    let output = Command::new(plutil)
        .arg("-lint")
        .arg(definition)
        .stdin(Stdio::null())
        .output()?;
    if output.status.success() {
        return Ok(());
    }
    let said = String::from_utf8_lossy(&output.stdout);
    Err(io::Error::new(
        io::ErrorKind::InvalidData,
        format!("plutil rejected {}: {}", definition.display(), said.trim()),
    ))
}

fn parse_loaded_job(output: &str) -> Option<LoadedJob> {
    let value = |key: &str| {
        output
            .lines()
            .filter_map(|line| line.trim().strip_prefix(key))
            .map(str::trim)
            .next()
    };
    let definition = output
        .lines()
        .filter_map(|line| line.trim().strip_prefix("path = "))
        .map(|path| PathBuf::from(path.trim()))
        .find(|path| path.is_absolute())?;
    Some(LoadedJob {
        definition,
        pid: value("pid = ").and_then(|pid| pid.parse().ok()),
        stderr: value("stderr path = ")
            .map(PathBuf::from)
            .filter(|path| path.is_absolute()),
    })
}

/// Unloads the job and loads it again, and says what each step answered. Values arrive as
/// arguments, never as script text.
const RELOAD_SCRIPT: &str = r#"umask 077
# The log is opened once, on descriptor 3, and every command writes there. A descriptor outlives the
# file being removed or rotated, and a log that cannot be opened is replaced by /dev/null, so
# logging can never keep a command from running. (`exec` is not wrapped in a group or `command`:
# bash then never finishes exiting.)
if ( : >> "$4" ) 2>/dev/null; then exec 3>>"$4"; else exec 3>/dev/null; fi
stamp() { /bin/date '+%Y-%m-%dT%H:%M:%S%z'; }
note() { echo "$(stamp) $*" >&3 2>&3; }
note "bootout $1"
/bin/launchctl bootout "$1" >&3 2>&3
status=$?
note "bootout finished with status $status"
# About half a minute in all, because whatever held the job up may take a while to let go. The last
# delay is zero: it is the final attempt.
attempt=0
for delay in 1 2 3 5 8 11 0; do
  attempt=$((attempt + 1))
  note "bootstrap attempt $attempt"
  if /bin/launchctl bootstrap "$2" "$3" >&3 2>&3; then
    note "bootstrap succeeded"
    exit 0
  fi
  note "bootstrap attempt $attempt failed"
  if [ "$delay" -gt 0 ]; then /bin/sleep "$delay"; fi
done
note "GAVE UP after $attempt attempts: the job is not loaded. Load it with: launchctl bootstrap $2 $3"
exit 1
"#;

impl ServiceRestarter for Launchd {
    fn restart(&self) -> io::Result<()> {
        let job = self.loaded_job()?;
        let log = job.stderr.unwrap_or_else(|| self.fallback_log.clone());
        // The helper outlives the job it unloads: it has its own session, so launchd's cleanup of
        // the job's processes does not reach it before it has loaded the job again.
        let mut command = Command::new("/bin/sh");
        command
            .arg("-c")
            .arg(RELOAD_SCRIPT)
            .arg("reload")
            .arg(self.target())
            .arg(Self::domain())
            .arg(job.definition)
            .arg(log)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        unsafe {
            command.pre_exec(|| crate::session::check(libc::setsid()));
        }
        command.spawn().map(|_| ())
    }
}

/// How a frontend takes part in a restart.
pub struct FrontendRestart {
    /// The owner is supervised elsewhere. This frontend starts one only to replace a restarted one.
    pub external_owner: bool,
    /// Without a service manager the frontend only exits with the restart code.
    pub service: Option<Box<dyn ServiceRestarter>>,
}

impl FrontendRestart {
    pub fn from_environment(fallback_log: PathBuf) -> Self {
        Self {
            external_owner: std::env::var_os("MYTERM_REQUIRE_EXTERNAL_SESSION_OWNER")
                .is_some_and(|value| value == "1"),
            service: Launchd::from_environment(fallback_log).map(|launchd| Box::new(launchd) as _),
        }
    }

    #[cfg(test)]
    pub fn standalone() -> Self {
        Self {
            external_owner: false,
            service: None,
        }
    }

    /// Called when the lease of the owner `owner_pid` drops. When that owner had asked for a
    /// restart, how this frontend leaves: after the service manager was asked to reload it, or
    /// for the supervisor to restart it.
    pub fn owner_restarted(&self, owner: &Path, owner_pid: u32) -> Option<Exit> {
        marker_is_from(owner, owner_pid)
            .then(|| reload_or_exit("This frontend", self.service.as_deref()))
    }
}

/// Ask for the reload, or say why the supervisor will have to do with the exit code alone.
pub fn reload_or_exit(who: &str, service: Option<&dyn ServiceRestarter>) -> Exit {
    match service.map(ServiceRestarter::restart) {
        Some(Ok(())) => {
            log_error!("{who} is being reloaded from its service definition.");
            Exit::Reloading
        }
        Some(Err(error)) => {
            log_error!(
                "{who} could not be reloaded from its service definition ({error}). It exits for its supervisor, which may start it from a stale definition."
            );
            Exit::RestartRequested
        }
        None => {
            log_error!("{who} exits for its supervisor to restart it.");
            Exit::RestartRequested
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::TestDirectory;
    use std::os::unix::fs::{symlink, PermissionsExt};

    fn owner(directory: &TestDirectory) -> PathBuf {
        directory.0.join(".o.0123456789abcdef")
    }

    fn write_text(owner: &Path, text: &str, mode: u32) {
        let marker = marker_path(owner);
        fs::write(&marker, text).unwrap();
        fs::set_permissions(&marker, fs::Permissions::from_mode(mode)).unwrap();
    }

    fn now() -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs()
    }

    fn fresh(owner: &Path) -> bool {
        fresh_marker_pid(owner).is_some()
    }

    #[test]
    fn a_written_marker_is_private_fresh_and_names_its_owner() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let owner = owner(&directory);
        assert!(!fresh(&owner));
        write_marker(&owner)?;
        assert!(fresh(&owner));
        assert!(marker_is_from(&owner, std::process::id()));
        assert!(!marker_is_from(&owner, std::process::id() + 1));
        let metadata = fs::metadata(marker_path(&owner))?;
        assert_eq!(metadata.mode() & 0o777, 0o600);
        remove_marker(&owner);
        assert!(!fresh(&owner));
        Ok(())
    }

    #[test]
    fn each_instance_has_its_own_marker() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let first = owner(&directory);
        let second = directory.0.join(".o.fedcba9876543210");
        write_marker(&first)?;
        assert!(fresh(&first));
        assert!(!fresh(&second), "another instance's restart is not this one's");
        assert_ne!(marker_path(&first), marker_path(&second));
        Ok(())
    }

    #[test]
    fn the_previous_owner_is_gone_only_when_its_process_is() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let owner = owner(&directory);
        assert_eq!(previous_owner(&owner), PreviousOwner::NotRestarting);
        write_marker(&owner)?;
        assert_eq!(previous_owner(&owner), PreviousOwner::Leaving);
        let mut child = Command::new("/usr/bin/true").spawn()?;
        let pid = child.id();
        child.wait()?;
        write_marker_as(&owner, pid)?;
        assert_eq!(previous_owner(&owner), PreviousOwner::Gone);
        Ok(())
    }

    #[test]
    fn a_stale_marker_is_ignored() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let owner = owner(&directory);
        write_text(&owner, &format!("1 {}\n", now() - 121), 0o600);
        assert!(!fresh(&owner));
        write_text(&owner, &format!("1 {}\n", now() - 60), 0o600);
        assert!(fresh(&owner));
        Ok(())
    }

    #[test]
    fn a_marker_from_the_future_is_ignored() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let owner = owner(&directory);
        write_text(&owner, &format!("1 {}\n", now() + 3600), 0o600);
        assert!(!fresh(&owner));
        Ok(())
    }

    #[test]
    fn a_marker_that_others_can_write_or_that_is_unreadable_is_ignored() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let owner = owner(&directory);
        write_text(&owner, &format!("1 {}\n", now()), 0o666);
        assert!(!fresh(&owner));
        write_text(&owner, "not a marker", 0o600);
        assert!(!fresh(&owner));
        write_text(&owner, &format!("1 {} extra", now()), 0o600);
        assert!(!fresh(&owner));
        Ok(())
    }

    #[test]
    fn a_linked_marker_is_ignored_and_replaced_by_a_new_one() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let owner = owner(&directory);
        let target = directory.0.join("elsewhere");
        fs::write(&target, format!("1 {}\n", now()))?;
        fs::set_permissions(&target, fs::Permissions::from_mode(0o600))?;
        symlink(&target, marker_path(&owner))?;
        assert!(!fresh(&owner));
        write_marker(&owner)?;
        assert!(fresh(&owner));
        assert_eq!(
            fs::read_to_string(&target)?.split_whitespace().next(),
            Some("1"),
            "the marker was written through the link"
        );
        Ok(())
    }

    #[test]
    fn only_service_jobs_can_be_restarted_through_launchd() {
        let log = || PathBuf::from("/tmp/reload.log");
        assert!(Launchd::for_label("0", log()).is_none());
        assert!(Launchd::for_label("", log()).is_none());
        assert!(Launchd::for_label("application.com.apple.Terminal.1.2", log()).is_none());
        assert!(Launchd::for_label("a/b", log()).is_none());
        let launchd = Launchd::for_label("com.example.job", log()).unwrap();
        assert!(launchd.target().starts_with("gui/"));
        assert!(launchd.target().ends_with("/com.example.job"));
    }

    #[test]
    fn a_loaded_job_is_read_from_what_launchctl_prints() {
        let printed = "gui/501/com.example.job = {\n\tactive count = 1\n\tpath = /Users/a b/Library/LaunchAgents/com.example.job.plist\n\tstdout path = /tmp/out.log\n\tstderr path = /tmp/err.log\n\tstate = running\n\tpid = 4242\n\tpath = /elsewhere\n}\n";
        assert_eq!(
            parse_loaded_job(printed),
            Some(LoadedJob {
                definition: PathBuf::from("/Users/a b/Library/LaunchAgents/com.example.job.plist"),
                pid: Some(4242),
                stderr: Some(PathBuf::from("/tmp/err.log")),
            })
        );
        let bare = parse_loaded_job("\tpath = /x.plist\n").unwrap();
        assert_eq!((bare.pid, bare.stderr), (None, None));
        assert_eq!(parse_loaded_job("\tpath = relative.plist\n"), None);
        assert_eq!(parse_loaded_job(""), None);
    }

    /// Runs the reload script against stand-in commands, and returns what they were called with.
    fn run_reload_script(
        directory: &TestDirectory,
        log: &Path,
        remove_log_at_bootout: bool,
        bootstraps_fail_until_line: usize,
    ) -> io::Result<(bool, Vec<String>)> {
        let record = directory.0.join("calls");
        let standin = directory.0.join("launchctl");
        fs::write(
            &standin,
            format!(
                "#!/bin/sh\necho \"$@\" >> '{}'\n{}[ \"$1\" = bootstrap ] && [ \"$(wc -l < '{}')\" -lt {} ] && exit 1\nexit 0\n",
                record.display(),
                if remove_log_at_bootout {
                    format!("[ \"$1\" = bootout ] && rm -f '{}'\n", log.display())
                } else {
                    String::new()
                },
                record.display(),
                bootstraps_fail_until_line
            ),
        )?;
        fs::set_permissions(&standin, fs::Permissions::from_mode(0o700))?;
        let script = RELOAD_SCRIPT
            .replace("/bin/launchctl", &standin.display().to_string())
            .replace("/bin/sleep", "true");
        let status = Command::new("/bin/sh")
            .args(["-c", &script, "reload", "gui/501/job", "gui/501", "/x/job.plist"])
            .arg(log)
            .status()?;
        Ok((
            status.success(),
            fs::read_to_string(&record)?.lines().map(str::to_owned).collect(),
        ))
    }

    #[test]
    fn a_log_that_cannot_be_written_does_not_keep_the_job_from_being_reloaded() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let calls = run_reload_script(&directory, &directory.0.join("missing").join("reload.log"), false, 4)?.1;
        assert_eq!(calls.len(), 4, "{calls:?}");
        assert_eq!(calls[0], "bootout gui/501/job");
        Ok(())
    }

    #[test]
    fn a_job_that_cannot_be_loaded_is_tried_for_half_a_minute_and_the_failure_is_logged() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let log = directory.0.join("reload.log");
        let (succeeded, calls) = run_reload_script(&directory, &log, false, 1_000_000)?;
        assert!(!succeeded);
        assert_eq!(calls.iter().filter(|call| call.starts_with("bootstrap")).count(), 7);
        let written = fs::read_to_string(&log)?;
        assert!(written.contains("bootstrap attempt 7 failed"), "{written}");
        assert!(
            written.contains("GAVE UP after 7 attempts: the job is not loaded. Load it with: launchctl bootstrap gui/501 /x/job.plist"),
            "{written}"
        );
        Ok(())
    }

    #[test]
    fn a_definition_plutil_rejects_is_not_reloaded() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let plutil = Path::new("/usr/bin/plutil");
        let good = directory.0.join("good.plist");
        fs::write(
            &good,
            r#"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>Label</key><string>x</string></dict></plist>"#,
        )?;
        lint_definition(plutil, &good)?;
        let bad = directory.0.join("bad.plist");
        fs::write(&bad, "<plist><dict><key>Label</key>")?;
        let error = lint_definition(plutil, &bad).expect_err("a truncated property list");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(error.to_string().contains("plutil rejected"), "{error}");
        Ok(())
    }

    #[test]
    fn a_log_that_is_removed_while_the_script_runs_does_not_skip_a_command() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let log = directory.0.join("reload.log");
        let (succeeded, calls) = run_reload_script(&directory, &log, true, 4)?;
        assert!(succeeded);
        assert_eq!(calls.len(), 4, "{calls:?}");
        assert!(!log.exists(), "the stand-in removed the log after it was opened");
        Ok(())
    }

    #[test]
    fn the_reload_script_unloads_then_loads_with_retries_and_logs() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let log = directory.0.join("reload.log");
        let (succeeded, calls) = run_reload_script(&directory, &log, false, 4)?;
        assert!(succeeded);
        assert_eq!(
            calls,
            [
                "bootout gui/501/job",
                "bootstrap gui/501 /x/job.plist",
                "bootstrap gui/501 /x/job.plist",
                "bootstrap gui/501 /x/job.plist",
            ]
        );
        let written = fs::read_to_string(&log)?;
        assert!(written.contains("bootstrap attempt 3") && written.contains("bootstrap succeeded"), "{written}");
        assert_eq!(fs::metadata(&log)?.mode() & 0o077, 0, "the log is private");
        Ok(())
    }
}
