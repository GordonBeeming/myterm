//! What moving a session between owners relies on, checked against real owners. The tests that name
//! an earlier release need its test binary: set MYTERM_TEST_OLD_OWNER to it.

use super::relay_session_tests::launch_fixture_session;
use super::*;
use crate::idle::Table;
use crate::restore::RestoreStore;
use crate::socket::Socket;

const SESSION: [u8; 16] = [61; 16];
const CLIENT: [u8; 16] = [94; 16];
const VIEWER: [u8; 16] = [95; 16];

/// An owner nobody wrote down, which is what one of an earlier release looks like. It is a real one
/// when MYTERM_TEST_OLD_OWNER is set.
pub(crate) fn old_owner(
    path: &std::path::Path,
    restore: &std::path::Path,
) -> io::Result<HandoffProcess> {
    spawn_owner(path, restore, false)
}

/// With `tells_lines` it knows what is typed in its sessions, as owners do since this release.
pub(super) fn spawn_owner(
    path: &std::path::Path,
    restore: &std::path::Path,
    tells_lines: bool,
) -> io::Result<HandoffProcess> {
    let binary = match std::env::var_os("MYTERM_TEST_OLD_OWNER") {
        Some(binary) => PathBuf::from(binary),
        // A copy, so that it is not taken for this build.
        None => {
            let copy = path.with_file_name("earlier-server");
            if !copy.exists() {
                let copied = std::process::Command::new("/bin/cp")
                    .arg("-c")
                    .arg(std::env::current_exe()?)
                    .arg(&copy)
                    .status()?;
                assert!(copied.success());
            }
            copy
        }
    };
    run_owner(&binary, path, restore, tells_lines)
}

/// One of this build, whichever the earlier ones are.
pub(crate) fn current_owner(
    path: &std::path::Path,
    restore: &std::path::Path,
) -> io::Result<HandoffProcess> {
    run_owner(&std::env::current_exe()?, path, restore, true)
}

fn run_owner(
    binary: &std::path::Path,
    path: &std::path::Path,
    restore: &std::path::Path,
    tells_lines: bool,
) -> io::Result<HandoffProcess> {
    let child = std::process::Command::new(binary)
        .args(["--ignored", "--exact", "tests::handoff_process_fixture", "--nocapture"])
        .args(["session-owner".as_ref(), path.as_os_str()])
        .env("MYTERM_TEST_HANDOFF_ROLE", "idle-retiring-owner")
        .env("MYTERM_TEST_HANDOFF_PATH", path)
        .env("MYTERM_TEST_HANDOFF_PEER", "0")
        .env("MYTERM_RESTORE_DIRECTORY", restore)
        .envs((!tells_lines).then_some(("MYTERM_TEST_TELLS_NO_LINES", "1")))
        .stdout(std::process::Stdio::null())
        .spawn()?;
    Ok(HandoffProcess { child })
}

/// An owner whose only frontend is this test.
pub(crate) fn lease_of(
    path: &std::path::Path,
) -> io::Result<(PathBuf, UnixStream, std::sync::Arc<crate::owners::Owner>)> {
    let mut lease = None;
    eventually("the owner can be reached", || {
        lease = handoff::lease_for_test(path).ok();
        lease.is_some()
    });
    let (first, stream) = lease.ok_or(io::ErrorKind::NotFound)?;
    let owner = crate::owners::Owner::leased(0, &first, &stream)?;
    Ok((first, stream, owner))
}

pub(super) fn ask(path: &std::path::Path, kind: u8, payload: &[u8]) -> io::Result<(u8, Vec<u8>)> {
    let mut client = owner_connected_client_at(path)?;
    send(&mut client, kind, payload)?;
    receive(&mut client)
}

pub(super) fn eventually(what: &str, mut check: impl FnMut() -> bool) {
    // Long enough for a busy machine. It ends as soon as the check holds.
    let deadline = std::time::Instant::now() + Duration::from_secs(60);
    while !check() {
        if std::time::Instant::now() >= deadline {
            show_what_runs(what);
            panic!("timed out waiting until {what}");
        }
        thread::sleep(Duration::from_millis(20));
    }
}

