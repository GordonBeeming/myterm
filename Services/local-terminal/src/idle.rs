//! Whether a terminal session can be stopped and started again without anyone losing work.
//! Whatever is not known counts against it.

use crate::handoff::{argument_limit, arguments, process_ids, process_info};
use crate::ledger::Seen;
use std::collections::HashMap;
use std::ffi::{CStr, OsStr};
use std::fs::OpenOptions;
use std::io;
use std::mem::MaybeUninit;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::time::Duration;

/// How long a session must have printed nothing and been sent nothing.
pub(crate) const QUIET: Duration = Duration::from_secs(if cfg!(test) { 2 } else { 30 });
/// How long after itself an agent may still be starting the servers for its tools.
pub(crate) const START_WINDOW: Duration = Duration::from_secs(120);
const SHELLS: [&[u8]; 4] = [b"zsh", b"bash", b"fish", b"sh"];

/// Why a session stays with the owner it has.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Staying {
    Working,
    AwaitingInput,
    ProgramRunning,
    BackgroundJobs,
    /// It printed or was typed in too recently.
    RecentActivity,
    /// It may hold a line that was typed and not sent.
    InputUnknown,
    NotResumable,
    /// The agent was started with options that would be lost.
    LaunchOptions,
    /// The agent skips approvals, which it would not do when it came back.
    PermissionMode,
    /// A plugin folder the agent was started with has gone.
    PluginMissing,
    /// An agent that does not say whether it still has work in the background.
    BackgroundUnknown,
    /// It shows pictures, or more lines than can be taken along.
    ScreenIncomplete,
    FolderMissing,
    /// The updated server already has as many sessions as it can run.
    NoRoom,
    /// It could not be looked at.
    Unknown,
}

impl Staying {
    pub(crate) fn code(self) -> &'static str {
        match self {
            Self::Working => "working",
            Self::AwaitingInput => "awaitingInput",
            Self::ProgramRunning => "programRunning",
            Self::BackgroundJobs => "backgroundJobs",
            Self::RecentActivity => "recentInput",
            Self::InputUnknown => "inputUnknown",
            Self::NotResumable => "notResumable",
            Self::LaunchOptions => "launchOptions",
            Self::PermissionMode => "permissionMode",
            Self::PluginMissing => "pluginMissing",
            Self::BackgroundUnknown => "backgroundUnknown",
            Self::ScreenIncomplete => "screenIncomplete",
            Self::FolderMissing => "folderMissing",
            Self::NoRoom => "noRoom",
            Self::Unknown => "unknown",
        }
    }
}

/// What is in front of a pane's shell.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Front {
    Prompt,
    Agent,
    Program,
    /// More runs in the pane than what is in front.
    Jobs,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Report {
    Working,
    AwaitingInput,
    /// The owner names neither.
    NotBusy,
    /// The owner is too old to say, and the pane has not shown it either.
    Unknown,
}

pub(crate) struct Pane {
    pub front: Front,
    pub report: Report,
    /// The agent's resume command is saved with the run it belongs to, which is only done for an
    /// agent whose hooks report. Without that, one that is working looks like one that is not.
    pub resumable: bool,
    pub quiet_for: Duration,
    /// The pane was seen with nothing typed, at a prompt or after a turn, and nothing was sent to
    /// it since.
    pub nothing_typed: bool,
}

/// With `forced`, a person was told that a line they did not send will be lost.
pub(crate) fn judge(pane: &Pane, forced: bool) -> Result<(), Staying> {
    // With nothing but the shell in the pane, what is said of an agent is about one that has gone.
    if pane.front != Front::Prompt {
        match pane.report {
            Report::Working => return Err(Staying::Working),
            Report::AwaitingInput => return Err(Staying::AwaitingInput),
            Report::NotBusy | Report::Unknown => {}
        }
    }
    match pane.front {
        Front::Program => return Err(Staying::ProgramRunning),
        Front::Jobs => return Err(Staying::BackgroundJobs),
        Front::Agent if pane.report == Report::Unknown => return Err(Staying::Unknown),
        Front::Agent if !pane.resumable => return Err(Staying::NotResumable),
        Front::Agent | Front::Prompt => {}
    }
    if forced {
        return Ok(());
    }
    if !pane.nothing_typed {
        return Err(Staying::InputUnknown);
    }
    if pane.quiet_for < QUIET {
        return Err(Staying::RecentActivity);
    }
    Ok(())
}

