//! What an agent was started with, and how much of that the command that brings it back repeats.
//!
//! Options are read from the running process and nowhere else. One that is not in these lists could
//! mean anything, so an agent that has one is not started again without it. One that skips approvals
//! or widens the sandbox was the person's choice for that agent, and is repeated like any other.

use crate::resume_command::{quoted, Agent, Unresumable};
use std::path::{Path, PathBuf};

const MAX_VALUE: usize = 1024;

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
    Plugin,
    /// Codex's `key=value`.
    Setting,
    /// Chooses the conversation or how it is shown, which the command sees to.
    Left,
}

use Meaning::{File, Left, Path as Place, Plugin, Same, Setting};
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
    (&["--settings"], One, File),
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
    (&["--dangerously-skip-permissions"], Nothing, Same),
    (&["--allow-dangerously-skip-permissions"], Nothing, Same),
    (&["--allowedTools", "--allowed-tools"], Many, Same),
    (&["--permission-mode"], One, Same),
];

const CODEX: &[Known] = &[
    (&["--model", "-m"], One, Same),
    (&["--config", "-c"], One, Setting),
    (&["--add-dir"], One, Place),
    (&["--enable"], One, Same),
    (&["--disable"], One, Same),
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
    (&["--sandbox", "-s"], One, Same),
    (&["--ask-for-approval", "-a"], One, Same),
    (&["--approve-for-me"], Nothing, Same),
    (&["--full-auto"], Nothing, Same),
    (&["--dangerously-bypass-approvals-and-sandbox", "--yolo"], Nothing, Same),
    (&["--dangerously-bypass-hook-trust"], Nothing, Same),
];

