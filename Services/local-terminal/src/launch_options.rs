//! What an agent was started with, and how much of that the command that brings it back repeats.
//!
//! Options are read from the running process and nowhere else. One that is not in these lists could
//! mean anything, so an agent that has one is not started again without it.

use crate::resume_command::{quoted, Agent, Unresumable};
use std::path::{Path, PathBuf};

/// Whether an agent that skips approvals, or has a wider sandbox than usual, comes back that way.
/// When it does not, it is left where it is for as long as it can stay, and after a restart it
/// comes back in its normal mode, which is said outright: the person's own default can be wider
/// than what the agent had.
const REPEATS_PERMISSION_MODE: bool = false;

const MAX_VALUE: usize = 1024;
const NORMAL_SANDBOX: &str = "workspace-write";

/// Options that can only take something away, or can do so in a file. Without them, the normal mode
/// may do more than the agent could.
const NARROWS: &[&str] = &[
    "--settings",
    "--setting-sources",
    "--managed-settings",
    "--disallowedTools",
    "--disallowed-tools",
    "--tools",
    "--restricted",
    "--safe-mode",
    "--deny",
    "--sandbox",
];

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Takes {
    Nothing,
    One,
    /// Every word up to the next option.
    Many,
    /// One that may be left out. A word that follows is as good as a prompt here.
    Perhaps,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Meaning {
    /// Said again as it was.
    Same,
    /// A file or folder, which has to be there.
    Path,
    /// JSON, as a file. Inline it can hold a secret, which is not to be written down.
    File,
    /// The same, when it does not also say what may be done without asking.
    Settings,
    Plugin,
    /// Codex's `key=value`.
    Setting,
    Feature,
    /// Chooses the conversation or how it is shown, which the command sees to.
    Left,
    /// Skips approvals or widens the sandbox.
    Widens,
    /// Does so unless it has one of these values.
    WidensUnless(&'static [&'static str]),
    /// Understood with these values only. There is no way to name the normal mode in its place.
    OnlyIf(&'static [&'static str]),
}

use Meaning::{Feature, File, Left, OnlyIf, Path as Place, Plugin, Same, Setting, Settings, Widens, WidensUnless};
use Takes::{Many, Nothing, One, Perhaps};

type Known = (&'static [&'static str], Takes, Meaning);

/// The first name of each is the one that is repeated. Taken from the `--help` of Claude Code
/// 2.1.358, Codex 0.180.0, Antigravity 1.6.5 and Grok 2.0.31.
const CLAUDE: &[Known] = &[
    (&["--model"], One, Same),
    (&["--fallback-model"], One, Same),
    (&["--effort"], One, Same),
    (&["--agent"], One, Same),
    (&["--add-dir"], Many, Place),
    (&["--settings"], One, Settings),
    (&["--setting-sources"], One, Same),
    (&["--mcp-config"], Many, File),
    (&["--strict-mcp-config"], Nothing, Same),
    (&["--plugin-dir"], One, Plugin),
    (&["--tools"], Many, Same),
    (&["--disallowedTools", "--disallowed-tools"], Many, Same),
    (&["--restricted"], Nothing, Same),
    (&["--safe-mode"], Nothing, Same),
    (&["--disable-slash-commands"], Nothing, Same),
    (&["--chrome"], Nothing, Same),
    (&["--no-chrome"], Nothing, Same),
    (&["--ide"], Nothing, Same),
    (&["--verbose"], Nothing, Same),
    (&["--ax-screen-reader"], Nothing, Same),
    (&["--resume", "-r"], Perhaps, Left),
    (&["--continue", "-c"], Nothing, Left),
    (&["--session-id"], One, Left),
    (&["--fork-session"], Nothing, Left),
    (&["--name", "-n"], One, Left),
    (&["--dangerously-skip-permissions"], Nothing, Widens),
    (&["--allow-dangerously-skip-permissions"], Nothing, Widens),
    (&["--allowedTools", "--allowed-tools"], Many, Widens),
    // `acceptEdits` and `auto` approve what the normal mode asks about. `dontAsk` approves nothing.
    (&["--permission-mode"], One, WidensUnless(&["plan", "manual", "default", "dontAsk"])),
];