/// Runs an ignored test with a restore folder, which only the environment can name.
pub(crate) fn in_a_process_of_its_own(test: &str) -> io::Result<()> {
    let root = TestDirectory::new()?;
    let output = std::process::Command::new(std::env::current_exe()?)
        .args(["--ignored", "--exact", test, "--nocapture"])
        .env("MYTERM_RESTORE_DIRECTORY", root.0.join("restore"))
        .output()?;
    assert!(
        output.status.success() && String::from_utf8_lossy(&output.stdout).contains("1 passed"),
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    Ok(())
}

/// Starts an owner in the slot it is given, as the server does, and writes down which it was.
pub(super) fn start_beside(
    path: &std::path::Path,
) -> impl FnMut(u32) -> io::Result<()> + Send + 'static {
    let path = path.to_owned();
    move |slot| {
        if std::env::var_os("MYTERM_TEST_START_FAILS").is_some() {
            return Err(io::Error::other("this start fails"));
        }
        let child = HandoffProcess::command("idle-retiring-owner", &path, 0)?
            .arg("session-owner")
            .arg(&path)
            .env("MYTERM_SESSION_OWNER_SLOT", slot.to_string())
            .spawn()?;
        let directory = path.parent().ok_or(io::ErrorKind::NotFound)?;
        let note = directory.join(format!("owner-{slot}.pid"));
        fs::write(note, child.id().to_string())
    }
}

/// The owners a frontend started, which outlive it. They end with the test.
pub(super) struct StartedOwners(PathBuf);

impl StartedOwners {
    pub(super) fn new(directory: &std::path::Path) -> Self {
        Self(directory.to_owned())
    }

    pub(super) fn pid(&self, slot: u32) -> io::Result<u32> {
        fs::read_to_string(self.0.join(format!("owner-{slot}.pid")))?
            .parse()
            .map_err(io::Error::other)
    }
}

impl Drop for StartedOwners {
    fn drop(&mut self) {
        for slot in 0..=8 {
            if let Ok(pid) = self.pid(slot) {
                terminate(pid);
            }
        }
    }
}

/// The frontend as the server runs it after an update, for its parent's clients only.
pub(super) fn frontend_beside(
    path: &std::path::Path,
    external_owner: bool,
    stopping: impl Fn() -> bool,
) -> io::Result<()> {
    let app = unsafe { libc::getppid() } as u32;
    let directory = path.parent().ok_or(io::ErrorKind::NotFound)?;
    handoff::run_frontend_with_conversations(
        path,
        Some(start_beside(path)),
        |_| Ok(()),
        |stream| {
            if socket::peer_pid(stream)? != app {
                return Err(io::ErrorKind::PermissionDenied.into());
            }
            Ok(())
        },
        None,
        None,
        None,
        Some(directory.join("server-account")),
        crate::restart::FrontendRestart {
            external_owner,
            ..crate::restart::FrontendRestart::standalone()
        },
        stopping,
    )
    .map(|_| ())
}

pub(super) struct Beside {
    pub path: PathBuf,
    pub restore: PathBuf,
    pub frontend: Option<HandoffProcess>,
    pub started: StartedOwners,
    pub old: HandoffProcess,
    old_shell: u32,
    _root: TestDirectory,
}

impl Beside {
    /// An earlier owner without sessions, and the frontend it came with.
    pub(super) fn earlier() -> io::Result<Self> {
        Self::with_owner(false)
    }

    /// The same, when the earlier owner knows what is typed in its sessions.
    pub(super) fn telling_lines() -> io::Result<Self> {
        Self::with_owner(true)
    }

    fn with_owner(tells_lines: bool) -> io::Result<Self> {
        let root = TestDirectory::new()?;
        let (path, restore) = (root.0.join("s"), root.0.join("restore-state"));
        let old = spawn_owner(&path, &restore, tells_lines)?;
        let first = HandoffProcess::start("frontend", &path, old.id())?;
        Ok(Self {
            started: StartedOwners::new(&root.0),
            frontend: Some(first),
            _root: root,
            path,
            restore,
            old,
            old_shell: 0,
        })
    }

