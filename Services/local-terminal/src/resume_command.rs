//! The command that brings an agent back, for a session whose agent no app looks after.
//!
//! The words are the app's (AgentSessionResume in MyTermCore). What an agent reports arrives as
//! terminal output, which anything can print, so a report counts only when it carries a proof made
//! with a key that this shell alone was given, and when the process it names is the agent in front
//! of the shell. Whatever cannot be told for certain leaves no command.

use crate::handoff::{argument_limit, arguments, process_info};
use crate::launch_options::Launch;
use crate::ledger::Seen;
use crate::restore::{process_directory, valid_command, SavedSession};
use base64::Engine;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// Given to every shell, and never saved or sent.
pub(crate) const KEY_VARIABLE: &str = "MYTERM_REPORT_KEY";
const MAX_SESSION: usize = 64;
const MAX_PATH: usize = 4096;
const MAX_ANCESTORS: usize = 16;
/// An agent that is being hung up with the whole computer must not look like one that left.
const LEFT: Duration = Duration::from_secs(2);
/// An app that is there says within this time what has changed.
const APP_ANSWERS: Duration = Duration::from_secs(if cfg!(test) { 3 } else { 10 });

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Agent {
    Claude,
    Codex,
    Antigravity,
    Grok,
}

impl Agent {
    fn reported(name: &str) -> Option<Self> {
        match name {
            "claude" => Some(Self::Claude),
            "codex" => Some(Self::Codex),
            "antigravity" => Some(Self::Antigravity),
            "grok" => Some(Self::Grok),
            _ => None,
        }
    }

    fn of_program(path: &[u8]) -> Option<Self> {
        match path.rsplit(|byte| *byte == b'/').next()? {
            b"claude" => Some(Self::Claude),
            b"codex" | b"codex-statusline" => Some(Self::Codex),
            b"agy" | b"antigravity" => Some(Self::Antigravity),
            b"grok" | b"grok-macos-aarch" | b"grok-macos-aarch64" | b"grok-macos-x86_64" => {
                Some(Self::Grok)
            }
            _ => None,
        }
    }
}

/// Where a process has the program that it runs: first, or as the script of an interpreter. What
/// other programs were given is theirs, and can have any name.
pub(crate) fn programs(words: &[&[u8]]) -> impl Iterator<Item = usize> {
    let first = (!words.is_empty()).then_some(0);
    first.into_iter().chain(script(words))
}

fn script(words: &[&[u8]]) -> Option<usize> {
    const INTERPRETERS: [&str; 11] =
        ["sh", "bash", "zsh", "dash", "ksh", "node", "bun", "deno", "python", "ruby", "perl"];
    let name = words.first()?.rsplit(|byte| *byte == b'/').next()?;
    let name = std::str::from_utf8(name).ok()?.to_ascii_lowercase();
    // Some have their version in the name.
    let name = name.trim_end_matches(|each: char| each.is_ascii_digit() || each == '.');
    if !INTERPRETERS.contains(&name) {
        return None;
    }
    for (index, word) in words.iter().enumerate().skip(1) {
        match *word {
            // The program itself comes after these, and not its name.
            b"-c" | b"-e" | b"-p" | b"--eval" | b"--print" => return None,
            [b'-', flags @ .., b'c'] if !flags.starts_with(b"-") => return None,
            option if option.starts_with(b"-") => {}
            _ => return Some(index),
        }
    }
    None
}

fn named(words: &[&[u8]]) -> Option<(Agent, usize)> {
    programs(words).find_map(|index| Some((Agent::of_program(words[index])?, index)))
}

/// Whether these are the words of an agent that a saved command can bring back.
pub(crate) fn can_come_back(words: &[&[u8]]) -> bool {
    named(words).is_some()
}

/// Antigravity and Grok can run work in a service outside the pane, and their reports do not say for
/// certain whether any is left after a turn.
pub(crate) fn hides_background_work(words: &[&[u8]]) -> bool {
    matches!(named(words), Some((Agent::Antigravity | Agent::Grok, _)))
}