const CODEX: &[Known] = &[
    (&["--model", "-m"], One, Same),
    (&["--config", "-c"], One, Setting),
    (&["--add-dir"], One, Place),
    (&["--enable"], One, Feature),
    (&["--disable"], One, Feature),
    (&["--search"], Nothing, Same),
    (&["--oss"], Nothing, Same),
    (&["--local-provider"], One, Same),
    (&["--strict-config"], Nothing, Same),
    (&["--no-alt-screen"], Nothing, Same),
    (&["--no-daemon"], Nothing, Left),
    (&["--last"], Nothing, Left),
    (&["--all"], Nothing, Left),
    (&["--cd", "-C"], One, Left),
    (&["--image", "-i"], Many, Left),
    // Codex's usual sandbox in a trusted folder is `workspace-write`.
    (&["--sandbox", "-s"], One, WidensUnless(&["read-only", NORMAL_SANDBOX])),
    (&["--ask-for-approval", "-a"], One, WidensUnless(&["on-request", "untrusted"])),
    (&["--approve-for-me"], Nothing, Widens),
    (&["--full-auto"], Nothing, Widens),
    (&["--dangerously-bypass-approvals-and-sandbox", "--yolo"], Nothing, Widens),
    (&["--dangerously-bypass-hook-trust"], Nothing, Widens),
];

const ANTIGRAVITY: &[Known] = &[
    (&["--model"], One, Same),
    (&["--effort"], One, Same),
    (&["--agent"], One, Same),
    (&["--add-dir"], One, Place),
    (&["--settings"], One, Settings),
    (&["--project"], One, Same),
    (&["--sandbox"], Nothing, Same),
    (&["--no-server"], Nothing, Same),
    (&["--conversation", "--resume", "-r"], One, Left),
    (&["--continue", "-c"], Nothing, Left),
    (&["--prompt-interactive", "-i"], One, Left),
    // Part of the command already.
    (&["--remote-agent"], Nothing, Left),
    (&["--dangerously-skip-permissions"], Nothing, Widens),
    (&["--mode"], One, OnlyIf(&["plan"])),
];

const GROK: &[Known] = &[
    (&["--model", "-m"], One, Same),
    (&["--reasoning-effort", "--effort"], One, Same),
    (&["--agent"], One, Same),
    (&["--add-dir"], One, Place),
    (&["--tools"], One, Same),
    (&["--disallowed-tools"], One, Same),
    (&["--deny", "--disallowedTools"], One, Same),
    (&["--disable-web-search"], Nothing, Same),
    (&["--no-memory"], Nothing, Same),
    (&["--no-plan"], Nothing, Same),
    (&["--no-subagents"], Nothing, Same),
    (&["--minimal"], Nothing, Same),
    (&["--fullscreen"], Nothing, Same),
    (&["--no-alt-screen"], Nothing, Same),
    (&["--resume", "-r"], Perhaps, Left),
    (&["--fork"], Perhaps, Left),
    (&["--continue", "-c"], Nothing, Left),
    (&["--fork-session"], Nothing, Left),
    (&["--session-id", "-s"], One, Left),
    (&["--cwd"], One, Left),
    (&["--always-approve"], Nothing, Widens),
    (&["--allow", "--allowedTools", "--allowed-tools"], One, Widens),
    (&["--permission-mode"], One, WidensUnless(&["default", "plan"])),
];

#[derive(Clone, Debug, Eq, PartialEq)]
enum Part {
    /// An option as it is typed, its value quoted.
    Said(String),
    Plugin(PathBuf),
}

/// The options of an agent that is running.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub(crate) struct Launch {
    parts: Vec<Part>,
    widens: bool,
    unknown: bool,
    /// What is said instead of the options that are left out, so that no default decides it.
    instead: Vec<&'static str>,
}