    /// An earlier owner with one session, and no frontend.
    fn new() -> io::Result<Self> {
        let root = TestDirectory::new()?;
        let (path, restore) = (root.0.join("s"), root.0.join("restore-state"));
        let old = old_owner(&path, &restore)?;
        let first = HandoffProcess::start("frontend", &path, old.id())?;
        let (watching, old_shell) = launch_fixture_session(&path, SESSION)?;
        drop((watching, first));
        Ok(Self {
            started: StartedOwners::new(&root.0),
            frontend: None,
            _root: root,
            path,
            restore,
            old,
            old_shell,
        })
    }

    pub(super) fn update(&mut self) -> io::Result<()> {
        self.update_as("side-by-side-frontend")
    }

    pub(super) fn update_as(&mut self, role: &str) -> io::Result<()> {
        self.update_with(role, "")
    }

    /// `crash_at` names the step of a move that the frontend dies at.
    pub(super) fn update_with(&mut self, role: &str, crash_at: &str) -> io::Result<()> {
        self.frontend = None;
        let child = HandoffProcess::command(role, &self.path, 0)?
            .env("MYTERM_RESTORE_DIRECTORY", &self.restore)
            .env("MYTERM_TEST_CRASH_AT", crash_at)
            .spawn()?;
        self.frontend = Some(HandoffProcess { child });
        Ok(())
    }

    /// The shell a viewer of the session finds.
    fn shell_of(&self, session: [u8; 16]) -> io::Result<u32> {
        let (kind, ready) = ask(&self.path, 12, &[session, VIEWER].concat())?;
        if kind != 0x81 {
            return Err(io::Error::other(String::from_utf8_lossy(&ready).into_owned()));
        }
        Ok(u32::from_be_bytes(ready[4..8].try_into().map_err(io::Error::other)?))
    }
}