/// Whether that process is one of the agents that can be brought back.
pub(crate) fn is_agent(process: libc::pid_t) -> bool {
    let Ok(limit) = argument_limit() else {
        return false;
    };
    arguments(process, &mut vec![0; limit]).is_ok_and(|words| named(&words).is_some())
}

/// Why an agent that is there has no command.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Unresumable {
    /// It was started with options that may mean anything.
    LaunchOptions,
    /// It skips approvals, or has a wider sandbox than usual.
    PermissionMode,
    /// A plugin folder it was started with has gone.
    PluginMissing,
    /// It keeps its account somewhere the command cannot name.
    Profile,
    /// It did not say which conversation it is in, or where.
    Incomplete,
    /// The app was told not to bring agents back here.
    TurnedOff,
}

impl Unresumable {
    pub(crate) fn code(self) -> &'static str {
        match self {
            Self::LaunchOptions => "launchOptions",
            Self::PermissionMode => "permissionMode",
            Self::PluginMissing => "pluginMissing",
            Self::Profile => "profile",
            Self::Incomplete => "incomplete",
            Self::TurnedOff => "turnedOff",
        }
    }
}

/// A report whose proof holds.
#[derive(Clone, Debug)]
pub(crate) struct Report {
    agent: Agent,
    /// Nothing when it has none, or one that no agent would give.
    session: Option<String>,
    directory: Option<PathBuf>,
    /// The processes from the hook up to the shell.
    ancestors: Vec<libc::pid_t>,
    /// When the hook was called, on a clock that only goes forward.
    captured: f64,
    launcher: &'static str,
    /// The folder of a Claude sign-in that is not the standard one.
    profile: Option<String>,
    /// It did not say which sign-in, or named one that the command cannot.
    profile_unknown: bool,
    remote: bool,
    route_known: bool,
}

impl Report {
    /// `fields` is what follows `7337;`.
    pub(crate) fn proven(fields: &str, key: &str) -> Option<Self> {
        let (fields, proof) = fields.rsplit_once(";proof=")?;
        let expected = hex::encode(Sha256::digest(format!("{key}\n{fields}\n{key}")));
        if proof != expected {
            return None;
        }
        let value = |name: &str| {
            fields
                .split(';')
                .filter_map(|field| field.split_once('='))
                .find(|(key, _)| *key == name)
                .map(|(_, value)| value)
                .filter(|value| !value.is_empty())
        };
        let agent = Agent::reported(value("agent")?)?;
        let captured = value("captured")?.parse().ok().filter(|at: &f64| at.is_finite())?;
        let ancestors = value("run")?
            .split(',')
            .take(MAX_ANCESTORS)
            .map(|pid| pid.parse().ok().filter(|pid| *pid > 1))
            .collect::<Option<Vec<_>>>()?;
        let named = value("config64").map(path);
        let standard = value("config") == Some("default");
        let route = value("agy_route");
        Some(Self {
            agent,
            session: value("session").filter(|id| is_session(id)).map(str::to_owned),
            directory: value("cwd64").and_then(path).map(PathBuf::from),
            ancestors,
            captured,
            launcher: match value("launcher") {
                Some("codex-statusline") => "codex-statusline",
                _ => "codex",
            },
            profile_unknown: value("profile").is_some()
                || (agent == Agent::Claude && !standard && !matches!(named, Some(Some(_)))),
            profile: named.flatten(),
            remote: route == Some("remote-agent"),
            route_known: matches!(route, Some("local" | "remote-agent")),
        })
    }

