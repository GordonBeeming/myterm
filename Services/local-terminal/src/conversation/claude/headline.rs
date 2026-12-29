//! One line saying what a tool is doing, or did, from its name and main argument.

use serde_json::Value;
use std::path::Path;

const LIMIT: usize = 120;

fn argument(input: &Value, key: &str) -> Option<String> {
    let text = input.get(key)?.as_str()?.trim();
    let line = text.lines().next().unwrap_or_default();
    (!line.is_empty()).then(|| crate::conversation::util::prefix(line, LIMIT).to_owned())
}

fn file(input: &Value, key: &str) -> Option<String> {
    let path = argument(input, key)?;
    let name = Path::new(&path).file_name()?.to_string_lossy().into_owned();
    Some(name)
}

pub fn headline(tool: &str, input: &Value, done: bool) -> String {
    let tense = |running: &'static str, finished: &'static str| {
        if done {
            finished
        } else {
            running
        }
    };
    let (verb, target) = match tool {
        "Read" => ("Read", file(input, "file_path")),
        "Edit" | "MultiEdit" => (tense("Edit", "Edited"), file(input, "file_path")),
        "Write" => (tense("Write", "Wrote"), file(input, "file_path")),
        "NotebookEdit" => (tense("Edit", "Edited"), file(input, "notebook_path")),
        "Bash" => (tense("Run", "Ran"), argument(input, "command")),
        "Grep" => (
            tense("Search for", "Searched for"),
            argument(input, "pattern"),
        ),
        "Glob" => (tense("Find", "Found"), argument(input, "pattern")),
        "Agent" | "Task" => ("Subagent:", argument(input, "description")),
        "WebFetch" => (tense("Fetch", "Fetched"), argument(input, "url")),
        "WebSearch" => (
            tense("Search the web for", "Searched the web for"),
            argument(input, "query"),
        ),
        "TodoWrite" => return tense("Update the plan", "Updated the plan").into(),
        "ExitPlanMode" => return tense("Propose a plan", "Proposed a plan").into(),
        "AskUserQuestion" => return tense("Ask a question", "Asked a question").into(),
        "Skill" => (tense("Use skill", "Used skill"), argument(input, "skill")),
        _ => (
            tense("Use", "Used"),
            Some(tool.rsplit("__").next().unwrap_or(tool).to_owned()),
        ),
    };
    match target {
        Some(target) => format!("{verb} {target}"),
        None => format!("{verb} {tool}").replace(':', ""),
    }
}