const ANTIGRAVITY: &[Known] = &[
    (&["--model"], One, Same),
    (&["--effort"], One, Same),
    (&["--agent"], One, Same),
    (&["--add-dir"], One, Place),
    (&["--settings"], One, File),
    (&["--project"], One, Same),
    (&["--sandbox"], Nothing, Same),
    (&["--no-server"], Nothing, Same),
    (&["--conversation", "--resume", "-r"], One, Left),
    (&["--continue", "-c"], Nothing, Left),
    (&["--prompt-interactive", "-i"], One, Left),
    // Part of the command already.
    (&["--remote-agent"], Nothing, Left),
    (&["--dangerously-skip-permissions"], Nothing, Same),
    (&["--mode"], One, Same),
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
    (&["--always-approve"], Nothing, Same),
    (&["--allow", "--allowedTools", "--allowed-tools"], One, Same),
    (&["--permission-mode"], One, Same),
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
    unknown: bool,
    /// What is said instead of options that are not understood, so that no default decides it.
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
                Nothing | Perhaps => self.say(names[0], None, *meaning, directory)?,
                _ => values
                    .into_iter()
                    .try_for_each(|value| self.say(names[0], Some(value), *meaning, directory))?,
            }
        }
        Some(())
    }

    fn say(&mut self, name: &str, value: Option<&str>, meaning: Meaning, directory: Option<&Path>) -> Option<()> {
        let is_flag = value.is_none();
        let value = value.unwrap_or_default();
        if value.len() > MAX_VALUE || value.chars().any(char::is_control) {
            return None;
        }
        let place = || {
            let path = directory.map_or_else(|| PathBuf::from(value), |directory| directory.join(value));
            path.is_absolute().then_some(path)
        };
        match meaning {
            Left => return Some(()),
            Setting if !is_known_setting(value) => return None,
            _ => {}
        }
        let value = match meaning {
            Plugin if is_our_plugin(value) => return Some(()),
            Plugin => {
                self.parts.push(Part::Plugin(place()?));
                return Some(());
            }
            Place | File => {
                let path = place().filter(|path| path.exists())?;
                path.to_str()?.to_owned()
            }
            _ => value.to_owned(),
        };
        // Joined, so that a value can begin with a dash and a prompt cannot be taken for one.
        self.parts.push(Part::Said(if is_flag { name.to_owned() } else { format!("{name}={}", quoted(&value)) }));
        Some(())
    }

    /// Whether it goes further without asking than the normal mode does.
    pub(crate) fn skips_approvals(&self) -> bool {
        const SKIPS: &[&str] = &[
            "--dangerously-skip-permissions",
            "--dangerously-bypass-approvals-and-sandbox",
            "--always-approve",
            "--approve-for-me",
            "--full-auto",
            "--permission-mode='acceptEdits'",
            "--permission-mode='auto'",
            "--permission-mode='bypassPermissions'",
            "--ask-for-approval='never'",
            "--sandbox='danger-full-access'",
        ];
        self.parts.iter().any(|part| matches!(part, Part::Said(option) if SKIPS.contains(&option.as_str())))
    }

    /// What would be different about the agent if it were started again with `arguments`.
    pub(crate) fn lost(&self) -> Option<Unresumable> {
        if self.unknown {
            return Some(Unresumable::LaunchOptions);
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

/// Whether a Codex setting is understood, and cannot hold a secret.
fn is_known_setting(setting: &str) -> bool {
    let Some((key, _)) = setting.split_once('=') else {
        return false;
    };
    match key.trim() {
        "sandbox_mode" | "approval_policy" | "model" | "model_provider" | "model_reasoning_effort"
        | "model_reasoning_summary" | "model_verbosity" => true,
        key if key.starts_with("mcp_servers.") => key.rsplit('.').next().is_some_and(|last| {
            [
                "command",
                "args",
                "cwd",
                "enabled",
                "startup_timeout_sec",
                "tool_timeout_sec",
                "default_tools_approval_mode",
            ]
            .contains(&last)
        }),
        _ => false,
    }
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
            (Agent::Antigravity, "--sandbox=false"),
            (Agent::Claude, "--dangerously-skip-permissions --something-new"),
            (Agent::Codex, "--yolo --something-new"),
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
    fn skipped_approvals_and_a_wider_sandbox_are_repeated() {
        for (agent, line, expected) in [
            (Agent::Claude, "--dangerously-skip-permissions --model a", "--dangerously-skip-permissions --model='a'"),
            (Agent::Claude, "--allow-dangerously-skip-permissions", "--allow-dangerously-skip-permissions"),
            (Agent::Claude, "--permission-mode acceptEdits", "--permission-mode='acceptEdits'"),
            (Agent::Claude, "--permission-mode=bypassPermissions", "--permission-mode='bypassPermissions'"),
            (Agent::Claude, "--allowed-tools Bash Edit", "--allowedTools='Bash' --allowedTools='Edit'"),
            (Agent::Codex, "--yolo --model a", "--dangerously-bypass-approvals-and-sandbox --model='a'"),
            (Agent::Codex, "--full-auto -a never", "--full-auto --ask-for-approval='never'"),
            (Agent::Codex, "--dangerously-bypass-hook-trust", "--dangerously-bypass-hook-trust"),
            (Agent::Codex, "-s danger-full-access", "--sandbox='danger-full-access'"),
            (Agent::Codex, "-c approval_policy=\"never\"", "--config='approval_policy=\"never\"'"),
            (Agent::Codex, "--enable guardian_approval", "--enable='guardian_approval'"),
            (
                Agent::Codex,
                "-c mcp_servers.a.default_tools_approval_mode=approve",
                "--config='mcp_servers.a.default_tools_approval_mode=approve'",
            ),
            (Agent::Antigravity, "--dangerously-skip-permissions", "--dangerously-skip-permissions"),
            (Agent::Antigravity, "--mode accept-edits", "--mode='accept-edits'"),
            (Agent::Grok, "--always-approve --allow Bash", "--always-approve --allow='Bash'"),
        ] {
            let command = again(agent, line);
            assert_eq!(command, format!("x {expected}"), "{line}");
            assert_eq!(read(agent, line).added_to(&command), command, "said once");
        }
        assert!(read(Agent::Claude, "--model a --dangerously-skip-permissions").skips_approvals());
        assert!(read(Agent::Codex, "--yolo").skips_approvals());
        assert!(!read(Agent::Claude, "--model a --permission-mode default").skips_approvals());
    }

    #[test]
    fn a_settings_file_is_repeated_whatever_it_allows() -> std::io::Result<()> {
        let directory = crate::tests::TestDirectory::new()?;
        let path = directory.0.join("settings.json");
        let line = format!("--settings {}", path.display());
        assert_eq!(read(Agent::Claude, &line).lost(), Some(Unresumable::LaunchOptions));
        std::fs::write(&path, r#"{"permissions":{"defaultMode":"bypassPermissions"}}"#)?;
        assert_eq!(again(Agent::Claude, &line), format!("x --settings='{}'", path.display()));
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
