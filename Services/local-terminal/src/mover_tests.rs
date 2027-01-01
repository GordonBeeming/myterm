//! Sessions that go from an earlier release's owner to the one of this release, with real shells
//! and real processes. With MYTERM_TEST_OLD_OWNER set the earlier owner is a real one too.

use super::handover_tests::{ask, eventually, parent, Beside};
use super::*;
use std::path::Path;

const CLIENT: [u8; 16] = [94; 16];
pub(super) const PROMPT: [u8; 16] = [71; 16];
pub(super) const AGENT: [u8; 16] = [72; 16];
const BUSY: [u8; 16] = [73; 16];
pub(super) const SERVER: [u8; 16] = [74; 16];

/// Stands in for an agent: it reports as the hooks do, says which run it is, and works for as
/// long as the file `gate` beside it is missing when it is told to.
const FIXTURE_AGENT: &str = r#"#!/bin/sh
here=$(dirname "$0")
id=$1
[ "$1" = --resume ] && id=$2
report() { printf '\033]7337;agent=claude;event=%s;session=%s;turn_start=%s\033\\' "$1" "$id" "$2"; }
echo "$id $$ $*" >> "$here/runs"
report ready
echo "agent $id is here"
while read -r line; do
  report working 1
  if [ "$line" = long ]; then while [ ! -e "$here/gate" ]; do sleep 0.05; done; fi
  echo "answered $line"
  report finished
done
"#;

/// A client of one session that stays attached.
pub(super) struct Client {
    pub(super) stream: UnixStream,
    session: [u8; 16],
    pub(super) shell: u32,
    pub(super) seen: Vec<u8>,
    /// What the session showed when it was attached to.
    pub(super) checkpoint: Vec<u8>,
}

impl Client {
    pub(super) fn launch(beside: &Path, session: [u8; 16]) -> io::Result<Self> {
        Self::launch_as(beside, session, true)
    }

    /// The Mac app says where its shell integration is. A phone does not.
    pub(super) fn launch_as(beside: &Path, session: [u8; 16], from_the_app: bool) -> io::Result<Self> {
        Self::launch_shell(beside, session, from_the_app, "/bin/zsh")
    }

    fn launch_shell(
        beside: &Path,
        session: [u8; 16],
        from_the_app: bool,
        shell: &str,
    ) -> io::Result<Self> {
        let root = beside.parent().ok_or(io::ErrorKind::NotFound)?;
        let home = root.join("home");
        fs::create_dir_all(&home)?;
        let resources = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Resources").canonicalize()?;
        let mut environment = serde_json::json!({
            "HOME": home, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color",
        });
        if from_the_app {
            environment["ZDOTDIR"] = serde_json::json!(resources.join("zsh"));
            environment["MYTERM_RESOURCE_DIR"] = serde_json::json!(resources);
            environment["MYTERM_PANE_ID"] = "pane".into();
        }
        let settings = serde_json::json!({
            "shell": shell, "arguments": ["-i"], "cwd": home, "columns": 80, "rows": 24,
            "cellWidth": 9, "cellHeight": 16, "scrollback": 10000,
            "environment": environment,
        });
        let mut request = [session, CLIENT].concat();
        request.extend(serde_json::to_vec(&settings)?);
        Self::open(beside, 11, &request)
    }

    pub(super) fn attach(path: &Path, session: [u8; 16]) -> io::Result<Self> {
        Self::open(path, 12, &[session, CLIENT].concat())
    }

    fn open(path: &Path, kind: u8, request: &[u8]) -> io::Result<Self> {
        let mut stream = owner_connected_client_at(path)?;
        stream.set_read_timeout(Some(Duration::from_secs(15)))?;
        send(&mut stream, kind, request)?;
        let (kind, identity) = receive(&mut stream)?;
        if kind != 0x81 {
            return Err(io::Error::other(String::from_utf8_lossy(&identity).into_owned()));
        }
        receive_frame(&mut stream, 0x84)?;
        let (_, begin) = receive(&mut stream)?;
        let length = u32::from_be_bytes(begin[8..12].try_into().map_err(io::Error::other)?) as usize;
        let mut checkpoint = Vec::new();
        while checkpoint.len() < length {
            checkpoint.extend(receive(&mut stream)?.1);
        }
        send(&mut stream, 13, &begin[..8])?;
        let shown = myterm_terminal_state::History::from_checkpoint(&checkpoint)?;
        Ok(Self {
            stream,
            session: *request.first_chunk().ok_or(io::ErrorKind::InvalidInput)?,
            shell: u32::from_be_bytes(identity[4..8].try_into().map_err(io::Error::other)?),
            seen: shown.output,
            checkpoint,
        })
    }

    pub(super) fn enter(&mut self, text: &[u8]) -> io::Result<()> {
        send(&mut self.stream, 3, text)
    }

    /// Reads until the session has printed `text` since the last time it was asked.
    pub(super) fn until(&mut self, text: &str) -> io::Result<()> {
        loop {
            if let Some(at) = self.seen.windows(text.len()).position(|window| window == text.as_bytes()) {
                self.seen.drain(..at + text.len());
                return Ok(());
            }
            let (kind, bytes) = receive(&mut self.stream).map_err(|error| {
                let seen = String::from_utf8_lossy(&self.seen).into_owned();
                io::Error::other(format!("waiting for {text:?}: {error}, seen {seen:?}"))
            })?;
            match kind {
                0x82 => self.seen.extend(bytes),
                0x83 => return Err(io::Error::other(String::from_utf8_lossy(&bytes).into_owned())),
                _ => {}
            }
        }
    }

    /// Takes control (7) or gives it up (8), as it is now.
    fn control(&mut self, beside: &Path, kind: u8) -> io::Result<()> {
        let session = self.session;
        let (_, control) = ask(beside, 15, &[session, CLIENT].concat())?;
        send(&mut self.stream, kind, &control[..24])?;
        loop {
            match receive(&mut self.stream)? {
                (0x84, _) => return Ok(()),
                (0x85, _) => return Err(io::Error::other("control was refused")),
                (0x82, bytes) => self.seen.extend(bytes),
                _ => {}
            }
        }
    }

    /// Runs something, so that the shell says its line is empty.
    pub(super) fn run(&mut self, command: &str) -> io::Result<()> {
        self.seen.clear();
        self.enter(format!("{command}\r").as_bytes())?;
        self.until("\x1b]7339;busy\x07")?;
        self.until("\x1b]7339;prompt\x07")
    }

    /// Options may follow the id.
    pub(super) fn start_agent(&mut self, beside: &Path, session: [u8; 16], words: &str) -> io::Result<()> {
        let id = words.split(' ').next().unwrap_or_default();
        let directory = beside.parent().ok_or(io::ErrorKind::NotFound)?;
        let agent = directory.join("claude");
        if !agent.exists() {
            use std::os::unix::fs::PermissionsExt;
            fs::write(&agent, FIXTURE_AGENT)?;
            fs::set_permissions(&agent, fs::Permissions::from_mode(0o700))?;
        }
        let agent = agent.display();
        self.enter(format!("{agent} {words}\r").as_bytes())?;
        self.until(&format!("agent {id} is here"))?;
        let mut settings = [session, CLIENT].concat();
        settings.extend(serde_json::to_vec(&serde_json::json!({
            "revision": 1, "command": format!("{agent} --resume {id}"),
            "directory": directory.join("home"), "rearm": "run-1",
        }))?);
        let mut client = owner_connected_client_at(beside)?;
        send(&mut client, 21, &settings)?;
        let (_, reply) = receive(&mut client)?;
        assert_eq!(String::from_utf8_lossy(&reply), "Terminal restore saved");
        Ok(())
    }

