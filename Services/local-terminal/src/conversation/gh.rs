//! What a shell command did with issues, work items and pull requests, read from the command
//! and what it printed. Nothing is ever run.

use serde_json::Value;
use std::path::Path;

use super::artifacts::{self, Found, LIMIT};
use super::az;
use super::events::ArtifactKind;

/// The longest command read. Longer ones are scripts, not a lookup.
const COMMAND_LIMIT: usize = 64 * 1024;
/// How far substitutions may nest before the command is left alone.
const DEPTH_LIMIT: usize = 16;

const ISSUE_VERBS: &[&str] = &[
    "view", "create", "comment", "edit", "close", "reopen", "develop",
];
const PULL_VERBS: &[&str] = &[
    "view", "create", "comment", "edit", "review", "merge", "checks", "diff", "ready", "close",
    "reopen",
];
/// Flags whose next word is their value, so a number there is not the one looked up.
const VALUE_FLAGS: &[&str] = &[
    "-R",
    "--repo",
    "-b",
    "--body",
    "-F",
    "--body-file",
    "-t",
    "--title",
    "-q",
    "--jq",
    "--json",
    "-T",
    "--template",
    "-B",
    "--base",
    "-i",
    "--interval",
    "--milestone",
    "--subject",
    "--match-head-commit",
    "-A",
    "--author-email",
];

#[derive(Default)]
struct Segment {
    words: Vec<String>,
    /// Inside `$(…)`, so what it prints goes into the command and not into the output.
    captured: bool,
}

/// What `command` looked up or made with `gh` or `az`. `origin` is the `owner/repo` of
/// `folder`, which is what a bare number means to the CLI when no repository is named.
pub fn looked_up(
    command: &str,
    output: Option<&Value>,
    folder: &Path,
    origin: Option<&str>,
) -> Vec<Found> {
    if command.len() > COMMAND_LIMIT {
        return Vec::new();
    }
    let segments = Lexer::new(command).segments();
    let (mut named, mut guessed) = (Vec::new(), Vec::new());
    let (mut ran, mut azure, mut others, mut elsewhere) = (false, false, false, false);
    for segment in &segments {
        let mut words = segment.words.iter().map(String::as_str).peekable();
        let mut repository = None;
        while let Some(&word) = words.peek() {
            let Some((name, value)) = assignment(word) else {
                break;
            };
            if name == "GH_REPO" {
                repository = Some(value);
            }
            words.next();
        }
        let Some(program) = words.next() else {
            continue;
        };
        let arguments: Vec<&str> = words.collect();
        if let Some(call) = az::invocation(program, &arguments) {
            azure = true;
            for argument in &arguments {
                urls_in(argument, &mut named);
            }
            guessed.extend(call);
            continue;
        }
        match invocation(program, &arguments) {
            Some(call) => {
                ran = true;
                for argument in &arguments {
                    urls_in(argument, &mut named);
                }
                let repository = match call.repository.or(repository) {
                    // Another host's repository is not one on GitHub, nor is it the origin.
                    Some(spelled) => repository_of(spelled),
                    None => origin.filter(|_| !elsewhere).map(str::to_owned),
                };
                if let (Some(number), Some(repository)) = (call.number, repository) {
                    let found = artifacts::numbered(&repository, call.kind, number, false);
                    guessed.extend(artifacts::item(&found.url).map(|_| found));
                }
            }
            None if program == "cd" => {
                elsewhere |= !arguments.first().is_some_and(|to| within(to, folder));
            }
            None => {
                others |= !segment.captured
                    && !["export", "set", "unset", "true", "sleep"].contains(&program);
            }
        }
    }
    if !ran && !azure {
        return Vec::new();
    }
    // `az` answers in JSON, which is only its own when nothing else printed beside it.
    let mixed = others || (ran && azure);
    for text in printed(output) {
        if azure && !mixed {
            if let Ok(answer) = serde_json::from_str::<Value>(text) {
                az::answered(&answer, &mut named);
                continue;
            }
        }
        for line in text.lines() {
            if named.len() >= LIMIT {
                break;
            }
            if azure || others {
                // Only a line that is nothing but the address is surely the command's.
                let line = line.trim();
                let line = line.strip_prefix("url:").unwrap_or(line).trim();
                if artifacts::url_in(line) == Some(line) {
                    named.extend(if azure {
                        az::address(line, None)
                    } else {
                        artifacts::item(line)
                    });
                }
            } else {
                urls_in(line, &mut named);
            }
        }
    }
    // A real address says which of the two a number is, so it goes first.
    guessed.retain(|guess| named.iter().all(|found: &Found| found.key() != guess.key()));
    named.append(&mut guessed);
    named.truncate(LIMIT);
    named
}