impl Launch {
    /// `words` follow the program's name, and `directory` is the one it runs in.
    pub(crate) fn read(agent: Agent, words: &[&[u8]], directory: Option<&Path>) -> Self {
        let mut launch = Self::default();
        if launch.take(agent, words, directory).is_none() {
            let narrowed = words.iter().any(|word| {
                let name = word.split(|byte| *byte == b'=').next().unwrap_or_default();
                NARROWS.iter().any(|known| known.as_bytes() == name)
            });
            return Self { unknown: true, instead: strictest(agent, narrowed), ..Self::default() };
        }
        // Said already, where it was something that is repeated.
        let has = |parts: &[Part], names: [&str; 2]| {
            parts.iter().any(|part| matches!(part, Part::Said(option) if names.iter().any(|name| option.starts_with(name))))
        };
        let parts = &launch.parts;
        launch.instead.retain(|option| match option.split_once('=') {
            Some((SANDBOX, _)) => !has(parts, ["--sandbox=", "--config='sandbox_mode="]),
            Some((APPROVAL, _)) => !has(parts, ["--ask-for-approval=", "--config='approval_policy="]),
            Some((name, _)) => !has(parts, [name; 2]),
            None => true,
        });
        launch
    }

    /// Nothing when there is an option that is not understood.
    fn take(&mut self, agent: Agent, words: &[&[u8]], directory: Option<&Path>) -> Option<()> {
        let known = match agent {
            Agent::Claude => CLAUDE,
            Agent::Codex => CODEX,
            Agent::Antigravity => ANTIGRAVITY,
            Agent::Grok => GROK,
        };
        // A program that gives itself a title can leave empty words behind.
        let words: Vec<&str> = words
            .iter()
            .map(|word| std::str::from_utf8(word))
            .collect::<Result<_, _>>()
            .ok()?;
        let mut words = words.into_iter().peekable();
        while let Some(word) = words.next() {
            if word == "--" {
                break;
            }
            if !word.starts_with('-') || word == "-" {
                continue;
            }
            let (name, joined) = match word.split_once('=') {
                Some((name, value)) => (name, Some(value)),
                None => (word, None),
            };
            let (names, takes, meaning) = known.iter().find(|(names, ..)| names.contains(&name))?;
            let mut values = Vec::new();
            match (takes, joined) {
                (Nothing, Some(_)) => return None,
                (Nothing | Perhaps, _) => {}
                (_, Some(value)) => values.push(value),
                (One, None) => values.push(words.next()?),
                (Many, None) => {
                    while let Some(value) = words.next_if(|word| !word.starts_with('-')) {
                        values.push(value);
                    }
                }
            }
            match takes {
                Nothing | Perhaps => self.say(agent, names[0], None, *meaning, directory)?,
                _ => values
                    .into_iter()
                    .try_for_each(|value| self.say(agent, names[0], Some(value), *meaning, directory))?,
            }
        }
        Some(())
    }

    fn say(&mut self, agent: Agent, name: &str, value: Option<&str>, meaning: Meaning, directory: Option<&Path>) -> Option<()> {
        let is_flag = value.is_none();
        let value = value.unwrap_or_default();
        if value.len() > MAX_VALUE || value.chars().any(char::is_control) {
            return None;
        }
        let place = || {
            let path = directory.map_or_else(|| PathBuf::from(value), |directory| directory.join(value));
            path.is_absolute().then_some(path)
        };
        let widens = match meaning {
            Left => return Some(()),
            Widens => true,
            WidensUnless(usual) => !usual.contains(&value),
            OnlyIf(understood) if !understood.contains(&value) => return None,
            Setting => setting_widens(value)?,
            Feature if touches_permissions(value) => return None,
            Settings if settings_widen(&place()?)? => return None,
            _ => false,
        };
        if widens {
            self.widens = true;
            if !REPEATS_PERMISSION_MODE {
                for option in normal(agent, name, value) {
                    if !self.instead.contains(option) {
                        self.instead.push(option);
                    }
                }
                return Some(());
            }
        }
        let value = match meaning {
            Plugin if is_our_plugin(value) => return Some(()),
            Plugin => {
                self.parts.push(Part::Plugin(place()?));
                return Some(());
            }
            Place | File | Settings => {
                let path = place().filter(|path| path.exists())?;
                path.to_str()?.to_owned()
            }
            _ => value.to_owned(),
        };
        // Joined, so that a value can begin with a dash and a prompt cannot be taken for one.
        self.parts.push(Part::Said(if is_flag { name.to_owned() } else { format!("{name}={}", quoted(&value)) }));
        Some(())
    }

