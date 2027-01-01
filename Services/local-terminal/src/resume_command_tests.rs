//! Agents that nobody but the server looks after: no app is attached, and nothing sends the
//! command that brings them back.

use super::handover_tests::{eventually, spawn_owner, Beside};
use super::mover_tests::{runs, wait_for_move, watched, Client as Moving};
use super::*;
use crate::restore_tests::{fast_timing, stored, wait_for, Owner};
use std::path::Path;

pub(super) const SESSION: [u8; 16] = [75; 16];
// Who `Client::attach` comes back as.
const CLIENT: [u8; 16] = [94; 16];

pub(super) const ONE: &str = "0a1b2c3d-0000-4000-8000-000000000001";
const OTHER: &str = "0a1b2c3d-0000-4000-8000-000000000002";

/// Runs the hook that the server gave its shell, as Claude Code does. It answers each line, and
/// works on `long` until the file `gate` is there.
const FIXTURE_AGENT: &str = r#"#!/bin/sh
here=$(cd "$(dirname "$0")/.." && pwd)
id=
for word in "$@"; do case "$word" in 0a1b2c3d-*) id=$word;; esac; done
hook() {
  printf '{"session_id":"%s","cwd":"%s","hook_event_name":"%s"}' "$id" "$PWD" "$2" |
    /bin/sh "$MYTERM_RESOURCE_DIR/myterm-agent-hook" claude "$1"
}
above=$$
parents=
while [ "${above:-0}" -gt 1 ]; do above=$(($(ps -o ppid= -p "$above"))); parents="$parents $above"; done
echo "$parents" >> "$here/../started-by"
echo "$id $$ $*" >> "$here/../runs"
hook ready SessionStart
echo "agent is here"
while read -r line; do
  hook working UserPromptSubmit
  if [ "$line" = long ]; then while [ ! -e "$here/../gate" ]; do sleep 0.05; done; fi
  if [ "$line" = other ]; then id=0a1b2c3d-0000-4000-8000-000000000002; hook ready SessionStart; fi
  if [ "$line" = show ]; then cat "$here/../fake"; fi
  echo "answered $line"
  hook finished Stop
  [ "$line" != leave ] || exit 0
done
"#;

/// The account's home, where `claude` is the stand-in.
pub(super) fn home(root: &Path) -> io::Result<PathBuf> {
    use std::os::unix::fs::PermissionsExt;
    let home = root.join("home");
    fs::create_dir_all(home.join("bin"))?;
    fs::write(home.join("bin/claude"), FIXTURE_AGENT)?;
    fs::set_permissions(home.join("bin/claude"), fs::Permissions::from_mode(0o700))?;
    fs::write(home.join(".zshrc"), "export PATH=\"$HOME/bin:$PATH\"\n")?;
    Ok(home)
}

/// What a phone asks for: no start-up files, and no command to come back to.
pub(super) fn launch(stream: &mut UnixStream, home: &Path) -> io::Result<()> {
    let settings = serde_json::json!({
        "shell": "/bin/zsh", "arguments": ["-i"], "cwd": home, "columns": 80, "rows": 24,
        "cellWidth": 9, "cellHeight": 16, "scrollback": 1000,
        "environment": {"HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"},
    });
    let mut payload = [SESSION, CLIENT].concat();
    payload.extend(serde_json::to_vec(&settings)?);
    send(stream, 11, &payload)?;
    // A client that has gone before the server looks at it is turned away.
    let (kind, reply) = receive(stream)?;
    assert_eq!(kind, 0x81, "{}", String::from_utf8_lossy(&reply));
    Ok(())
}

fn owner(directory: &TestDirectory, name: &str, restore: bool) -> io::Result<Owner> {
    let path = directory.0.join(name);
    let account = Shell::for_test_account("/bin/zsh".into(), directory.0.join("home"));
    let server = Server::bind(&path, |_| Ok(()), account)?
        .with_restore_store(directory.0.join("restore.json"))
        .with_run_directory(directory.0.join(format!("run-{name}")))
        .with_restore_timing(fast_timing());
    Owner::run(path, server, restore)
}