struct Process {
    parent: u32,
    group: u32,
    session: libc::pid_t,
    seen: Seen,
}

/// The processes of this computer at one moment.
pub(crate) struct Table(HashMap<libc::pid_t, Process>);

impl Table {
    pub(crate) fn read() -> io::Result<Self> {
        let mut table = HashMap::new();
        for pid in process_ids()? {
            let (Some(info), Some(seen)) = (process_info(pid), Seen::now(pid)) else {
                continue;
            };
            // SAFETY: getsid has no preconditions.
            let session = unsafe { libc::getsid(pid) };
            let process = Process {
                parent: info.pbi_ppid,
                group: info.pbi_pgid,
                session,
                seen,
            };
            table.insert(pid, process);
        }
        Ok(Self(table))
    }

    /// Whether the number belongs to a later process by now.
    pub(crate) fn is_another(&self, seen: &Seen) -> bool {
        self.0.get(&seen.pid).is_some_and(|process| process.seen != *seen)
    }

    /// Nothing for one that has gone.
    pub(crate) fn parent_of(&self, seen: &Seen) -> Option<u32> {
        self.0.get(&seen.pid).map(|process| process.parent)
    }

    /// Everything that runs in the pane of `shell`, however it was started and whoever is its
    /// parent now.
    pub(crate) fn pane(&self, shell: libc::pid_t) -> Vec<Seen> {
        self.0
            .values()
            .filter(|process| process.session == shell || self.is_below(process, shell))
            .map(|process| process.seen)
            .collect()
    }

    /// The shell of a pane and the agents in it, with the servers they started for themselves:
    /// what must not run twice. Anything else there was given its own life by someone.
    pub(crate) fn shell_and_agents(
        &self,
        shell: libc::pid_t,
        window: Duration,
        is_agent: impl Fn(&[&[u8]]) -> bool,
    ) -> Vec<Seen> {
        let mut all = self.with_servers(shell, &self.agents(shell, is_agent).0, window);
        all.extend(self.0.get(&shell).map(|process| process.seen).filter(|shell| !all.contains(shell)));
        all
    }

    /// The agents in the pane of `shell`, and what cannot be told for one, which is so for a moment
    /// while a process becomes another program.
    pub(crate) fn agents(
        &self,
        shell: libc::pid_t,
        is_agent: impl Fn(&[&[u8]]) -> bool,
    ) -> (Vec<Seen>, Vec<Seen>) {
        let (mut agents, mut unsure) = (Vec::new(), Vec::new());
        let mut buffer = argument_limit().map(|limit| vec![0; limit]).unwrap_or_default();
        for seen in self.pane(shell) {
            match arguments(seen.pid, &mut buffer) {
                Ok(words) if is_agent(&words) => agents.push(seen),
                Ok(_) => {}
                Err(_) if seen.is_running() => unsure.push(seen),
                Err(_) => {}
            }
        }
        (agents, unsure)
    }

    /// Those agents, and the servers they started for themselves.
    pub(crate) fn with_servers(&self, shell: libc::pid_t, agents: &[Seen], window: Duration) -> Vec<Seen> {
        let agents: Vec<&Process> = agents.iter().filter_map(|seen| self.0.get(&seen.pid)).collect();
        let mut pane = self.pane(shell);
        pane.retain(|seen| {
            agents.iter().any(|agent| agent.seen.pid == seen.pid || self.belongs_to(seen, agent, window))
        });
        pane
    }

    pub(crate) fn has(&self, seen: &Seen) -> bool {
        self.0.get(&seen.pid).is_some_and(|process| process.seen == *seen)
    }

    fn is_below(&self, process: &Process, shell: libc::pid_t) -> bool {
        let mut parent = process.parent;
        // Bounded, because parents read one by one can form a loop.
        for _ in 0..self.0.len() {
            let Ok(pid) = libc::pid_t::try_from(parent) else {
                return false;
            };
            if pid == shell {
                return true;
            }
            match self.0.get(&pid) {
                Some(above) if pid > 1 => parent = above.parent,
                _ => return false,
            }
        }
        false
    }