    /// What the connection said at its end, if it ended in that time.
    pub(super) fn ending_within(&mut self, time: Duration) -> Option<String> {
        let deadline = std::time::Instant::now() + time;
        while let Some(left) = deadline.checked_duration_since(std::time::Instant::now()) {
            self.stream.set_read_timeout(Some(left.max(Duration::from_millis(1)))).ok()?;
            match receive(&mut self.stream) {
                Ok((0x83, reason)) => return Some(String::from_utf8_lossy(&reason).into_owned()),
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return None,
                Err(error) => return Some(error.to_string()),
            }
        }
        None
    }

    /// The last word of the connection, if it had one.
    pub(super) fn ending(&mut self) -> Option<String> {
        loop {
            match receive(&mut self.stream) {
                Ok((0x83, reason)) => return Some(String::from_utf8_lossy(&reason).into_owned()),
                Ok(_) => {}
                Err(_) => return None,
            }
        }
    }
}

/// The shell a session has now, for as long as it is somewhere.
pub(super) fn shell_now(path: &Path, session: [u8; 16]) -> Option<u32> {
    let mut stream = owner_connected_client_at(path).ok()?;
    send(&mut stream, 12, &[session, [95; 16]].concat()).ok()?;
    let (kind, identity) = receive(&mut stream).ok()?;
    let shell = identity.get(4..8).filter(|_| kind == 0x81)?;
    shell.try_into().ok().map(u32::from_be_bytes)
}

/// An owner with nothing to do leaves, and the next may have another place.
pub(super) fn is_with_a_new_owner(beside: &Beside, shell: u32) -> io::Result<bool> {
    let owner = parent(shell)?;
    let started = (0..=8).any(|slot| beside.started.pid(slot).is_ok_and(|pid| pid == owner));
    Ok(started && owner != beside.old.id())
}

pub(super) fn wait_for_move(beside: &Beside, session: [u8; 16], from: u32) -> io::Result<u32> {
    let mut shell = from;
    eventually("the session has moved", || {
        // Every look is a client that comes and goes, which a move waits for.
        thread::sleep(Duration::from_millis(700));
        shell = shell_now(&beside.path, session).unwrap_or(from);
        shell != from
    });
    assert!(is_with_a_new_owner(beside, shell)?, "it is not with the new owner");
    assert!(!process_is_running(from), "its old shell still runs");
    Ok(shell)
}

