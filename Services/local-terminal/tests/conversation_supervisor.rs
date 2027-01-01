//! The frontend's supervision of the conversation host, against a stand-in host.

use myterm_server::conversation::supervisor::{
    announce, build_line, host_command, Paths, Supervisor,
};
use myterm_server::conversation::{serve, Config, Host};
use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

const SECOND: Duration = Duration::from_secs(1);

/// One test at a time. A process that another test is starting holds a copy of every open socket
/// until it runs its program, so a socket closed here would not look closed yet.
static TURN: Mutex<()> = Mutex::new(());

struct Fixture {
    root: tempfile::TempDir,
    paths: Paths,
    starts: Arc<AtomicUsize>,
    last: Arc<AtomicU32>,
    _turn: MutexGuard<'static, ()>,
}

impl Fixture {
    fn new() -> Self {
        // A test that failed has nothing to leave half done here.
        let turn = TURN.lock().unwrap_or_else(PoisonError::into_inner);
        let root = tempfile::Builder::new().prefix("sup").tempdir().unwrap();
        let paths = Paths::new(&root.path().join("terminal.sock"), None).unwrap();
        Self {
            root,
            paths,
            starts: Arc::default(),
            last: Arc::default(),
            _turn: turn,
        }
    }

    fn enable(&self) {
        fs::write(&self.paths.marker, b"").unwrap();
    }

    /// Supervises a shell script standing in for the server's executable.
    fn supervise(&self, script: &str) -> Supervisor {
        let executable = self.executable(script);
        let starts = Arc::clone(&self.starts);
        let last = Arc::clone(&self.last);
        let program = executable.clone();
        Supervisor::new(
            self.paths.clone(),
            move || Ok(program.clone()),
            move |paths| {
                starts.fetch_add(1, Ordering::SeqCst);
                let mut command = host_command(&executable, paths);
                // SAFETY: setsid is async-signal-safe.
                unsafe {
                    command.pre_exec(|| {
                        if libc::setsid() == -1 {
                            return Err(io::Error::last_os_error());
                        }
                        Ok(())
                    });
                }
                let child: Child = command.spawn()?;
                last.store(child.id(), Ordering::SeqCst);
                Ok(child)
            },
        )
    }

    /// What a host of the build that `supervise` was last given says when it starts.
    fn announce(&self, process: u32) {
        let build = build_line(&self.root.path().join("fake-host")).unwrap();
        let mut line = format!("{process} ").into_bytes();
        line.extend(build);
        fs::write(self.paths.socket.with_extension("running"), line).unwrap();
    }

    fn aside(&self, process: u32) -> PathBuf {
        self.root
            .path()
            .join(format!("conversation-host-{process}.sock"))
    }

