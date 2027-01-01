//! Installs the hooks that make an agent report what it is doing, for a machine that has no app to
//! do it. The content and the merge rules are the app's (AgentHooksController and
//! AgentStatusCallback), so that either can read, refresh and remove what the other wrote.
//!
//! Running `install` is the consent, as pressing "Set Up Hooks" is in the app. Nothing is written
//! without it. Afterwards the server rewrites the hooks of the agents that were installed this way
//! when a new version words them differently.

use serde_json::{json, Map, Value};
use std::ffi::OsString;
use std::fs::{self, DirBuilder};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};

const HOOK_MARKER: &str = "# myterm-managed-hook";
const STATUS_MARKER: &str = "# myterm-managed-status";
const ORIGINAL_STATUS: &str = "mytermOriginalStatusLine";
const ANTIGRAVITY_GROUP: &str = "myterm-managed-activity";
const USAGE: &str =
    "Usage: myterm-server agent-hooks install|remove|status <claude|codex|antigravity|grok|all>";

struct Event {
    name: &'static str,
    activity: &'static str,
    timeout: u64,
    matcher: Option<&'static str>,
}

const fn on(name: &'static str, activity: &'static str) -> Event {
    Event { name, activity, timeout: 5, matcher: None }
}

const fn matching(name: &'static str, activity: &'static str, matcher: &'static str) -> Event {
    Event { name, activity, timeout: 5, matcher: Some(matcher) }
}

struct Target {
    agent: &'static str,
    settings: &'static str,
    events: &'static [Event],
    /// Antigravity reports permission dialogs through its status line, not a hook.
    status_settings: Option<&'static str>,
}

const TARGETS: [Target; 4] = [
    Target {
        agent: "claude",
        settings: ".claude/settings.json",
        events: &[
            on("SessionStart", "ready"),
            on("UserPromptSubmit", "working"),
            on("Stop", "finished"),
            on("Notification", "awaitingInput"),
            on("SessionEnd", "exited"),
        ],
        status_settings: None,
    },
    Target {
        agent: "codex",
        settings: ".codex/hooks.json",
        events: &[
            on("SessionStart", "ready"),
            on("UserPromptSubmit", "working"),
            on("Stop", "finished"),
            on("PermissionRequest", "awaitingInput"),
            matching("PreToolUse", "awaitingInput", "^request_user_input$"),
            on("PostToolUse", "working"),
            on("Interrupt", "ready"),
            Event { name: "SessionEnd", activity: "exited", timeout: 3, matcher: None },
        ],
        status_settings: None,
    },
    Target {
        agent: "antigravity",
        settings: ".gemini/config/hooks.json",
        events: &[
            on("SessionStart", "ready"),
            on("PreInvocation", "working"),
            matching("PreToolUse", "awaitingInput", "^ask_question$"),
            matching("PostToolUse", "working", "^ask_question$"),
            on("Stop", "finished"),
        ],
        status_settings: Some(".gemini/antigravity-cli/settings.json"),
    },
    Target {
        agent: "grok",
        settings: ".grok/hooks/myterm.json",
        events: &[
            on("SessionStart", "ready"),
            on("UserPromptSubmit", "working"),
            on("PreToolUse", "working"),
            matching("Notification", "awaitingInput", "permission_prompt|elicitation_dialog|idle_prompt"),
            on("PostToolUse", "working"),
            on("PostToolUseFailure", "working"),
            on("PermissionDenied", "working"),
            on("Stop", "finished"),
            on("StopFailure", "finished"),
            on("StopCancelled", "finished"),
            on("SessionEnd", "exited"),
        ],
        status_settings: None,
    },
];

/// `agent-hooks <action> <agent>`, for the person at this machine.
pub fn run(arguments: &[OsString]) -> io::Result<()> {
    let home = home()?;
    let arguments: Vec<&str> = arguments.iter().filter_map(|argument| argument.to_str()).collect();
    let report = execute(&home, &arguments)?;
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &report)?;
    output.write_all(b"\n")?;
    output.flush()
}