    /// What would be different about the agent if it were started again with `arguments`.
    pub(crate) fn lost(&self) -> Option<Unresumable> {
        if self.unknown {
            return Some(Unresumable::LaunchOptions);
        }
        if self.widens && !REPEATS_PERMISSION_MODE {
            return Some(Unresumable::PermissionMode);
        }
        let missing = |part: &Part| matches!(part, Part::Plugin(folder) if !folder.exists());
        self.parts.iter().any(missing).then_some(Unresumable::PluginMissing)
    }

    /// `command` with what it does not say yet about how this agent was started.
    pub(crate) fn added_to(&self, command: &str) -> String {
        // An agent can refuse an option that is given twice.
        let said = quoted_words(command);
        let options = self.parts.iter().filter_map(|part| match part {
            Part::Said(option) => Some(option.clone()),
            Part::Plugin(folder) => {
                folder.to_str().filter(|_| folder.exists()).map(|folder| format!("{PLUGIN}{}", quoted(folder)))
            }
        });
        let options = options.chain(self.instead.iter().map(|option| (*option).to_owned()));
        let missing = options.filter(|option| !said.contains(&option.as_str()));
        missing.fold(command.to_owned(), |command, option| format!("{command} {option}"))
    }
}

const SANDBOX: &str = "--sandbox";
const APPROVAL: &str = "--ask-for-approval";

/// The agent's normal mode, as far as the option that is left out decided it. What it did not
/// decide was the person's default before, and is that again.
fn normal(agent: Agent, name: &str, value: &str) -> &'static [&'static str] {
    const CODEX_SANDBOX: &[&str] = &["--sandbox=workspace-write"];
    const CODEX_APPROVAL: &[&str] = &["--ask-for-approval=on-request"];
    const CODEX_BOTH: &[&str] = &["--sandbox=workspace-write", "--ask-for-approval=on-request"];
    match agent {
        Agent::Claude | Agent::Grok => &["--permission-mode=default"],
        // It has no option that says so. Nothing is wider than what is left out here.
        Agent::Antigravity => &[],
        Agent::Codex => match name {
            "--sandbox" => CODEX_SANDBOX,
            "--ask-for-approval" => CODEX_APPROVAL,
            "--config" if value.trim_start().starts_with("sandbox_mode") => CODEX_SANDBOX,
            "--config" => CODEX_APPROVAL,
            "--dangerously-bypass-hook-trust" => &[],
            _ => CODEX_BOTH,
        },
    }
}

/// For an agent whose options are not understood, any of which may have held it back.
fn strictest(agent: Agent, narrowed: bool) -> Vec<&'static str> {
    match agent {
        Agent::Codex => vec!["--sandbox=read-only", "--ask-for-approval=on-request"],
        Agent::Antigravity => vec!["--mode=plan"],
        Agent::Claude | Agent::Grok if narrowed => vec!["--permission-mode=plan"],
        Agent::Claude | Agent::Grok => vec!["--permission-mode=default"],
    }
}

const PLUGIN: &str = "--plugin-dir=";

/// A saved command without the plugin folders that have gone since, and whether there were any. A
/// missing folder keeps Claude Code from starting at all.
pub(crate) fn without_missing_plugins(command: &str) -> (String, bool) {
    let mut kept = Vec::new();
    let mut missing = false;
    for word in quoted_words(command) {
        let folder = word.strip_prefix(PLUGIN).map(unquoted);
        if folder.is_some_and(|folder| !Path::new(&folder).exists()) {
            missing = true;
        } else {
            kept.push(word);
        }
    }
    (if missing { kept.join(" ") } else { command.to_owned() }, missing)
}

/// The words of a command as they are written. It was put together with `quoted`.
fn quoted_words(command: &str) -> Vec<&str> {
    let (mut inside, mut escaped) = (false, false);
    command
        .split(|character| {
            if escaped {
                escaped = false;
                return false;
            }
            match character {
                '\'' => inside = !inside,
                '\\' if !inside => escaped = true,
                ' ' => return !inside,
                _ => {}
            }
            false
        })
        .collect()
}