    /// Without the options it was started with.
    fn command(&self) -> Result<String, Unresumable> {
        let session = quoted(self.session.as_deref().ok_or(Unresumable::Incomplete)?);
        if self.directory.as_ref().is_none_or(|directory| !directory.is_dir()) {
            return Err(Unresumable::Incomplete);
        }
        if self.profile_unknown {
            return Err(Unresumable::Profile);
        }
        if self.agent == Agent::Antigravity && !self.route_known {
            return Err(Unresumable::LaunchOptions);
        }
        let command = match self.agent {
            Agent::Claude => {
                let profile = self.profile.as_deref().map(quoted);
                let profile = profile.map_or_else(String::new, |folder| format!("CLAUDE_CONFIG_DIR={folder} "));
                format!("{profile}claude --resume {session}")
            }
            Agent::Codex => format!("{} resume {session}", self.launcher),
            Agent::Antigravity => {
                let route = if self.remote { " --remote-agent" } else { "" };
                format!("agy{route} --conversation {session}")
            }
            Agent::Grok => format!("grok --resume {session}"),
        };
        Ok(command)
    }
}

fn is_session(id: &str) -> bool {
    // A dash in front would make it an option, quoted or not.
    (1..=MAX_SESSION).contains(&id.len())
        && !id.starts_with('-')
        && id.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte))
}

fn path(encoded: &str) -> Option<String> {
    let bytes = base64::engine::general_purpose::STANDARD.decode(encoded).ok()?;
    let path = String::from_utf8(bytes).ok()?;
    (path.starts_with('/') && path.len() <= MAX_PATH && !path.chars().any(char::is_control))
        .then_some(path)
}

/// Read the same by sh, bash, zsh and fish, which takes a backslash inside quotes for an escape.
pub(crate) fn quoted(value: &str) -> String {
    let mut quoted = String::from("'");
    for character in value.chars() {
        match character {
            '\'' => quoted.push_str(r"'\''"),
            '\\' => quoted.push_str(r"'\\'"),
            _ => quoted.push(character),
        }
    }
    quoted + "'"
}

/// What the agent with this process was started with. Nothing when it has gone or is no agent.
pub(crate) fn launch_of(process: Seen) -> Option<Launch> {
    let mut buffer = vec![0; argument_limit().ok()?];
    let words = arguments(process.pid, &mut buffer).ok()?;
    let (agent, index) = named(&words)?;
    let directory = u32::try_from(process.pid).ok().and_then(process_directory);
    let launch = Launch::read(agent, &words[index + 1..], directory.as_deref());
    // Its number may have gone to another process while it was read.
    process.is_running().then_some(launch)
}

/// The agent that reported, if it is in front of this shell, and what it was started with.
fn in_front(report: &Report, shell: libc::pid_t, foreground: libc::pid_t) -> Option<(Seen, Launch)> {
    let terminal = process_info(shell)?.e_tdev;
    let mut buffer = vec![0; argument_limit().ok()?];
    let mut found = None;
    for pid in &report.ancestors {
        let words = arguments(*pid, &mut buffer).ok()?;
        if let Some((agent, _)) = named(&words) {
            if agent != report.agent {
                return None;
            }
            found = Some(*pid);
            break;
        }
    }
    let pid = found?;
    let agent = process_info(pid)?;
    if agent.e_tdev != terminal || libc::pid_t::try_from(agent.pbi_pgid) != Ok(foreground) {
        return None;
    }
    let mut above = pid;
    for _ in 0..MAX_ANCESTORS {
        if above == shell {
            let seen = Seen::now(pid)?;
            return Some((seen, launch_of(seen)?));
        }
        above = libc::pid_t::try_from(process_info(above)?.pbi_ppid).ok()?;
    }
    None
}

struct Run {
    process: Seen,
    session: Option<String>,
    /// What brings the conversation back, without the options in `launch`.
    command: Result<String, Unresumable>,
    launch: Launch,
    directory: Option<PathBuf>,
    /// Tells this run from a later one of the same conversation.
    name: String,
    /// When what it says and what the app saved were first seen to differ.
    differs: Option<Instant>,
}

impl Run {
    fn is_named_in(&self, command: &str) -> bool {
        self.session.as_deref().is_some_and(|session| command.contains(&quoted(session)))
    }

