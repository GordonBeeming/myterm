//! Agents that go on after the session owner they ran under has ended. The next owner may only
//! bring an agent back once the one that ran before has gone, or two would work on one conversation.
//!
//! Beside the saved sessions an owner keeps which shells it ran them in. A shell leads the Unix
//! session of its terminal, and the system hands out its process number again only once nothing is
//! left in that session. So the shell is enough to find what ran under it, even after it has gone.
//! The number alone is no proof, though: once the session had emptied, another shell can have got
//! it. An agent is only ended when it was there while the shell was known to run, or has the
//! terminal's id in its environment.

use crate::handoff::{argument_limit, has_in_environment};
use crate::idle::{Table, START_WINDOW};
use crate::ledger::Seen;
use crate::restore::{self, Identifier};
use crate::resume_command::can_come_back;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// What an owner writes beside the sessions it saves.
pub(crate) const BY_OWNER: &str = "shells";
/// What a frontend writes for an owner of a release that does not.
pub(crate) const BY_FRONTEND: &str = "seen-shells";

const LOOK: Duration = Duration::from_millis(200);
/// From here on it is asked to leave, then ended, and then given up on.
const ASK: Duration = Duration::from_secs(3);
const END: Duration = Duration::from_secs(8);
const GIVE_UP: Duration = Duration::from_secs(12);
/// How often a list that cannot be read is tried again, and after how long.
const LOADS: usize = 3;
const LOAD_AGAIN: Duration = Duration::from_millis(50);

/// A shell, and when it was last known to run.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub(crate) struct Shell {
    #[serde(flatten)]
    seen: Seen,
    /// In microseconds since 1970. What was there by then and is in the shell's Unix session was
    /// in it then. Something later can be in the session of another shell with the same number.
    alive: u64,
}

/// What ran in a session before.
#[derive(Clone, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
pub(crate) struct Before {
    shells: Vec<Shell>,
    /// When a list could not be read that may have named more, in microseconds since 1970.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    unread: Option<u64>,
}

impl Before {
    pub(crate) fn unread() -> Self {
        Self { shells: Vec::new(), unread: Some(now()) }
    }

    pub(crate) fn add(&mut self, other: &Self) {
        for shell in &other.shells {
            match self.shells.iter_mut().find(|known| known.seen == shell.seen) {
                Some(known) => known.alive = known.alive.max(shell.alive),
                None => self.shells.push(*shell),
            }
        }
        self.unread = self.unread.max(other.unread);
    }

    /// The shell it has now, if that still runs.
    pub(crate) fn see(&mut self, seen: Seen) {
        // The time first, so that it ran then for certain.
        let alive = now();
        let alive = if seen.is_running() { alive } else { 0 };
        self.add(&Self { shells: vec![Shell { seen, alive }], unread: None });
    }

    /// The latest with that number.
    pub(crate) fn shell(&self, pid: libc::pid_t) -> Option<Seen> {
        self.shells.iter().rev().map(|shell| shell.seen).find(|seen| seen.pid == pid)
    }

    /// Whether the time it was last seen is that old.
    pub(crate) fn is_older_than(&self, age: Duration) -> bool {
        let latest = self.shells.iter().map(|shell| shell.alive).max().unwrap_or_default();
        Duration::from_micros(now().saturating_sub(latest)) >= age
    }

    fn is_empty(&self) -> bool {
        self.shells.is_empty() && self.unread.is_none()
    }
}

fn micros(time: SystemTime) -> u64 {
    let since = time.duration_since(UNIX_EPOCH).unwrap_or_default();
    u64::try_from(since.as_micros()).unwrap_or(u64::MAX)
}

fn now() -> u64 {
    micros(SystemTime::now())
}