/// Brings hooks installed from here up to this version's wording. Agents that were never
/// installed this way are left alone, whatever their files hold.
pub fn refresh_installed() -> io::Result<()> {
    refresh_in(&home()?)
}

fn home() -> io::Result<PathBuf> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|home| home.is_absolute())
        .ok_or_else(|| failure("HOME is not set, so there is nowhere to find agent settings."))
}

fn failure(message: impl Into<String>) -> io::Error {
    io::Error::other(message.into())
}

fn execute(home: &Path, arguments: &[&str]) -> io::Result<Value> {
    let [action, agent] = arguments else {
        return Err(failure(USAGE));
    };
    let targets: Vec<&Target> = TARGETS
        .iter()
        .filter(|target| *agent == "all" || target.agent == *agent)
        .collect();
    if targets.is_empty() || !matches!(*action, "install" | "remove" | "status") {
        return Err(failure(USAGE));
    }
    let mut states = Map::new();
    let mut problems = Vec::new();
    for target in targets {
        let done = match *action {
            "install" => install(home, target, false).and_then(|()| remember(home, target.agent, true)),
            "remove" => remove(home, target).and_then(|()| remember(home, target.agent, false)),
            _ => Ok(()),
        }
        .and_then(|()| installed(home, target));
        match done {
            Ok(installed) => {
                let state = if installed { "installed" } else { "notInstalled" };
                states.insert(target.agent.into(), state.into());
            }
            // One file that cannot be read does not hold back the other agents.
            Err(error) => problems.push(format!("{}: {error}", target.agent)),
        }
    }
    if !problems.is_empty() {
        return Err(failure(problems.join("; ")));
    }
    Ok(Value::Object(states))
}

/// The app's command, word for word: the script comes from whichever MyTerm hosts the pane.
fn command(agent: &str, activity: &str) -> String {
    format!(
        r#"[ ! -r "${{MYTERM_RESOURCE_DIR:-}}/myterm-agent-hook" ] || exec /bin/sh "$MYTERM_RESOURCE_DIR/myterm-agent-hook" {agent} {activity} {HOOK_MARKER}"#
    )
}

fn install(home: &Path, target: &Target, preserving_status: bool) -> io::Result<()> {
    rolling_back(home, target, || {
        let path = home.join(target.settings);
        let mut root = read(&path)?;
        let mut hooks = hooks_of(&root, target, &path)?;
        for event in target.events {
            let mut entries = without_ours(hooks.get(event.name), &path)?;
            let mut entry = json!({"hooks": [{
                "type": "command",
                "command": command(target.agent, event.activity),
                "timeout": event.timeout,
            }]});
            if let Some(matcher) = event.matcher {
                entry["matcher"] = matcher.into();
            }
            entries.push(entry);
            hooks.insert(event.name.into(), entries.into());
        }
        put_hooks(&mut root, target, hooks);
        write(&path, &root)?;
        match target.status_settings {
            Some(status) => install_status(&home.join(status), preserving_status),
            None => Ok(()),
        }
    })
}

fn remove(home: &Path, target: &Target) -> io::Result<()> {
    rolling_back(home, target, || {
        let path = home.join(target.settings);
        if path.try_exists()? {
            let mut root = read(&path)?;
            let mut hooks = hooks_of(&root, target, &path)?;
            let before = hooks.clone();
            for event in target.events {
                let entries = without_ours(hooks.get(event.name), &path)?;
                // Dropping the key keeps the file as it was before anything was added.
                if entries.is_empty() {
                    hooks.remove(event.name);
                } else {
                    hooks.insert(event.name.into(), entries.into());
                }
            }
            if hooks != before {
                put_hooks(&mut root, target, hooks);
                write(&path, &root)?;
            }
        }
        match target.status_settings {
            Some(status) => remove_status(&home.join(status)),
            None => Ok(()),
        }
    })
}

