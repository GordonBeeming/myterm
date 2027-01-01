//! Once the first owner has left, another has its place. Releases that know of one owner look
//! nowhere else, and would start a second one beside ours.

use super::handover_tests::{ask, eventually, lease_of, parent, spawn_owner, Beside};
use super::mover_tests::{runs, shell_now, wait_for_move, watched, Client, AGENT, PROMPT};
use super::resume_command_tests::{home, launch, ONE, SESSION};
use super::{owner_connected_client_at, process_is_running, HandoffProcess};
use crate::handoff;
use crate::restore::RestoreStore;
use crate::socket::{lock_is_held, Socket};
use std::fs;
use std::io;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::thread;
use std::time::Duration;

fn first_of(beside: &Beside) -> io::Result<PathBuf> {
    handoff::owner_endpoint(&beside.path)
}

/// What the owner in a place has saved.
fn saved(beside: &Beside, place: &str) -> io::Result<RestoreStore> {
    let first = first_of(beside)?;
    let name = first.file_name().unwrap_or_default().to_string_lossy().replace(".o.", ".r.");
    Ok(RestoreStore::new(beside.restore.join(format!("{name}{place}.json"))))
}

fn status(beside: &Beside) -> io::Result<serde_json::Value> {
    let request = [&[9; 16][..], br#"{"action":"status"}"#].concat();
    Ok(serde_json::from_slice(&ask(&beside.path, 23, &request)?.1)?)
}

/// An agent and a shell with the new owner, and the first one gone. With a `crash_at` the new owner
/// may be gone too by the time this returns, so nothing more is asked of it.
fn all_moved(crash_at: &str) -> io::Result<(Beside, u32)> {
    let mut beside = Beside::earlier()?;
    let mut agent = Client::launch(&beside.path, AGENT)?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    beside.update_with("supervised-frontend", crash_at)?;
    Client::attach(&beside.path, PROMPT)?.run("true")?;
    watched(&beside, AGENT)?;
    let mut client = Client::attach(&beside.path, AGENT)?;
    client.enter(b"hello\r")?;
    client.until("answered hello")?;
    drop(client);
    let new = beside.started.pid(1)?;
    if crash_at.is_empty() {
        wait_for_move(&beside, PROMPT, prompt.shell)?;
        wait_for_move(&beside, AGENT, agent.shell)?;
        eventually("the agent is back", || runs(&beside.path).is_ok_and(|runs| runs.len() == 2));
    }
    eventually("the first owner has left", || {
        beside.old.child.try_wait().is_ok_and(|left| left.is_some())
    });
    Ok((beside, new))
}

fn agents_alive(beside: &Beside) -> io::Result<(usize, usize)> {
    let runs = runs(&beside.path)?;
    Ok((runs.len(), runs.iter().filter(|run| process_is_running(run.1)).count()))
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn no_other_owner_can_start_once_the_first_has_left() -> io::Result<()> {
    let (mut beside, new) = all_moved("")?;
    let first = first_of(&beside)?;
    eventually("the place is taken", || lock_is_held(&first) && UnixStream::connect(&first).is_ok());
    // What a release that knows of one owner does before it brings anything back.
    let refused = Socket::bind(&first).map(|_| ()).map_err(|error| error.kind());
    assert_eq!(refused, Err(io::ErrorKind::WouldBlock));
    let shells = [PROMPT, AGENT].map(|session| shell_now(&beside.path, session));

    // Longer than a supervised owner is given to come back, and nothing was looked for again.
    thread::sleep(Duration::from_secs(3));
    assert!(status(&beside)?["trouble"].is_null());

    // Such a release finds every session by the names it knows.
    beside.frontend = None;
    let (_, lease, owner) = lease_of(&beside.path)?;
    assert_eq!(owner.pid, new);
    let mut listed = owner.sessions()?;
    listed.sort_unstable();
    let mut expected = vec![PROMPT, AGENT];
    expected.sort_unstable();
    assert_eq!(listed, expected);
    drop((lease, owner));

    // This one finds one owner, not the same one twice.
    for role in ["supervised-frontend", "side-by-side-frontend"] {
        beside.update_as(role)?;
        assert_eq!([PROMPT, AGENT].map(|session| shell_now(&beside.path, session)), shells);
        let status = status(&beside)?;
        assert!(status["trouble"].is_null() && status["heldTotal"] == 0, "{status}");
        assert!(beside.started.pid(0).is_err() && beside.started.pid(2).is_err());
    }
    assert_eq!(agents_alive(&beside)?, (2, 1));
    Ok(())
}

/// What is saved is where any release looks for it, so it comes back once whoever looks.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_owner_that_dies_in_the_first_place_leaves_its_sessions_there() -> io::Result<()> {
    let (mut beside, new) = all_moved("")?;
    let first = saved(&beside, "")?;
    eventually("the sessions are saved there", || {
        first.load().is_ok_and(|(_, records)| records.len() == 2)
    });
    assert!(!saved(&beside, "-1")?.exists());
    beside.frontend = None;
    let pid = libc::pid_t::try_from(new).map_err(io::Error::other)?;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGKILL) }, 0);
    eventually("it has gone", || !process_is_running(new));
    let before = runs(&beside.path)?.len();
    beside.update_as("supervised-frontend")?;
    come_back_once(&beside, new, before)
}