fn saved_command(directory: &TestDirectory) -> Option<String> {
    let saved: serde_json::Value =
        serde_json::from_str(&stored(&directory.0.join("restore.json"))).ok()?;
    Some(saved["sessions"][0]["command"].as_str()?.to_owned())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_a_phone_started_is_resumed_after_the_server_restarts() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let home = home(&directory.0)?;
    {
        let owner = owner(&directory, "first", false)?;
        launch(&mut owner.connect()?, &home)?;
        let mut pane = Moving::attach(&owner.path, SESSION)?;
        at_prompt(&mut pane)?;
        pane.enter(format!("claude {ONE}\r").as_bytes())?;
        pane.until("agent is here")?;
        let expected = format!("claude --resume '{ONE}'");
        wait_for("the command to be saved", || saved_command(&directory).as_ref() == Some(&expected));
    }
    let owner = owner(&directory, "second", true)?;
    let mut pane = Moving::attach(&owner.path, SESSION)?;
    pane.until("agent is here")?;
    pane.enter(b"again\r")?;
    pane.until("answered again")?;
    let started: Vec<String> =
        runs(&directory.0.join("x"))?.into_iter().map(|(_, _, how)| how).collect();
    assert_eq!(started, [ONE.to_owned(), format!("--resume {ONE}")]);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_a_phone_started_moves_by_itself_after_a_turn() -> io::Result<()> {
    let mut beside = Beside::telling_lines()?;
    let root = beside.path.parent().ok_or(io::ErrorKind::NotFound)?.to_owned();
    launch(&mut owner_connected_client_at(&beside.path)?, &home(&root)?)?;
    let mut pane = Moving::attach(&beside.path, SESSION)?;
    at_prompt(&mut pane)?;
    pane.enter(format!("claude {ONE}\r").as_bytes())?;
    pane.until("agent is here")?;
    let first = pane.shell;
    beside.update()?;
    watched(&beside, SESSION)?;
    let mut pane = Moving::attach(&beside.path, SESSION)?;
    pane.enter(b"hello\r")?;
    pane.until("answered hello")?;
    wait_for_move(&beside, SESSION, first)?;
    let mut pane = Moving::attach(&beside.path, SESSION)?;
    pane.until("agent is here")?;
    pane.enter(b"again\r")?;
    pane.until("answered again")?;
    let started: Vec<String> = runs(&beside.path)?.into_iter().map(|(_, _, how)| how).collect();
    assert_eq!(started, [ONE.to_owned(), format!("--resume {ONE}")]);
    Ok(())
}

/// Long enough for everything that is going to change the command to have done so.
const SETTLED: Duration = Duration::from_millis(4500);

fn resumes(session: &str) -> Option<String> {
    Some(format!("claude --resume '{session}'"))
}

/// The first prompt may have been printed before the pane was attached to, and its mark is not in
/// what a screen is made up of. The one after a command is always seen.
fn at_prompt(pane: &mut Moving) -> io::Result<()> {
    pane.enter(b"echo at-'prompt'\r")?;
    pane.until("at-prompt")?;
    pane.until("\x1b]7339;prompt\x07")
}

/// A pane as a phone starts it, at its first prompt.
fn pane(owner: &Owner, directory: &TestDirectory) -> io::Result<Moving> {
    launch(&mut owner.connect()?, &home(&directory.0)?)?;
    let mut pane = Moving::attach(&owner.path, SESSION)?;
    at_prompt(&mut pane)?;
    Ok(pane)
}

fn start(pane: &mut Moving, command: &str) -> io::Result<()> {
    pane.enter(format!("{command}\r").as_bytes())?;
    pane.until("agent is here")
}

fn turn(pane: &mut Moving, text: &str) -> io::Result<()> {
    pane.enter(format!("{text}\r").as_bytes())?;
    pane.until(&format!("answered {text}"))
}

/// What the Mac app sends about the pane, as its `revision`th request.
fn app_says(owner: &Owner, revision: u64, command: Option<&str>) -> io::Result<()> {
    let settings = match command {
        Some(command) => serde_json::json!({"revision": revision, "command": command, "rearm": "run-1"}),
        None => serde_json::json!({"revision": revision}),
    };
    let mut client = owner.connect()?;
    send(&mut client, 21, &[&SESSION[..], &CLIENT, &serde_json::to_vec(&settings)?].concat())?;
    let (_, reply) = receive(&mut client)?;
    assert_eq!(String::from_utf8_lossy(&reply), "Terminal restore saved");
    Ok(())
}

fn details(path: &Path) -> io::Result<serde_json::Value> {
    let (_, details) = ask(path, 50, &[])?;
    let details: serde_json::Value = serde_json::from_slice(&details)?;
    Ok(details["sessions"][0].clone())
}

fn resume_state(owner: &Owner) -> io::Result<serde_json::Value> {
    Ok(details(&owner.path)?["agentResume"].clone())
}

/// What the restart status says of the one pane that was brought back.
fn resume_entry(owner: &Owner) -> io::Result<serde_json::Value> {
    let request = [&[0; 16][..], br#"{"action":"status"}"#].concat();
    let (_, status) = ask(&owner.path, 23, &request)?;
    let status: serde_json::Value = serde_json::from_slice(&status)?;
    Ok(status["resumes"][0].clone())
}

fn ask(path: &Path, kind: u8, payload: &[u8]) -> io::Result<(u8, Vec<u8>)> {
    let mut client = owner_connected_client_at(path)?;
    send(&mut client, kind, payload)?;
    receive(&mut client)
}

/// How each agent was started, oldest first.
fn starts(path: &Path) -> io::Result<Vec<String>> {
    Ok(runs(path)?.into_iter().map(|(_, _, how)| how).collect())
}

/// How many agents this server started. One that a killed server had begun can still turn up
/// after the next server is there, and then has no server above it.
fn started_by(path: &Path, server: u32) -> io::Result<usize> {
    let root = path.parent().ok_or(io::ErrorKind::NotFound)?;
    let parents = fs::read_to_string(root.join("started-by"))?;
    let server = server.to_string();
    Ok(parents.lines().filter(|line| line.split(' ').any(|parent| parent == server)).count())
}

/// An agent that a phone started, with an owner that an update is about to leave behind.
fn beside_an_agent(options: &str) -> io::Result<(Beside, Moving)> {
    let beside = Beside::telling_lines()?;
    let root = beside.path.parent().ok_or(io::ErrorKind::NotFound)?.to_owned();
    launch(&mut owner_connected_client_at(&beside.path)?, &home(&root)?)?;
    let mut pane = Moving::attach(&beside.path, SESSION)?;
    at_prompt(&mut pane)?;
    start(&mut pane, &format!("claude {options} {ONE}"))?;
    Ok((beside, pane))
}

/// Options as agents are really started with them, and how they are said again.
fn usual_options(root: &Path) -> io::Result<(String, String)> {
    let plugin = root.join("my plugin");
    fs::create_dir_all(&plugin)?;
    let plugin = plugin.canonicalize()?;
    let plugin = plugin.display();
    Ok((
        format!("--setting-sources=user,local --plugin-dir '{plugin}' --add-dir /tmp --model opus"),
        format!("--setting-sources=user,local --plugin-dir={plugin} --add-dir=/tmp --model=opus"),
    ))
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_printed_report_neither_makes_a_command_nor_changes_one() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let owner = owner(&directory, "first", false)?;
    let mut pane = pane(&owner, &directory)?;
    let fake = directory.0.join("fake");

    // The agent's own words, kept from the terminal, for when it has left.
    start(&mut pane, &format!("claude {OTHER}"))?;
    wait_for("the first command", || saved_command(&directory) == resumes(OTHER));
    pane.enter(b"hello\r")?;
    pane.until("\x1b]7337;")?;
    pane.until("\x1b\\")?;
    pane.until("\x1b]7337;")?;
    while !pane.seen.windows(2).any(|window| window == b"\x1b\\") {
        let (_, bytes) = receive(&mut pane.stream)?;
        pane.seen.extend(bytes);
    }
    let length = pane.seen.windows(2).position(|window| window == b"\x1b\\").ok_or(io::ErrorKind::NotFound)?;
    let genuine = [b"\x1b]7337;", &pane.seen[..length + 2]].concat();
    assert!(String::from_utf8_lossy(&genuine).contains(";proof="), "{}", String::from_utf8_lossy(&genuine));
    turn(&mut pane, "leave")?;
    wait_for("the command to go", || saved_command(&directory).is_none());

    let made_up = String::from_utf8_lossy(&genuine).replace(OTHER, "made-up");
    let unproven = made_up.split(";proof=").next().unwrap_or_default().to_owned() + "\x1b\\";
    fs::write(&fake, [&genuine[..], made_up.as_bytes(), unproven.as_bytes()].concat())?;
    pane.enter(format!("cat {}; echo sh''own\r", fake.display()).as_bytes())?;
    pane.until("shown")?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory), None);

    // With a real agent in front, whose command it would replace.
    start(&mut pane, &format!("claude {ONE}"))?;
    wait_for("the second command", || saved_command(&directory) == resumes(ONE));
    pane.enter(b"show\r")?;
    pane.until("answered show")?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory), resumes(ONE));
    Ok(())
}

