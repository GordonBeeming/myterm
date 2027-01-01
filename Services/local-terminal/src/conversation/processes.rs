//! What the system says about another conversation host: what its agents run, who is connected to
//! it, and who has a log open. Releases that cannot be asked have to be looked at from outside.
//! Whatever cannot be read is an error, which callers take as a reason to leave things alone.

use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::{self, Read, Seek, SeekFrom};
use std::mem::{size_of, size_of_val};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use super::process::{end_group, signal_group};
use crate::process_end::group_runs;

/// How long after itself an agent may still be starting the servers for its tools.
const START_WINDOW: Duration = Duration::from_secs(120);
const CONVERSATION: &[u8] = b"MYTERM_CONVERSATION_ID=";
/// The end of a transcript, which has to hold its last line.
const LAST_LINE: u64 = 1024 * 1024;
/// How long a process may be unreadable before that counts as not knowing.
const UNREADABLE: Duration = Duration::from_secs(1);
/// How often left agents are looked for before giving up on a conversation.
const LOOKS: usize = 5;
/// How long an agent that was left behind gets to end by itself, and then to be gone.
const ASKED_TO_END: Duration = Duration::from_secs(2);
const TOLD_TO_END: Duration = Duration::from_secs(5);

fn check(result: libc::c_int) -> io::Result<usize> {
    usize::try_from(result).map_err(|_| io::Error::last_os_error())
}

#[derive(Clone, Copy)]
struct Process {
    parent: u32,
    session: libc::pid_t,
    group: u32,
    user: libc::uid_t,
    started: Duration,
}

/// A process and when it started, which tells it from a later one that got its number.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Started {
    pub pid: libc::pid_t,
    /// In microseconds since 1970.
    pub at: u64,
}

impl Started {
    /// Nothing if it does not run any more.
    pub fn of(pid: libc::pid_t) -> Option<Self> {
        let info = info(pid)?;
        let at = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec;
        Some(Self { pid, at })
    }
}

fn info(pid: libc::pid_t) -> Option<libc::proc_bsdinfo> {
    // SAFETY: the struct is plain data that the kernel fills, and the size passed is its size.
    unsafe {
        let mut info: libc::proc_bsdinfo = std::mem::zeroed();
        let size = size_of::<libc::proc_bsdinfo>() as libc::c_int;
        let written =
            libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size);
        (written == size && info.pbi_status != libc::SZOMB).then_some(info)
    }
}

/// Every process this account can see.
fn table() -> io::Result<HashMap<libc::pid_t, Process>> {
    let mut pids: Vec<libc::pid_t> = vec![0; 4096];
    let count = loop {
        let size = libc::c_int::try_from(size_of_val(pids.as_slice())).map_err(io::Error::other)?;
        // SAFETY: the buffer is `size` bytes long.
        let count = check(unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), size) })?;
        // A full buffer may have left some out.
        if count < pids.len() {
            break count;
        }
        pids.resize(pids.len() * 2, 0);
    };
    Ok(pids[..count]
        .iter()
        .filter_map(|&pid| {
            let info = info(pid).filter(|_| pid > 0)?;
            let process = Process {
                parent: info.pbi_ppid,
                // SAFETY: getsid has no preconditions.
                session: unsafe { libc::getsid(pid) },
                group: info.pbi_pgid,
                user: info.pbi_uid,
                started: Duration::from_secs(info.pbi_start_tvsec)
                    + Duration::from_micros(info.pbi_start_tvusec),
            };
            Some((pid, process))
        })
        .collect())
}

/// What a process was started with, or nothing if it has ended.
fn words(pid: libc::pid_t) -> io::Result<Option<(Words, Words)>> {
    retried(|| started_with(pid), || info(pid).is_some())
}