/// When this computer started. Nothing from before runs any more.
fn started() -> io::Result<u64> {
    let mut time = libc::timeval { tv_sec: 0, tv_usec: 0 };
    let mut size = std::mem::size_of_val(&time);
    let mut name = [libc::CTL_KERN, libc::KERN_BOOTTIME];
    // SAFETY: the option writes at most `size` bytes into `time`.
    let result = unsafe {
        libc::sysctl(name.as_mut_ptr(), 2, (&raw mut time).cast(), &mut size, std::ptr::null_mut(), 0)
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    u64::try_from(time.tv_sec).map(|seconds| seconds * 1_000_000).map_err(io::Error::other)
}

/// What each session ran in.
pub(crate) type Shells = BTreeMap<String, Before>;

pub(crate) fn path(saved: &Path, by: &str) -> PathBuf {
    saved.with_extension(by)
}

/// No process outlives the computer, so nothing is lost when this does not reach the disk.
pub(crate) fn save(saved: &Path, by: &str, shells: &Shells) -> io::Result<()> {
    restore::replace_private_for_now(&path(saved, by), &serde_json::to_vec(shells).map_err(io::Error::other)?)
}

/// One list, for who goes on writing it.
pub(crate) fn load_one(saved: &Path, by: &str) -> io::Result<Shells> {
    match read(&path(saved, by)) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Shells::new()),
        read => read,
    }
}

fn read(path: &Path) -> io::Result<Shells> {
    serde_json::from_slice(&std::fs::read(path)?).map_err(io::Error::other)
}

/// What every owner and frontend wrote.
#[derive(Default)]
pub(crate) struct Known {
    pub shells: Shells,
    /// A list could not be read, so any session may have run in more than is known.
    pub incomplete: bool,
}

/// What every owner and frontend wrote that kept its sessions in this folder. A session can have
/// been with another owner before, whose file nobody reads any more.
pub(crate) fn load(directory: &Path) -> Known {
    for _ in 0..LOADS {
        match try_load(directory) {
            Ok(known) if !known.incomplete => return known,
            // One that was renamed or replaced meanwhile is there the next time.
            _ => std::thread::sleep(LOAD_AGAIN),
        }
    }
    try_load(directory).unwrap_or_else(|error| {
        log_error!("Could not read which shells ran before: {error}");
        Known { incomplete: true, ..Known::default() }
    })
}

fn try_load(directory: &Path) -> io::Result<Known> {
    let mut all = Known::default();
    let entries = match std::fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(all),
        Err(error) => return Err(error),
    };
    for entry in entries {
        let path = entry?.path();
        if !path.extension().is_some_and(|by| by == BY_OWNER || by == BY_FRONTEND) {
            continue;
        }
        match read(&path) {
            Ok(shells) => {
                for (session, before) in shells {
                    all.shells.entry(session).or_default().add(&before);
                }
            }
            Err(error) => {
                let written = std::fs::metadata(&path).and_then(|file| file.modified()).map(micros);
                if matches!((written, started()), (Ok(written), Ok(started)) if written < started) {
                    continue;
                }
                log_error!("Could not read which shells an owner had: {error}");
                all.incomplete = true;
            }
        }
    }
    Ok(all)
}

pub(crate) fn key(session: &Identifier) -> String {
    hex::encode(session)
}

/// What is left in the Unix sessions of some shells.
#[derive(Debug, Default, PartialEq)]
struct Left {
    /// Known to be from there, with the servers they started for themselves.
    agents: Vec<Seen>,
    /// It may be another terminal's, so it is never signalled.
    unproven: Option<libc::pid_t>,
    /// Another owner has one of the shells, so nothing of it may be ended.
    in_use: bool,
}

/// `pane` is what the environment of everything in the session has as `MYTERM_PANE_ID`.
fn left_of(table: &Table, shells: &[Shell], pane: &str) -> Left {
    let mut left = Left::default();
    let mut buffer = argument_limit().map(|limit| vec![0; limit]).unwrap_or_default();
    let pane = format!("MYTERM_PANE_ID={pane}");
    for shell in shells {
        let seen = &shell.seen;
        if table.is_another(seen) {
            continue;
        }
        if table.parent_of(seen).is_some_and(|parent| parent > 1) {
            left.in_use = true;
            continue;
        }
        let (agents, unsure) = table.agents(seen.pid, can_come_back);
        let (ours, others): (Vec<Seen>, Vec<Seen>) = agents.into_iter().partition(|agent| {
            table.has(seen)
                || agent.started_by(shell.alive)
                || has_in_environment(agent.pid, &mut buffer, pane.as_bytes()).unwrap_or(false)
        });
        left.agents.extend(table.with_servers(seen.pid, &ours, START_WINDOW));
        // A shell that went on without its owner could start another.
        left.agents.extend(table.has(seen).then_some(*seen));
        left.unproven = left.unproven.or(others.first().or(unsure.first()).map(|other| other.pid));
    }
    left
}