/// A phone tells a turn that just ended from an agent that was never asked anything, and keeps what
/// was read as read by this moment, so it has to be the same every time.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_finished_turn_says_when_it_ended_whatever_is_printed_later() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let owner = owner(&directory, "first", false)?;
    let mut pane = pane(&owner, &directory)?;
    for (event, state) in [("ready", "idle"), ("working", "working"), ("finished", "finished")] {
        pane.enter(format!("printf '\\033]7337;agent=claude;event={event}\\007'\r").as_bytes())?;
        wait_for(state, || details(&owner.path).is_ok_and(|now| now["agentState"] == state));
    }
    let ended = details(&owner.path)?;
    assert!(ended["agentSince"].is_u64(), "{ended}");
    for _ in 0..20 {
        thread::sleep(Duration::from_millis(20));
        at_prompt(&mut pane)?;
        assert_eq!(details(&owner.path)?["agentSince"], ended["agentSince"]);
    }
    assert!(details(&owner.path)?["changedAt"].as_u64() > ended["changedAt"].as_u64());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_command_follows_the_agent_to_another_conversation_and_goes_with_it() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let owner = owner(&directory, "first", false)?;
    let mut pane = pane(&owner, &directory)?;
    start(&mut pane, &format!("claude {ONE}"))?;
    wait_for("the command", || saved_command(&directory) == resumes(ONE));
    assert_eq!(resume_state(&owner)?, "ready");
    turn(&mut pane, "other")?;
    wait_for("the other conversation", || saved_command(&directory) == resumes(OTHER));
    turn(&mut pane, "leave")?;
    wait_for("the command to go", || saved_command(&directory).is_none());
    assert_eq!(resume_state(&owner)?, serde_json::Value::Null);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_apps_command_wins_whichever_comes_first() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let owner = owner(&directory, "first", false)?;
    let mut pane = pane(&owner, &directory)?;
    start(&mut pane, &format!("claude {ONE}"))?;
    wait_for("the server's command", || saved_command(&directory) == resumes(ONE));
    // An app that attaches later knows of no agent at first, and says so.
    app_says(&owner, 1, None)?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory), resumes(ONE));
    let apps = format!("myterm-claude --resume '{ONE}'");
    app_says(&owner, 2, Some(&apps))?;
    turn(&mut pane, "hello")?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory).as_ref(), Some(&apps));
    // The agent ends, the app says so, and nothing puts either command back.
    turn(&mut pane, "leave")?;
    app_says(&owner, 3, None)?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory), None);

    // The app is first this time.
    app_says(&owner, 4, Some(&apps))?;
    start(&mut pane, &format!("claude {ONE}"))?;
    turn(&mut pane, "hello")?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory).as_ref(), Some(&apps));
    // Taking it back while the agent goes on means that it is not to come back.
    app_says(&owner, 5, None)?;
    turn(&mut pane, "hello")?;
    thread::sleep(SETTLED);
    turn(&mut pane, "hello")?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory), None);
    assert_eq!(resume_state(&owner)?, "turnedOff");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_app_that_attaches_after_a_restart_leaves_the_agent_as_it_is() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    {
        let owner = owner(&directory, "first", false)?;
        start(&mut pane(&owner, &directory)?, &format!("claude {ONE}"))?;
        wait_for("the command", || saved_command(&directory) == resumes(ONE));
    }
    let owner = owner(&directory, "second", true)?;
    app_says(&owner, 1, None)?;
    let mut pane = Moving::attach(&owner.path, SESSION)?;
    pane.until("agent is here")?;
    app_says(&owner, 2, None)?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory), resumes(ONE));
    let apps = format!("myterm-claude --resume '{ONE}'");
    app_says(&owner, 3, Some(&apps))?;
    turn(&mut pane, "hello")?;
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory).as_ref(), Some(&apps));
    assert_eq!(runs(&owner.path)?.len(), 2, "it was started again");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_that_cannot_come_back_as_it_was_says_why() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let owner = owner(&directory, "first", false)?;
    let mut pane = pane(&owner, &directory)?;
    start(&mut pane, &format!("claude --something-new {ONE}"))?;
    wait_for("the reason", || resume_state(&owner).is_ok_and(|state| state == "launchOptions"));
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory), None);
    turn(&mut pane, "leave")?;
    pane.until("\x1b]7339;prompt\x07")?;

    // One without hooks.
    fs::write(directory.0.join("home/bin/claude"), "#!/bin/sh\nwhile read -r line; do :; done\n")?;
    pane.enter(b"claude\r")?;
    wait_for("the lack of reports", || resume_state(&owner).is_ok_and(|state| state == "noReport"));
    thread::sleep(SETTLED);
    assert_eq!(saved_command(&directory), None);
    Ok(())
}