/// The runs of each agent: its session, its process and how it was started.
pub(super) fn runs(beside: &Path) -> io::Result<Vec<(String, u32, String)>> {
    let file = beside.with_file_name("runs");
    fs::read_to_string(file)?
        .lines()
        .map(|line| {
            let mut words = line.splitn(3, ' ');
            let mut word = || words.next().unwrap_or_default().to_owned();
            Ok((word(), word().parse().map_err(io::Error::other)?, word()))
        })
        .collect()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn idle_sessions_move_and_the_others_stay_until_they_are() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("for i in {1..200}; do print -P \"%F{red}line $i%f\"; done")?;
    let mut agent = Client::launch(&beside.path, AGENT)?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    let mut busy = Client::launch(&beside.path, BUSY)?;
    busy.start_agent(&beside.path, BUSY, "two")?;
    let mut server = Client::launch(&beside.path, SERVER)?;
    server.enter(b"tail -f /dev/null\r")?;
    server.until("7339;busy")?;
    let old = [prompt.shell, agent.shell, busy.shell, server.shell];

    beside.update()?;
    watched(&beside, BUSY)?;
    let mut busy = Client::attach(&beside.path, BUSY)?;
    busy.enter(b"long\r")?;
    busy.until("event=working")?;
    let mut server = Client::attach(&beside.path, SERVER)?;
    let mut prompt = Client::attach(&beside.path, PROMPT)?;
    let mut agent = Client::attach(&beside.path, AGENT)?;
    // Nobody can know what was in their lines when the update came.
    thread::sleep(Duration::from_secs(4));
    for (session, shell) in [PROMPT, AGENT, BUSY, SERVER].into_iter().zip(old) {
        assert_eq!(shell_now(&beside.path, session), Some(shell));
    }

    prompt.run("cd /private/tmp")?;
    agent.enter(b"hello\r")?;
    agent.until("answered hello")?;
    wait_for_move(&beside, PROMPT, old[0])?;
    wait_for_move(&beside, AGENT, old[1])?;
    for client in [&mut prompt, &mut agent] {
        assert_eq!(client.ending(), None, "a client was told that its session ended");
    }
    let mut prompt = Client::attach(&beside.path, PROMPT)?;
    let shown = String::from_utf8_lossy(&prompt.seen).into_owned();
    assert!(shown.contains("line 1\u{1b}") || shown.contains("line 1\r"), "{shown}");
    assert!(shown.contains("line 200"), "{shown}");
    prompt.seen.clear();
    prompt.enter(b"pwd\r")?;
    prompt.until("busy\x07/private/tmp")?;
    let mut agent = Client::attach(&beside.path, AGENT)?;
    agent.enter(b"again\r")?;
    agent.until("answered again")?;

    for (session, shell) in [(BUSY, old[2]), (SERVER, old[3])] {
        assert_eq!(shell_now(&beside.path, session), Some(shell));
    }
    fs::write(beside.path.with_file_name("gate"), b"")?;
    busy.until("answered long")?;
    wait_for_move(&beside, BUSY, old[2])?;
    assert_eq!(shell_now(&beside.path, SERVER), Some(old[3]));
    server.enter(b"\x03")?;
    server.until("7339;prompt")?;
    server.run("true")?;
    wait_for_move(&beside, SERVER, old[3])?;

    eventually("the earlier owner has left", || {
        beside.old.child.try_wait().is_ok_and(|left| left.is_some())
    });
    eventually("both agents are back", || runs(&beside.path).is_ok_and(|runs| runs.len() == 4));
    for id in ["one", "two"] {
        let runs: Vec<_> = runs(&beside.path)?.into_iter().filter(|run| run.0 == id).collect();
        assert_eq!(runs.len(), 2);
        assert!(!process_is_running(runs[0].1), "the first run of {id} goes on");
        assert!(process_is_running(runs[1].1));
        assert!(runs[1].2.starts_with("--resume"));
    }
    assert!(fs::read_dir(&beside.restore)?.flatten().all(|entry| {
        !entry.file_name().to_string_lossy().starts_with("screen.")
    }));
    Ok(())
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum AlsoDies {
    Nobody,
    OldOwner,
    NewOwner,
}

/// Ends the frontend at one step of a move, and an owner with it, and sees what the next frontend
/// makes of what is left.
fn crash(step: &str, also: AlsoDies) -> io::Result<()> {
    let what = format!("{step}, {also:?}");
    let mut beside = Beside::earlier()?;
    let mut agent = Client::launch(&beside.path, AGENT)?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    beside.update_with("side-by-side-frontend", step)?;
    watched(&beside, AGENT)?;
    let mut agent = Client::attach(&beside.path, AGENT)?;
    agent.enter(b"hello\r")?;
    agent.until("answered hello")?;
    eventually(&format!("the frontend is gone ({what})"), || {
        beside.frontend.as_mut().is_some_and(|child| {
            child.child.try_wait().is_ok_and(|left| left.is_some())
        })
    });
    match also {
        AlsoDies::Nobody => {}
        AlsoDies::OldOwner => {
            beside.old.child.kill()?;
            beside.old.child.wait()?;
        }
        AlsoDies::NewOwner => {
            let pid = libc::pid_t::try_from(beside.started.pid(1)?).map_err(io::Error::other)?;
            assert_eq!(unsafe { libc::kill(pid, libc::SIGKILL) }, 0);
            eventually("the new owner has gone", || !process_is_running(pid.unsigned_abs()));
        }
    }
    // The new owner may have brought the agent back before it died, and then the next one does.
    let died_with_it = also == AlsoDies::NewOwner && runs(&beside.path)?.len() == 2;
    let expected = if died_with_it { 3 } else { 2 };

    beside.update()?;
    let again = std::time::Instant::now();
    let mut client = loop {
        thread::sleep(Duration::from_millis(700));
        let attached = Client::attach(&beside.path, AGENT);
        let runs = runs(&beside.path)?;
        match attached {
            // One that stayed is the one that was there. A new one has its agent back first.
            Ok(client) if client.shell == agent.shell || runs.len() == expected => break client,
            attached if again.elapsed() > Duration::from_secs(15) => {
                let seen = attached.map(|client| client.shell).map_err(|error| error.to_string());
                return Err(io::Error::other(format!(
                    "{what}: not usable after {:?}. Attaching gives {seen:?}. {}",
                    again.elapsed(),
                    what_is_left(&beside, agent.shell, &runs)
                )));
            }
            _ => {}
        }
    };
    println!("{what}: usable after {:?}", again.elapsed());
    client.seen.clear();
    client.enter(b"again\r")?;
    client.until("answered again").map_err(|error| io::Error::other(format!("{what}: {error}")))?;
    if client.shell == agent.shell {
        wait_for_move(&beside, AGENT, agent.shell)?;
    } else {
        assert!(is_with_a_new_owner(&beside, client.shell)?, "{what}");
        assert_eq!(client.ending_within(Duration::from_secs(4)), None, "{what}: moved again");
    }
    eventually(&format!("the agent is back ({what})"), || runs(&beside.path).is_ok_and(|runs| runs.len() == expected));
    thread::sleep(Duration::from_secs(1));
    let runs = runs(&beside.path)?;
    let alive = runs.iter().filter(|run| process_is_running(run.1)).count();
    assert_eq!((runs.len(), alive), (expected, 1), "{what}: {runs:?}");
    let ledger = crate::ledger::Ledger::open(&beside.restore);
    assert!(ledger.is_err(), "the frontend let go of the ledger");
    let written = fs::read_to_string(beside.restore.join("owners.json"))?;
    assert!(written.contains("\"moves\":[]"), "{what}: {written}");
    Ok(())
}

/// Every row of a checkpoint, each of its cells with all that it looks like.
pub(super) fn rows_of(checkpoint: &[u8]) -> io::Result<Vec<Vec<(Vec<u8>, serde_json::Value)>>> {
    use base64::{engine::general_purpose::STANDARD, Engine};
    let checkpoint: serde_json::Value = serde_json::from_slice(checkpoint)?;
    let damaged = || io::Error::from(io::ErrorKind::InvalidData);
    let state = &checkpoint["state"];
    let lines = state["normal"]["lines"].as_array().ok_or_else(damaged)?;
    let mut rows = Vec::new();
    for line in lines {
        let packed = STANDARD.decode(line["cells"].as_str().ok_or_else(damaged)?);
        let packed = packed.map_err(io::Error::other)?;
        let mut rest = &packed[..];
        let mut row = vec![(Vec::new(), line["wrapped"].clone())];
        while let Some((header, after)) = rest.split_first_chunk::<13>() {
            let number = |at: usize| {
                u32::from_be_bytes([header[at], header[at + 1], header[at + 2], header[at + 3]]) as usize
            };
            let (text, after) = after.split_at_checked(number(9)).ok_or_else(damaged)?;
            let place = [&header[..4], &header[8..9], text].concat();
            row.push((place, state["attributes"][number(4)].clone()));
            rest = after;
        }
        rows.push(row);
    }
    while rows.last().is_some_and(|row| row.len() == 1) {
        rows.pop();
    }
    Ok(rows)
}

/// Five thousand lines come back as they were, also when the frontend dies once they are only in
/// its file.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_long_screen_comes_back_row_by_row() -> io::Result<()> {
    const LINES: usize = 5000;
    for step in ["", "sent", "stopped", "adopted"] {
        let mut beside = Beside::telling_lines()?;
        let mut client = Client::launch(&beside.path, PROMPT)?;
        let mut text = String::new();
        for line in 0..LINES {
            let colour = line % 8;
            text += &format!("\x1b[3{colour}mline {line}\x1b[m \x1b]8;;https://example.com/{line}\x1b\\link\x1b]8;;\x1b\\ ");
            text += &format!("\u{1f389} \u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467} e\u{301} \u{6f22} \x1b[1;4;48;2;{colour};20;30mbold\x1b[m");
            // Some go on in the next row.
            text += &"wide ".repeat(if line % 50 == 0 { 20 } else { 0 });
            text += "\n";
        }
        let home = beside.path.with_file_name("home");
        fs::write(home.join("rows"), text)?;
        client.run("cat rows")?;
        let shown = Client::attach(&beside.path, PROMPT)?;
        let before = rows_of(&shown.checkpoint)?;
        assert!(before.len() > LINES + LINES / 50, "{}", before.len());
        for wanted in ["https://example.com/4999", "\u{1f389}", "line 0\u{1b}", "line 4999\u{1b}"] {
            assert!(String::from_utf8_lossy(&shown.seen).contains(wanted), "{wanted:?} was not there");
        }
        let shell = client.shell;
        drop((client, shown));
        beside.update_with("side-by-side-frontend", step)?;
        if !step.is_empty() {
            eventually(&format!("the frontend is gone ({step})"), || {
                beside.frontend.as_mut().is_some_and(|child| {
                    child.child.try_wait().is_ok_and(|left| left.is_some())
                })
            });
            beside.update()?;
        }
        eventually(&format!("the session is with the new owner ({step})"), || {
            thread::sleep(Duration::from_millis(700));
            shell_now(&beside.path, PROMPT)
                .is_some_and(|now| is_with_a_new_owner(&beside, now).unwrap_or(false))
        });
        let after = rows_of(&Client::attach(&beside.path, PROMPT)?.checkpoint)?;
        assert!(after.len() >= before.len(), "{step}: {} of {} rows", after.len(), before.len());
        for (index, (before, after)) in before.iter().zip(&after).enumerate() {
            assert_eq!(before, after, "{step}: row {index}");
        }
        assert!(!process_is_running(shell), "{step}");
    }
    Ok(())
}