/// Whether every event holds the hook this version writes.
fn installed(home: &Path, target: &Target) -> io::Result<bool> {
    let path = home.join(target.settings);
    let root = read(&path)?;
    let hooks = hooks_of(&root, target, &path)?;
    let all = target.events.iter().all(|event| {
        let expected = command(target.agent, event.activity);
        entries(hooks.get(event.name)).any(|entry| {
            entry.get("matcher").and_then(Value::as_str) == event.matcher
                && handlers(entry).any(|handler| {
                    handler.get("command").and_then(Value::as_str) == Some(&expected)
                        && handler.get("timeout").and_then(Value::as_u64) == Some(event.timeout)
                })
        })
    });
    let status = match target.status_settings {
        Some(status) => read(&home.join(status))?
            .get("statusLine")
            .is_some_and(|line| ours_status(line) && line.get("enabled") != Some(&Value::Bool(false))),
        None => true,
    };
    Ok(all && status)
}

fn refresh_in(home: &Path) -> io::Result<()> {
    let mut problems = Vec::new();
    for agent in remembered(home)? {
        let Some(target) = TARGETS.iter().find(|target| target.agent == agent) else {
            continue;
        };
        let outcome = stale(home, target).and_then(|stale| {
            if stale { install(home, target, true) } else { Ok(()) }
        });
        if let Err(error) = outcome {
            problems.push(format!("{agent}: {error}"));
        }
    }
    if problems.is_empty() { Ok(()) } else { Err(failure(problems.join("; "))) }
}

/// A hook of ours that says something else than this version would. A set with one deleted by hand
/// is not stale, and stays as the person left it.
fn stale(home: &Path, target: &Target) -> io::Result<bool> {
    let path = home.join(target.settings);
    let root = read(&path)?;
    let hooks = hooks_of(&root, target, &path)?;
    let hook = target.events.iter().any(|event| {
        let expected = command(target.agent, event.activity);
        entries(hooks.get(event.name)).flat_map(handlers).any(|handler| {
            handler.get("command").and_then(Value::as_str).is_some_and(|found| {
                found.ends_with(HOOK_MARKER)
                    && (found != expected
                        || handler.get("timeout").and_then(Value::as_u64) != Some(event.timeout))
            })
        })
    });
    let status = match target.status_settings {
        Some(status) => read(&home.join(status))?.get("statusLine").is_some_and(|line| {
            ours_status(line)
                && line.get("enabled") != Some(&Value::Bool(false))
                && line.get("command").and_then(Value::as_str)
                    != Some(&status_command(line.get(ORIGINAL_STATUS)))
        }),
        None => false,
    };
    Ok(hook || status)
}

/// The hooks by event. Antigravity keeps them in a group of its own, and holds the handlers of
/// events without a matcher directly.
fn hooks_of(root: &Map<String, Value>, target: &Target, path: &Path) -> io::Result<Map<String, Value>> {
    let key = if target.agent == "antigravity" { ANTIGRAVITY_GROUP } else { "hooks" };
    let mut hooks = match root.get(key) {
        None => Map::new(),
        Some(Value::Object(hooks)) => hooks.clone(),
        Some(_) => return Err(unexpected(path, key)),
    };
    if target.agent == "antigravity" {
        for event in target.events.iter().filter(|event| event.matcher.is_none()) {
            if let Some(Value::Array(direct)) = hooks.get_mut(event.name) {
                for handler in direct.iter_mut() {
                    *handler = json!({"hooks": [handler.take()]});
                }
            }
        }
    }
    Ok(hooks)
}

fn put_hooks(root: &mut Map<String, Value>, target: &Target, mut hooks: Map<String, Value>) {
    let key = if target.agent == "antigravity" {
        for event in target.events.iter().filter(|event| event.matcher.is_none()) {
            if let Some(Value::Array(wrapped)) = hooks.get_mut(event.name) {
                *wrapped = wrapped.iter().flat_map(handlers).cloned().collect();
            }
        }
        ANTIGRAVITY_GROUP
    } else {
        "hooks"
    };
    if hooks.is_empty() {
        root.remove(key);
    } else {
        root.insert(key.into(), hooks.into());
    }
}

