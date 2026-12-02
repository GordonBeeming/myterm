use crate::restore::RestoreTiming;
use crate::server::Server;
use crate::session::Shell;
use crate::tests::{receive, send, TestDirectory};
use std::fs;
use std::io;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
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
struct Owner {
    path: PathBuf,
    stop: Arc<AtomicBool>,
    forget_allowed: Arc<AtomicBool>,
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
        let path = directory.join(name);
        let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?
            .with_restore_store(store.to_path_buf())
            .with_restore_timing(timing)
            .with_network_check(move || network.load(Ordering::Acquire));
        if restore {
            server.restore_saved_sessions();
            server.persist_restore_state(true);
        }
        let stop = Arc::new(AtomicBool::new(false));
        let forget_allowed = Arc::new(AtomicBool::new(true));
        let (stopping, forgetting) = (Arc::clone(&stop), Arc::clone(&forget_allowed));
        let worker = thread::spawn(move || {
            while !stopping.load(Ordering::Acquire) {
                server.step_with_control(100, [None, None])?;
                server.persist_restore_state(forgetting.load(Ordering::Acquire));
            }
            Ok(())
        });
        Ok(Self {
            path,
            stop,
            forget_allowed,
            worker: Some(worker),
        })
    }

    fn connect(&self) -> io::Result<UnixStream> {
        let client = UnixStream::connect(&self.path)?;
        client.set_read_timeout(Some(Duration::from_secs(10)))?;
        Ok(client)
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

fn fast_timing() -> RestoreTiming {
    RestoreTiming {
        quiet: Duration::from_millis(100),
        shell_deadline: Duration::from_secs(1),
        early_failure_window: Duration::from_millis(800),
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

fn launch(owner: &Owner, directory: &Path) -> io::Result<UnixStream> {
    let mut socket = owner.connect()?;
    let mut payload = [SESSION, CLIENT].concat();
    payload.extend(
        format!(
            r#"{{"shell":"/bin/sh","arguments":["-i"],"cwd":"{}","environment":{{"MYTERM_TEST":"kept","MYTERM_STARTUP_TOKEN":"00000000-0000-0000-0000-000000000000"}}}}"#,
            directory.display()
        )
        .as_bytes(),
    );
    send(&mut socket, LAUNCH, &payload)?;
    assert_eq!(receive(&mut socket)?.0, READY);
    Ok(socket)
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

fn wait_for(description: &str, condition: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !condition() {
        assert!(Instant::now() < deadline, "Timed out waiting for {description}");
        thread::sleep(Duration::from_millis(20));
    }
}

fn stored(store: &Path) -> String {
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
    assert_eq!(receive(&mut terminal)?.0, READY);
    let output = read_until(&mut terminal, "resumed-42-agent-folder")?;
    assert!(!output.contains("No live terminal session"));

    // Reattaching must find the same shell, not run the command again.
    drop(terminal);
    let mut terminal = attach(&owner)?;
    assert_eq!(receive(&mut terminal)?.0, READY);
    send(&mut terminal, 3, b"echo reattached-marker\n")?;
    let later = read_until(&mut terminal, "reattached-marker\r\n")?;
    assert_eq!(later.matches("resumed-42").count(), 0, "{later}");
    Ok(())
}

#[test]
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
fn sessions_dying_during_shutdown_are_kept_for_the_next_start() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let mut terminal = launch(&owner, &directory.0)?;
    wait_for("the session to be saved", || {
        stored(&store).contains(&"47".repeat(16))
    });
    owner.forget_allowed.store(false, Ordering::Release);
    send(&mut terminal, STOP, &[])?;
    assert_eq!(receive_end(&mut terminal)?, b"Terminal session stopped");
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
    let store = directory.0.join("restore.json");
    {
        let owner = Owner::start(&directory.0, "first", &store, false)?;
        let _terminal = launch(&owner, work)?;
        let settings = format!(r#"{{"command":"{command}"}}"#);
        assert_eq!(set_restore(&owner, &settings)?, b"Terminal restore saved");
        wait_for("the command to reach disk", || {
            stored(&store).contains("command")
        });
    }
    let owner = Owner::start_with(&directory.0, "second", &store, true, fast_timing(), network)?;
    let mut terminal = attach(&owner)?;
    assert_eq!(receive(&mut terminal)?.0, READY);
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

#[test]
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
fn a_command_that_always_fails_stops_after_three_retries_and_says_so() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (_owner, mut terminal) =
        restart_with_command(&directory, &work, "echo x >> runs; false", online())?;
    read_until(
        &mut terminal,
        "\r\nMyTerm: the agent could not be resumed automatically. The shell is ready.",
    )?;
    assert_eq!(runs(&work, "runs"), 4, "one attempt and three retries");
    thread::sleep(Duration::from_secs(1));
    assert_eq!(runs(&work, "runs"), 4, "it must not loop");
    send(&mut terminal, 3, b"echo prompt-works\n")?;
    read_until(&mut terminal, "prompt-works\r\n")?;
    Ok(())
}

#[test]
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
fn a_command_that_ran_past_the_window_is_not_retried() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let (_owner, _terminal) = restart_with_command(
        &directory,
        &work,
        "echo x >> runs; sleep 1.2; false",
        online(),
    )?;
    wait_for("the command", || runs(&work, "runs") == 1);
    thread::sleep(Duration::from_secs(2));
    assert_eq!(runs(&work, "runs"), 1, "the person may have left it on purpose");
    Ok(())
}

#[test]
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
    // Real line breaks, so the typed command's echo cannot satisfy this.
    read_until(
        &mut terminal,
        "\r\nMyTerm: waiting for the network. The agent will resume when it is back.",
    )?;
    assert_eq!(runs(&work, "runs"), 0);
    send(&mut terminal, 3, b"pwd\n")?;
    read_until(&mut terminal, "work")?;

    network.store(true, Ordering::Release);
    wait_for("the held command", || runs(&work, "runs") == 1);
    thread::sleep(Duration::from_millis(800));
    assert_eq!(runs(&work, "runs"), 1);
    Ok(())
}

#[test]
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
fn a_requested_run_goes_through_the_same_rules_and_happens_once() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let work = work_directory(&directory)?;
    let store = directory.0.join("restore.json");
    let owner = Owner::start(&directory.0, "first", &store, false)?;
    let _terminal = launch(&owner, &work)?;
    let settings = r#"{"command":"echo x >> runs","run":true}"#;
    assert_eq!(set_restore(&owner, settings)?, b"Terminal restore saved");
    wait_for("the command", || runs(&work, "runs") == 1);
    assert_eq!(set_restore(&owner, settings)?, b"Terminal restore saved");
    thread::sleep(Duration::from_secs(1));
    assert_eq!(runs(&work, "runs"), 1);
    Ok(())
}

#[test]
fn the_system_reachability_check_answers_without_failing() {
    // The answer depends on the machine running the test, so only the call is checked.
    println!("network available: {}", crate::restore::network_available());
}