/// `before` is how often the agent had been started when its owner went.
fn come_back_once(beside: &Beside, gone: u32, before: usize) -> io::Result<()> {
    for session in [PROMPT, AGENT] {
        let mut shell = None;
        eventually("the session is back", || {
            thread::sleep(Duration::from_millis(200));
            shell = shell_now(&beside.path, session);
            shell.is_some()
        });
        let owner = parent(shell.ok_or(io::ErrorKind::NotFound)?)?;
        assert!(owner != gone && process_is_running(owner));
    }
    let once = (before + 1, 1);
    eventually("its agent is back", || agents_alive(beside).is_ok_and(|runs| runs == once));
    thread::sleep(Duration::from_secs(3));
    assert_eq!(agents_alive(beside)?, once);
    let written = fs::read_to_string(beside.restore.join("owners.json"))?;
    assert!(written.contains("\"moves\":[]"), "{written}");
    Ok(())
}

/// An earlier release whose own owner is started there reads what ours saved, with the command the
/// server found out for an agent that no app looked after.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_earlier_release_brings_back_what_this_one_saved() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let root = beside.path.parent().ok_or(io::ErrorKind::NotFound)?.to_owned();
    // It serves, so that it is there to be found.
    ask(&beside.path, 20, &[])?;
    beside.update_as("supervised-frontend")?;
    // Kept until the session is there: a client that has gone is not served.
    let mut phone = owner_connected_client_at(&beside.path)?;
    launch(&mut phone, &home(&root)?)?;
    let mut pane = Client::attach(&beside.path, SESSION)?;
    drop(phone);
    pane.until("\x1b]7339;prompt\x07")?;
    pane.enter(format!("claude {ONE}\r").as_bytes())?;
    pane.until("agent is here")?;
    drop(pane);
    eventually("the first owner has left", || {
        beside.old.child.try_wait().is_ok_and(|left| left.is_some())
    });
    let store = saved(&beside, "")?;
    eventually("the command is saved there", || {
        fs::read_to_string(store.path()).is_ok_and(|saved| saved.contains("\"command_rearm\":\"server-"))
    });
    beside.frontend = None;
    let ours = beside.started.pid(1)?;
    let pid = libc::pid_t::try_from(ours).map_err(io::Error::other)?;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGKILL) }, 0);
    eventually("it has gone", || !process_is_running(ours));

    beside.old = spawn_owner(&beside.path, &beside.restore, false)?;
    beside.frontend = Some(HandoffProcess::start("frontend", &beside.path, beside.old.id())?);
    let mut pane = Client::attach(&beside.path, SESSION)?;
    assert_eq!(parent(pane.shell)?, beside.old.id());
    if std::env::var_os("MYTERM_TEST_OLD_OWNER").is_some() {
        // 1.9.38 runs a saved command only in a shell that the app gave its own start-up files.
        pane.until(&format!("Run it when ready: claude --resume '{ONE}'"))?;
        assert_eq!(runs(&beside.path)?.len(), 1);
        return Ok(());
    }
    pane.until("agent is here")?;
    pane.enter(b"again\r")?;
    pane.until("answered again")?;
    let runs = runs(&beside.path)?;
    let how: Vec<&str> = runs.iter().map(|run| run.2.as_str()).collect();
    assert_eq!(how, [ONE.to_owned(), format!("--resume {ONE}")]);
    assert!(!process_is_running(runs[0].1));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_crash_while_the_place_is_taken_brings_every_session_back_once() -> io::Result<()> {
    for step in ["first-place-taken", "first-place-saved"] {
        let (mut beside, new) = all_moved(step)?;
        eventually(&format!("the owner died ({step})"), || !process_is_running(new));
        let before = runs(&beside.path)?.len();
        beside.update_as("supervised-frontend")?;
        come_back_once(&beside, new, before).map_err(|error| io::Error::other(format!("{step}: {error}")))?;
    }
    Ok(())
}