/// The ledger, and what still runs of the session that was moving.
fn what_is_left(beside: &Beside, shell: u32, runs: &[(String, u32, String)]) -> String {
    let ledger = fs::read_to_string(beside.restore.join("owners.json"));
    let ledger = ledger.ok().and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok());
    let moves: Vec<String> = ledger
        .iter()
        .flat_map(|ledger| ledger["moves"].as_array().into_iter().flatten())
        .map(|entry| format!("{} {} {}", entry["from"], entry["step"], entry["processes"]))
        .collect();
    let running: Vec<u32> = std::iter::once(shell)
        .chain(runs.iter().map(|run| run.1))
        .filter(|pid| process_is_running(*pid))
        .collect();
    let owner = handoff::endpoint(&beside.path).map(|(owner, _)| crate::socket::lock_is_held(&owner));
    format!("Moves: {moves:?}. Runs: {runs:?}, still there: {running:?}. First owner's lock held: {owner:?}")
}

const STEPS: [&str; 6] = ["held", "begun", "sent", "stopped", "adopted", "screened"];

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_frontend_that_dies_in_a_move_leaves_one_session_and_one_agent() -> io::Result<()> {
    STEPS.iter().try_for_each(|step| crash(step, AlsoDies::Nobody))
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_earlier_owner_that_dies_with_it_does_not_lose_or_double_the_session() -> io::Result<()> {
    STEPS.iter().try_for_each(|step| crash(step, AlsoDies::OldOwner))
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_new_owner_that_dies_with_it_does_not_lose_or_double_the_session() -> io::Result<()> {
    STEPS.iter().try_for_each(|step| crash(step, AlsoDies::NewOwner))
}

/// Control that a mover was left with, when the owner only did the first half of its stop.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn control_that_a_dead_mover_held_is_given_back() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut agent = Client::launch(&beside.path, AGENT)?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    agent.control(&beside.path, 8)?;
    let mut mover = Client::open(&beside.path, 12, &[&AGENT[..], b"myterm-mover-v1\0"].concat())?;
    mover.control(&beside.path, 7)?;
    drop(mover);
    beside.update()?;
    assert_eq!(shell_now(&beside.path, AGENT), Some(agent.shell));
    eventually("nobody has control", || {
        ask(&beside.path, 15, &[AGENT, CLIENT].concat())
            .is_ok_and(|(kind, control)| kind == 0x84 && control[..16] == [0; 16])
    });
    let mut client = Client::attach(&beside.path, AGENT)?;
    client.control(&beside.path, 7)?;
    client.enter(b"again\r")?;
    client.until("answered again")?;
    client.control(&beside.path, 8)?;
    wait_for_move(&beside, AGENT, agent.shell)?;
    Ok(())
}

/// Nobody has control when the move begins, and then a phone asks for it with what it last knew.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_client_that_takes_control_during_a_move_gets_it() -> io::Result<()> {
    for step in ["wait:held", "wait:begun"] {
        let mut beside = Beside::earlier()?;
        let mut prompt = Client::launch(&beside.path, PROMPT)?;
        prompt.run("true")?;
        beside.update_with("side-by-side-frontend", step)?;
        let mut phone = Client::attach(&beside.path, PROMPT)?;
        phone.run("true")?;
        phone.control(&beside.path, 8)?;
        let (_, known) = ask(&beside.path, 15, &[PROMPT, CLIENT].concat())?;
        let reached = beside.path.with_file_name("reached");
        eventually("a move is under way", || reached.exists());
        send(&mut phone.stream, 7, &known[..24])?;
        fs::write(beside.path.with_file_name("go-on"), b"")?;
        let control = loop {
            let (kind, control) = receive(&mut phone.stream)?;
            assert_ne!(kind, 0x85, "{step}: it was refused control that nobody had");
            if kind == 0x84 && control[..16] == CLIENT {
                break control;
            }
        };
        assert_eq!(control[24], 1, "{step}");
        phone.run("echo typed")?;
        assert_eq!(shell_now(&beside.path, PROMPT), Some(prompt.shell), "{step}");
        wait_for_move(&beside, PROMPT, prompt.shell)?;
    }
    Ok(())
}

/// The same once the session has been told to stop. Nothing is answered, and the connection ends
/// without a reason, which a client takes for keys that may not have arrived.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_client_that_takes_control_too_late_is_not_told_it_has_it() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    beside.update_with("side-by-side-frontend", "wait:sent")?;
    let mut phone = Client::attach(&beside.path, PROMPT)?;
    phone.run("true")?;
    phone.control(&beside.path, 8)?;
    let (_, known) = ask(&beside.path, 15, &[PROMPT, CLIENT].concat())?;
    let reached = beside.path.with_file_name("reached");
    eventually("the stop has been sent", || reached.exists());
    // The connection may have ended by now, which says the same.
    let _ = send(&mut phone.stream, 7, &known[..24]);
    let _ = phone.enter(b"echo lost\r");
    fs::write(beside.path.with_file_name("go-on"), b"")?;
    loop {
        match receive(&mut phone.stream) {
            Ok((kind, control)) => {
                assert!(!matches!(kind, 0x83 | 0x85), "{kind:#x}");
                assert!(kind != 0x84 || control[..16] != CLIENT, "it was told that it has control");
            }
            Err(_) => break,
        }
    }
    wait_for_move(&beside, PROMPT, prompt.shell)?;
    let mut phone = Client::attach(&beside.path, PROMPT)?;
    phone.control(&beside.path, 7)?;
    phone.run("echo typed")?;
    Ok(())
}

/// Nobody touches anything after the update, and the sessions go all the same.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn sessions_that_were_idle_before_the_update_move_untouched() -> io::Result<()> {
    let mut beside = Beside::telling_lines()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    let mut agent = Client::launch(&beside.path, AGENT)?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    agent.enter(b"hello\r")?;
    agent.until("answered hello")?;
    // Started, and never told anything.
    let mut new = Client::launch(&beside.path, SERVER)?;
    new.start_agent(&beside.path, SERVER, "two")?;
    let mut draft = Client::launch(&beside.path, BUSY)?;
    draft.run("true")?;
    draft.enter(b"echo half")?;
    draft.until("half")?;
    beside.update()?;
    wait_for_move(&beside, PROMPT, prompt.shell)?;
    wait_for_move(&beside, AGENT, agent.shell)?;
    wait_for_move(&beside, SERVER, new.shell)?;
    thread::sleep(Duration::from_secs(4));
    assert_eq!(shell_now(&beside.path, BUSY), Some(draft.shell), "a half-typed line was lost");
    let mut client = Client::attach(&beside.path, BUSY)?;
    client.enter(b" typed\r")?;
    client.until("busy\x07half typed")?;
    wait_for_move(&beside, BUSY, draft.shell)?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn sessions_a_phone_started_move_and_their_agents_come_back() -> io::Result<()> {
    let mut beside = Beside::telling_lines()?;
    let mut prompt = Client::launch_as(&beside.path, PROMPT, false)?;
    prompt.run("true")?;
    let mut agent = Client::launch_as(&beside.path, AGENT, false)?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    agent.enter(b"hello\r")?;
    agent.until("answered hello")?;
    beside.update()?;
    wait_for_move(&beside, PROMPT, prompt.shell)?;
    wait_for_move(&beside, AGENT, agent.shell)?;
    eventually("the agent is back", || runs(&beside.path).is_ok_and(|runs| runs.len() == 2));
    let mut agent = Client::attach(&beside.path, AGENT)?;
    agent.enter(b"again\r")?;
    agent.until("answered again")?;
    Ok(())
}