fn unexpected(path: &Path, key: &str) -> io::Error {
    failure(format!(
        "{} holds something unexpected at {key}, so it was left alone.",
        path.display()
    ))
}

fn entries(value: Option<&Value>) -> impl Iterator<Item = &Value> {
    value.and_then(Value::as_array).into_iter().flatten()
}

fn handlers(entry: &Value) -> impl Iterator<Item = &Value> {
    entries(entry.get("hooks"))
}

fn ours(handler: &Value) -> bool {
    handler
        .get("command")
        .and_then(Value::as_str)
        .is_some_and(|command| command.ends_with(HOOK_MARKER))
}

/// An event's entries with our handlers taken out, and everybody else's as they were.
fn without_ours(value: Option<&Value>, path: &Path) -> io::Result<Vec<Value>> {
    let all = match value {
        None => return Ok(Vec::new()),
        Some(Value::Array(all)) => all,
        Some(_) => return Err(unexpected(path, "a hook event")),
    };
    Ok(all
        .iter()
        .filter_map(|entry| {
            if !handlers(entry).any(ours) {
                return Some(entry.clone());
            }
            let kept: Vec<Value> = handlers(entry).filter(|handler| !ours(handler)).cloned().collect();
            if kept.is_empty() {
                return None;
            }
            let mut entry = entry.clone();
            entry["hooks"] = kept.into();
            Some(entry)
        })
        .collect())
}

fn ours_status(line: &Value) -> bool {
    line.get("command")
        .and_then(Value::as_str)
        .is_some_and(|command| command.ends_with(STATUS_MARKER))
}

fn prior_command(original: Option<&Value>) -> &str {
    original
        .filter(|original| original.get("enabled") != Some(&Value::Bool(false)))
        .and_then(|original| original.get("command"))
        .and_then(Value::as_str)
        .unwrap_or("")
}

fn status_command(original: Option<&Value>) -> String {
    let quoted = format!("'{}'", prior_command(original).replace('\'', r"'\''"));
    format!(
        r#"if [ -r "${{MYTERM_RESOURCE_DIR:-}}/myterm-antigravity-status" ]; then exec /bin/sh "$MYTERM_RESOURCE_DIR/myterm-antigravity-status" {quoted}; else exec /bin/sh -c {quoted}; fi {STATUS_MARKER}"#
    )
}

fn install_status(path: &Path, preserving: bool) -> io::Result<()> {
    let mut root = read(path)?;
    let current = root.get("statusLine").cloned();
    let status = match &current {
        None => Map::new(),
        Some(Value::Object(status)) => status.clone(),
        Some(_) => return Err(unexpected(path, "statusLine")),
    };
    let managed = current.as_ref().is_some_and(ours_status);
    if preserving && !managed {
        return Ok(());
    }
    // The person's own line is kept inside ours, so that removal can put every option back.
    let original = if managed {
        status.get(ORIGINAL_STATUS).cloned().unwrap_or(Value::Null)
    } else {
        current.clone().unwrap_or(Value::Null)
    };
    let mut line = match (managed, &original) {
        (true, _) => status.clone(),
        (false, Value::Object(original)) => original.clone(),
        _ => Map::new(),
    };
    line.insert("type".into(), "command".into());
    let enabled = if preserving {
        status.get("enabled").cloned().unwrap_or(Value::Bool(true))
    } else {
        Value::Bool(true)
    };
    line.insert("enabled".into(), enabled);
    if !managed && prior_command(Some(&original)).is_empty() {
        line.insert("stack_with_default".into(), true.into());
    }
    line.insert("command".into(), status_command(Some(&original)).into());
    line.insert(ORIGINAL_STATUS.into(), original);
    root.insert("statusLine".into(), line.into());
    write(path, &root)
}