/// The owner that restarts for its own sessions finds its place free.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_place_is_left_to_sessions_that_are_still_to_come_back() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    // Typed and not sent, so it stays.
    prompt.enter(b"echo")?;
    beside.update_as("supervised-frontend")?;
    shell_now(&beside.path, PROMPT);
    let first = first_of(&beside)?;
    beside.old.child.kill()?;
    beside.old.child.wait()?;
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    while std::time::Instant::now() < deadline {
        assert!(!lock_is_held(&first));
        thread::sleep(Duration::from_millis(5));
    }
    assert!(saved(&beside, "")?.exists());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn nothing_moves_until_the_update_is_accepted() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    let folder = beside.restore.with_file_name("server-activation");
    fs::create_dir(&folder)?;
    let journal = folder.join("activation.json");
    fs::write(&journal, r#"{"schema":1,"phase":"switching"}"#)?;
    beside.update()?;
    Client::attach(&beside.path, PROMPT)?.run("true")?;
    for phase in ["switching", "repair", "something new"] {
        fs::write(&journal, format!(r#"{{"schema":1,"phase":"{phase}"}}"#))?;
        thread::sleep(Duration::from_secs(6));
        // Nor when it is asked for.
        let (_, answer) = ask(&beside.path, 60, br#"{"all":true}"#)?;
        let answer: serde_json::Value = serde_json::from_slice(&answer)?;
        assert_eq!(answer["sessions"][0]["staying"], "unknown", "{answer}");
        thread::sleep(Duration::from_secs(1));
        assert_eq!(shell_now(&beside.path, PROMPT), Some(prompt.shell), "{phase}");
        assert!(beside.old.child.try_wait()?.is_none());
        let status = status(&beside)?;
        assert_eq!((&status["trouble"], &status["heldTotal"]), (&"updateUnfinished".into(), &1.into()));
    }
    fs::write(&journal, r#"{"schema":1,"phase":"activated"}"#)?;
    wait_for_move(&beside, PROMPT, prompt.shell)?;
    assert!(status(&beside)?["trouble"].is_null());
    Ok(())
}

/// What the updater writes while it tries a release, and what it writes when it went back.
fn journal(beside: &Beside, phase: &str) -> io::Result<()> {
    let folder = beside.restore.with_file_name("server-activation");
    fs::create_dir_all(&folder)?;
    fs::write(folder.join("activation.json"), format!(r#"{{"schema":1,"phase":"{phase}"}}"#))
}

/// The updater tries the release, a terminal is opened, and it goes back.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_terminal_opened_before_the_update_is_accepted_is_there_after_going_back() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    journal(&beside, "switching")?;
    beside.update()?;
    let mut opened = Client::launch(&beside.path, AGENT)?;
    opened.run("true")?;
    assert_eq!(shell_now(&beside.path, AGENT), Some(opened.shell), "another client cannot find it");
    let listed = ask(&beside.path, 20, &[])?.1;
    assert!(listed.windows(16).any(|id| id == AGENT), "{listed:x?}");
    beside.frontend = None;
    journal(&beside, "restored")?;
    // The frontend of a release that knows of one owner.
    beside.frontend = Some(HandoffProcess::start("frontend", &beside.path, beside.old.id())?);
    let mut pane = Client::attach(&beside.path, AGENT)?;
    assert_eq!(pane.shell, opened.shell);
    pane.run("true")?;
    assert_eq!(shell_now(&beside.path, PROMPT), Some(prompt.shell));

    // It moves like any other once the next try is accepted.
    beside.frontend = None;
    journal(&beside, "activated")?;
    beside.update()?;
    Client::attach(&beside.path, AGENT)?.run("true")?;
    wait_for_move(&beside, AGENT, opened.shell)?;
    Ok(())
}

/// Both lists are there with one owner too: without them the app takes the server for an older one.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_server_with_one_owner_says_that_nothing_is_held() -> io::Result<()> {
    let (beside, _) = all_moved("")?;
    // Long enough for the frontend to have nothing more to look after.
    for _ in 0..15 {
        let status = status(&beside)?;
        assert!(status["held"].is_array() && status["heldTotal"].is_u64(), "{status}");
        thread::sleep(Duration::from_millis(200));
    }
    let status = status(&beside)?;
    assert_eq!((&status["held"], &status["heldTotal"]), (&serde_json::json!([]), &0.into()), "{status}");
    Ok(())
}