/// The ones of which an agent goes on, or of which that cannot be said.
pub(crate) fn with_something_left(shells: &Shells) -> Shells {
    if shells.is_empty() {
        return Shells::new();
    }
    let table = match Table::read() {
        Ok(table) => table,
        Err(error) => {
            log_error!("Could not see which earlier agents have gone: {error}");
            return shells.clone();
        }
    };
    let goes_on = |before: &Before| {
        let left = left_of(&table, &before.shells, "");
        is_open(before) || !left.agents.is_empty() || left.unproven.is_some()
    };
    shells.iter().filter(|(_, before)| goes_on(before)).map(|(id, before)| (id.clone(), before.clone())).collect()
}

/// Whether what ran there cannot be known. It ends with the computer.
fn is_open(before: &Before) -> bool {
    before.unread.is_some_and(|unread| !started().is_ok_and(|started| unread < started))
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Leaving {
    Gone,
    Wait,
    /// Nothing may be started in its place.
    Stays(Why),
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Why {
    /// It cannot be ended.
    Goes(Option<libc::pid_t>),
    /// An agent that may be another terminal's.
    Unproven(libc::pid_t),
    /// What ran there could not be read.
    Unread,
}

/// The wait for the agents that ran in a session before, which holds its resume command back.
pub(crate) struct Leftover {
    before: Before,
    pane: String,
    since: Option<Instant>,
    next: Instant,
    last: Option<libc::c_int>,
}

impl Leftover {
    /// Nothing when nothing ran there before.
    pub(crate) fn of(before: Before, pane: String) -> Option<Self> {
        (!before.is_empty()).then(|| Self { before, pane, since: None, next: Instant::now(), last: None })
    }

    pub(crate) fn before(&self) -> &Before {
        &self.before
    }

    /// `table` has the processes of this computer once any session needed them, for the others
    /// that are looked at in the same moment.
    pub(crate) fn advance(&mut self, table: &mut Option<Table>) -> Leaving {
        let now = Instant::now();
        if now < self.next {
            return Leaving::Wait;
        }
        self.next = now + LOOK;
        let waited = now.duration_since(*self.since.get_or_insert(now));
        // Without a look nobody can say that it has gone.
        let read = match table {
            Some(_) => Ok(()),
            None => Table::read().map(|read| *table = Some(read)),
        };
        let left = match read {
            Ok(()) => table
                .as_ref()
                .map(|table| left_of(table, &self.before.shells, &self.pane))
                .unwrap_or_default(),
            Err(error) => {
                if waited < GIVE_UP {
                    return Leaving::Wait;
                }
                log_error!("Could not see whether an earlier agent has gone: {error}");
                return self.give_up(Why::Goes(None));
            }
        };
        if left.agents.is_empty() && !left.in_use && left.unproven.is_none() {
            if is_open(&self.before) {
                return self.give_up(Why::Unread);
            }
            return Leaving::Gone;
        }
        if waited >= GIVE_UP {
            return self.give_up(match (left.agents.first(), left.unproven) {
                (None, Some(other)) => Why::Unproven(other),
                (agent, _) => Why::Goes(agent.map(|agent| agent.pid)),
            });
        }
        // The system hung up their terminal when its owner went, which most leave for by themselves.
        // One that had not got as far as listening for that is told once more.
        let signal = match waited {
            waited if waited >= END => libc::SIGKILL,
            waited if waited >= ASK => libc::SIGTERM,
            _ => libc::SIGHUP,
        };
        if self.last != Some(signal) || signal == libc::SIGKILL {
            self.last = Some(signal);
            for process in left.agents.iter().filter(|process| process.is_running()) {
                // SAFETY: it is still the process that was found. One that left is no error.
                unsafe { libc::kill(process.pid, signal) };
            }
        }
        Leaving::Wait
    }

    /// A later try begins again from the start.
    fn give_up(&mut self, why: Why) -> Leaving {
        self.since = None;
        self.last = None;
        Leaving::Stays(why)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::restore::RestoreRun;
    use crate::tests::TestDirectory;
    use std::io::Read;
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};

    /// Goes on without its terminal until it is killed, as a stubborn agent would.
    #[test]
    #[ignore = "stands for an agent in the other tests"]
    fn stands_for_an_agent() {
        // SAFETY: ignoring a signal has no other effect.
        unsafe {
            libc::signal(libc::SIGHUP, libc::SIG_IGN);
            libc::signal(libc::SIGTERM, libc::SIG_IGN);
        }
        std::thread::sleep(Duration::from_secs(60));
    }

    /// A program that goes on in the Unix session of a shell that has gone.
    struct Survivor {
        shell: libc::pid_t,
        process: Seen,
        _directory: TestDirectory,
    }

    impl Survivor {
        /// This test program under that name.
        fn named(name: &str, pane: &str) -> io::Result<Self> {
            let directory = TestDirectory::new()?;
            let program = directory.0.join(name);
            std::os::unix::fs::symlink(std::env::current_exe()?, &program)?;
            let words = ["--ignored", "--exact", "leftover::tests::stands_for_an_agent"];
            Self::start(directory, &program, &words, pane)
        }

        fn start(directory: TestDirectory, program: &Path, words: &[&str], pane: &str) -> io::Result<Self> {
            let mut shell = Command::new("/bin/sh");
            shell
                .args(["-c", "\"$@\" </dev/null >/dev/null 2>&1 & echo $!", "sh"])
                .arg(program)
                .args(words)
                .env("MYTERM_PANE_ID", pane)
                .stdout(Stdio::piped());
            // SAFETY: setsid may be called between fork and exec.
            unsafe {
                shell.pre_exec(|| match libc::setsid() {
                    -1 => Err(io::Error::last_os_error()),
                    _ => Ok(()),
                });
            }
            let mut shell = shell.spawn()?;
            let mut told = String::new();
            shell.stdout.take().ok_or(io::ErrorKind::BrokenPipe)?.read_to_string(&mut told)?;
            let leader = libc::pid_t::try_from(shell.id()).map_err(io::Error::other)?;
            shell.wait()?;
            let pid = told.trim().parse().map_err(io::Error::other)?;
            // Until it has become the program, and that has set itself up.
            std::thread::sleep(Duration::from_millis(500));
            let process = Seen::now(pid).ok_or(io::ErrorKind::NotFound)?;
            Ok(Self { shell: leader, process, _directory: directory })
        }

        /// The record of a shell with that number, which was last seen at that time.
        fn before(&self, alive: u64) -> Before {
            let shell = serde_json::json!({
                "pid": self.shell, "seconds": 1, "microseconds": 0, "alive": alive,
            });
            let before = serde_json::json!({ "shells": [shell] });
            serde_json::from_value(before).unwrap_or_default()
        }
    }

    impl Drop for Survivor {
        fn drop(&mut self) {
            if self.process.is_running() {
                // SAFETY: it is still the process this test started.
                unsafe { libc::kill(self.process.pid, libc::SIGKILL) };
            }
        }
    }

    fn outcome(before: Before, pane: &str) -> io::Result<Leaving> {
        let mut leftover = Leftover::of(before, pane.into()).ok_or(io::ErrorKind::NotFound)?;
        loop {
            match leftover.advance(&mut None) {
                Leaving::Wait => std::thread::sleep(Duration::from_millis(50)),
                end => return Ok(end),
            }
        }
    }

    /// The pane's own session had emptied, and its number went to the shell of another.
    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn an_agent_of_a_later_shell_with_the_same_number_is_left_alone() -> io::Result<()> {
        let agent = Survivor::named("claude", "another")?;
        let end = outcome(agent.before(now() - 60_000_000), "pane")?;
        assert!(agent.process.is_running(), "it was ended");
        assert_eq!(end, Leaving::Stays(Why::Unproven(agent.process.pid)));
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn every_agent_that_can_come_back_is_ended_first() -> io::Result<()> {
        // By when it was there.
        for name in ["claude", "codex", "grok", "agy"] {
            let agent = Survivor::named(name, "another")?;
            assert_eq!(outcome(agent.before(now()), "pane")?, Leaving::Gone, "{name}");
            assert!(!agent.process.is_running(), "{name} goes on");
        }
        // By its terminal.
        let agent = Survivor::named("claude", "pane")?;
        assert_eq!(outcome(agent.before(0), "pane")?, Leaving::Gone);
        assert!(!agent.process.is_running());
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_program_that_was_given_an_agents_name_is_left_alone() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let file = directory.0.join("claude");
        // Without anyone writing to it, whoever reads it waits.
        assert!(Command::new("/usr/bin/mkfifo").arg(&file).status()?.success());
        let file = file.to_string_lossy().into_owned();
        let words = ["/usr/bin/tail", file.as_str()];
        let program = Survivor::start(directory, Path::new("/usr/bin/nohup"), &words, "pane")?;
        assert_eq!(outcome(program.before(now()), "pane")?, Leaving::Gone);
        assert!(program.process.is_running(), "it was ended");
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_list_that_cannot_be_read_says_that_more_may_have_run() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let saved = directory.0.join(".r.one.json");
        let mut before = Before::default();
        before.see(Seen::now(std::process::id() as libc::pid_t).ok_or(io::ErrorKind::NotFound)?);
        save(&saved, BY_OWNER, &Shells::from([("one".into(), before.clone())]))?;
        let known = load(&directory.0);
        assert!(!known.incomplete && known.shells.get("one") == Some(&before));

        let damaged = directory.0.join(".r.one-2.shells");
        std::fs::write(&damaged, "{\"two\":")?;
        let known = load(&directory.0);
        assert!(known.incomplete && known.shells.get("one") == Some(&before));
        assert_eq!(outcome(Before::unread(), "pane")?, Leaving::Stays(Why::Unread));

        // What was written before this computer started is about nothing that still runs.
        let long_ago = UNIX_EPOCH + Duration::from_secs(1);
        std::fs::File::options().write(true).open(&damaged)?.set_modified(long_ago)?;
        assert!(!load(&directory.0).incomplete);
        let unread = Before { unread: Some(1), ..Before::default() };
        assert_eq!(outcome(unread, "pane")?, Leaving::Gone);
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn what_another_owner_has_is_never_ended_and_nothing_is_started_beside_it() -> io::Result<()> {
        // Its parent is there, as the owner of a live shell is.
        let mut shell = std::process::Command::new("/bin/sleep").arg("60").spawn()?;
        let pid = libc::pid_t::try_from(shell.id()).map_err(io::Error::other)?;
        let seen = Seen::now(pid).ok_or(io::ErrorKind::NotFound)?;
        let mut before = Before::default();
        before.see(seen);
        let mut leftover = Leftover::of(before, "pane".into()).ok_or(io::ErrorKind::NotFound)?;
        let began = Instant::now();
        let end = loop {
            match leftover.advance(&mut None) {
                Leaving::Wait => std::thread::sleep(Duration::from_millis(50)),
                end => break end,
            }
        };
        assert!(matches!(end, Leaving::Stays(_)), "{end:?}");
        assert!(began.elapsed() >= GIVE_UP);
        assert!(shell.try_wait()?.is_none(), "it was ended");
        shell.kill()?;
        shell.wait()?;
        std::thread::sleep(LOOK);
        assert_eq!(leftover.advance(&mut None), Leaving::Gone);

        let mut run = RestoreRun::new("claude --resume one".into(), None, String::new());
        let restore::Effect::Notice(said) = run.blocked_by(Why::Goes(Some(pid))) else {
            return Err(io::Error::other("nothing was said"));
        };
        assert!(said.contains("claude --resume one") && said.contains(&pid.to_string()), "{said}");
        assert!(run.is_finished() && !run.has_yet_to_start());
        assert_eq!(run.state(), restore::ResumeState::Failed(restore::ResumeFailure::StillRunning));
        Ok(())
    }
}