    pub(crate) fn front(
        &self,
        shell: libc::pid_t,
        window: Duration,
        is_agent: impl Fn(&[&[u8]]) -> bool,
    ) -> io::Result<Front> {
        self.front_and_agent(shell, window, is_agent).map(|(front, _)| front)
    }

    /// Whether anything in front of the shell is one of `these`, by its arguments.
    pub(crate) fn has_in_front(&self, shell: libc::pid_t, these: impl Fn(&[&[u8]]) -> bool) -> bool {
        let (Some(info), Ok(limit)) = (process_info(shell), argument_limit()) else {
            return false;
        };
        let mut buffer = vec![0; limit];
        self.0
            .values()
            .filter(|process| process.group == info.e_tpgid)
            .any(|process| arguments(process.seen.pid, &mut buffer).is_ok_and(|words| these(&words)))
    }

    /// What is in front, and the agent there if one is.
    ///
    /// `is_agent` tells an agent by its arguments. The servers an agent starts for itself count as
    /// part of it when they started within `window` of it.
    pub(crate) fn front_and_agent(
        &self,
        shell: libc::pid_t,
        window: Duration,
        is_agent: impl Fn(&[&[u8]]) -> bool,
    ) -> io::Result<(Front, Option<Seen>)> {
        let gone = || io::Error::new(io::ErrorKind::NotFound, "The terminal's shell has gone");
        let info = process_info(shell).ok_or_else(gone)?;
        let own = self.0.get(&shell).ok_or_else(gone)?;
        let mut buffer = vec![0; argument_limit()?];
        let foreground = info.e_tpgid;
        let pane = self.pane(shell);
        if foreground == own.group {
            // The shell's process can have become another program without changing its number.
            let words = arguments(shell, &mut buffer)?;
            let name = words.first().and_then(|name| name.rsplit(|byte| *byte == b'/').next());
            // A login shell is started with a dash before its name.
            let name = name.map(|name| name.strip_prefix(b"-").unwrap_or(name));
            if !name.is_some_and(|name| SHELLS.contains(&name)) {
                return Ok((Front::Program, None));
            }
            let front = match pane.len() {
                1 if reads_a_line_itself(info.e_tdev).unwrap_or(false) => Front::Prompt,
                // A loop or a `read` runs in the shell's own process.
                1 => Front::Program,
                _ => Front::Jobs,
            };
            return Ok((front, None));
        }
        // Wrappers each run one thing, and the last agent among them is the one that works.
        let mut above = vec![shell];
        let mut agent: Option<&Process> = None;
        let mut parent = shell;
        while let Some(process) = self.only_child(parent, foreground) {
            let pid = process.seen.pid;
            if arguments(pid, &mut buffer).is_ok_and(|words| is_agent(&words)) {
                if agent.is_some_and(|outer| !process.seen.started_with(&outer.seen, window)) {
                    return Ok((Front::Jobs, None));
                }
                agent = Some(process);
            }
            above.push(pid);
            parent = pid;
            // Two processes that read as each other's parent would never end.
            if above.len() > self.0.len() {
                return Ok((Front::Jobs, None));
            }
        }
        let Some(agent) = agent else {
            // It may be an agent beside something else, which is not only a program.
            let beside = pane.iter().any(|seen| {
                seen.pid != shell
                    && arguments(seen.pid, &mut buffer).is_ok_and(|words| is_agent(&words))
            });
            return Ok((if beside { Front::Jobs } else { Front::Program }, None));
        };
        if let Some(index) = above.iter().position(|pid| *pid == agent.seen.pid) {
            above.truncate(index + 1);
        }
        let all_its_own = pane
            .iter()
            .filter(|seen| !above.contains(&seen.pid))
            .all(|seen| self.belongs_to(seen, agent, window));
        let front = if all_its_own { Front::Agent } else { Front::Jobs };
        Ok((front, Some(agent.seen)))
    }