fn restart(beside: &Beside, action: &str) -> io::Result<serde_json::Value> {
    let request = [&[9; 16][..], serde_json::json!({ "action": action }).to_string().as_bytes()].concat();
    let (kind, reply) = ask(&beside.path, 23, &request)?;
    assert_eq!(kind, 0x8d, "{}", String::from_utf8_lossy(&reply));
    serde_json::from_slice(&reply).map_err(io::Error::other)
}

/// An earlier owner with a half-typed line and an agent at work, and an agent in the current one.
struct TwoOwners {
    beside: Beside,
    draft: u32,
    busy: u32,
    working: Client,
    new: u32,
    current: u32,
}

impl TwoOwners {
    fn start() -> io::Result<Self> {
        let mut beside = Beside::earlier()?;
        let mut draft = Client::launch(&beside.path, PROMPT)?;
        draft.run("true")?;
        draft.enter(b"echo half")?;
        let mut busy = Client::launch(&beside.path, BUSY)?;
        busy.start_agent(&beside.path, BUSY, "one")?;
        beside.update()?;
        watched(&beside, BUSY)?;
        let mut working = Client::attach(&beside.path, BUSY)?;
        working.enter(b"long\r")?;
        working.until("event=working")?;
        let mut new = Client::launch(&beside.path, AGENT)?;
        new.start_agent(&beside.path, AGENT, "two")?;
        let current = parent(new.shell)?;
        thread::sleep(Duration::from_secs(1));
        Ok(Self { beside, draft: draft.shell, busy: busy.shell, working, new: new.shell, current })
    }

    fn end_the_turn(&mut self) -> io::Result<()> {
        fs::write(self.beside.path.with_file_name("gate"), b"")
    }

    /// Both owners and the frontend go, the sessions come back in one owner and each agent once.
    fn wait_and_come_back(mut self) -> io::Result<()> {
        // A process that was not waited for still looks like one that runs.
        eventually("the earlier owner has left", || {
            self.beside.old.child.try_wait().is_ok_and(|left| left.is_some())
        });
        eventually("the frontend leaves with the current owner", || {
            self.beside.frontend.as_mut().is_some_and(|child| {
                child.child.try_wait().is_ok_and(|left| left.is_some())
            })
        });
        self.beside.update()?;
        let path = &self.beside.path;
        let mut owners = Vec::new();
        for (session, shell) in [(PROMPT, self.draft), (BUSY, self.busy), (AGENT, self.new)] {
            owners.push(parent(wait_for_move(&self.beside, session, shell)?)?);
        }
        assert!(owners.iter().all(|owner| *owner == owners[0] && *owner != self.current));
        // An agent that the current owner took over before it restarted as well was started twice,
        // one after the other.
        for id in ["one", "two"] {
            eventually("only the last run of the agent is there", || {
                runs(path).is_ok_and(|runs| {
                    let runs: Vec<_> = runs.into_iter().filter(|run| run.0 == id).collect();
                    let alive = runs.iter().map(|run| process_is_running(run.1));
                    runs.len() > 1 && alive.rev().eq((0..runs.len()).map(|at| at == 0))
                })
            });
        }
        let status = restart(&self.beside, "status")?;
        assert_eq!(status["held"], serde_json::json!([]), "{status}");
        assert_eq!(status["heldTotal"], 0);
        Ok(())
    }
}

/// Waits until the frontend watches a session of an earlier owner. A turn that began before that
/// proves nothing, and the session would stay.
pub(super) fn watched(beside: &Beside, session: [u8; 16]) -> io::Result<()> {
    let name = crate::server::session_text(session);
    let mut failed = None;
    eventually("the frontend watches the session", || match restart(beside, "status") {
        Ok(status) => held(&status).iter().any(|(id, why)| *id == name.as_str() && *why != "unknown"),
        Err(error) => {
            failed = Some(error);
            true
        }
    });
    failed.map_or(Ok(()), Err)
}

fn held(status: &serde_json::Value) -> Vec<(serde_json::Value, serde_json::Value)> {
    let held = status["held"].as_array().into_iter().flatten();
    held.map(|held| (held["session"].clone(), held["staying"].clone())).collect()
}

/// A server with sessions in two owners is one server to whoever restarts it.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restart_waits_for_the_agents_of_every_owner() -> io::Result<()> {
    let name = crate::server::session_text;
    let mut two = TwoOwners::start()?;
    let status = restart(&two.beside, "status")?;
    assert_eq!((&status["state"], &status["busy"]), (&"none".into(), &1.into()), "{status}");
    assert_eq!(
        (&status["ownerPid"], &status["agentsTotal"], &status["heldTotal"]),
        (&two.current.into(), &1.into(), &2.into()),
        "{status}"
    );
    assert_eq!(status["agents"][0]["session"], name(BUSY));
    let expected = [(PROMPT, "inputUnknown"), (BUSY, "working")]
        .map(|(id, staying)| (name(id).into(), staying.into()));
    assert_eq!(held(&status), expected, "{status}");

    assert_eq!(restart(&two.beside, "whenIdle")?["state"], "waiting");
    thread::sleep(Duration::from_secs(5));
    assert!(process_is_running(two.current), "it did not wait for the agent of the other owner");
    assert_eq!(shell_now(&two.beside.path, BUSY), Some(two.busy));
    two.end_the_turn()?;
    two.wait_and_come_back()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restart_that_is_called_off_is_for_no_owner() -> io::Result<()> {
    let mut two = TwoOwners::start()?;
    assert_eq!(restart(&two.beside, "whenIdle")?["state"], "waiting");
    assert_eq!(restart(&two.beside, "cancel")?["state"], "none");
    two.end_the_turn()?;
    two.working.until("answered long")?;
    // It moves by itself now, and nothing else changes.
    let moved = wait_for_move(&two.beside, BUSY, two.busy)?;
    assert_eq!(parent(moved)?, two.current);
    thread::sleep(Duration::from_secs(3));
    assert!(process_is_running(two.draft) && process_is_running(two.new));
    assert_eq!(restart(&two.beside, "status")?["state"], "none");
    Ok(())
}