    fn executable(&self, script: &str) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let path = self.root.path().join("fake-host");
        fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        path
    }

    fn starts(&self) -> usize {
        self.starts.load(Ordering::SeqCst)
    }

    /// Waits for the last started host to be gone, without collecting its exit status.
    fn wait_for_exit(&self) {
        let pid = self.last.load(Ordering::SeqCst).to_string();
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let state = Command::new("/bin/ps")
                .args(["-o", "stat=", "-p", &pid])
                .output()
                .unwrap();
            let state = String::from_utf8_lossy(&state.stdout).trim().to_owned();
            if state.is_empty() || state.starts_with('Z') {
                return;
            }
            assert!(Instant::now() < deadline, "the stand-in host did not exit");
            thread::sleep(Duration::from_millis(10));
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let pid = self.last.load(Ordering::SeqCst) as libc::pid_t;
        if pid > 1 {
            // SAFETY: a plain signal to the stand-in this test started.
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn starts_nothing_until_the_marker_appears_and_then_starts_one_host() {
    let fixture = Fixture::new();
    let mut supervisor = fixture.supervise(r#"printf '%s\n' "$@" > "$0.args"; exec /bin/sleep 60"#);
    let start = Instant::now();
    for second in 0..5 {
        supervisor.tick(start + SECOND * second);
    }
    assert_eq!(fixture.starts(), 0);

    fixture.enable();
    // Looking at the marker is limited to once a second, however often the loop turns.
    supervisor.tick(start + SECOND * 4 + Duration::from_millis(900));
    assert_eq!(fixture.starts(), 0);
    for second in 5..20 {
        supervisor.tick(start + SECOND * second);
    }
    assert_eq!(fixture.starts(), 1);

    let recorded = fixture.root.path().join("fake-host.args");
    let expected = format!(
        "conversation-host\n{}\n{}\n",
        fixture.paths.socket.display(),
        fixture.paths.state.display()
    );
    let deadline = Instant::now() + Duration::from_secs(10);
    while fs::read_to_string(&recorded).unwrap_or_default() != expected {
        assert!(Instant::now() < deadline, "the host got other arguments");
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn conversations_are_kept_in_the_durable_directory_when_there_is_one() {
    let socket = Path::new("/private/tmp/server/terminal.sock");
    let paths = Paths::new(socket, Some(Path::new("/Users/someone/restore"))).unwrap();
    assert_eq!(
        paths.state,
        Path::new("/Users/someone/restore/conversations")
    );
    // The app and the frontend look for these beside the public socket, wherever the state is.
    assert_eq!(
        paths.socket,
        Path::new("/private/tmp/server/conversation-host.sock")
    );
    assert_eq!(
        paths.marker,
        Path::new("/private/tmp/server/conversations.enabled")
    );

    let command = host_command(Path::new("/server"), &paths);
    let arguments: Vec<_> = command.get_args().collect();
    assert_eq!(arguments[2], "/Users/someone/restore/conversations");
}

#[test]
fn conversations_are_kept_beside_the_socket_without_a_durable_directory() {
    let socket = Path::new("/private/tmp/server/terminal.sock");
    for durable in [None, Some(Path::new("restore")), Some(Path::new(""))] {
        let paths = Paths::new(socket, durable).unwrap();
        assert_eq!(paths.state, Path::new("/private/tmp/server/conversations"));
        assert_eq!(
            paths.socket,
            Path::new("/private/tmp/server/conversation-host.sock")
        );
        assert_eq!(
            paths.marker,
            Path::new("/private/tmp/server/conversations.enabled")
        );
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_marker_present_at_start_up_starts_the_host_on_the_first_look() {
    let fixture = Fixture::new();
    fixture.enable();
    let mut supervisor = fixture.supervise("exec /bin/sleep 60");
    supervisor.tick(Instant::now());
    assert_eq!(fixture.starts(), 1);
}

#[test]
fn a_second_server_in_the_directory_does_not_share_the_conversations() {
    let directory = Path::new("/private/tmp/server");
    assert!(Paths::new(&directory.join("terminal.sock"), None).is_some());
    assert_eq!(Paths::new(&directory.join("other.sock"), None), None);
}

#[test]
#[ignore = "subprocess fixture for the tests of a host that is already there"]
fn host_process_fixture() {
    let Some(socket) = std::env::var_os("MYTERM_TEST_CONVERSATION_HOST").map(PathBuf::from) else {
        return;
    };
    let mut config = Config::new(socket.with_file_name("state"), BTreeMap::new());
    config.socket_directory = socket.parent().map(Path::to_owned);
    config.retire_interval = Duration::from_millis(50);
    let host = Host::new(config)
        .map_err(|failure| failure.message)
        .unwrap();
    // SAFETY: getppid has no preconditions.
    let test = unsafe { libc::getppid() };
    let refuse = |_: &UnixStream| Err(io::ErrorKind::PermissionDenied.into());
    // SAFETY: getppid has no preconditions.
    serve(
        host,
        UnixListener::bind(socket).unwrap(),
        refuse,
        || unsafe { libc::getppid() != test },
    )
    .unwrap();
}

/// The real host, started by someone else.
fn earlier_host(fixture: &Fixture) -> Child {
    let child = Command::new(std::env::current_exe().unwrap())
        .args(["--ignored", "--exact", "host_process_fixture"])
        .env("MYTERM_TEST_CONVERSATION_HOST", &fixture.paths.socket)
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while UnixStream::connect(&fixture.paths.socket).is_err() {
        assert!(Instant::now() < deadline, "the host did not start");
        thread::sleep(Duration::from_millis(10));
    }
    child
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_live_host_is_reused_and_replaced_only_after_it_ends() {
    let fixture = Fixture::new();
    fixture.enable();
    let mut host = earlier_host(&fixture);
    let mut supervisor = fixture.supervise("exec /bin/sleep 60");
    fixture.announce(host.id());
    let start = Instant::now();
    for second in 0..5 {
        supervisor.tick(start + SECOND * second);
    }
    assert_eq!(fixture.starts(), 0);

    host.kill().unwrap();
    host.wait().unwrap();
    supervisor.tick(start + SECOND * 5);
    assert_eq!(fixture.starts(), 0, "the first restart waits a second");
    supervisor.tick(start + SECOND * 6);
    assert_eq!(fixture.starts(), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_reused_host_can_leave_once_nothing_needs_it() {
    let fixture = Fixture::new();
    fixture.enable();
    let mut host = earlier_host(&fixture);
    let mut supervisor = fixture.supervise("exec /bin/sleep 60");
    fixture.announce(host.id());
    let start = Instant::now();
    supervisor.tick(start);
    supervisor.tick(start + SECOND);
    assert!(host.try_wait().unwrap().is_none());

    fs::remove_file(&fixture.paths.marker).unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while host.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            host.kill().unwrap();
            panic!("the supervisor kept the host");
        }
        thread::sleep(Duration::from_millis(10));
    }
    for second in 2..10 {
        supervisor.tick(start + SECOND * second);
    }
    assert_eq!(fixture.starts(), 0);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_build_is_recorded_for_a_started_host_and_again_by_the_next_frontend() {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let fixture = Fixture::new();
    let recorded = || fs::read(&fixture.paths.build);
    // The host is started after the record is written, or it could read an old one.
    let script = format!(
        "cp '{}' \"$0.seen\"; exec /bin/sleep 60",
        fixture.paths.build.display()
    );
    let mut supervisor = fixture.supervise(&script);
    let start = Instant::now();
    supervisor.tick(start);
    assert!(recorded().is_err(), "conversations are off");
    fixture.enable();
    fs::write(&fixture.paths.build, "an earlier build\n").unwrap();
    supervisor.tick(start + SECOND);
    assert_eq!(fixture.starts(), 1);

    let program = fixture.root.path().join("fake-host");
    let file = fs::metadata(&program).unwrap();
    let first = recorded().unwrap();
    assert_eq!(
        String::from_utf8(first.clone()).unwrap(),
        format!(
            "{} {} {}\n",
            fs::canonicalize(&program).unwrap().display(),
            file.size(),
            file.mtime()
        )
    );
    let mode = fs::metadata(&fixture.paths.build).unwrap().permissions();
    assert_eq!(mode.mode() & 0o777, 0o600);
    let deadline = Instant::now() + Duration::from_secs(10);
    while fs::read(fixture.root.path().join("fake-host.seen")).unwrap_or_default() != first {
        assert!(Instant::now() < deadline, "the host read another record");
        thread::sleep(Duration::from_millis(10));
    }
    drop(supervisor);

    // The next frontend is another build, and finds the host already there.
    let _listener = UnixListener::bind(&fixture.paths.socket).unwrap();
    fixture.announce(std::process::id());
    let mut next = fixture.supervise("exec /bin/sleep 61 # another build");
    next.tick(start + SECOND * 2);
    // That host made room, and is not told of the new build before its successor has looked at
    // what it has.
    assert_eq!(fixture.starts(), 2);
    assert!(UnixStream::connect(fixture.aside(std::process::id())).is_ok());
    assert!(!fixture.paths.socket.exists());
    assert_eq!(recorded().unwrap(), b"");
    drop(next);

    fs::remove_file(fixture.aside(std::process::id())).unwrap();
    let mut alone = fixture.supervise("exec /bin/sleep 62 # a third build");
    alone.tick(start + SECOND * 3);
    let last = recorded().unwrap();
    assert_ne!(last, first);
    assert_eq!(last, build_line(&program).unwrap());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_host_of_another_build_makes_room_and_keeps_running() {
    let fixture = Fixture::new();
    fixture.enable();
    // A release that announces nothing counts as another build.
    let mut host = earlier_host(&fixture);
    let usual_lock = fixture.root.path().join("conversation-host.sock.lock");
    let aside = fixture.aside(host.id());
    let aside_lock = fixture
        .root
        .path()
        .join(format!("conversation-host-{}.sock.lock", host.id()));
    fs::write(&usual_lock, "its lock").unwrap();
    let mut supervisor = fixture.supervise("exec /bin/sleep 60");
    let start = Instant::now();
    supervisor.tick(start);
    assert_eq!(fixture.starts(), 1);
    assert!(host.try_wait().unwrap().is_none());
    assert!(UnixStream::connect(&aside).is_ok());
    assert!(!fixture.paths.socket.exists() && !usual_lock.exists());
    assert_eq!(fs::read_to_string(&aside_lock).unwrap(), "its lock");
    drop(supervisor);

    // A frontend that died between the two renames leaves the lock under its usual name.
    fs::rename(&aside_lock, &usual_lock).unwrap();
    fixture.supervise("exec /bin/sleep 60").tick(start);
    assert!(!usual_lock.exists());
    assert_eq!(fs::read_to_string(&aside_lock).unwrap(), "its lock");
    host.kill().unwrap();
    host.wait().unwrap();
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn what_a_host_announces_is_what_the_supervisor_looks_for() {
    let fixture = Fixture::new();
    fixture.enable();
    let mut supervisor = fixture.supervise("exec /bin/sleep 60");
    let _listener = UnixListener::bind(&fixture.paths.socket).unwrap();
    let build = build_line(&fixture.root.path().join("fake-host")).unwrap();
    announce(&fixture.paths.socket, &build).unwrap();
    supervisor.tick(Instant::now());
    assert_eq!(fixture.starts(), 0);
    assert!(fixture.paths.socket.exists());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_build_that_cannot_be_recorded_does_not_stop_the_host() {
    let fixture = Fixture::new();
    fixture.enable();
    fs::create_dir(&fixture.paths.build).unwrap();
    let mut supervisor = fixture.supervise("exec /bin/sleep 60");
    supervisor.tick(Instant::now());
    assert_eq!(fixture.starts(), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_crashing_host_is_restarted_with_doubling_waits_up_to_thirty_seconds() {
    let fixture = Fixture::new();
    fixture.enable();
    let mut supervisor = fixture.supervise("exit 3");
    let mut now = Instant::now();
    supervisor.tick(now);
    for (index, wait) in [1, 2, 4, 8, 16, 30, 30].into_iter().enumerate() {
        assert_eq!(fixture.starts(), index + 1);
        fixture.wait_for_exit();
        now += SECOND;
        supervisor.tick(now);
        now += SECOND * (wait - 1);
        if wait > 1 {
            supervisor.tick(now);
        }
        assert_eq!(
            fixture.starts(),
            index + 1,
            "started before {wait} s passed"
        );
        now += SECOND;
        supervisor.tick(now);
    }
    assert_eq!(fixture.starts(), 8);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn a_host_that_ran_for_a_minute_is_restarted_without_the_earlier_waits() {
    let fixture = Fixture::new();
    fixture.enable();
    // Fails twice, then runs until it is told to stop.
    let mut supervisor = fixture.supervise(
        r#"n=$(cat "$0.n" 2>/dev/null || echo 0); echo $((n + 1)) > "$0.n"
        [ "$n" -lt 2 ] && exit 1
        while [ ! -e "$0.stop" ]; do /bin/sleep 0.05; done"#,
    );
    let mut now = Instant::now();
    supervisor.tick(now);
    for wait in [1, 2] {
        fixture.wait_for_exit();
        now += SECOND;
        supervisor.tick(now);
        now += SECOND * wait;
        supervisor.tick(now);
    }
    assert_eq!(fixture.starts(), 3);
    now += SECOND * 61;
    supervisor.tick(now);
    assert_eq!(fixture.starts(), 3);

    fs::write(fixture.root.path().join("fake-host.stop"), b"").unwrap();
    fixture.wait_for_exit();
    now += SECOND;
    supervisor.tick(now);
    supervisor.tick(now + SECOND);
    assert_eq!(fixture.starts(), 4, "the wait went back to one second");
}

#[test]
fn a_host_that_cannot_be_started_is_tried_again_later() {
    let fixture = Fixture::new();
    fixture.enable();
    let starts = Arc::clone(&fixture.starts);
    let mut supervisor = Supervisor::new(fixture.paths.clone(), std::env::current_exe, move |_| {
        starts.fetch_add(1, Ordering::SeqCst);
        Err(io::ErrorKind::NotFound.into())
    });
    let start = Instant::now(); // not-a-wait: the test moves this clock by hand
    for second in 0..=7 {
        supervisor.tick(start + SECOND * second);
    }
    // At 0, 1, 3 and 7 seconds.
    assert_eq!(fixture.starts(), 4);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn removing_the_marker_leaves_a_running_host_alone_and_starts_no_other() {
    let fixture = Fixture::new();
    fixture.enable();
    let mut supervisor = fixture.supervise(r#"while [ ! -e "$0.stop" ]; do /bin/sleep 0.05; done"#);
    let start = Instant::now();
    supervisor.tick(start);
    fs::remove_file(&fixture.paths.marker).unwrap();
    supervisor.tick(start + SECOND);
    let pid = fixture.last.load(Ordering::SeqCst) as libc::pid_t;
    // SAFETY: signal 0 only asks whether the process exists.
    assert_eq!(unsafe { libc::kill(pid, 0) }, 0);

    fs::write(fixture.root.path().join("fake-host.stop"), b"").unwrap();
    fixture.wait_for_exit();
    for second in 2..40 {
        supervisor.tick(start + SECOND * second);
    }
    assert_eq!(fixture.starts(), 1);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
fn the_host_outlives_the_frontend_and_the_next_one_finds_it() {
    let fixture = Fixture::new();
    fixture.enable();
    let mut supervisor = fixture.supervise("exec /bin/sleep 60");
    supervisor.tick(Instant::now());
    let pid = fixture.last.load(Ordering::SeqCst) as libc::pid_t;
    drop(supervisor);
    // SAFETY: signal 0 only asks whether the process exists.
    assert_eq!(
        unsafe { libc::kill(pid, 0) },
        0,
        "the host left with its frontend"
    );
    // SAFETY: getsid only reads the session of the process.
    assert_eq!(
        unsafe { libc::getsid(pid) },
        pid,
        "the host has no session of its own"
    );

    // The stand-in is a shell and cannot listen, so the test does that for it.
    let _listener = UnixListener::bind(&fixture.paths.socket).unwrap();
    let mut replacement = fixture.supervise("exec /bin/sleep 60");
    fixture.announce(std::process::id());
    let start = Instant::now();
    for second in 0..5 {
        replacement.tick(start + SECOND * second);
    }
    assert_eq!(fixture.starts(), 1);
}