    fn only_child(&self, parent: libc::pid_t, group: u32) -> Option<&Process> {
        let mut children = self.0.values().filter(|process| {
            process.group == group && u32::try_from(parent) == Ok(process.parent)
        });
        children.next().filter(|_| children.next().is_none())
    }

    /// Whether a process is one of the servers an agent runs for its tools, and not work it was
    /// asked to do. Claude Code and Codex both start those servers with themselves and in their own
    /// Unix session, and give every command they run a session of its own. A command can share the
    /// start time, and a server started late can hold work, so all of it must agree.
    fn belongs_to(&self, seen: &Seen, agent: &Process, window: Duration) -> bool {
        self.0.get(&seen.pid).is_some_and(|process| {
            process.session == agent.session
                && self.is_below(process, agent.seen.pid)
                && seen.started_with(&agent.seen, window)
        }) && listens(seen.pid).is_ok_and(|listens| !listens)
    }
}

unsafe extern "C" {
    /// The libc crate declares only the one that is not safe to call from two threads.
    fn devname_r(
        device: libc::dev_t,
        kind: libc::mode_t,
        name: *mut libc::c_char,
        size: libc::c_int,
    ) -> *mut libc::c_char;
}

/// Whether what has this terminal edits the line itself, as shells do at their prompt and only
/// there: they take the terminal's own editing and echo away, and give them back to what they run.
fn reads_a_line_itself(terminal: u32) -> io::Result<bool> {
    let device = libc::dev_t::try_from(terminal).map_err(io::Error::other)?;
    let mut name = [0_u8; 128];
    // SAFETY: the buffer is writable for the size passed.
    let found = unsafe {
        devname_r(device, libc::S_IFCHR, name.as_mut_ptr().cast(), name.len() as libc::c_int)
    };
    if found.is_null() {
        return Err(io::ErrorKind::NotFound.into());
    }
    let name = CStr::from_bytes_until_nul(&name).map_err(io::Error::other)?;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOCTTY | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(Path::new("/dev").join(OsStr::from_bytes(name.to_bytes())))?;
    if file.metadata()?.rdev() != u64::from(terminal) {
        return Err(io::Error::other("The terminal's device is another one"));
    }
    let mut mode = MaybeUninit::<libc::termios>::uninit();
    // SAFETY: the call fills the structure when it succeeds, and it is read only then.
    let mode = unsafe {
        if libc::tcgetattr(file.as_raw_fd(), mode.as_mut_ptr()) != 0 {
            return Err(io::Error::last_os_error());
        }
        mode.assume_init()
    };
    Ok(mode.c_lflag & (libc::ICANON | libc::ECHO) == 0)
}

/// Where the kernel's `struct socket_fdinfo` keeps what is read here. The libc crate has no
/// declaration of it, and the layout is the same on both processors.
mod socket_layout {
    pub const SIZE: usize = 792;
    pub const OPTIONS: usize = 188;
    pub const KIND: usize = 256;
    pub const REMOTE_PORT: usize = 264;
    pub const LOCAL_PORT: usize = 268;
    pub const FLAVOR: libc::c_int = 3;
    pub const KIND_INTERNET: i32 = 1;
    pub const KIND_TCP: i32 = 2;
}

/// Whether anything can reach the process through a network port of its own.
fn listens(pid: libc::pid_t) -> io::Result<bool> {
    let entry = std::mem::size_of::<libc::proc_fdinfo>();
    let mut descriptors = vec![0_u8; entry * 256];
    let read = loop {
        let size = libc::c_int::try_from(descriptors.len()).map_err(io::Error::other)?;
        // SAFETY: the buffer is writable for `size` bytes.
        let read = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, descriptors.as_mut_ptr().cast(), size)
        };
        let read = usize::try_from(read).map_err(io::Error::other)?;
        if read == 0 {
            return Err(io::Error::last_os_error());
        }
        // A full buffer may have left some out.
        if read < descriptors.len() {
            break read;
        }
        descriptors.resize(descriptors.len() * 2, 0);
    };
    for descriptor in descriptors[..read].chunks_exact(entry) {
        // SAFETY: the kernel wrote a whole entry, which has no invalid values.
        let descriptor: libc::proc_fdinfo =
            unsafe { std::ptr::read_unaligned(descriptor.as_ptr().cast()) };
        if descriptor.proc_fdtype == libc::PROX_FDTYPE_SOCKET as u32
            && socket_listens(pid, descriptor.proc_fd)?
        {
            return Ok(true);
        }
    }
    Ok(false)
}