pub(super) fn parent(pid: u32) -> io::Result<u32> {
    let pid = libc::pid_t::try_from(pid).map_err(io::Error::other)?;
    let parent = std::process::Command::new("/bin/ps")
        .args(["-o", "ppid=", "-p", &pid.to_string()])
        .output()?;
    String::from_utf8_lossy(&parent.stdout)
        .trim()
        .parse()
        .map_err(io::Error::other)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_earlier_owner_keeps_its_sessions_and_a_new_one_takes_the_next() -> io::Result<()> {
    let mut beside = Beside::new()?;
    beside.update()?;
    assert_eq!(beside.shell_of(SESSION)?, beside.old_shell);
    let (watching, new_shell) = launch_fixture_session(&beside.path, [60; 16])?;
    assert_eq!(parent(new_shell)?, beside.started.pid(1)?);
    assert_eq!(parent(beside.old_shell)?, beside.old.id());

    let listed = [&[0_u8][..], &[60; 16], &SESSION].concat();
    assert_eq!(ask(&beside.path, 20, &[])?, (0x8a, listed));
    let (kind, details) = ask(&beside.path, 50, &[])?;
    assert_eq!(kind, 0xa0);
    let details: serde_json::Value = serde_json::from_slice(&details)?;
    assert_eq!(details["sessions"].as_array().map(Vec::len), Some(2), "{details}");

    // A frontend that takes over finds both, and starts none.
    drop(watching);
    beside.update()?;
    assert_eq!(beside.shell_of([60; 16])?, new_shell);
    assert_eq!(beside.shell_of(SESSION)?, beside.old_shell);
    let (watching, next_shell) = launch_fixture_session(&beside.path, [59; 16])?;
    assert_eq!(parent(next_shell)?, beside.started.pid(1)?);
    assert!(beside.started.pid(2).is_err(), "a third owner was started");

    // What a lost owner had is waited for, and the other owner's sessions go on.
    beside.old.child.kill()?;
    beside.old.child.wait()?;
    eventually("the loss is noticed", || {
        beside
            .shell_of(SESSION)
            .is_err_and(|error| error.to_string().contains("Try again"))
    });
    assert_eq!(beside.shell_of([60; 16])?, new_shell);
    drop(watching);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_supervised_server_gets_a_new_owner_beside_the_one_its_supervisor_runs() -> io::Result<()> {
    let mut beside = Beside::new()?;
    beside.update_as("supervised-frontend")?;
    assert_eq!(beside.shell_of(SESSION)?, beside.old_shell);
    let (_watching, shell) = launch_fixture_session(&beside.path, [60; 16])?;
    assert_eq!(parent(shell)?, beside.started.pid(1)?);

    // An owner of this build that the supervisor runs needs none beside it.
    let root = TestDirectory::new()?;
    let path = root.0.join("s");
    let started = StartedOwners::new(&root.0);
    let start = |role: &str| -> io::Result<HandoffProcess> {
        let child = HandoffProcess::command(role, &path, 0)?
            .env("MYTERM_RESTORE_DIRECTORY", root.0.join("restore"))
            .spawn()?;
        Ok(HandoffProcess { child })
    };
    let owner = start("owner")?;
    let _frontend = start("supervised-frontend")?;
    let (_watching, shell) = launch_fixture_session(&path, SESSION)?;
    assert_eq!(parent(shell)?, owner.id());
    assert!((0..=2).all(|slot| started.pid(slot).is_err()), "an owner was started");
    Ok(())
}

/// Both are jobs of their own, and nothing orders them.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_supervised_earlier_owner_that_starts_after_the_frontend_gets_a_new_one_beside_it() -> io::Result<()> {
    let root = TestDirectory::new()?;
    let (path, restore) = (root.0.join("s"), root.0.join("restore-state"));
    let started = StartedOwners::new(&root.0);
    let child = HandoffProcess::command("supervised-frontend", &path, 0)?
        .env("MYTERM_RESTORE_DIRECTORY", &restore)
        .spawn()?;
    let _frontend = HandoffProcess { child };
    thread::sleep(Duration::from_secs(1));
    let old = old_owner(&path, &restore)?;
    let (_watching, shell) = launch_fixture_session(&path, SESSION)?;
    assert_eq!(parent(shell)?, started.pid(1)?);
    assert_ne!(parent(shell)?, old.id());
    Ok(())
}

const NO_SESSION: &str = crate::server::NO_SESSION;

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn no_second_owner_is_started_until_the_ledger_is_free() -> io::Result<()> {
    let mut beside = Beside::new()?;
    let held = crate::ledger::Ledger::open(&beside.restore)?;
    beside.update()?;
    // It waits a while, and then goes on with the owner there is.
    assert_eq!(beside.shell_of(SESSION)?, beside.old_shell);
    let (mut watching, shell) = launch_fixture_session(&beside.path, [60; 16])?;
    assert_eq!(parent(shell)?, beside.old.id());
    assert!(beside.started.pid(1).is_err(), "a second owner was started");

    // The same frontend goes over to one once it may.
    drop(held);
    eventually("the client is let go to connect again", || receive(&mut watching).is_err());
    assert_eq!(beside.shell_of([60; 16])?, shell);
    assert_eq!(beside.shell_of(SESSION)?, beside.old_shell);
    let (_watching, newer) = launch_fixture_session(&beside.path, [58; 16])?;
    assert_eq!(parent(newer)?, beside.started.pid(1)?);
    Ok(())
}

/// An update that finds sessions with both owners.
fn with_a_session_each() -> io::Result<(Beside, u32)> {
    let mut beside = Beside::new()?;
    beside.update()?;
    let (watching, shell) = launch_fixture_session(&beside.path, [60; 16])?;
    assert_eq!(parent(shell)?, beside.started.pid(1)?);
    drop(watching);
    beside.frontend = None;
    Ok((beside, shell))
}

fn said(result: io::Result<u32>) -> String {
    result.map_or_else(|error| error.to_string(), |shell| format!("shell {shell}"))
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn both_owners_are_served_while_the_ledger_is_held() -> io::Result<()> {
    let (mut beside, new_shell) = with_a_session_each()?;
    let held = crate::ledger::Ledger::open(&beside.restore)?;
    beside.update()?;
    assert_eq!(beside.shell_of(SESSION)?, beside.old_shell);
    assert_eq!(beside.shell_of([60; 16])?, new_shell);
    assert!(said(beside.shell_of([50; 16])).contains("Try again"));
    let mut watching = owner_connected_client_at(&beside.path)?;
    send(&mut watching, 12, &[[60; 16], VIEWER].concat())?;
    let (_, _, sequence, _) = receive_checkpoint_with_control(&mut watching)?;
    send(&mut watching, 13, &sequence.to_be_bytes())?;

    drop(held);
    eventually("nothing is in doubt", || said(beside.shell_of([50; 16])) == NO_SESSION);
    assert_eq!(beside.shell_of(SESSION)?, beside.old_shell);
    // There was an owner for new sessions already, so no client was sent away.
    send(&mut watching, 7, &[0; 24])?;
    receive(&mut watching)?;
    assert!(beside.started.pid(2).is_err(), "a third owner was started");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn both_owners_are_served_when_the_ledger_is_damaged() -> io::Result<()> {
    let (mut beside, new_shell) = with_a_session_each()?;
    let file = beside.restore.join("owners.json");
    fs::write(&file, b"{\"version\":")?;
    beside.update()?;
    assert_eq!(beside.shell_of(SESSION)?, beside.old_shell);
    assert_eq!(beside.shell_of([60; 16])?, new_shell);
    assert!(said(beside.shell_of([50; 16])).contains("Try again"));
    let (_watching, newer) = launch_fixture_session(&beside.path, [58; 16])?;
    assert_eq!(parent(newer)?, beside.started.pid(1)?);
    assert_eq!(fs::read(&file)?, b"{\"version\":", "the damaged file was not kept");
    assert!(beside.started.pid(2).is_err(), "a third owner was started");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_owner_that_does_not_answer_is_waited_for_and_the_other_is_served() -> io::Result<()> {
    let (mut beside, new_shell) = with_a_session_each()?;
    let old = beside.old.id() as libc::pid_t;
    assert_eq!(unsafe { libc::kill(old, libc::SIGSTOP) }, 0);
    let served = beside.update().and_then(|()| {
        Ok((beside.shell_of([60; 16])?, said(beside.shell_of(SESSION)), said(beside.shell_of([50; 16]))))
    });
    // Before anything can fail, so that the owner can end with the test.
    assert_eq!(unsafe { libc::kill(old, libc::SIGCONT) }, 0);
    let (shell, silent, unknown) = served?;
    assert_eq!(shell, new_shell);
    assert!(silent.contains("Try again"), "{silent}");
    assert!(unknown.contains("Try again"), "{unknown}");
    eventually("its session is back", || {
        beside.shell_of(SESSION).is_ok_and(|shell| shell == beside.old_shell)
    });
    eventually("nothing is in doubt", || said(beside.shell_of([50; 16])) == NO_SESSION);
    assert!(beside.started.pid(2).is_err(), "a third owner was started");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_server_keeps_its_socket_and_lock_under_another_name() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let (first, second) = (directory.0.join("first"), directory.0.join("second"));
    let old = Socket::bind(&first)?;
    for suffix in ["", ".lock"] {
        let name = |path: &std::path::Path| {
            let mut name = path.as_os_str().to_os_string();
            name.push(suffix);
            name
        };
        fs::rename(name(&first), name(&second))?;
    }
    assert!(crate::socket::lock_is_held(&second));
    assert!(!crate::socket::lock_is_held(&first));

    let new = Socket::bind(&first)?;
    for (path, server) in [(&second, &old), (&first, &new)] {
        let mut client = UnixStream::connect(path)?;
        let (mut accepted, _) = server.listener.accept()?;
        client.write_all(b"x")?;
        accepted.set_nonblocking(false)?;
        let mut byte = [0];
        accepted.read_exact(&mut byte)?;
    }
    // The old server leaves by the name it was given, which is the new one's by then.
    drop(old);
    assert!(UnixStream::connect(&first).is_ok(), "the new server lost its name");
    Ok(())
}

#[test]
#[ignore = "needs a session owner built from an earlier release"]
fn an_owner_of_an_earlier_release_lets_one_session_go_and_then_leaves() -> io::Result<()> {
    let root = TestDirectory::new()?;
    let path = root.0.join("s");
    let restore = root.0.join("restore");
    let mut owner = old_owner(&path, &restore)?;
    let frontend = HandoffProcess::start("frontend", &path, owner.id())?;
    let (mut watching, shell) = launch_fixture_session(&path, SESSION)?;
    let (kept, kept_shell) = launch_fixture_session(&path, [62; 16])?;

    // Everything a move needs to know before it starts.
    let (kind, listed) = ask(&path, 20, &[])?;
    assert_eq!(kind, 0x8a);
    assert_eq!(listed, [&[0_u8][..], &SESSION, &[62; 16]].concat());
    let (kind, ready) = ask(&path, 12, &[SESSION, VIEWER].concat())?;
    assert_eq!(kind, 0x81, "{}", String::from_utf8_lossy(&ready));
    assert_eq!(ready[4..8], shell.to_be_bytes());
    assert_eq!(restart_status(&path)?["ownerPid"], owner.id());
    let file = fs::read_dir(&restore)?
        .filter_map(|entry| entry.ok().map(|entry| entry.path()))
        .find(|path| path.extension().is_some_and(|extension| extension == "json"))
        .ok_or(io::ErrorKind::NotFound)?;
    let saved = || -> io::Result<Vec<[u8; 16]>> {
        let (_, records) = RestoreStore::new(file.clone()).load()?;
        records.iter().map(|record| record.session()).collect()
    };
    eventually("both are saved", || saved().is_ok_and(|saved| saved.len() == 2));
    let processes = Table::read()?.pane(shell as libc::pid_t);
    assert!(!processes.is_empty());

    // A stop that was decided before someone took control is refused.
    let target = [SESSION, CLIENT].concat();
    let (kind, control) = ask(&path, 15, &target)?;
    assert_eq!(kind, 0x84);
    send(&mut watching, 7, &control[..24])?;
    let taken = loop {
        let (kind, control) = receive(&mut watching)?;
        if kind == 0x84 {
            break control;
        }
    };
    assert_eq!(taken[..16], CLIENT);
    let (kind, reason) = ask(&path, 14, &[&target[..], &control[..24]].concat())?;
    assert_eq!(kind, 0x83);
    assert!(String::from_utf8_lossy(&reason).contains("control changed"));
    assert!(processes.iter().all(crate::ledger::Seen::is_running));

    let (kind, reason) = ask(&path, 14, &[&target[..], &taken[..24]].concat())?;
    assert_eq!((kind, reason.as_slice()), (0x83, &b"Terminal session stopped"[..]));
    assert_eq!(saved()?, vec![[62; 16]], "answered before the file had let it go");
    eventually("the shell has gone", || {
        !processes.iter().any(crate::ledger::Seen::is_running)
    });
    assert!(process_is_running(kept_shell));

    // Nobody controls the other one, and this owner lets only a controller stop a session.
    let other = [[62; 16], CLIENT].concat();
    let (_, control) = ask(&path, 15, &other)?;
    let (kind, _) = ask(&path, 14, &[&other[..], &control[..24]].concat())?;
    assert_eq!(kind, 0x83);
    assert!(process_is_running(kept_shell));
    let mut mover = owner_connected_client_at(&path)?;
    send(&mut mover, 12, &[[62; 16], VIEWER].concat())?;
    let (_, control, sequence, _) = receive_checkpoint_with_control(&mut mover)?;
    send(&mut mover, 13, &sequence.to_be_bytes())?;
    send(&mut mover, 7, &control[..24])?;
    let taken = loop {
        let (kind, control) = receive(&mut mover)?;
        if kind == 0x84 {
            break control;
        }
    };
    let stop = [&[62; 16][..], &VIEWER, &taken[..24]].concat();
    assert_eq!(ask(&path, 14, &stop)?, (0x83, b"Terminal session stopped".to_vec()));
    assert!(saved()?.is_empty());

    // With its last session gone, it leaves by itself once no frontend holds it.
    drop(mover);
    drop((watching, kept));
    drop(frontend);
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while owner.child.try_wait()?.is_none() {
        assert!(std::time::Instant::now() < deadline, "the empty owner stayed");
        thread::sleep(Duration::from_millis(20));
    }
    Ok(())
}