    /// `command` with the options, as far as they can be repeated.
    fn full(&self, command: &str) -> Result<String, Unresumable> {
        let full = self.launch.added_to(command);
        valid_command(&full).then_some(full).ok_or(Unresumable::LaunchOptions)
    }

    /// The server's own command. One with options it cannot repeat is none.
    fn servers(&self) -> Result<String, Unresumable> {
        let command = self.command.as_ref().map_err(|reason| *reason)?;
        match self.launch.lost() {
            Some(Unresumable::LaunchOptions) => Err(Unresumable::LaunchOptions),
            _ => self.full(command),
        }
    }
}

/// Names the runs whose command the server saved, to tell them from the app's for as long as the
/// command is there, whichever owner has it.
const SERVER_RUN: &str = "server-";

fn is_the_servers(saved: &SavedSession) -> bool {
    saved.command().is_some() && saved.command_rearm().is_some_and(|name| name.starts_with(SERVER_RUN))
}

/// Whether `full` is `command` with options added to it.
pub(crate) fn extends(full: &str, command: &str) -> bool {
    full.strip_prefix(command).is_some_and(|more| more.starts_with(" --"))
}

/// Looks after the saved command of one shell.
#[derive(Default)]
pub(crate) struct ResumeCommand {
    run: Option<Run>,
    newest: f64,
    gone: Option<Instant>,
    /// The app took back its command while the agent may still be there.
    withdrawn: Option<Instant>,
    turned_off: bool,
    /// What the agent there had before it was brought back, by the codes of `Unresumable`.
    not_kept: BTreeSet<String>,
}

impl ResumeCommand {
    /// `turned_off` is for a shell of an app that does not bring agents back.
    pub(crate) fn new(turned_off: bool, not_kept: BTreeSet<String>) -> Self {
        Self { turned_off, not_kept, ..Self::default() }
    }

    pub(crate) fn reported(&mut self, report: &Report, shell: u32, foreground: libc::pid_t) {
        // Hooks are programs of their own, and can finish in another order than they were called.
        if report.captured <= self.newest {
            return;
        }
        let Some((process, launch)) =
            libc::pid_t::try_from(shell).ok().and_then(|shell| in_front(report, shell, foreground))
        else {
            return;
        };
        self.newest = report.captured;
        // Its own shell may have added it again.
        if launch.lost() == Some(Unresumable::PermissionMode) {
            self.not_kept.remove(Unresumable::PermissionMode.code());
        }
        let same = self
            .run
            .take()
            .filter(|run| run.process == process && run.session == report.session);
        let (name, differs) = same.map_or_else(
            || (format!("{SERVER_RUN}{}", hex::encode(rand::random::<[u8; 8]>())), None),
            |run| (run.name, run.differs),
        );
        self.gone = None;
        self.run = Some(Run {
            process,
            session: report.session.clone(),
            command: report.command(),
            launch,
            directory: report.directory.clone(),
            name,
            differs,
        });
    }

    /// Whether what the app asks to save leaves the command alone: an app that knows of no agent
    /// says so, and that is not a wish to lose the one that is there.
    /// `resuming` is as for `follow`.
    pub(crate) fn outlasts(&self, app: Option<&str>, saved: &SavedSession, resuming: bool) -> bool {
        app.is_none() && is_the_servers(saved) && (self.run.is_some() || resuming)
    }

    /// What the app's own run is called when it gives no name.
    pub(crate) fn name_for_app(command: Option<&str>, name: Option<String>, saved: &SavedSession) -> Option<String> {
        name.or_else(|| (command.is_some() && is_the_servers(saved)).then(|| "app".into()))
    }

    /// The app's request was carried out, on a session that was saved as `before`.
    pub(crate) fn app_saved(&mut self, command: Option<&str>, before: &SavedSession) {
        if command.is_some() {
            self.withdrawn = None;
            self.turned_off = false;
        } else if before.command().is_some() && !is_the_servers(before) {
            self.withdrawn = Some(Instant::now());
        }
        if let Some(run) = &mut self.run {
            run.differs = None;
        }
    }