fn remove_status(path: &Path) -> io::Result<()> {
    let mut root = read(path)?;
    let Some(line) = root.get("statusLine").filter(|line| ours_status(line)) else {
        return Ok(());
    };
    match line.get(ORIGINAL_STATUS).cloned() {
        Some(Value::Null) | None => root.remove("statusLine"),
        Some(original) => root.insert("statusLine".into(), original),
    };
    write(path, &root)
}

/// Antigravity has two files, and half an installation is worse than none.
fn rolling_back(home: &Path, target: &Target, change: impl FnOnce() -> io::Result<()>) -> io::Result<()> {
    let Some(status) = target.status_settings else {
        return change();
    };
    let files = [home.join(target.settings), home.join(status)];
    let mut originals = Vec::new();
    for file in &files {
        originals.push(read_bytes(file)?);
    }
    let Err(error) = change() else {
        return Ok(());
    };
    let mut unrestored = Vec::new();
    for (file, original) in files.iter().zip(originals) {
        let restored = match original {
            Some(bytes) => replace(file, &bytes),
            None => forget(file),
        };
        if let Err(problem) = restored {
            unrestored.push(format!("{}: {problem}", file.display()));
        }
    }
    if unrestored.is_empty() {
        Err(error)
    } else {
        Err(failure(format!("{error} Could not restore {}", unrestored.join("; "))))
    }
}

fn read_bytes(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn forget(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

fn read(path: &Path) -> io::Result<Map<String, Value>> {
    let Some(bytes) = read_bytes(path)?.filter(|bytes| !bytes.is_empty()) else {
        return Ok(Map::new());
    };
    match serde_json::from_slice(&bytes) {
        Ok(Value::Object(root)) => Ok(root),
        _ => Err(failure(format!(
            "{} is not a JSON object, so it was left alone.",
            path.display()
        ))),
    }
}

fn write(path: &Path, root: &Map<String, Value>) -> io::Result<()> {
    let mut bytes = serde_json::to_vec_pretty(root)?;
    bytes.push(b'\n');
    replace(path, &bytes)
}

/// Whole or not at all, through a symlink rather than over it (a dotfiles folder often owns these
/// files), and with the permissions the file already had.
fn replace(path: &Path, contents: &[u8]) -> io::Result<()> {
    let real = match fs::canonicalize(path) {
        Ok(real) => real,
        Err(error) if error.kind() == io::ErrorKind::NotFound => path.to_owned(),
        Err(error) => return Err(error),
    };
    let directory = real.parent().ok_or(io::ErrorKind::InvalidInput)?;
    DirBuilder::new().recursive(true).mode(0o700).create(directory)?;
    let mode = match fs::metadata(&real) {
        Ok(metadata) => metadata.permissions().mode() & 0o777,
        Err(error) if error.kind() == io::ErrorKind::NotFound => 0o600,
        Err(error) => return Err(error),
    };
    let mut file = tempfile::NamedTempFile::new_in(directory)?;
    file.write_all(contents)?;
    file.as_file().set_permissions(fs::Permissions::from_mode(mode))?;
    file.persist(&real).map_err(|failure| failure.error)?;
    Ok(())
}

/// Which agents were installed from here, which is all `refresh_installed` may touch.
const REMEMBERED: &str = ".config/myterm/agent-hooks.json";

fn remembered(home: &Path) -> io::Result<Vec<String>> {
    Ok(read(&home.join(REMEMBERED))?
        .get("agents")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|agent| agent.as_str().map(str::to_owned))
        .collect())
}

fn remember(home: &Path, agent: &str, installed: bool) -> io::Result<()> {
    let path = home.join(REMEMBERED);
    let mut agents = remembered(home)?;
    let known = agents.iter().any(|known| known == agent);
    if known == installed {
        return Ok(());
    }
    if installed {
        agents.push(agent.to_owned());
    } else {
        agents.retain(|known| known != agent);
    }
    let mut root = Map::new();
    root.insert("agents".into(), agents.into());
    write(&path, &root)
}

#[cfg(test)]
#[path = "agent_hooks_tests.rs"]
mod tests;