fn unquoted(word: &str) -> String {
    let (mut inside, mut escaped) = (false, false);
    let mut plain = String::new();
    for character in word.chars() {
        match character {
            _ if escaped => {
                escaped = false;
                plain.push(character);
            }
            '\'' => inside = !inside,
            '\\' if !inside => escaped = true,
            _ => plain.push(character),
        }
    }
    plain
}

/// What the `myterm-claude` command adds by itself, and adds again.
fn is_our_plugin(folder: &str) -> bool {
    folder
        .rsplit_once("/myterm-claude-activity-")
        .is_some_and(|(_, digest)| digest.len() == 64 && digest.bytes().all(|byte| byte.is_ascii_hexdigit()))
}

/// Nothing for a Codex setting that is not known to be harmless, or that can hold a secret.
fn setting_widens(setting: &str) -> Option<bool> {
    let (key, value) = setting.split_once('=')?;
    let value = value.trim().trim_matches(['"', '\'']);
    match key.trim() {
        "sandbox_mode" => Some(!["read-only", NORMAL_SANDBOX].contains(&value)),
        "approval_policy" => Some(!["on-request", "untrusted"].contains(&value)),
        "model" | "model_provider" | "model_reasoning_effort" | "model_reasoning_summary" | "model_verbosity" => {
            Some(false)
        }
        key if key.starts_with("mcp_servers.") => {
            let last = key.rsplit('.').next()?;
            ["command", "args", "cwd", "enabled", "startup_timeout_sec", "tool_timeout_sec"]
                .contains(&last)
                .then_some(false)
        }
        _ => None,
    }
}

fn touches_permissions(feature: &str) -> bool {
    let feature = feature.to_ascii_lowercase();
    ["approv", "sandbox", "permission", "trust", "guardian", "yolo"].iter().any(|word| feature.contains(word))
}