    /// Brings the saved session up to date, and says whether it changed it. `resuming` is while
    /// the server itself is bringing an agent back, and has its own idea of when that ended.
    pub(crate) fn follow(&mut self, saved: &mut SavedSession, resuming: bool) -> bool {
        let now = Instant::now();
        let ours = is_the_servers(saved);
        let Some(run) = &mut self.run else {
            if !resuming {
                self.not_kept.clear();
            }
            return false;
        };
        if !run.process.is_running() {
            let gone = now.duration_since(*self.gone.get_or_insert(now));
            let patience = if ours || saved.command().is_none() { LEFT } else { APP_ANSWERS };
            if resuming || gone < patience {
                return false;
            }
            let leaves = ours || saved.command().is_some_and(|command| run.is_named_in(command));
            self.run = None;
            self.not_kept.clear();
            self.gone = None;
            self.withdrawn = None;
            if leaves {
                let directory = saved.directory();
                saved.set_restore(None, directory, None);
            }
            return leaves;
        }
        if let Some(since) = self.withdrawn {
            if now.duration_since(since) < APP_ANSWERS {
                return false;
            }
            // It had heard of the agent, which is still there.
            self.withdrawn = None;
            self.turned_off = true;
        }
        let wanted = if self.turned_off { None } else { run.servers().ok() };
        if let Some(command) = saved.command() {
            // What the server typed names its own run, and is cleared by that name when it ends.
            if run.is_named_in(command) && (!ours || resuming) {
                run.differs = None;
                // The app knows nothing of the options.
                let full = run.full(command).ok().filter(|full| !resuming && full != command);
                let changed = full.is_some();
                if let Some(full) = full {
                    let directory = saved.directory();
                    saved.set_restore(Some(full), directory, None);
                }
                return changed;
            }
            if !ours {
                // Of a conversation that has been left, unless an app is about to say so.
                if now.duration_since(*run.differs.get_or_insert(now)) < APP_ANSWERS {
                    return false;
                }
            }
        }
        let current = saved.command().zip(saved.command_rearm());
        let unchanged = match (&wanted, &current) {
            (Some(wanted), Some((command, name))) => {
                wanted == command && *name == run.name && saved.directory() == run.directory
            }
            (None, None) => saved.command().is_none(),
            _ => false,
        };
        if unchanged {
            return false;
        }
        match wanted {
            Some(command) => {
                saved.set_restore(Some(command), run.directory.clone(), Some(run.name.clone()));
            }
            None => {
                let directory = saved.directory();
                saved.set_restore(None, directory, None);
            }
        }
        run.differs = None;
        true
    }