/// A restart that does not wait ends the sessions of every owner, and brings them back in one.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restart_now_brings_every_session_back_in_one_owner() -> io::Result<()> {
    let two = TwoOwners::start()?;
    restart(&two.beside, "now")?;
    two.wait_and_come_back()
}

/// What the shell runs in its own process has no process of its own to be seen by.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_loop_of_the_shell_itself_is_never_ended() -> io::Result<()> {
    for earlier in [true, false] {
        let mut beside = if earlier { Beside::earlier()? } else { Beside::telling_lines()? };
        let mut client = Client::launch(&beside.path, PROMPT)?;
        client.run("true")?;
        client.enter(b"while read -r line; do echo \"got $line\"; done\r")?;
        client.enter(b"one\r")?;
        client.until("got one")?;
        beside.update()?;
        thread::sleep(Duration::from_secs(3));
        let request = serde_json::json!({ "all": true }).to_string();
        let (kind, reply) = ask(&beside.path, 60, request.as_bytes())?;
        assert_eq!(kind, 0x93);
        let told: serde_json::Value = serde_json::from_slice(&reply)?;
        assert_eq!(told["sessions"][0]["staying"], "programRunning", "{told}");
        thread::sleep(Duration::from_secs(3));
        let mut client = Client::attach(&beside.path, PROMPT)?;
        client.enter(b"two\r")?;
        client.until("got two")?;
        assert_eq!(shell_now(&beside.path, PROMPT), Some(client.shell));
    }
    Ok(())
}

/// A loop that reads single keys without showing them has its terminal as a prompt has it. The
/// server still does not take it for one by itself.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_loop_that_looks_like_a_prompt_does_not_move_by_itself() -> io::Result<()> {
    for earlier in [true, false] {
        let mut beside = if earlier { Beside::earlier()? } else { Beside::telling_lines()? };
        let mut client = Client::launch(&beside.path, PROMPT)?;
        client.run("true")?;
        client.enter(b"while read -s -k 1 key; do echo \"got $key\"; done\r")?;
        client.until("busy\x07")?;
        client.enter(b"a")?;
        client.until("got a")?;
        beside.update()?;
        thread::sleep(Duration::from_secs(8));
        let mut client = Client::attach(&beside.path, PROMPT)?;
        client.enter(b"b")?;
        client.until("got b")?;
        thread::sleep(Duration::from_secs(5));
        assert_eq!(shell_now(&beside.path, PROMPT), Some(client.shell));
        assert_eq!(parent(client.shell)?, beside.old.id());
        // Asked for, it stays as long as the shell was seen to begin the loop.
        if !earlier {
            let (_, reply) = ask(&beside.path, 60, br#"{"all":true}"#)?;
            let told: serde_json::Value = serde_json::from_slice(&reply)?;
            assert_eq!(told["sessions"][0]["staying"], "programRunning", "{told}");
        }
    }
    Ok(())
}

/// What fish reads with its own `read` looks the same, and fish never says when it is at a prompt.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_loop_that_fish_reads_itself_does_not_move_by_itself() -> io::Result<()> {
    let installed = ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"];
    let Some(fish) = installed.into_iter().find(|fish| Path::new(fish).exists()) else {
        eprintln!("fish is not installed, so this tested nothing");
        return Ok(());
    };
    for earlier in [true, false] {
        let mut beside = if earlier { Beside::earlier()? } else { Beside::telling_lines()? };
        let mut client = Client::launch_shell(&beside.path, PROMPT, false, fish)?;
        client.enter(b"while read -l line; echo got=$line; end\r")?;
        thread::sleep(Duration::from_secs(1));
        client.enter(b"a\r")?;
        client.until("got=a")?;
        beside.update()?;
        thread::sleep(Duration::from_secs(8));
        let mut client = Client::attach(&beside.path, PROMPT)?;
        client.enter(b"b\r")?;
        client.until("got=b")?;
        thread::sleep(Duration::from_secs(5));
        assert_eq!(shell_now(&beside.path, PROMPT), Some(client.shell));
        assert_eq!(parent(client.shell)?, beside.old.id());
    }
    Ok(())
}

/// The owner's file is replaced where it is, and the first frontend after that starts no owner.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_owner_whose_file_was_replaced_is_not_taken_for_this_build() -> io::Result<()> {
    let mut beside = Beside::telling_lines()?;
    let mut client = Client::launch(&beside.path, PROMPT)?;
    client.run("true")?;
    let server = beside.path.with_file_name("earlier-server");
    let next = beside.path.with_file_name("next-server");
    fs::copy(&server, &next)?;
    fs::rename(&next, &server)?;
    for fails in [true, false] {
        beside.frontend = None;
        let mut command =
            HandoffProcess::command_of(&server, "side-by-side-frontend", &beside.path, 0);
        command.env("MYTERM_RESTORE_DIRECTORY", &beside.restore);
        if fails {
            command.env("MYTERM_TEST_START_FAILS", "1");
        }
        beside.frontend = Some(HandoffProcess { child: command.spawn()? });
        if fails {
            eventually("the old owner is served", || {
                shell_now(&beside.path, PROMPT) == Some(client.shell)
            });
            let ledger = fs::read_to_string(beside.restore.join("owners.json")).unwrap_or_default();
            assert!(!ledger.contains("\"build\":\""), "{ledger}");
        }
    }
    wait_for_move(&beside, PROMPT, client.shell)?;
    Ok(())
}