/// One that is being replaced by another program, or is ending, cannot be read for a moment.
fn retried<T>(
    mut read: impl FnMut() -> io::Result<T>,
    mut is_there: impl FnMut() -> bool,
) -> io::Result<Option<T>> {
    let deadline = Instant::now() + UNREADABLE;
    loop {
        match read() {
            Ok(words) => return Ok(Some(words)),
            Err(_) if !is_there() => return Ok(None),
            Err(error) if Instant::now() >= deadline => return Err(error),
            Err(_) => std::thread::sleep(Duration::from_millis(5)),
        }
    }
}

type Words = Vec<Vec<u8>>;

/// The arguments and the environment a process was started with.
fn started_with(pid: libc::pid_t) -> io::Result<(Words, Words)> {
    let mut limit: libc::c_int = 0;
    let mut size = size_of_val(&limit);
    let mut name = [libc::CTL_KERN, libc::KERN_ARGMAX];
    // SAFETY: the option writes at most `size` bytes into `limit`.
    check(unsafe {
        libc::sysctl(
            name.as_mut_ptr(),
            2,
            (&raw mut limit).cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    })?;
    let mut buffer = vec![0_u8; usize::try_from(limit).map_err(io::Error::other)?];
    let mut size = buffer.len();
    let mut name = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    // SAFETY: the option writes at most `size` bytes into the buffer.
    check(unsafe {
        libc::sysctl(
            name.as_mut_ptr(),
            3,
            buffer.as_mut_ptr().cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    })?;
    let unreadable = || io::Error::other("A process's arguments could not be read");
    let (count, rest) = buffer
        .get(..size)
        .and_then(|bytes| bytes.split_first_chunk::<4>())
        .ok_or_else(unreadable)?;
    let count = usize::try_from(i32::from_ne_bytes(*count)).map_err(|_| unreadable())?;
    // The program's path comes first, padded with zeros, then the arguments.
    let program = rest.iter().position(|byte| *byte == 0).ok_or_else(unreadable)?;
    let rest = &rest[program..];
    let start = rest.iter().position(|byte| *byte != 0).ok_or_else(unreadable)?;
    let mut words = rest[start..].split(|byte| *byte == 0).map(<[u8]>::to_vec);
    let arguments = words.by_ref().take(count).collect();
    Ok((arguments, words.filter(|entry| !entry.is_empty()).collect()))
}

fn value<'a>(environment: &'a [Vec<u8>], name: &[u8]) -> Option<&'a [u8]> {
    environment.iter().find_map(|entry| entry.strip_prefix(name))
}

/// Ends the agent that a host which has gone left running for a conversation, with everything in its
/// process group, as its own host would have. `known` is what that host recorded of it; an agent is
/// also found by the conversation it was started for, because a release may have recorded nothing.
/// An error means that one may still run.
pub fn end_agents(conversation: &str, known: Option<Started>) -> io::Result<()> {
    // Looked for again until there is none: what was found may have ended by itself, and its
    // number may be another process's by the time it would be signalled.
    for _ in 0..LOOKS {
        let found = left_agents(conversation, known)?;
        if found.is_empty() {
            return Ok(());
        }
        for (group, member) in found {
            if Started::of(member.pid) == Some(member) {
                end(group)?;
            }
        }
    }
    Err(io::Error::other("agents keep being started for the conversation"))
}

/// The process groups of such agents, each with the process that tells whose it is.
fn left_agents(
    conversation: &str,
    known: Option<Started>,
) -> io::Result<BTreeMap<libc::pid_t, Started>> {
    let mut groups = BTreeMap::new();
    if let Some(known) = known.filter(|known| Started::of(known.pid) == Some(*known)) {
        groups.insert(known.pid, known);
    }
    // SAFETY: getuid has no preconditions.
    let user = unsafe { libc::getuid() };
    for (pid, process) in table()? {
        let group = libc::pid_t::try_from(process.group).map_err(io::Error::other)?;
        // A host gives an agent a group and not a session of its own. What an agent runs as a
        // command has both, and outlives it.
        if process.user != user || group <= 1 || process.session == group || groups.contains_key(&group)
        {
            continue;
        }
        // Nothing if it ended since the list was read.
        let Some(member) = Started::of(pid) else {
            continue;
        };
        let Some((arguments, environment)) = words(pid)? else {
            continue;
        };
        // The system hides the environment of its own programs, and no agent is one of those.
        let is_for_it = value(&environment, CONVERSATION) == Some(conversation.as_bytes());
        if is_for_it && (is_agent(&arguments) || known.is_some_and(|known| known.pid == group)) {
            groups.insert(group, member);
        }
    }
    Ok(groups)
}