    /// Why the agent that is there would not come back, for people to read.
    pub(crate) fn reason(&self) -> Option<&'static str> {
        let run = self.run.as_ref()?;
        if self.turned_off {
            return Some(Unresumable::TurnedOff.code());
        }
        run.servers().err().map(Unresumable::code)
    }

    /// What the agent that is there would lose, though there is a command for it.
    pub(crate) fn would_lose(&self) -> Option<&'static str> {
        self.run.as_ref()?.launch.lost().map(Unresumable::code)
    }

    /// What the agent that is there has lost already.
    pub(crate) fn not_kept(&self) -> &BTreeSet<String> {
        &self.not_kept
    }

    /// What is to be remembered for when it is brought back: both of these.
    pub(crate) fn to_remember(&self) -> BTreeSet<String> {
        let mut codes = self.not_kept.clone();
        codes.extend(self.would_lose().map(str::to_owned));
        codes
    }

    /// The command to save when the app gives this one. The app repeats what it gave before
    /// without the options that were added to it since.
    pub(crate) fn full(&self, command: String, saved: &SavedSession, resuming: bool) -> String {
        if let Some(had) = saved.command().filter(|had| resuming && extends(had, &command)) {
            return had.to_owned();
        }
        let run = self.run.as_ref().filter(|run| !resuming && run.is_named_in(&command));
        run.and_then(|run| run.full(&command).ok()).unwrap_or(command)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const KEY: &str = "00112233";
    const ID: &str = "0a1b2c3d-0000-4000-8000-000000000001";

    fn signed(fields: &str) -> String {
        let proof = hex::encode(Sha256::digest(format!("{KEY}\n{fields}\n{KEY}")));
        format!("{fields};proof={proof}")
    }

    fn encoded(text: &str) -> String {
        base64::engine::general_purpose::STANDARD.encode(text)
    }

    /// What the server would save for an agent in /tmp that was started without options.
    fn command(fields: &str) -> Result<String, Unresumable> {
        let fields = format!("{fields};cwd64={};captured=1.5;run=10,9", encoded("/tmp"));
        Report::proven(&signed(&fields), KEY).expect("a proven report").command()
    }

    #[test]
    fn the_commands_are_the_ones_the_app_builds() {
        let claude = format!("agent=claude;event=ready;session={ID};config=default");
        assert_eq!(command(&claude), Ok(format!("claude --resume '{ID}'")));
        let folder = "/Users/a b/it's";
        let profiled = format!("agent=claude;event=ready;session={ID};config64={}", encoded(folder));
        assert_eq!(
            command(&profiled),
            Ok(format!(r"CLAUDE_CONFIG_DIR='/Users/a b/it'\''s' claude --resume '{ID}'"))
        );
        for launcher in ["codex", "codex-statusline"] {
            let codex = format!("agent=codex;event=ready;session={ID};launcher={launcher}");
            assert_eq!(command(&codex), Ok(format!("{launcher} resume '{ID}'")));
        }
        let agy = |route| format!("agent=antigravity;event=ready;session={ID};agy_route={route}");
        assert_eq!(command(&agy("local")), Ok(format!("agy --conversation '{ID}'")));
        assert_eq!(
            command(&agy("remote-agent")),
            Ok(format!("agy --remote-agent --conversation '{ID}'"))
        );
        assert_eq!(command(&agy("unknown")), Err(Unresumable::LaunchOptions));
        let grok = format!("agent=grok;event=ready;session={ID}");
        assert_eq!(command(&grok), Ok(format!("grok --resume '{ID}'")));
    }

    #[test]
    fn nothing_is_guessed() {
        let codex = format!("agent=codex;event=ready;session={ID};launcher=codex");
        assert_eq!(command(&format!("{codex};profile=other")), Err(Unresumable::Profile));
        // An older hook does not say which sign-in it is, and a relative folder names none.
        let unsaid = format!("agent=claude;event=ready;session={ID}");
        assert_eq!(command(&unsaid), Err(Unresumable::Profile));
        let relative = format!("{unsaid};config64={}", encoded("work"));
        assert_eq!(command(&relative), Err(Unresumable::Profile));
        for id in ["", "-c", "a b", "a'b", "$(x)", &"a".repeat(65)] {
            let claude = format!("agent=claude;event=ready;session={id};config=default");
            assert!(command(&claude).is_err(), "{id}");
        }
    }

    #[test]
    fn a_report_without_the_shells_own_proof_is_none() {
        let fields = format!("agent=claude;event=ready;session={ID};config=default;captured=1;run=10");
        assert!(Report::proven(&signed(&fields), KEY).is_some());
        assert!(Report::proven(&signed(&fields), "another").is_none());
        assert!(Report::proven(&fields, KEY).is_none());
        let changed = signed(&fields).replace("000000000001", "000000000002");
        assert!(Report::proven(&changed, KEY).is_none());
        for missing in [";captured=1", ";run=10", "agent=claude;"] {
            assert!(Report::proven(&signed(&fields.replace(missing, "")), KEY).is_none());
        }
    }
}