fn urls_in(text: &str, found: &mut Vec<Found>) {
    for token in text.split(|c: char| c.is_whitespace() || "\"'<>|`[]()".contains(c)) {
        if found.len() >= LIMIT {
            return;
        }
        found.extend(artifacts::url_in(token).and_then(artifacts::item));
    }
}

/// A command's output as text, whether it came as a string or as blocks of them.
fn printed(output: Option<&Value>) -> Vec<&str> {
    match output {
        Some(Value::String(text)) => vec![text],
        Some(Value::Array(blocks)) => blocks
            .iter()
            .filter_map(|block| block["text"].as_str())
            .collect(),
        _ => Vec::new(),
    }
}

struct Invocation<'a> {
    kind: ArtifactKind,
    number: Option<u64>,
    repository: Option<&'a str>,
}

/// `program arguments` as a `gh issue` or `gh pr` command that concerns particular ones.
fn invocation<'a>(program: &str, arguments: &[&'a str]) -> Option<Invocation<'a>> {
    if program != "gh" && !program.ends_with("/gh") {
        return None;
    }
    let mut repository = None;
    let mut positional = Vec::new();
    let mut words = arguments.iter().copied();
    while let Some(word) = words.next() {
        if VALUE_FLAGS.contains(&word)
            || (["-c", "--comment", "-r", "--reason"].contains(&word)
                && positional.get(1) == Some(&"close"))
        {
            let value = words.next();
            if word == "-R" || word == "--repo" {
                repository = value;
            }
        } else if let Some(value) = word.strip_prefix("--repo=") {
            repository = Some(value);
        } else if let Some(value) = word.strip_prefix("-R").filter(|value| !value.is_empty()) {
            repository = Some(value.trim_start_matches('='));
        } else if !word.starts_with('-') {
            positional.push(word);
        }
    }
    let (noun, verb) = (*positional.first()?, *positional.get(1)?);
    let (kind, verbs) = match noun {
        "issue" => (ArtifactKind::Issue, ISSUE_VERBS),
        "pr" => (ArtifactKind::PullRequest, PULL_VERBS),
        _ => return None,
    };
    if !verbs.contains(&verb) {
        return None;
    }
    let number = positional
        .get(2)
        .filter(|_| verb != "create")
        .map(|word| word.trim_start_matches('#'))
        .and_then(|word| word.parse().ok())
        .filter(|number| *number > 0);
    Some(Invocation {
        kind,
        number,
        repository,
    })
}

/// `owner/repo` of what `--repo` or `GH_REPO` was given, if it is on GitHub.
fn repository_of(spelled: &str) -> Option<String> {
    let bare = spelled.strip_prefix("github.com/").unwrap_or(spelled);
    if artifacts::is_repository(bare) {
        return Some(bare.to_owned());
    }
    artifacts::github_repository(spelled)
}

fn within(path: &str, folder: &Path) -> bool {
    let path = Path::new(path);
    !path.starts_with("~")
        && !path.to_string_lossy().starts_with(['$', '-'])
        && !path
            .components()
            .any(|part| part == std::path::Component::ParentDir)
        && (path.is_relative() || path.starts_with(folder))
}

fn assignment(word: &str) -> Option<(&str, &str)> {
    let (name, value) = word.split_once('=')?;
    let valid = !name.is_empty()
        && !name.starts_with(|c: char| c.is_ascii_digit())
        && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_');
    valid.then_some((name, value))
}

/// What the word being read is.
#[derive(Default)]
enum Next {
    #[default]
    Argument,
    /// Where a redirection points.
    Redirect,
    /// What ends a here-document.
    Delimiter,
}

/// The command being read.
#[derive(Default)]
struct Command {
    words: Vec<String>,
    heredocs: Vec<String>,
    next: Next,
}