/// What an agent started outside its own group: for each process group, everything in it.
pub type Commands = BTreeMap<libc::pid_t, Vec<Started>>;

/// The commands of an agent, which have a session of their own and outlive it. Something that has
/// detached itself is no longer below the agent and is left alone, as closing a terminal leaves it.
pub fn commands_of(agent: Started) -> io::Result<Commands> {
    let mut groups = Commands::new();
    if Started::of(agent.pid) != Some(agent) {
        return Ok(groups);
    }
    let table = table()?;
    let Some(own) = table.get(&agent.pid).map(|process| process.session) else {
        return Ok(groups);
    };
    // SAFETY: getuid has no preconditions.
    let user = unsafe { libc::getuid() };
    for (&pid, process) in &table {
        let group = libc::pid_t::try_from(process.group).map_err(io::Error::other)?;
        // The host and every agent share one session, and there a process can join another agent's
        // group. Nothing can join a group of a session it was not started in.
        if process.session == own || process.user != user || group <= 1 {
            continue;
        }
        let began_below = table
            .get(&process.session)
            .is_some_and(|leader| is_below(&table, leader, agent.pid));
        if began_below || is_below(&table, process, agent.pid) {
            // Nothing if it ended since the list was read.
            groups.entry(group).or_default().extend(Started::of(pid));
        }
    }
    Ok(groups)
}

/// Ends what `commands_of` found, and leaves in it whatever may still run.
pub fn end_commands(commands: &mut Commands) -> io::Result<()> {
    let mut outcome = Ok(());
    commands.retain(|&group, members| {
        // The number may be another group's by now, unless something of it is still in it.
        let is_there = members.iter().any(|member| {
            // SAFETY: getpgid has no preconditions.
            Started::of(member.pid) == Some(*member) && unsafe { libc::getpgid(member.pid) } == group
        });
        if !is_there {
            return false;
        }
        match end(group) {
            Ok(()) => false,
            Err(error) => {
                outcome = Err(error);
                true
            }
        }
    });
    outcome
}

/// How the server starts agents for a conversation.
fn is_agent(arguments: &[Vec<u8>]) -> bool {
    arguments
        .iter()
        .any(|argument| argument == b"stream-json" || argument == b"app-server")
        || matches!(arguments, [.., agent, leader, stdio]
            if agent == b"agent" && leader == b"--no-leader" && stdio == b"stdio")
}