/// The frontend dies at each step of the move, and the next one finishes it.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_move_that_is_cut_off_starts_the_agent_once() -> io::Result<()> {
    for step in ["screened", "begun", "sent", "stopped", "adopted"] {
        let mut beside = Beside::telling_lines()?;
        let root = beside.path.parent().ok_or(io::ErrorKind::NotFound)?.to_owned();
        launch(&mut owner_connected_client_at(&beside.path)?, &home(&root)?)?;
        let mut pane = Moving::attach(&beside.path, SESSION)?;
        at_prompt(&mut pane)?;
        start(&mut pane, &format!("claude {ONE}"))?;
        beside.update_with("side-by-side-frontend", step)?;
        watched(&beside, SESSION)?;
        let mut pane = Moving::attach(&beside.path, SESSION)?;
        turn(&mut pane, "hello")?;
        drop(pane);
        eventually(&format!("the frontend is gone at {step}"), || {
            beside.frontend.as_mut().is_some_and(|child| child.child.try_wait().is_ok_and(|left| left.is_some()))
        });
        beside.update()?;
        wait_for(&format!("the agent after {step}"), || runs(&beside.path).is_ok_and(|runs| runs.len() == 2));
        thread::sleep(SETTLED);
        let started = runs(&beside.path)?;
        let alive = started.iter().filter(|run| process_is_running(run.1)).count();
        assert_eq!((started.len(), alive), (2, 1), "{step}: {started:?}");
        assert_eq!(started[1].2, format!("--resume {ONE}"), "{step}");
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_options_it_was_started_with_are_there_after_a_restart() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let (typed, again) = usual_options(&directory.0)?;
    {
        let owner = owner(&directory, "first", false)?;
        start(&mut pane(&owner, &directory)?, &format!("claude {typed} {ONE}"))?;
        wait_for("the command", || saved_command(&directory).is_some());
        assert_eq!(resume_state(&owner)?, "ready");
        // The app knows nothing of them.
        let apps = format!("claude --resume '{ONE}' --name 'mine'");
        app_says(&owner, 1, Some(&apps))?;
        let saved = saved_command(&directory).unwrap_or_default();
        assert!(saved.starts_with(&apps) && saved.contains("--model='opus'"), "{saved}");
    }
    let owner = owner(&directory, "second", true)?;
    let mut pane = Moving::attach(&owner.path, SESSION)?;
    pane.until("agent is here")?;
    assert_eq!(starts(&owner.path)?[1], format!("--resume {ONE} --name mine {again}"));
    // The app says it once more, and is not taken for one that asks for less.
    app_says(&owner, 1, Some(&format!("claude --resume '{ONE}' --name 'mine'")))?;
    turn(&mut pane, "hello")?;
    thread::sleep(SETTLED);
    let saved = saved_command(&directory).unwrap_or_default();
    assert_eq!(saved.matches("--model").count(), 1, "{saved}");
    assert!(details(&owner.path)?["agentNotKept"].is_null());
    // It ends, and the app gives the command it still remembers.
    turn(&mut pane, "leave")?;
    wait_for("the command to go", || saved_command(&directory).is_none());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_permission_mode_is_not_kept_over_a_restart_and_that_is_said() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    {
        let owner = owner(&directory, "first", false)?;
        let mut pane = pane(&owner, &directory)?;
        start(&mut pane, &format!("claude --dangerously-skip-permissions --model opus {ONE}"))?;
        wait_for("the reason", || resume_state(&owner).is_ok_and(|state| state == "permissionMode"));
        assert!(details(&owner.path)?["agentNotKept"].is_null());
    }
    for name in ["second", "third"] {
        let owner = owner(&directory, name, true)?;
        let mut pane = Moving::attach(&owner.path, SESSION)?;
        pane.until("agent is here")?;
        let started = starts(&owner.path)?;
        assert_eq!(started.last(), Some(&format!("--resume {ONE} --model=opus --permission-mode=default")), "{name}");
        wait_for("the command to be good again", || resume_state(&owner).is_ok_and(|state| state == "ready"));
        thread::sleep(SETTLED);
        assert_eq!(details(&owner.path)?["agentNotKept"], serde_json::json!(["permissionMode"]), "{name}");
        let entry = || resume_entry(&owner);
        wait_for("the restart's own list", || entry().is_ok_and(|entry| entry["state"] == "back"));
        assert_eq!(entry()?["notKept"], serde_json::json!(["permissionMode"]), "{name}");
        if name == "third" {
            turn(&mut pane, "leave")?;
            wait_for("nothing to say", || details(&owner.path).is_ok_and(|now| now["agentNotKept"].is_null()));
        }
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_plugin_that_has_gone_is_left_out_after_a_restart_and_that_is_said() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let (typed, _) = usual_options(&directory.0)?;
    {
        let owner = owner(&directory, "first", false)?;
        start(&mut pane(&owner, &directory)?, &format!("claude {typed} {ONE}"))?;
        wait_for("the command", || saved_command(&directory).is_some_and(|command| command.contains("plugin-dir")));
    }
    fs::remove_dir(directory.0.join("my plugin"))?;
    let owner = owner(&directory, "second", true)?;
    Moving::attach(&owner.path, SESSION)?.until("agent is here")?;
    assert_eq!(
        starts(&owner.path)?[1],
        format!("--resume {ONE} --setting-sources=user,local --add-dir=/tmp --model=opus")
    );
    assert_eq!(details(&owner.path)?["agentNotKept"], serde_json::json!(["pluginMissing"]));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_that_would_come_back_different_is_not_moved_even_when_asked() -> io::Result<()> {
    for (options, reason) in [
        ("--dangerously-skip-permissions --model opus", "permissionMode"),
        ("--permission-mode=acceptEdits", "permissionMode"),
        ("--something-new", "launchOptions"),
        ("--plugin-dir \"$HOME/../gone\"", "pluginMissing"),
    ] {
        let (mut beside, pane) = beside_an_agent(options)?;
        let first = pane.shell;
        beside.update()?;
        watched(&beside, SESSION)?;
        let mut pane = Moving::attach(&beside.path, SESSION)?;
        turn(&mut pane, "hello")?;
        drop(pane);
        let mut told = serde_json::Value::Null;
        eventually(&format!("the reason is {reason}"), || {
            thread::sleep(Duration::from_millis(300));
            let answer = ask(&beside.path, 60, br#"{"all":true}"#);
            told = answer.ok().and_then(|(_, answer)| serde_json::from_slice(&answer).ok()).unwrap_or_default();
            told["sessions"][0]["staying"] == reason
        });
        // Longer than an idle agent waits for its move.
        thread::sleep(Duration::from_secs(8));
        let mut pane = Moving::attach(&beside.path, SESSION)?;
        assert_eq!(pane.shell, first, "{reason}: {told}");
        turn(&mut pane, "again")?;
        assert_eq!(starts(&beside.path)?.len(), 1, "{reason}");
    }
    Ok(())
}

/// The record in the ledger is all that the next frontend has to go by.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_move_keeps_the_options_also_when_it_is_cut_off() -> io::Result<()> {
    for step in ["", "sent", "stopped", "adopted"] {
        let plugins = TestDirectory::new()?;
        let (typed, again) = usual_options(&plugins.0)?;
        let (mut beside, mut pane) = beside_an_agent(&typed)?;
        let first = pane.shell;
        turn(&mut pane, "hello")?;
        // What an app or an earlier release saved has none of them.
        let settings = serde_json::json!({"revision": 1, "command": format!("claude --resume '{ONE}'"), "rearm": "run-1"});
        let request = [&SESSION[..], &CLIENT, &serde_json::to_vec(&settings)?].concat();
        assert_eq!(ask(&beside.path, 21, &request)?.1, b"Terminal restore saved");
        drop(pane);
        beside.update_with("side-by-side-frontend", step)?;
        if step.is_empty() {
            wait_for_move(&beside, SESSION, first)?;
        } else {
            eventually(&format!("the frontend is gone at {step}"), || {
                beside.frontend.as_mut().is_some_and(|child| child.child.try_wait().is_ok_and(|left| left.is_some()))
            });
            beside.update()?;
        }
        wait_for(&format!("the agent after {step:?}"), || starts(&beside.path).is_ok_and(|runs| runs.len() == 2));
        thread::sleep(SETTLED);
        let started = runs(&beside.path)?;
        assert_eq!(started.iter().filter(|run| process_is_running(run.1)).count(), 1, "{step}: {started:?}");
        assert_eq!(starts(&beside.path)?[1..], [format!("--resume {ONE} {again}")], "{step}");
    }
    Ok(())
}

/// The whole server dies at different moments of bringing the agent back.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_server_that_is_killed_while_it_restarts_leaves_one_agent() -> io::Result<()> {
    let (mut beside, pane) = beside_an_agent("--model opus")?;
    drop(pane);
    wait_for("the command to be saved", || {
        details(&beside.path).is_ok_and(|now| now["agentResume"] == "ready")
    });
    thread::sleep(Duration::from_secs(1));
    let mut servers = 1;
    for moment in [Some(0), Some(150), Some(400), Some(800), Some(1500), None, None] {
        beside.frontend = None;
        beside.old.child.kill()?;
        beside.old.child.wait()?;
        beside.old = spawn_owner(&beside.path, &beside.restore, true)?;
        let server = beside.old.id();
        servers += 1;
        match moment {
            Some(wait) => thread::sleep(Duration::from_millis(wait)),
            // Right after the agent was started.
            None => eventually("the agent is started", || started_by(&beside.path, server).is_ok_and(|count| count > 0)),
        }
        let started = started_by(&beside.path, server)?;
        assert!(started <= 1, "one server started it {started} times");
    }
    beside.frontend = Some(HandoffProcess::start("frontend", &beside.path, beside.old.id())?);
    let before = starts(&beside.path)?.len();
    let mut pane = Moving::attach(&beside.path, SESSION)?;
    turn(&mut pane, "again")?;
    thread::sleep(SETTLED);
    let started = runs(&beside.path)?;
    assert!(started.len() <= servers && started.len() <= before + 1, "{started:?}");
    let alive: Vec<_> = started.iter().filter(|run| process_is_running(run.1)).collect();
    assert_eq!(alive.len(), 1, "{started:?}");
    assert!(started[1..].iter().all(|run| run.2 == format!("--resume {ONE} --model=opus")), "{started:?}");
    Ok(())
}