/// Whether a settings file lets more be done without asking. It cannot be given in part, and
/// nothing when it cannot be read.
fn settings_widen(path: &Path) -> Option<bool> {
    let settings: serde_json::Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    let settings = settings.as_object()?;
    let widens = |(key, value): (&String, &serde_json::Value)| match key.as_str() {
        "permissions" => value.as_object().is_none_or(|rules| {
            rules.iter().any(|(key, value)| match key.as_str() {
                "deny" | "ask" | "disableBypassPermissionsMode" | "disableAutoMode" => false,
                "defaultMode" => !["plan", "default", "manual"].iter().any(|mode| value == mode),
                _ => true,
            })
        }),
        "toolPermission" | "autoMode" | "enableAllProjectMcpServers" => true,
        key => key.starts_with("skip") || touches_permissions(key),
    };
    Some(settings.iter().any(widens))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(agent: Agent, line: &str) -> Launch {
        let words: Vec<&[u8]> = line.split(' ').map(str::as_bytes).collect();
        Launch::read(agent, &words, Some(Path::new("/usr")))
    }

    fn again(agent: Agent, line: &str) -> String {
        let launch = read(agent, line);
        assert_eq!(launch.lost(), None, "{line}");
        launch.added_to("x")
    }

    #[test]
    fn known_options_are_repeated_with_their_values_quoted() {
        for (agent, line, expected) in [
            (Agent::Claude, "fix it", "x"),
            (Agent::Claude, "--resume abc --name one --model opus hello", "x --model='opus'"),
            (Agent::Claude, "--setting-sources=user,local --resume abc", "x --setting-sources='user,local'"),
            // Relative to where it runs, and each of several said by itself.
            (Agent::Claude, "--add-dir bin /tmp --effort high", "x --add-dir='/usr/bin' --add-dir='/tmp' --effort='high'"),
            (Agent::Claude, "--agent $(id) --permission-mode plan", "x --agent='$(id)' --permission-mode='plan'"),
            (Agent::Claude, "--agent it's", r"x --agent='it'\''s'"),
            (Agent::Claude, "--disallowed-tools Bash --strict-mcp-config", "x --disallowedTools='Bash' --strict-mcp-config"),
            (Agent::Claude, "--tools= --model -odd", "x --tools='' --model='-odd'"),
            (Agent::Claude, "--model opus -- --dangerously-skip-permissions", "x --model='opus'"),
            (Agent::Codex, "--no-daemon resume --last -m gpt -C /tmp", "x --model='gpt'"),
            (Agent::Codex, "-c model_reasoning_effort=high -s read-only", "x --config='model_reasoning_effort=high' --sandbox='read-only'"),
            (Agent::Codex, "-c mcp_servers.a.command=b --search", "x --config='mcp_servers.a.command=b' --search"),
            // What the person chose, and no wider than the normal mode.
            (Agent::Codex, "-s workspace-write -a on-request", "x --sandbox='workspace-write' --ask-for-approval='on-request'"),
            (Agent::Codex, "-c sandbox_mode=workspace-write", "x --config='sandbox_mode=workspace-write'"),
            (Agent::Claude, "--permission-mode dontAsk", "x --permission-mode='dontAsk'"),
            (Agent::Antigravity, "--mode plan", "x --mode='plan'"),
            (Agent::Antigravity, "--remote-agent --project p --conversation c", "x --project='p'"),
            (Agent::Grok, "--effort high --deny Bash -r abc", "x --reasoning-effort='high' --deny='Bash'"),
        ] {
            assert_eq!(again(agent, line), expected, "{line}");
        }
    }

    #[test]
    fn what_is_not_known_for_certain_is_not_repeated_at_all() {
        let (long, missing) = ("x".repeat(MAX_VALUE + 1), "--add-dir /nowhere/at/all");
        for (agent, line) in [
            (Agent::Claude, "--model opus --something-new"),
            (Agent::Claude, "-p hello"),
            (Agent::Claude, "--mcp-config {\"a\":1}"),
            (Agent::Claude, "--settings {\"a\":1}"),
            (Agent::Claude, "--append-system-prompt hello"),
            (Agent::Claude, "--verbose=yes"),
            (Agent::Claude, "--model"),
            (Agent::Claude, "--model a\nb"),
            (Agent::Claude, missing),
            (Agent::Claude, &format!("--model {long}")),
            (Agent::Codex, "-p work"),
            (Agent::Codex, "-mgpt"),
            (Agent::Codex, "-c mcp_servers.a.env.TOKEN=b"),
            (Agent::Codex, "-c mcp_servers.a.default_tools_approval_mode=approve"),
            (Agent::Codex, "--enable guardian_approval"),
            (Agent::Antigravity, "--sandbox=false"),
            (Agent::Antigravity, "--mode accept-edits --model a"),
            (Agent::Grok, "--sandbox mine"),
        ] {
            let launch = read(agent, line);
            assert_eq!(launch.lost(), Some(Unresumable::LaunchOptions), "{line}");
            // Only the app can have saved a command for it, and that gets the strictest mode.
            let strict = match agent {
                Agent::Codex => "x --sandbox=read-only --ask-for-approval=on-request",
                Agent::Antigravity => "x --mode=plan",
                _ if line.contains("--settings") || line.contains("--sandbox") => "x --permission-mode=plan",
                _ => "x --permission-mode=default",
            };
            assert_eq!(launch.added_to("x"), strict, "{line}");
        }
    }

    #[test]
    fn a_permission_mode_is_told_apart_and_the_rest_is_kept() {
        const ASKS: &str = " --permission-mode=default";
        const SANDBOXED: &str = " --sandbox=workspace-write";
        const APPROVED: &str = " --ask-for-approval=on-request";
        let both = [SANDBOXED, APPROVED].concat();
        for (agent, line, instead) in [
            (Agent::Claude, "--dangerously-skip-permissions --model a", ASKS),
            (Agent::Claude, "--allow-dangerously-skip-permissions --model a", ASKS),
            (Agent::Claude, "--permission-mode acceptEdits --model a", ASKS),
            (Agent::Claude, "--permission-mode=bypassPermissions --model a", ASKS),
            (Agent::Claude, "--allowedTools Bash Edit --model a", ASKS),
            (Agent::Codex, "--dangerously-bypass-approvals-and-sandbox --model a", &both),
            (Agent::Codex, "--yolo --model a", &both),
            (Agent::Codex, "--full-auto -a never --model a", &both),
            // The sandbox was the person's default, which may be narrower than the normal one.
            (Agent::Codex, "-a never --model a", APPROVED),
            (Agent::Codex, "-c approval_policy=\"never\" --model a", APPROVED),
            (Agent::Codex, "-s danger-full-access --model a", SANDBOXED),
            (Agent::Codex, "-c sandbox_mode=danger-full-access --model a", SANDBOXED),
            (Agent::Antigravity, "--dangerously-skip-permissions --model a", ""),
            (Agent::Grok, "--always-approve --model a", ASKS),
            (Agent::Grok, "--allow Bash --model a", ASKS),
        ] {
            let launch = read(agent, line);
            assert_eq!(launch.lost(), Some(Unresumable::PermissionMode), "{line}");
            let command = launch.added_to("x");
            assert_eq!(command, format!("x --model='a'{instead}"), "{line}");
            assert_eq!(launch.added_to(&command), command, "said once");
        }
        // A narrower part that is repeated is not talked over.
        for (agent, line, expected) in [
            (Agent::Claude, "--allowedTools Bash --permission-mode plan", "x --permission-mode='plan'"),
            (Agent::Codex, "-s read-only -a never", "x --sandbox='read-only' --ask-for-approval=on-request"),
            (
                Agent::Codex,
                "--approve-for-me -c sandbox_mode=read-only",
                "x --config='sandbox_mode=read-only' --ask-for-approval=on-request",
            ),
        ] {
            assert_eq!(read(agent, line).added_to("x"), expected, "{line}");
        }
    }

    #[test]
    fn a_settings_file_that_skips_approvals_is_not_repeated() -> std::io::Result<()> {
        let directory = crate::tests::TestDirectory::new()?;
        let path = directory.0.join("settings.json");
        for (settings, lost) in [
            (r#"{"model":"a","permissions":{"deny":["Bash"],"defaultMode":"plan"}}"#, None),
            (r#"{"permissions":{"defaultMode":"bypassPermissions"}}"#, Some(Unresumable::LaunchOptions)),
            (r#"{"permissions":{"allow":["Bash"]}}"#, Some(Unresumable::LaunchOptions)),
            (r#"{"sandbox":{"enabled":false}}"#, Some(Unresumable::LaunchOptions)),
            ("not json", Some(Unresumable::LaunchOptions)),
        ] {
            std::fs::write(&path, settings)?;
            let launch = read(Agent::Claude, &format!("--settings {}", path.display()));
            assert_eq!(launch.lost(), lost, "{settings}");
        }
        Ok(())
    }

    #[test]
    fn a_plugin_folder_that_has_gone_is_left_out_and_said() -> std::io::Result<()> {
        let directory = crate::tests::TestDirectory::new()?;
        let plugin = directory.0.join("it's a plugin");
        std::fs::create_dir(&plugin)?;
        let (words, path) = (["--plugin-dir", "--model=a"], plugin.display().to_string());
        let words = [words[0].as_bytes(), path.as_bytes(), words[1].as_bytes()];
        let launch = Launch::read(Agent::Claude, &words, None);
        assert_eq!(launch.lost(), None);
        let command = launch.added_to("claude --resume 'a --plugin-dir=/b'");
        assert!(command.contains("it'\\''s a plugin' --model='a'"), "{command}");
        assert_eq!(without_missing_plugins(&command), (command.clone(), false));

        std::fs::remove_dir(&plugin)?;
        assert_eq!(launch.lost(), Some(Unresumable::PluginMissing));
        let without = "claude --resume 'a --plugin-dir=/b' --model='a'".to_owned();
        assert_eq!(launch.added_to("claude --resume 'a --plugin-dir=/b'"), without);
        assert_eq!(without_missing_plugins(&command), (without, true));
        let ours = format!("--plugin-dir /tmp/myterm-claude-activity-{}", "a".repeat(64));
        assert_eq!(again(Agent::Claude, &ours), "x");
        Ok(())
    }
}