impl Command {
    fn take(&mut self, word: &mut Option<String>) {
        if let Some(word) = word.take() {
            match std::mem::take(&mut self.next) {
                Next::Argument => self.words.push(word),
                Next::Delimiter => self.heredocs.push(word),
                Next::Redirect => {}
            }
        }
    }
}

/// Splits a command line into the commands in it, honouring quotes, escapes, substitutions and
/// here-documents. It only reads: nothing is expanded.
struct Lexer {
    text: Vec<char>,
    at: usize,
    done: Vec<Segment>,
}

impl Lexer {
    fn new(command: &str) -> Self {
        Self {
            text: command.chars().collect(),
            at: 0,
            done: Vec::new(),
        }
    }

    fn segments(mut self) -> Vec<Segment> {
        self.list(0);
        self.done
    }

    fn next(&mut self) -> Option<char> {
        let c = self.text.get(self.at).copied();
        self.at += usize::from(c.is_some());
        c
    }

    fn peek(&self) -> Option<char> {
        self.text.get(self.at).copied()
    }

    /// Reads commands to the end, or to the `)` that closes the substitution being read.
    fn list(&mut self, depth: usize) {
        let mut command = Command::default();
        let mut word: Option<String> = None;
        let mut open = 0usize;
        while let Some(c) = self.next() {
            match c {
                '\'' => {
                    let word = word.get_or_insert_default();
                    while let Some(c) = self.next().filter(|c| *c != '\'') {
                        word.push(c);
                    }
                }
                '"' => self.quoted(word.get_or_insert_default(), depth),
                '\\' => match self.next() {
                    Some('\n') | None => {}
                    Some(c) => word.get_or_insert_default().push(c),
                },
                '$' if self.peek() == Some('(') => {
                    self.substitution(word.get_or_insert_default(), depth)
                }
                '#' if word.is_none() => {
                    while self.peek().is_some_and(|c| c != '\n') {
                        self.at += 1;
                    }
                }
                ' ' | '\t' => command.take(&mut word),
                '<' | '>' => {
                    // `2>` names a stream, not an argument.
                    if word
                        .as_ref()
                        .is_some_and(|word| word.chars().all(|c| c.is_ascii_digit()))
                    {
                        word = None;
                    }
                    command.take(&mut word);
                    let mut operator = String::from(c);
                    while let Some(next) = self.peek().filter(|c| "<>&-|".contains(*c)) {
                        operator.push(next);
                        self.at += 1;
                    }
                    command.next = if operator == "<<" || operator == "<<-" {
                        Next::Delimiter
                    } else {
                        Next::Redirect
                    };
                }
                '\n' => {
                    command.take(&mut word);
                    // A here-document is what the command was given, so it stays with it.
                    for delimiter in std::mem::take(&mut command.heredocs) {
                        let body = self.heredoc(&delimiter);
                        command.words.push(body);
                    }
                    self.end(&mut command, &mut word, depth);
                }
                '&' if self.peek() == Some('>') => {}
                ';' | '&' | '|' => self.end(&mut command, &mut word, depth),
                '(' => {
                    self.end(&mut command, &mut word, depth);
                    open += 1;
                }
                ')' => {
                    self.end(&mut command, &mut word, depth);
                    if open == 0 && depth > 0 {
                        return;
                    }
                    open = open.saturating_sub(1);
                }
                c => word.get_or_insert_default().push(c),
            }
        }
        self.end(&mut command, &mut word, depth);
    }

    fn end(&mut self, command: &mut Command, word: &mut Option<String>, depth: usize) {
        command.take(word);
        let words = std::mem::take(&mut command.words);
        if !words.is_empty() {
            self.done.push(Segment {
                words,
                captured: depth > 0,
            });
        }
    }

    fn quoted(&mut self, word: &mut String, depth: usize) {
        while let Some(c) = self.next() {
            match c {
                '"' => return,
                '\\' => match self.next() {
                    Some('\n') | None => {}
                    Some(c) => {
                        if !"\"\\$`".contains(c) {
                            word.push('\\');
                        }
                        word.push(c);
                    }
                },
                '$' if self.peek() == Some('(') => self.substitution(word, depth),
                c => word.push(c),
            }
        }
    }