/// Text typed while something runs that does not read it is in the line of the next prompt.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_line_typed_ahead_of_its_prompt_is_kept() -> io::Result<()> {
    for earlier in [true, false] {
        let mut beside = if earlier { Beside::earlier()? } else { Beside::telling_lines()? };
        let mut client = Client::launch(&beside.path, PROMPT)?;
        client.run("true")?;
        beside.update()?;
        let mut client = Client::attach(&beside.path, PROMPT)?;
        client.enter(b"sleep 3\r")?;
        client.until("7339;busy\x07")?;
        client.enter(b"echo ahead")?;
        thread::sleep(Duration::from_secs(9));
        assert_eq!(shell_now(&beside.path, PROMPT), Some(client.shell), "the line was lost");
        client.seen.clear();
        client.enter(b"=$((40 + 2))\r")?;
        client.until("ahead=42")?;
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_prompt_that_an_interrupt_led_to_moves() -> io::Result<()> {
    for earlier in [true, false] {
        let mut beside = if earlier { Beside::earlier()? } else { Beside::telling_lines()? };
        Client::launch(&beside.path, PROMPT)?.run("true")?;
        beside.update()?;
        let mut client = Client::attach(&beside.path, PROMPT)?;
        client.enter(b"sleep 60\r")?;
        client.until("7339;busy\x07")?;
        thread::sleep(Duration::from_millis(300));
        client.enter(b"\x03")?;
        client.until("7339;prompt\x07")?;
        wait_for_move(&beside, PROMPT, client.shell)?;
    }
    Ok(())
}

/// What was started to outlive its terminal goes on when the owner of that terminal dies.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_program_that_outlives_its_owner_is_left_alone() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut agent = Client::launch(&beside.path, AGENT)?;
    agent.enter(b"nohup tail -f /dev/null > /dev/null 2>&1 & echo pid=$! | tr = _\r")?;
    agent.until("\npid_").or_else(|_| agent.until("pid_"))?;
    agent.until("\r\n")?;
    agent.run("true")?;
    // `nohup` is still on its way to becoming `tail` when the shell prints the number.
    let mut found = None;
    eventually("the program runs", || {
        found = std::process::Command::new("/usr/bin/pgrep")
            .args(["-P", &agent.shell.to_string(), "tail"])
            .output()
            .ok()
            .and_then(|output| String::from_utf8_lossy(&output.stdout).trim().parse().ok());
        found.is_some()
    });
    let kept: u32 = found.ok_or_else(|| io::Error::other("the program was not found"))?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    beside.update()?;
    assert_eq!(shell_now(&beside.path, AGENT), Some(agent.shell));
    thread::sleep(Duration::from_secs(1));
    beside.old.child.kill()?;
    beside.old.child.wait()?;
    wait_for_move(&beside, AGENT, agent.shell)?;
    eventually("the agent is back", || runs(&beside.path).is_ok_and(|runs| runs.len() == 2));
    // Longer than anything left of a session gets before it is ended.
    thread::sleep(Duration::from_secs(9));
    let survived = process_is_running(kept);
    terminate(kept);
    assert!(survived, "a program its owner did not know of was ended");
    let runs = runs(&beside.path)?;
    assert!(!process_is_running(runs[0].1) && process_is_running(runs[1].1), "{runs:?}");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_person_can_have_sessions_moved_without_waiting() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut draft = Client::launch(&beside.path, PROMPT)?;
    draft.run("true")?;
    draft.enter(b"echo half")?;
    let mut agent = Client::launch(&beside.path, AGENT)?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    let mut busy = Client::launch(&beside.path, BUSY)?;
    busy.start_agent(&beside.path, BUSY, "two")?;
    let mut server = Client::launch(&beside.path, SERVER)?;
    server.enter(b"tail -f /dev/null\r")?;
    server.until("7339;busy")?;
    beside.update()?;
    watched(&beside, BUSY)?;
    let mut working = Client::attach(&beside.path, BUSY)?;
    working.enter(b"long\r")?;
    working.until("event=working")?;
    let name = |id: [u8; 16]| crate::server::session_text(id);
    let move_now = |request: serde_json::Value| -> io::Result<serde_json::Value> {
        let (kind, reply) = ask(&beside.path, 60, request.to_string().as_bytes())?;
        assert_eq!(kind, 0x93);
        serde_json::from_slice(&reply).map_err(io::Error::other)
    };
    // Each session has to be watched before it can be judged.
    thread::sleep(Duration::from_secs(1));
    let told = move_now(serde_json::json!({ "sessions": [name(BUSY)] }))?;
    let stays = serde_json::json!({ "id": name(BUSY), "staying": "working" });
    assert_eq!(told, serde_json::json!({ "sessions": [stays], "conversations": [] }));
    assert_eq!(move_now(serde_json::json!({ "sessions": ["nonsense"] }))?["sessions"], serde_json::Value::Null);

    let told = move_now(serde_json::json!({ "all": true }))?;
    assert_eq!(
        told["sessions"],
        serde_json::json!([
            { "id": name(PROMPT) },
            { "id": name(AGENT) },
            stays,
            { "id": name(SERVER), "staying": "programRunning" },
        ])
    );
    wait_for_move(&beside, PROMPT, draft.shell)?;
    wait_for_move(&beside, AGENT, agent.shell)?;
    assert_eq!(shell_now(&beside.path, BUSY), Some(busy.shell));
    assert_eq!(shell_now(&beside.path, SERVER), Some(server.shell));
    let told = move_now(serde_json::json!({ "sessions": [name(PROMPT)] }))?;
    assert_eq!(told["sessions"], serde_json::json!([]), "it is where it belongs");
    Ok(())
}

/// Keys sent at every moment of a move. The session stays, or the key was sent to a client whose
/// connection ended without a word, which is how it learns that the key may not have arrived.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_key_sent_during_a_move_keeps_the_session_where_it_is() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    beside.update_with("side-by-side-frontend", "wait:begun")?;
    let mut prompt = Client::attach(&beside.path, PROMPT)?;
    prompt.run("true")?;
    let reached = beside.path.with_file_name("reached");
    eventually("the move has begun", || reached.exists());
    prompt.enter(b"draft")?;
    fs::write(beside.path.with_file_name("go-on"), b"")?;
    prompt.until("draft").or_else(|_| prompt.until("t"))?;
    thread::sleep(Duration::from_secs(4));
    assert_eq!(shell_now(&beside.path, PROMPT), Some(prompt.shell), "a draft was lost");
    let written = fs::read_to_string(beside.restore.join("owners.json"))?;
    assert!(written.contains("\"moves\":[]"), "{written}");
    assert!(fs::read_dir(&beside.restore)?.flatten().all(|entry| {
        !entry.file_name().to_string_lossy().starts_with("screen.")
    }));
    // The line is still there, and the session goes once it was sent.
    prompt.seen.clear();
    prompt.enter(b"\x15echo sent\r")?;
    prompt.until("busy\x07sent")?;
    wait_for_move(&beside, PROMPT, prompt.shell)?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_supervised_owner_is_asked_to_leave_once_its_sessions_have_moved() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    let mut server = Client::launch(&beside.path, SERVER)?;
    server.enter(b"tail -f /dev/null\r")?;
    server.until("7339;busy")?;
    beside.update_as("supervised-frontend")?;
    let mut prompt = Client::attach(&beside.path, PROMPT)?;
    prompt.run("true")?;
    wait_for_move(&beside, PROMPT, prompt.shell)?;
    thread::sleep(Duration::from_secs(4));
    assert!(beside.old.child.try_wait()?.is_none(), "it was stopped with a session");
    assert_eq!(shell_now(&beside.path, SERVER), Some(server.shell));

    let mut server = Client::attach(&beside.path, SERVER)?;
    server.enter(b"\x03")?;
    server.until("7339;prompt")?;
    server.run("true")?;
    wait_for_move(&beside, SERVER, server.shell)?;
    eventually("the earlier owner has left", || {
        beside.old.child.try_wait().is_ok_and(|left| left.is_some())
    });
    thread::sleep(Duration::from_secs(1));
    for session in [PROMPT, SERVER] {
        let shell = shell_now(&beside.path, session).ok_or(io::ErrorKind::NotFound)?;
        assert!(is_with_a_new_owner(&beside, shell)?);
    }
    Ok(())
}