fn socket_listens(pid: libc::pid_t, descriptor: i32) -> io::Result<bool> {
    let mut info = [0_u8; socket_layout::SIZE];
    // SAFETY: the buffer is writable for its whole size.
    let read = unsafe {
        libc::proc_pidfdinfo(
            pid,
            descriptor,
            socket_layout::FLAVOR,
            info.as_mut_ptr().cast(),
            socket_layout::SIZE as libc::c_int,
        )
    };
    if read <= 0 {
        let error = io::Error::last_os_error();
        // Closed since the list was read.
        return if error.raw_os_error() == Some(libc::EBADF) { Ok(false) } else { Err(error) };
    }
    if usize::try_from(read) != Ok(socket_layout::SIZE) {
        return Err(io::Error::other("This macOS describes sockets differently"));
    }
    let number = |at: usize| {
        info[at..]
            .first_chunk::<4>()
            .map_or(0, |bytes| i32::from_ne_bytes(*bytes))
    };
    let options = info[socket_layout::OPTIONS..]
        .first_chunk::<2>()
        .map_or(0, |bytes| i16::from_ne_bytes(*bytes));
    Ok(match number(socket_layout::KIND) {
        socket_layout::KIND_TCP => i32::from(options) & libc::SO_ACCEPTCONN != 0,
        // Without a connection, anyone may send to it.
        socket_layout::KIND_INTERNET => {
            number(socket_layout::LOCAL_PORT) != 0 && number(socket_layout::REMOTE_PORT) == 0
        }
        _ => false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::{LaunchOptions, Session, Shell};
    use std::io::{Read, Write};
    use std::time::Instant;

    fn idle(front: Front) -> Pane {
        Pane {
            front,
            report: Report::NotBusy,
            resumable: true,
            quiet_for: QUIET,
            nothing_typed: true,
        }
    }

    #[test]
    fn only_a_pane_with_nothing_to_lose_may_go() {
        assert_eq!(judge(&idle(Front::Agent), false), Ok(()));
        assert_eq!(judge(&Pane { resumable: false, ..idle(Front::Prompt) }, false), Ok(()));
        // Only the shell is there, whatever was last said of an agent.
        for report in [Report::Working, Report::AwaitingInput, Report::Unknown] {
            assert_eq!(judge(&Pane { report, ..idle(Front::Prompt) }, false), Ok(()));
        }
        let stays = [
            (Pane { report: Report::Working, ..idle(Front::Agent) }, Staying::Working),
            (Pane { report: Report::AwaitingInput, ..idle(Front::Agent) }, Staying::AwaitingInput),
            (Pane { report: Report::Unknown, ..idle(Front::Agent) }, Staying::Unknown),
            (idle(Front::Program), Staying::ProgramRunning),
            (idle(Front::Jobs), Staying::BackgroundJobs),
            (Pane { resumable: false, ..idle(Front::Agent) }, Staying::NotResumable),
            (Pane { nothing_typed: false, ..idle(Front::Prompt) }, Staying::InputUnknown),
            (
                Pane { quiet_for: QUIET - Duration::from_millis(1), ..idle(Front::Prompt) },
                Staying::RecentActivity,
            ),
        ];
        for (pane, reason) in stays {
            assert_eq!(judge(&pane, false), Err(reason));
            let given_up = matches!(reason, Staying::InputUnknown | Staying::RecentActivity);
            assert_eq!(judge(&pane, true), if given_up { Ok(()) } else { Err(reason) });
        }
    }

    /// `sleep 71` and a script that is told it is one stand in for an agent.
    fn stand_in(words: &[&[u8]]) -> bool {
        let sleeps = words.first().is_some_and(|name| name.ends_with(b"sleep"));
        (sleeps && words.get(1) == Some(&&b"71"[..])) || words.last() == Some(&&b"stand-in"[..])
    }

    /// An agent that starts three servers for its tools, one of them through another process, and
    /// then does `more`. The servers keep the arguments of a fork, so they are renamed.
    fn agent_with_servers(more: &str) -> String {
        format!(
            "/usr/bin/perl -MPOSIX -MIO::Socket::INET -e '\
             sub run {{ my $do = shift; return if fork; $do->() if $do; exec \"sleep\", \"90\" }} \
             sub hold {{ my $do = shift; return if fork; $do->(); sleep 90; exit }} \
             run() for 1..2; hold(sub {{ run() }}); {more} sleep 90 while 1' stand-in\n"
        )
    }

    fn settles_at(
        pane: &mut Session,
        line: &str,
        wanted: Front,
        window: Duration,
        count: usize,
    ) -> io::Result<()> {
        pane.master.write_all(line.as_bytes())?;
        let shell = libc::pid_t::try_from(pane.child.id()).map_err(io::Error::other)?;
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut output = [0; 4096];
        loop {
            // Unread output would stop the shell. There may be none.
            let _ = pane.master.read(&mut output);
            let table = Table::read()?;
            let found = table.front(shell, window, stand_in);
            // Until all of them run, it may be the right answer for a simpler pane.
            let complete = table.pane(shell).len() == count;
            if complete && matches!(&found, Ok(front) if *front == wanted) {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(io::Error::other(format!("{line:?}: {found:?}, not {wanted:?}")));
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    #[test]
    #[cfg_attr(not(feature = "slow-tests"), ignore = "slow: run script/test_server_slow.sh")]
    fn what_runs_in_a_real_pane_is_told_apart() -> io::Result<()> {
        let long = START_WINDOW;
        let short = Duration::from_millis(1500);
        let port = |kind: &str| {
            format!("hold(sub {{ $s = IO::Socket::INET->new(LocalAddr => \"127.0.0.1\", {kind}) }});")
        };
        let servers = agent_with_servers("");
        let with_job = agent_with_servers("run(sub { setsid() });");
        let with_tcp = agent_with_servers(&port("Listen => 1"));
        let with_udp = agent_with_servers(&port("Proto => \"udp\", LocalPort => 0"));
        let with_late = agent_with_servers("sleep 3; run();");
        let cases = [
            (servers.as_str(), Front::Agent, long, 6),
            // A command has a session of its own, however early it was started.
            (with_job.as_str(), Front::Jobs, long, 7),
            (with_tcp.as_str(), Front::Jobs, long, 7),
            (with_udp.as_str(), Front::Jobs, long, 7),
            // A server that was started again may be in the middle of something.
            (with_late.as_str(), Front::Jobs, short, 7),
            (with_late.as_str(), Front::Agent, long, 7),
            ("\n", Front::Prompt, long, 1),
            ("echo half", Front::Prompt, long, 1),
            // These run in the shell's own process.
            ("while :; do :; done\n", Front::Program, long, 1),
            ("while read -r line; do :; done\n", Front::Program, long, 1),
            // The shell here is bash, which takes -n; it stays echoing, unlike a line editor.
            ("read -n 1\n", Front::Program, long, 1),
            ("sleep 71\n", Front::Agent, long, 2),
            ("/bin/sh -c 'sleep 71; true'\n", Front::Agent, long, 3),
            ("sleep 72\n", Front::Program, long, 2),
            ("sleep 72 &\n", Front::Jobs, long, 2),
            ("sleep 72 & sleep 71\n", Front::Jobs, long, 3),
            ("(sleep 72 &) ; sleep 71\n", Front::Jobs, long, 3),
        ];
        for (line, wanted, window, count) in cases {
            let mut pane = Shell::for_test().start(LaunchOptions::default())?;
            let result = settles_at(&mut pane, line, wanted, window, count);
            let shell = libc::pid_t::try_from(pane.child.id()).map_err(io::Error::other)?;
            let processes = Table::read()?.pane(shell);
            let mut stopping = pane.begin_stop();
            while !stopping.reaped() {
                std::thread::sleep(Duration::from_millis(10));
            }
            for process in processes.iter().filter(|process| process.is_running()) {
                // SAFETY: it was started by this test and has not been replaced.
                unsafe { libc::kill(process.pid, libc::SIGKILL) };
            }
            result?;
        }
        Ok(())
    }
}