fn end(group: libc::pid_t) -> io::Result<()> {
    let signal = |signal| {
        // SAFETY: signalling a process group has no memory effects.
        check(unsafe { libc::killpg(group, signal) }).map(|_| ())
    };
    if signal(libc::SIGTERM).is_ok() {
        let deadline = Instant::now() + ASKED_TO_END;
        while group_runs(group) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    end_group(group, || signal_group(group), TOLD_TO_END)
}

/// Whether stopping the conversation's agent would end anything besides the agent itself: a
/// command or a server left running, or a subagent or teammate, which run inside the agent and
/// are known only from what it writes. `session` is the agent's own id for the conversation.
pub fn has_more_running(
    host: libc::pid_t,
    conversation: &str,
    session: Option<&str>,
) -> io::Result<bool> {
    let table = table()?;
    let children = table
        .iter()
        .filter(|(_, process)| u32::try_from(host) == Ok(process.parent));
    for (&pid, agent) in children {
        // Nothing if it ended since the list was read.
        let Some((_, environment)) = words(pid)? else {
            continue;
        };
        // The system hides the environment of its own programs. Without it, whose agent this is
        // cannot be known.
        if environment.is_empty() {
            return Ok(true);
        }
        if value(&environment, CONVERSATION) != Some(conversation.as_bytes()) {
            continue;
        }
        for (&other, process) in &table {
            if other != pid
                && is_below(&table, process, pid)
                && !is_tool_server(other, process, agent)?
            {
                return Ok(true);
            }
        }
        if let Some(session) = session {
            if has_helpers(&environment, session)? {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

fn is_below(
    table: &HashMap<libc::pid_t, Process>,
    process: &Process,
    ancestor: libc::pid_t,
) -> bool {
    let mut parent = process.parent;
    // Bounded, because parents read one by one can form a loop.
    for _ in 0..table.len() {
        match libc::pid_t::try_from(parent) {
            Ok(pid) if pid == ancestor => return true,
            Ok(pid) if pid > 1 => match table.get(&pid) {
                Some(above) => parent = above.parent,
                None => return false,
            },
            _ => return false,
        }
    }
    false
}

/// Claude Code and Codex start the servers for their tools with themselves and in their own Unix
/// session, and give every command they run a session of its own.
fn is_tool_server(pid: libc::pid_t, process: &Process, agent: &Process) -> io::Result<bool> {
    let with_it = process
        .started
        .checked_sub(agent.started)
        .is_some_and(|after| after <= START_WINDOW);
    if process.session != agent.session || !with_it {
        return Ok(false);
    }
    match sockets(pid) {
        Ok(sockets) => Ok(!sockets.iter().any(Socket::listens)),
        // Gone since, so there is nothing of it to lose.
        Err(_) if info(pid).is_none() => Ok(true),
        Err(error) => Err(error),
    }
}

/// Whether Claude Code has a subagent that has not finished, or a team, for this session. Both
/// stay quiet for minutes at a time while they work.
fn has_helpers(environment: &[Vec<u8>], session: &str) -> io::Result<bool> {
    use std::os::unix::ffi::OsStrExt;
    let path = |bytes: &[u8]| PathBuf::from(std::ffi::OsStr::from_bytes(bytes));
    let Some(home) = value(environment, b"CLAUDE_CONFIG_DIR=")
        .map(path)
        .or_else(|| value(environment, b"HOME=").map(|home| path(home).join(".claude")))
    else {
        return Ok(true);
    };
    for project in entries(&home.join("projects"))? {
        for transcript in entries(&project.join(session).join("subagents"))? {
            if transcript.extension().is_some_and(|end| end == "jsonl") && !finished(&transcript)? {
                return Ok(true);
            }
        }
    }
    for team in entries(&home.join("teams"))? {
        let text = match fs::read(team.join("config.json")) {
            Ok(text) => text,
            Err(error) if is_absent(&error) => continue,
            Err(error) => return Err(error),
        };
        let team: Value = serde_json::from_slice(&text).map_err(io::Error::other)?;
        let members = team["members"].as_array().map_or(0, Vec::len);
        if team["leadSessionId"] == session && members > 1 {
            return Ok(true);
        }
    }
    Ok(false)
}

fn is_absent(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
    )
}

fn entries(folder: &Path) -> io::Result<Vec<PathBuf>> {
    match fs::read_dir(folder) {
        Ok(entries) => entries.map(|entry| entry.map(|entry| entry.path())).collect(),
        Err(error) if is_absent(&error) => Ok(Vec::new()),
        Err(error) => Err(error),
    }
}

/// Whether the last thing in a subagent's transcript is its answer. Cut off, it reads as still
/// working, and then the conversation waits until its host ends the agent for being idle.
fn finished(transcript: &Path) -> io::Result<bool> {
    let mut file = fs::File::open(transcript)?;
    let length = file.metadata()?.len();
    file.seek(SeekFrom::Start(length.saturating_sub(LAST_LINE)))?;
    let mut end = Vec::new();
    file.take(LAST_LINE).read_to_end(&mut end)?;
    let last = end
        .split(|byte| *byte == b'\n')
        .rfind(|line| !line.is_empty());
    let Some(Ok(last)) = last.map(serde_json::from_slice::<Value>) else {
        return Ok(false);
    };
    Ok(last["type"] == "assistant" && last["message"]["stop_reason"] == "end_turn")
}

/// Where the kernel's `struct socket_fdinfo` keeps what is read here. The libc crate has no
/// declaration of it, and the layout is the same on both processors.
mod layout {
    pub const SIZE: usize = 792;
    pub const FLAVOR: libc::c_int = 3;
    pub const IDENTITY: usize = 160;
    pub const OPTIONS: usize = 188;
    pub const KIND: usize = 256;
    pub const REMOTE_PORT: usize = 264;
    pub const LOCAL_PORT: usize = 268;
    pub const PEER: usize = 264;
    pub const ADDRESS: usize = 282;
    pub const ADDRESS_LENGTH: usize = 104;
    pub const KIND_INTERNET: i32 = 1;
    pub const KIND_TCP: i32 = 2;
    pub const KIND_LOCAL: i32 = 3;
}

struct Socket([u8; layout::SIZE]);

impl Socket {
    fn bytes<const N: usize>(&self, at: usize) -> [u8; N] {
        self.0[at..].first_chunk::<N>().copied().unwrap_or([0; N])
    }

    fn kind(&self) -> i32 {
        i32::from_ne_bytes(self.bytes(layout::KIND))
    }

    fn identity(&self) -> u64 {
        u64::from_ne_bytes(self.bytes(layout::IDENTITY))
    }

    /// The socket at the other end of a local one, or 0.
    fn peer(&self) -> u64 {
        u64::from_ne_bytes(self.bytes(layout::PEER))
    }

    /// The name a local socket was bound to. An accepted one has its listener's.
    fn address(&self) -> &[u8] {
        let path = &self.0[layout::ADDRESS..layout::ADDRESS + layout::ADDRESS_LENGTH];
        path.split(|byte| *byte == 0).next().unwrap_or_default()
    }

    /// Whether anything can reach its process through a network port.
    fn listens(&self) -> bool {
        let number = |at| i32::from_ne_bytes(self.bytes(at));
        match self.kind() {
            layout::KIND_TCP => {
                let options = i16::from_ne_bytes(self.bytes(layout::OPTIONS));
                i32::from(options) & libc::SO_ACCEPTCONN != 0
            }
            // Without a connection, anyone may send to it.
            layout::KIND_INTERNET => {
                number(layout::LOCAL_PORT) != 0 && number(layout::REMOTE_PORT) == 0
            }
            _ => false,
        }
    }
}

fn sockets(pid: libc::pid_t) -> io::Result<Vec<Socket>> {
    let entry = size_of::<libc::proc_fdinfo>();
    let mut descriptors = vec![0_u8; entry * 256];
    let read = loop {
        let size = libc::c_int::try_from(descriptors.len()).map_err(io::Error::other)?;
        // SAFETY: the buffer is writable for `size` bytes.
        let read = check(unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, descriptors.as_mut_ptr().cast(), size)
        })?;
        if read == 0 {
            return Err(io::Error::last_os_error());
        }
        if read < descriptors.len() {
            break read;
        }
        descriptors.resize(descriptors.len() * 2, 0);
    };
    let mut found = Vec::new();
    for descriptor in descriptors[..read].chunks_exact(entry) {
        // SAFETY: the kernel wrote a whole entry, which has no invalid values.
        let descriptor: libc::proc_fdinfo =
            unsafe { std::ptr::read_unaligned(descriptor.as_ptr().cast()) };
        if descriptor.proc_fdtype != libc::PROX_FDTYPE_SOCKET as u32 {
            continue;
        }
        let mut socket = Socket([0; layout::SIZE]);
        // SAFETY: the buffer is writable for its whole size.
        let read = unsafe {
            libc::proc_pidfdinfo(
                pid,
                descriptor.proc_fd,
                layout::FLAVOR,
                socket.0.as_mut_ptr().cast(),
                layout::SIZE as libc::c_int,
            )
        };
        if read <= 0 {
            let error = io::Error::last_os_error();
            // Closed since the list was read.
            if error.raw_os_error() == Some(libc::EBADF) {
                continue;
            }
            return Err(error);
        }
        if usize::try_from(read) != Ok(layout::SIZE) {
            return Err(io::Error::other("This macOS describes sockets differently"));
        }
        found.push(socket);
    }
    Ok(found)
}

/// Whether any process but `ours` is connected to one of the host's named sockets. The one its
/// agents report opened pages to does not count.
pub fn has_other_clients(host: libc::pid_t, ours: &[libc::pid_t]) -> io::Result<bool> {
    // The host first: a connection of ours made in between would otherwise look like another's.
    let connected: Vec<_> = sockets(host)?
        .into_iter()
        .filter(|socket| {
            socket.kind() == layout::KIND_LOCAL
                && socket.peer() != 0
                && !socket.address().is_empty()
                && !socket.address().ends_with(b"/o.sock")
        })
        .map(|socket| socket.peer())
        .collect();
    let mut known = HashSet::new();
    for &pid in ours {
        known.extend(sockets(pid)?.iter().map(Socket::identity));
    }
    Ok(connected.iter().any(|peer| !known.contains(peer)))
}

extern "C" {
    fn proc_listpidspath(
        kind: u32,
        argument: u32,
        path: *const libc::c_char,
        flags: u32,
        buffer: *mut libc::c_void,
        size: libc::c_int,
    ) -> libc::c_int;
}

/// The processes that have the file open.
pub fn with_open(path: &Path) -> io::Result<Vec<libc::pid_t>> {
    use std::os::unix::ffi::OsStrExt;
    const ALL: u32 = 1;
    let path = std::ffi::CString::new(path.as_os_str().as_bytes())?;
    let mut pids: Vec<libc::pid_t> = vec![0; 4096];
    let size = libc::c_int::try_from(size_of_val(pids.as_slice())).map_err(io::Error::other)?;
    // SAFETY: the path is a C string and the buffer is writable for `size` bytes.
    let read = check(unsafe {
        proc_listpidspath(ALL, 0, path.as_ptr(), 0, pids.as_mut_ptr().cast(), size)
    })?;
    pids.truncate(read / size_of::<libc::pid_t>());
    pids.retain(|pid| *pid > 0);
    Ok(pids)
}

/// The process at the other end of a local connection.
pub fn peer(stream: &std::os::unix::net::UnixStream) -> io::Result<libc::pid_t> {
    use std::os::fd::AsRawFd;
    let mut pid: libc::pid_t = 0;
    let mut length = size_of_val(&pid) as libc::socklen_t;
    // SAFETY: the option writes at most `length` bytes into `pid`.
    check(unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            (&raw mut pid).cast(),
            &mut length,
        )
    })?;
    Ok(pid)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::process::{Child, Command, Stdio};

    fn own() -> libc::pid_t {
        libc::pid_t::try_from(std::process::id()).unwrap()
    }

    /// Ends a stand-in agent and what it started.
    struct Agent(Child);

    impl Drop for Agent {
        fn drop(&mut self) {
            let group = libc::pid_t::try_from(self.0.id()).unwrap();
            // SAFETY: the group is the child's own, and the child has not been collected.
            unsafe { libc::killpg(group, libc::SIGKILL) };
            self.0.wait().unwrap();
        }
    }

    fn agent(home: &Path, conversation: &str, does: &str) -> Agent {
        use std::os::unix::process::CommandExt;
        let python = Path::new("/Library/Developer/CommandLineTools/usr/bin/python3");
        let program = if python.exists() { python } else { Path::new("/usr/bin/python3") };
        let script = format!(
            "import os,subprocess,sys,time\n{does}\nprint('up', flush=True)\ntime.sleep(60)"
        );
        let mut child = Command::new(program)
            .args(["-c", &script])
            .args(does.ends_with("sys.argv").then_some("stream-json"))
            .env_clear()
            .env("HOME", home)
            .env("MYTERM_CONVERSATION_ID", conversation)
            .process_group(0)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut ready = [0; 3];
        child.stdout.as_mut().unwrap().read_exact(&mut ready).unwrap();
        Agent(child)
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn the_commands_of_an_agent_end_and_nothing_else_does() {
        let home = tempfile::tempdir().unwrap();
        let command = "subprocess.Popen(['/bin/sleep','60'], start_new_session=True)";
        let closed = agent(home.path(), "closed", command);
        let other = agent(home.path(), "other", command);
        let started = |agent: &Agent| Started::of(libc::pid_t::try_from(agent.0.id()).unwrap()).unwrap();
        let (closed, other) = (started(&closed), started(&other));

        let mut commands = commands_of(closed).unwrap();
        let groups: Vec<_> = commands.keys().copied().collect();
        assert_eq!(groups.len(), 1);
        end_commands(&mut commands).unwrap();

        assert!(commands.is_empty());
        assert!(groups.iter().all(|&group| !group_runs(group)));
        assert!(commands_of(closed).unwrap().is_empty());
        assert_eq!(Started::of(closed.pid), Some(closed), "the agent itself is ended by its host");
        let mut untouched = commands_of(other).unwrap();
        assert_eq!(untouched.len(), 1);
        end_commands(&mut untouched).unwrap();
        // One whose number now belongs to another process has no commands.
        assert!(commands_of(Started { at: closed.at + 1, ..closed }).unwrap().is_empty());
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_command_that_joined_another_agents_group_does_not_end_that_agent() {
        let home = tempfile::tempdir().unwrap();
        let other = agent(home.path(), "other", "");
        let group = other.0.id();
        let joins =
            format!("subprocess.Popen(['/bin/sleep','60'], preexec_fn=lambda: os.setpgid(0, {group}))");
        let closed = agent(home.path(), "closed", &joins);
        let started = |agent: &Agent| Started::of(libc::pid_t::try_from(agent.0.id()).unwrap()).unwrap();

        assert!(commands_of(started(&closed)).unwrap().is_empty());
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn work_an_agent_has_besides_itself_is_found() {
        let home = tempfile::tempdir().unwrap();
        // Other tests start short programs of the system from this process too, and those hide
        // whose they are.
        let more = |id: &str| {
            let deadline = std::time::Instant::now() + Duration::from_secs(3);
            loop {
                let more = has_more_running(own(), id, Some("s")).unwrap();
                if !more || std::time::Instant::now() >= deadline {
                    return more;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        };
        // Nothing is known to run for a conversation whose agent has ended.
        assert!(!more("none"));
        let _quiet = agent(home.path(), "quiet", "");
        assert!(!more("quiet"));
        let _tools = agent(home.path(), "tools", "subprocess.Popen(['/bin/sleep','60'])");
        assert!(!more("tools"));
        let _command = agent(
            home.path(),
            "command",
            "p=subprocess.Popen(['/bin/sleep','5'], start_new_session=True)",
        );
        assert!(more("command"));
        // One conversation's work does not hold back another.
        assert!(!more("quiet"));

        // A subagent runs inside the agent, so only its transcript tells.
        let helpers = home.path().join(".claude/projects/p/s/subagents");
        fs::create_dir_all(&helpers).unwrap();
        let transcript = helpers.join("agent-1.jsonl");
        fs::write(&transcript, "{\"type\":\"user\"}\n").unwrap();
        assert!(more("quiet"));
        let answer = r#"{"type":"assistant","message":{"stop_reason":"end_turn"}}"#;
        let mut file = fs::OpenOptions::new().append(true).open(&transcript).unwrap();
        writeln!(file, "{answer}").unwrap();
        assert!(!more("quiet"));
        let team = home.path().join(".claude/teams/t");
        fs::create_dir_all(&team).unwrap();
        let config = |members: &str| {
            let text = format!(r#"{{"leadSessionId":"s","members":[{members}]}}"#);
            fs::write(team.join("config.json"), text).unwrap();
        };
        config("{}");
        assert!(!more("quiet"));
        config("{},{}");
        assert!(more("quiet"));
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_process_that_cannot_be_read_for_a_moment_is_read_again() {
        let broken = || io::Error::from_raw_os_error(libc::EIO);
        let mut tries = 0;
        let read = retried(
            || {
                tries += 1;
                if tries < 4 { Err(broken()) } else { Ok("words") }
            },
            || true,
        );
        assert_eq!(read.unwrap(), Some("words"));
        assert_eq!(retried(|| Err::<(), _>(broken()), || false).unwrap(), None);
        assert!(retried(|| Err::<(), _>(broken()), || true).is_err());
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn only_the_agent_left_for_a_conversation_is_ended() {
        let home = tempfile::tempdir().unwrap();
        let stubborn = "import signal; signal.signal(signal.SIGTERM, signal.SIG_IGN)";
        // Named as an agent is, or only by what was recorded of it.
        let named = format!("{stubborn}\nsys.argv");
        let left = agent(home.path(), "left", &named);
        let recorded = agent(home.path(), "recorded", "");
        let other = agent(home.path(), "other", "");
        let command = agent(
            home.path(),
            "left",
            "p=subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)','stream-json'],\
             start_new_session=True)\nopen(os.environ['HOME']+'/command','w').write(str(p.pid))",
        );
        let pid = |agent: &Agent| libc::pid_t::try_from(agent.0.id()).unwrap();
        let command_pid: libc::pid_t =
            fs::read_to_string(home.path().join("command")).unwrap().parse().unwrap();
        let known = Started::of(pid(&recorded)).unwrap();
        let (left_pid, recorded_pid) = (pid(&left), pid(&recorded));
        // Somebody has to collect them, as the system does for a host that has gone.
        let collected = [left, recorded].map(|mut agent| {
            std::thread::spawn(move || agent.0.wait().map(|_| std::mem::forget(agent)))
        });
        end_agents("left", None).unwrap();
        assert_eq!(Started::of(left_pid), None);
        assert!(Started::of(recorded_pid).is_some());
        let later = Started { at: known.at + 1, ..known };
        end_agents("nobody", Some(later)).unwrap();
        assert!(Started::of(recorded_pid).is_some(), "another process has its number now");
        end_agents("recorded", Some(known)).unwrap();
        assert_eq!(Started::of(recorded_pid), None);
        for thread in collected {
            thread.join().unwrap().unwrap();
        }
        assert!(Started::of(command_pid).is_some(), "what it runs as a command goes on");
        assert!(Started::of(pid(&other)).is_some());
        assert!(Started::of(pid(&command)).is_some(), "it does not look like an agent");
        // SAFETY: a plain signal to a process this test started.
        unsafe { libc::kill(command_pid, libc::SIGKILL) };
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_client_of_another_process_is_told_from_our_own() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("s");
        let listener = UnixListener::bind(&path).unwrap();
        let (_pair, _other) = UnixStream::pair().unwrap();
        let _ours = UnixStream::connect(&path).unwrap();
        let _accepted = listener.accept().unwrap();
        assert!(!has_other_clients(own(), &[own()]).unwrap());
        let mut other = Command::new("/usr/bin/nc")
            .arg("-U")
            .arg(&path)
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        let _theirs = listener.accept().unwrap();
        assert!(has_other_clients(own(), &[own()]).unwrap());
        let pid = libc::pid_t::try_from(other.id()).unwrap();
        assert!(!has_other_clients(own(), &[own(), pid]).unwrap());
        other.kill().unwrap();
        other.wait().unwrap();
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn whoever_has_a_file_open_is_found() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("log");
        let file = fs::File::create(&path).unwrap();
        assert!(with_open(&path).unwrap().contains(&own()));
        drop(file);
        assert!(!with_open(&path).unwrap().contains(&own()));
    }
}