/// The supervisor starts its owner again, as after a restart of the Mac, where nothing else of
/// the server is left.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn after_a_restart_of_the_mac_one_owner_has_every_saved_session() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut server = Client::launch(&beside.path, SERVER)?;
    server.run("true")?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    beside.update_as("supervised-frontend")?;
    let mut prompt = Client::attach(&beside.path, PROMPT)?;
    prompt.run("true")?;
    wait_for_move(&beside, PROMPT, prompt.shell)?;
    assert_eq!(shell_now(&beside.path, SERVER), Some(server.shell));

    beside.frontend = None;
    beside.old.child.kill()?;
    beside.old.child.wait()?;
    let new = libc::pid_t::try_from(beside.started.pid(1)?).map_err(io::Error::other)?;
    assert_eq!(unsafe { libc::kill(new, libc::SIGKILL) }, 0);
    eventually("nothing is left", || !process_is_running(new as u32));

    let child = HandoffProcess::command("owner", &beside.path, 0)?
        .args(["session-owner".as_ref(), beside.path.as_os_str()])
        .env("MYTERM_RESTORE_DIRECTORY", &beside.restore)
        .spawn()?;
    beside.old = HandoffProcess { child };
    fs::remove_file(beside.path.with_file_name("owner-1.pid"))?;
    beside.update_as("supervised-frontend")?;
    for session in [PROMPT, SERVER] {
        let mut shell = None;
        eventually("the session is back", || {
            thread::sleep(Duration::from_millis(200));
            shell = shell_now(&beside.path, session);
            shell.is_some()
        });
        assert_eq!(parent(shell.ok_or(io::ErrorKind::NotFound)?)?, beside.old.id());
    }
    assert!(beside.started.pid(1).is_err(), "a second owner was started");
    let written = fs::read_to_string(beside.restore.join("owners.json"))?;
    let ledger: serde_json::Value = serde_json::from_str(&written)?;
    assert_eq!(ledger["moves"], serde_json::json!([]));
    assert_eq!(ledger["owners"].as_array().map(Vec::len), Some(1), "{written}");
    Ok(())
}

/// What a client does, or a session prints, between the last look and the stop.
fn stays_when(act: impl FnOnce(&mut Client, &Path) -> io::Result<()>) -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    let mut prompt = Client::launch(&beside.path, PROMPT)?;
    prompt.run("true")?;
    beside.update_with("side-by-side-frontend", "wait:begun")?;
    let mut prompt = Client::attach(&beside.path, PROMPT)?;
    prompt.run("true")?;
    let reached = beside.path.with_file_name("reached");
    eventually("the move has begun", || reached.exists());
    act(&mut prompt, &beside.path)?;
    thread::sleep(Duration::from_millis(300));
    fs::write(beside.path.with_file_name("go-on"), b"")?;
    thread::sleep(Duration::from_secs(1));
    assert_eq!(shell_now(&beside.path, PROMPT), Some(prompt.shell), "it moved all the same");
    // Nothing keeps it after that.
    wait_for_move(&beside, PROMPT, prompt.shell)?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_session_that_prints_or_is_resized_during_a_move_stays() -> io::Result<()> {
    stays_when(|client, _| {
        let terminal = std::process::Command::new("/bin/ps")
            .args(["-o", "tty=", "-p", &client.shell.to_string()])
            .output()?;
        let terminal = String::from_utf8_lossy(&terminal.stdout).trim().to_owned();
        fs::write(Path::new("/dev").join(terminal), b"a message\n")
    })?;
    stays_when(|client, _| {
        let geometry = [90_u16, 30, 9, 16].map(u16::to_be_bytes).concat();
        send(&mut client.stream, 4, &geometry)
    })
}

/// Goes on without its terminal until it is killed, and says when it finds an earlier run of itself.
const STUBBORN_AGENT: &str = r#"#!/bin/sh
trap '' HUP TERM
here=$(dirname "$0")
id=$1
[ "$1" = --resume ] && id=$2
report() { printf '\033]7337;agent=claude;event=%s;session=%s;turn_start=%s\033\\' "$1" "$id" "$2"; }
[ -e "$here/runs" ] && while read -r _ pid _; do
  kill -0 "$pid" 2>/dev/null && echo "$pid" >> "$here/doubled"
done < "$here/runs"
echo "$id $$ $*" >> "$here/runs"
report ready
echo "agent $id is here"
while read -r line; do report working 1; echo "answered $line"; report finished; done
while :; do sleep 0.1; done
"#;

fn with_a_stubborn_agent(beside: &Path) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let agent = beside.with_file_name("claude");
    fs::write(&agent, STUBBORN_AGENT)?;
    fs::set_permissions(&agent, fs::Permissions::from_mode(0o700))
}

fn came_back_once(beside: &Beside) -> io::Result<()> {
    let first = runs(&beside.path)?[0].1;
    assert!(process_is_running(first), "the agent did not outlive its owner");
    eventually("the agent is back", || runs(&beside.path).is_ok_and(|runs| runs.len() == 2));
    let doubled = fs::read_to_string(beside.path.with_file_name("doubled")).unwrap_or_default();
    let all = runs(&beside.path)?;
    for run in &all {
        // It ignores everything else, and would be left behind.
        unsafe { libc::kill(run.1 as libc::pid_t, libc::SIGKILL) };
    }
    assert_eq!(doubled, "", "a second agent was started while {first} was there: {all:?}");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_that_outlives_its_owner_is_ended_before_it_is_started_again() -> io::Result<()> {
    // Without an earlier owner it comes back with the one in its place, and beside one it is
    // handed on.
    for beside_another in [false, true] {
        let mut beside = Beside::earlier()?;
        with_a_stubborn_agent(&beside.path)?;
        let mut other = beside_another.then(|| Client::launch(&beside.path, SERVER)).transpose()?;
        if let Some(other) = &mut other {
            other.enter(b"tail -f /dev/null\r")?;
            other.until("7339;busy")?;
        }
        eventually("the earlier owner answers", || ask(&beside.path, 20, &[]).is_ok());
        beside.update()?;
        eventually("the new owner runs", || (0..2).any(|slot| beside.started.pid(slot).is_ok()));
        let mut agent = Client::launch(&beside.path, AGENT)?;
        assert!(is_with_a_new_owner(&beside, agent.shell)?);
        agent.start_agent(&beside.path, AGENT, "one")?;
        thread::sleep(Duration::from_secs(1));
        let owner = libc::pid_t::try_from(parent(agent.shell)?).map_err(io::Error::other)?;
        // Nobody is left that saw what ran.
        beside.frontend = None;
        assert_eq!(unsafe { libc::kill(owner, libc::SIGKILL) }, 0);
        eventually("the shell has gone", || !process_is_running(agent.shell));
        beside.update()?;
        came_back_once(&beside)?;
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_that_outlives_an_earlier_owner_is_ended_before_it_is_started_again() -> io::Result<()> {
    let mut beside = Beside::earlier()?;
    with_a_stubborn_agent(&beside.path)?;
    let mut agent = Client::launch(&beside.path, AGENT)?;
    agent.start_agent(&beside.path, AGENT, "one")?;
    beside.update()?;
    watched(&beside, AGENT)?;
    thread::sleep(Duration::from_secs(1));
    beside.frontend = None;
    beside.old.child.kill()?;
    beside.old.child.wait()?;
    eventually("the shell has gone", || !process_is_running(agent.shell));
    beside.update()?;
    came_back_once(&beside)
}