    /// Reads the commands inside `$(…)`, and keeps its source as part of the word.
    fn substitution(&mut self, word: &mut String, depth: usize) {
        let from = self.at - 1;
        self.at += 1;
        if depth >= DEPTH_LIMIT {
            self.at = self.text.len();
        } else {
            self.list(depth + 1);
        }
        word.extend(&self.text[from..self.at]);
    }

    fn heredoc(&mut self, delimiter: &str) -> String {
        let mut body = String::new();
        while self.peek().is_some() {
            let mut line = String::new();
            while let Some(c) = self.next().filter(|c| *c != '\n') {
                line.push(c);
            }
            if line.trim_start_matches('\t') == delimiter {
                break;
            }
            body.push_str(&line);
            body.push('\n');
        }
        body
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(command: &str, output: &str) -> Vec<String> {
        looked_up(
            command,
            Some(&output.into()),
            Path::new("/work/client-a/app"),
            Some("client-a/app"),
        )
        .into_iter()
        .map(|found| found.url)
        .collect()
    }

    const ISSUE: &str = "https://github.com/client-a/app/issues/317";
    const PULL: &str = "https://github.com/client-a/app/pull/7";

    #[test]
    fn a_number_means_the_named_repository_or_the_folders() {
        for command in [
            "gh issue view 317",
            "gh issue view '#317' --json title,body -q .title",
            "cd /work/client-a/app && GH_PAGER= gh issue view 317 2>&1",
            "echo start; gh issue comment 317 --body \"see the 12 notes\"",
            "gh issue close -c 'done in 2' 317",
        ] {
            assert_eq!(found(command, ""), [ISSUE], "{command}");
        }
        for command in [
            "gh issue view 317 --repo client-a/other",
            "gh issue view -R github.com/client-a/other 317",
            "gh issue view --repo=client-a/other 317",
            "GH_REPO=client-a/other gh issue view 317",
        ] {
            assert_eq!(
                found(command, ""),
                ["https://github.com/client-a/other/issues/317"],
                "{command}"
            );
        }
        assert_eq!(found("gh pr checks 7 --watch -i 30", ""), [PULL]);
    }

    #[test]
    fn a_number_with_no_known_repository_is_left_alone() {
        for command in [
            "cd /work/other && gh issue view 317",
            "cd .. && gh issue view 317",
            "gh issue view 317 -R ghe.client-a.test/client-a/app",
        ] {
            assert!(found(command, "").is_empty(), "{command}");
        }
    }

    #[test]
    fn other_commands_are_not_lookups_whatever_they_print() {
        for command in [
            "gh issue list --limit 317",
            "gh api repos/client-a/app/issues/317",
            "echo gh issue view 317",
            "grep 'gh issue view 317' notes.md",
            "cat <<EOF\ngh issue view 317\nEOF",
            "ls # ; gh issue view 317",
        ] {
            assert!(found(command, ISSUE).is_empty(), "{command}");
        }
    }

    #[test]
    fn addresses_come_from_the_arguments_and_the_output() {
        assert_eq!(
            found(&format!("gh issue view {ISSUE}#issuecomment-1"), ""),
            [ISSUE]
        );
        assert_eq!(
            found("gh pr create --fill", &format!("Creating\n{PULL}\n")),
            [PULL]
        );
        let body = format!(
            "git push -q && gh pr create --title t --body \"$(cat <<'EOF'\nCloses {ISSUE} \"now\" (1)\nEOF\n)\""
        );
        assert_eq!(found(&body, PULL), [ISSUE, PULL]);
        assert_eq!(
            found("url=$(gh pr create --fill) && echo $url", PULL),
            [PULL]
        );
        // The real address settles whether a number was an issue or a pull request.
        assert_eq!(found("gh issue view 7", &format!("url:\t{PULL}\n")), [PULL]);
    }

    #[test]
    fn what_another_command_prints_is_not_read() {
        let notes = format!("see {ISSUE} for more\n{PULL}\n");
        assert_eq!(found("cat notes.md && gh pr create --fill", &notes), [PULL]);
        assert!(found("cat notes.md", &notes).is_empty());
    }

    #[test]
    fn odd_input_is_survived() {
        for command in [
            "gh issue view \"317",
            "$($($($($($($($($($($($($($($($($($($($( gh issue view 317",
            "gh issue view 317 <<EOF",
            ") ) gh pr",
        ] {
            found(command, "");
        }
    }
}
