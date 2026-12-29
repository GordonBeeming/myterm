//! What a shell command did with issues, work items and pull requests, read from the command
//! and what it printed. Nothing is ever run.

use serde_json::Value;
use std::collections::BTreeMap;
use std::path::Path;

use super::artifacts::{self, Found, Origin, LIMIT};
use super::az;
use super::events::ArtifactKind;
use super::util;

/// The longest command read. Longer ones are scripts, not a lookup.
const COMMAND_LIMIT: usize = 64 * 1024;
/// The most output read, whole or not at all for JSON.
const OUTPUT_LIMIT: usize = 256 * 1024;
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

/// What a command follows: the line itself, `&&`, `||` or a `|`, which changes nothing about
/// whether it runs.
#[derive(Clone, Copy, Default, PartialEq)]
enum Join {
    #[default]
    Then,
    And,
    Or,
    Pipe,
}

/// The line, or a `( … )` or `$( … )` in it: each is a shell of its own.
#[derive(Default)]
struct Scope {
    parent: Option<usize>,
    depth: usize,
    joined: Join,
    captured: bool,
    /// Negated with `!`, or a function's body.
    skipped: bool,
    /// Left running with `&`.
    background: bool,
    units: Vec<Unit>,
}

#[derive(Clone, Copy)]
enum Unit {
    Segment(usize),
    Scope(usize),
}

/// A command line taken apart.
struct Script {
    segments: Vec<Segment>,
    /// The line itself is the first.
    scopes: Vec<Scope>,
    /// An `||` somewhere, so the line can succeed without its last command.
    either: bool,
    /// Nested further than is followed.
    too_deep: bool,
}

#[derive(Default)]
struct Segment {
    joined: Join,
    scope: usize,
    skipped: bool,
    background: bool,
    words: Vec<String>,
    /// Inside `$(…)`, so what it prints goes into the command and not into the output.
    captured: bool,
    /// Its standard output went somewhere else.
    redirected: bool,
    /// Piped onward, or left running.
    detached: bool,
}

/// What a successful `command` looked up or made with `gh` or `az`. `origin` is what `folder`'s
/// remote was when the folder's state was last read, which is what a bare number means to
/// either CLI when the command does not say.
pub fn looked_up(
    command: &str,
    output: Option<&Value>,
    folder: &Path,
    origin: Option<&Origin>,
    environment: &BTreeMap<String, String>,
) -> Vec<Found> {
    if command.len() > COMMAND_LIMIT {
        return Vec::new();
    }
    let Script {
        segments,
        scopes,
        either,
        too_deep,
    } = Lexer::new(command).script();
    let (mut named, mut guessed) = (Vec::new(), Vec::new());
    let (mut ran, mut printers, mut elsewhere) = (false, 0, false);
    // What `gh` reads that decides which repository and host a number is on.
    let mut shell = Shell {
        repository: environment.get("GH_REPO").map(String::as_str),
        host: environment.get("GH_HOST").map(String::as_str),
        unknown_repository: false,
    };
    // What the shell held on the way into each subshell, outermost first.
    let mut outer: Vec<(usize, Shell)> = Vec::new();
    let mut unsure = unsure(&segments, &scopes);
    // Past the limit the shape of the line is not known, so nothing in it is certain.
    if too_deep {
        unsure.fill(true);
    }
    for (segment, &unsure) in segments.iter().zip(&unsure) {
        let within_scopes =
            std::iter::successors(Some(segment.scope), |&scope| scopes[scope].parent);
        let mut chain: Vec<usize> = within_scopes.filter(|&scope| scope > 0).collect();
        chain.reverse();
        let shared = outer
            .iter()
            .zip(&chain)
            .take_while(|((was, _), is)| was == *is)
            .count();
        if let Some(&(_, before)) = outer.get(shared) {
            shell = before;
            outer.truncate(shared);
        }
        outer.extend(chain[shared..].iter().map(|&scope| (scope, shell)));
        let mut words = segment.words.iter().map(String::as_str).peekable();
        let (mut repository, mut inline_host) = (None, None);
        while let Some(&word) = words.peek() {
            let Some((name, value)) = assignment(word) else {
                break;
            };
            match name {
                "GH_REPO" => repository = Some(value),
                "GH_HOST" => inline_host = Some(value),
                _ => {}
            }
            words.next();
        }
        let Some(program) = words.next() else {
            // A shell variable, which reaches `gh` only if the name was already exported.
            shell.unknown_repository |= repository.is_some();
            shell.host = inline_host.map(|_| "").or(shell.host);
            continue;
        };
        // What can have written some of the output.
        let quiet = ["cd", "export", "set", "unset", "true", "sleep"].contains(&program);
        printers += usize::from(!segment.captured && !quiet);
        let arguments: Vec<&str> = words.collect();
        if ["cd", "pushd"].contains(&program) {
            elsewhere |= !arguments.first().is_some_and(|to| within(to, folder));
        }
        // A part of a pipeline and a command left running have shells of their own.
        let own_shell = segment.detached || segment.joined == Join::Pipe;
        if ["export", "unset"].contains(&program) && !own_shell {
            for argument in &arguments {
                let (name, value) = match assignment(argument) {
                    Some((name, value)) => (name, Some(value)),
                    None => (*argument, None),
                };
                // Only a certain `export NAME=value` or `unset NAME` says what it holds now.
                let known = !unsure && (program == "unset" || value.is_some());
                let value = value.filter(|_| known && program == "export");
                match name {
                    "GH_REPO" => {
                        shell.repository = value;
                        shell.unknown_repository = !known;
                    }
                    "GH_HOST" => shell.host = if known { value } else { Some("") },
                    _ => {}
                }
            }
        }
        let origin = origin.filter(|_| !elsewhere);
        if let Some(call) = az::invocation(program, &arguments, origin) {
            ran = true;
            if unsure {
                continue;
            }
            for argument in &arguments {
                urls_in(argument, &mut named);
            }
            guessed.extend(call);
            continue;
        }
        if let Some(call) = invocation(program, &arguments) {
            ran = true;
            // It may not have run at all, so it says nothing about what was looked up.
            if unsure {
                continue;
            }
            for argument in &arguments {
                urls_in(argument, &mut named);
            }
            let foreign = inline_host
                .or(shell.host)
                .is_some_and(|host| !host.eq_ignore_ascii_case("github.com"));
            let repository = match call.repository.or(repository).or(shell.repository) {
                // `owner/repo` alone is on whatever host `gh` was pointed at.
                Some(spelled) if foreign && artifacts::is_repository(spelled) => None,
                // Another host's repository is not one on GitHub, nor is it the origin.
                Some(spelled) => repository_of(spelled),
                None => match origin {
                    Some(Origin::GitHub(repository)) if !foreign && !shell.unknown_repository => {
                        Some(repository.clone())
                    }
                    _ => None,
                },
            };
            if let (Some(number), Some(repository)) = (call.number, repository) {
                let found = artifacts::numbered(&repository, call.kind, number, false);
                guessed.extend(artifacts::item(&found.url).map(|_| found));
            }
        }
    }
    if !ran {
        return Vec::new();
    }
    // With more than one thing printing, or a capture and something else, nothing says whose
    // a line is.
    let text = printed(output);
    let ours = segments
        .iter()
        .filter(|segment| !segment.captured)
        .find_map(|segment| call_in(&segment.words));
    if let Some(cli) = ours.filter(|_| printers == 1) {
        read(&text, cli, &mut named);
    } else if !either {
        named.extend(created_last(&segments, &unsure, &text));
    }
    // A real address says which of the two a number is, so it goes first.
    guessed.retain(|guess| named.iter().all(|found: &Found| found.key() != guess.key()));
    named.append(&mut guessed);
    named.truncate(LIMIT);
    named
}

/// What `gh` takes from the shell it runs in.
#[derive(Clone, Copy)]
struct Shell<'a> {
    repository: Option<&'a str>,
    host: Option<&'a str>,
    /// `GH_REPO` may hold something this cannot tell.
    unknown_repository: bool,
}

/// Marks in `unsure` what a scope holds that may not have run although the line succeeded.
/// `runs` says the scope certainly ran, and `proven` that it also succeeded.
fn visit(
    scope: usize,
    runs: bool,
    proven: bool,
    segments: &[Segment],
    scopes: &[Scope],
    unsure: &mut [bool],
) {
    let joined = |unit: &Unit| match *unit {
        Unit::Segment(at) => segments[at].joined,
        Unit::Scope(inner) => scopes[inner].joined,
    };
    let ends = |unit: &Unit| match *unit {
        Unit::Segment(at) => (segments[at].skipped, segments[at].background),
        Unit::Scope(inner) => (scopes[inner].skipped, scopes[inner].background),
    };
    // The and-or lists in the scope, each a row of pipelines.
    let mut lists: Vec<Vec<Vec<Unit>>> = Vec::new();
    for &unit in &scopes[scope].units {
        let join = joined(&unit);
        match lists.last_mut().filter(|_| join != Join::Then) {
            Some(list) => match list.last_mut().filter(|_| join == Join::Pipe) {
                Some(pipeline) => pipeline.push(unit),
                None => list.push(vec![unit]),
            },
            None => lists.push(vec![vec![unit]]),
        }
    }
    let count = lists.len();
    for (index, list) in lists.iter().enumerate() {
        let either = list.iter().any(|pipeline| joined(&pipeline[0]) == Join::Or);
        // Nothing waits for a list left running, so the line says nothing of how it went.
        let background = list
            .iter()
            .flatten()
            .last()
            .is_some_and(|unit| ends(unit).1);
        // The last list of what succeeded ran every `&&` in it, and each of them succeeded.
        let holds = proven && !either && !background && index + 1 == count;
        let mut skippable = false;
        for pipeline in list {
            let join = joined(&pipeline[0]);
            skippable |= join == Join::Or || (join == Join::And && !holds);
            // `!` turns a pipeline's failure into success.
            let negated = ends(&pipeline[0]).0;
            for (member, unit) in pipeline.iter().enumerate() {
                let ran = runs && !skippable && !negated && !ends(unit).0;
                match *unit {
                    Unit::Segment(at) => unsure[at] = !ran,
                    // Only the last of a pipeline decides how it went, and what a
                    // substitution says of itself is not what the line says.
                    Unit::Scope(inner) => visit(
                        inner,
                        ran,
                        ran && holds && member + 1 == pipeline.len() && !scopes[inner].captured,
                        segments,
                        scopes,
                        unsure,
                    ),
                }
            }
        }
    }
}

/// Whether each segment may not have run although the line succeeded.
fn unsure(segments: &[Segment], scopes: &[Scope]) -> Vec<bool> {
    let mut unsure = vec![false; segments.len()];
    visit(0, true, true, segments, scopes, &mut unsure);
    // Loops and branches run their bodies some number of times, which may be none, and a
    // function's body runs only if something calls it.
    let mut blocks = Vec::new();
    let (mut defining, mut left) = (false, false);
    for (at, segment) in segments.iter().enumerate() {
        let words: Vec<&str> = segment.words.iter().map(String::as_str).collect();
        let first = words.first().copied().unwrap_or_default();
        defining |= first == "function" || words.contains(&"()");
        match first {
            "if" | "while" | "until" | "for" | "case" => blocks.push(true),
            "}" | "fi" | "done" | "esac" => {
                blocks.pop();
            }
            _ => {}
        }
        if first == "{" || (defining && words.contains(&"{")) {
            blocks.push(defining || unsure[at]);
            defining = false;
        }
        unsure[at] |= left || blocks.contains(&true);
        // The line can end here and still succeed.
        left |= match (first, words.get(1).copied()) {
            ("exit", None) => segment.joined != Join::Or,
            ("exit", Some(status)) => status == "0",
            ("exec", Some(_)) => true,
            _ => false,
        };
    }
    unsure
}

/// What a create that ends the line made. The line succeeded, so the create did, and the last
/// thing printed is the address it gives.
fn created_last(segments: &[Segment], unsure: &[bool], texts: &[&str]) -> Option<Found> {
    let (last, &unsure) = segments
        .iter()
        .zip(unsure)
        .rev()
        .find(|(segment, _)| !segment.captured)?;
    if unsure || last.redirected || last.detached {
        return None;
    }
    let (cli, kind) = create_in(&last.words)?;
    let line = texts
        .iter()
        .rev()
        .flat_map(|text| text.lines().rev())
        .map(str::trim)
        .find(|line| !line.is_empty())?;
    let found = artifacts::url_in(line)
        .filter(|url| *url == line)
        .and_then(artifacts::item)?;
    let on_github = found.url.starts_with("https://github.com/");
    (found.kind == kind && on_github == (cli == Cli::GitHub)).then_some(found)
}

/// What `words` makes, if it is one of the creates that print an address.
fn create_in(words: &[String]) -> Option<(Cli, ArtifactKind)> {
    let mut words = words
        .iter()
        .map(String::as_str)
        .skip_while(|word| assignment(word).is_some());
    let program = words.next()?;
    let arguments: Vec<&str> = words.collect();
    if let Some(call) = invocation(program, &arguments) {
        return call.creates.then_some((Cli::GitHub, call.kind));
    }
    az::invocation(program, &arguments, None)?;
    matches!(arguments[..], ["repos", "pr", "create", ..])
        .then_some((Cli::Azure, ArtifactKind::PullRequest))
}

/// Takes what the one command that printed had to say.
fn read(texts: &[&str], cli: Cli, named: &mut Vec<Found>) {
    let mut left = OUTPUT_LIMIT;
    for &text in texts {
        // `az` answers in JSON.
        if cli == Cli::Azure && text.len() <= left {
            if let Ok(answer) = serde_json::from_str::<Value>(text) {
                left -= text.len();
                az::answered(&answer, named);
                continue;
            }
        }
        let text = util::prefix(text, left);
        left -= text.len();
        for line in text.lines() {
            if named.len() >= LIMIT {
                return;
            }
            if cli == Cli::GitHub {
                urls_in(line, named);
            } else {
                // Only a line that is nothing but the address is surely what was asked for.
                let line = line.trim();
                if artifacts::url_in(line) == Some(line) {
                    named.extend(az::address(line, None));
                }
            }
        }
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Cli {
    GitHub,
    Azure,
}

/// Which CLI's item command `words` is, if it is one.
fn call_in(words: &[String]) -> Option<Cli> {
    let mut words = words
        .iter()
        .map(String::as_str)
        .skip_while(|word| assignment(word).is_some());
    let program = words.next()?;
    let arguments: Vec<&str> = words.collect();
    if invocation(program, &arguments).is_some() {
        Some(Cli::GitHub)
    } else {
        az::invocation(program, &arguments, None).map(|_| Cli::Azure)
    }
}

fn urls_in(text: &str, found: &mut Vec<Found>) {
    for token in text.split(|c: char| c.is_whitespace() || "\"'<>|`[]".contains(c)) {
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
    creates: bool,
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
        creates: verb == "create",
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
    /// What ends a here-document, and whether tabs before it are ignored.
    Delimiter { indented: bool },
}

/// The command being read.
#[derive(Default)]
struct Command {
    words: Vec<String>,
    heredocs: Vec<(String, bool)>,
    next: Next,
    redirected: bool,
}

impl Command {
    fn take(&mut self, word: &mut Option<String>) {
        if let Some(word) = word.take() {
            match std::mem::take(&mut self.next) {
                Next::Argument => self.words.push(word),
                Next::Delimiter { indented } => self.heredocs.push((word, indented)),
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
    /// An `||` somewhere, so the line can succeed without its last command.
    either: bool,
    /// What joins the next command to the one before it.
    join: Join,
    scopes: Vec<Scope>,
    /// The scope being read.
    scope: usize,
    /// The next command or group is not to be counted on to have run.
    skipped: bool,
    too_deep: bool,
}

impl Lexer {
    fn new(command: &str) -> Self {
        Self {
            text: command.chars().collect(),
            at: 0,
            done: Vec::new(),
            either: false,
            join: Join::Then,
            scopes: vec![Scope::default()],
            scope: 0,
            skipped: false,
            too_deep: false,
        }
    }

    fn script(mut self) -> Script {
        self.list(0);
        Script {
            segments: self.done,
            scopes: self.scopes,
            either: self.either,
            too_deep: self.too_deep,
        }
    }

    /// Starts a shell inside the one being read, and says whether it did. Past the limit,
    /// what follows stays where it is.
    fn enter(&mut self, captured: bool) -> bool {
        let depth = self.scopes[self.scope].depth;
        if depth >= DEPTH_LIMIT {
            self.too_deep = true;
            return false;
        }
        let inner = self.scopes.len();
        self.scopes[self.scope].units.push(Unit::Scope(inner));
        self.scopes.push(Scope {
            parent: Some(self.scope),
            depth: depth + 1,
            joined: self.join,
            captured,
            skipped: std::mem::take(&mut self.skipped),
            background: false,
            units: Vec::new(),
        });
        self.scope = inner;
        true
    }

    /// Marks what `&` leaves running.
    fn leave_running(&mut self) {
        match self.scopes[self.scope].units.last() {
            Some(&Unit::Segment(at)) => self.done[at].background = true,
            Some(&Unit::Scope(inner)) => self.scopes[inner].background = true,
            None => {}
        }
    }

    fn next(&mut self) -> Option<char> {
        let c = self.text.get(self.at).copied();
        self.at += usize::from(c.is_some());
        c
    }

    fn peek(&self) -> Option<char> {
        self.text.get(self.at).copied()
    }

    /// Whether only blanks come before the next `)`.
    fn closes_at_once(&self) -> bool {
        self.text[self.at..]
            .iter()
            .find(|c| !matches!(c, ' ' | '\t'))
            == Some(&')')
    }

    /// Reads commands to the end, or to the `)` that closes the substitution being read.
    fn list(&mut self, depth: usize) {
        let mut command = Command::default();
        let mut word: Option<String> = None;
        // The scope each open parenthesis was read in.
        let mut open: Vec<usize> = Vec::new();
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
                    let stream = word.take_if(|word| word.chars().all(|c| c.is_ascii_digit()));
                    if c == '>' && stream.is_none_or(|stream| stream == "1") {
                        command.redirected = true;
                        // After a `)` it is the command inside that was redirected.
                        if command.words.is_empty() && word.is_none() {
                            if let Some(last) = self.done.last_mut() {
                                last.redirected = true;
                            }
                        }
                    }
                    command.take(&mut word);
                    let mut operator = String::from(c);
                    while let Some(next) = self.peek().filter(|c| "<>&-|".contains(*c)) {
                        operator.push(next);
                        self.at += 1;
                    }
                    command.next = match operator.as_str() {
                        "<<" => Next::Delimiter { indented: false },
                        "<<-" => Next::Delimiter { indented: true },
                        _ => Next::Redirect,
                    };
                }
                '\n' => {
                    command.take(&mut word);
                    // A here-document is what the command was given, so it stays with it.
                    for (delimiter, indented) in std::mem::take(&mut command.heredocs) {
                        let body = self.heredoc(&delimiter, indented);
                        command.words.push(body);
                    }
                    self.end(&mut command, &mut word, depth);
                }
                '&' if self.peek() == Some('>') => {}
                ';' => self.end(&mut command, &mut word, depth),
                '&' | '|' => {
                    self.end(&mut command, &mut word, depth);
                    if self.peek() == Some(c) {
                        self.at += 1;
                        self.either |= c == '|';
                        self.join = if c == '|' { Join::Or } else { Join::And };
                    } else {
                        if let Some(last) = self.done.last_mut() {
                            last.detached = true;
                        }
                        // A pipeline runs or not as one; `&` ends the list.
                        self.join = if c == '|' {
                            // `|&` takes both streams into the pipe.
                            self.at += usize::from(self.peek() == Some('&'));
                            Join::Pipe
                        } else {
                            self.leave_running();
                            Join::Then
                        };
                    }
                }
                // `name()` starts a function; `name=()` is an empty array.
                '(' if self.closes_at_once()
                    && word
                        .as_ref()
                        .or(command.words.last())
                        .is_some_and(|name| !name.contains('=')) =>
                {
                    while self.next().is_some_and(|c| c != ')') {}
                    command.take(&mut word);
                    command.words.push("()".into());
                }
                '(' => {
                    let body = command.words.last().is_some_and(|word| word == "()");
                    self.end(&mut command, &mut word, depth);
                    open.push(self.scope);
                    self.skipped |= body;
                    // What joins the group is the group's, not its first command's.
                    if self.enter(false) {
                        self.join = Join::Then;
                    }
                }
                ')' => {
                    self.end(&mut command, &mut word, depth);
                    match open.pop() {
                        Some(outer) => {
                            self.scope = outer;
                            self.join = Join::Then;
                        }
                        None if depth > 0 => return,
                        None => {}
                    }
                }
                c => word.get_or_insert_default().push(c),
            }
        }
        self.end(&mut command, &mut word, depth);
    }

    fn end(&mut self, command: &mut Command, word: &mut Option<String>, depth: usize) {
        command.take(word);
        let redirected = std::mem::take(&mut command.redirected);
        let mut words = std::mem::take(&mut command.words);
        let negations = words.iter().take_while(|word| *word == "!").count();
        words.drain(..negations);
        self.skipped ^= negations % 2 == 1;
        if !words.is_empty() {
            let join = std::mem::replace(&mut self.join, Join::Then);
            self.scopes[self.scope]
                .units
                .push(Unit::Segment(self.done.len()));
            self.done.push(Segment {
                joined: join,
                scope: self.scope,
                skipped: std::mem::take(&mut self.skipped),
                background: false,
                words,
                captured: depth > 0,
                redirected,
                detached: false,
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
            // The command around it is still waiting for its own join.
            let (join, outer) = (self.join, self.scope);
            self.enter(true);
            self.join = Join::Then;
            self.list(depth + 1);
            self.scope = outer;
            self.join = join;
        }
        word.extend(&self.text[from..self.at]);
    }

    fn heredoc(&mut self, delimiter: &str, indented: bool) -> String {
        let mut body = String::new();
        while self.peek().is_some() {
            let mut line = String::new();
            while let Some(c) = self.next().filter(|c| *c != '\n') {
                line.push(c);
            }
            let end = if indented {
                line.trim_start_matches('\t')
            } else {
                line.as_str()
            };
            if end == delimiter {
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
        found_in(command, output, None)
    }

    fn found_in(command: &str, output: &str, origin: Option<&Origin>) -> Vec<String> {
        let folder = Path::new("/work/client-a/app");
        looked_up(
            command,
            Some(&output.into()),
            folder,
            origin,
            &BTreeMap::new(),
        )
        .into_iter()
        .map(|found| found.url)
        .collect()
    }

    const ISSUE: &str = "https://github.com/client-a/app/issues/317";
    const PULL: &str = "https://github.com/client-a/app/pull/7";
    const NAMED: &str = "gh issue view 317 -R client-a/app";

    fn origin() -> Origin {
        Origin::GitHub("client-a/app".into())
    }

    #[test]
    fn what_may_have_been_skipped_is_not_a_lookup() {
        for command in [
            format!("true || {NAMED}"),
            format!("true || (echo; {NAMED})"),
            format!("true || echo $({NAMED})"),
            format!("test -f x || true && {NAMED}"),
            format!("false && {NAMED}; true"),
            format!("false && echo | {NAMED}\ntrue"),
            format!("true || {{ :; {NAMED}; }}"),
            format!("if false\nthen\n {NAMED}\nfi"),
            format!("for x in; do\n {NAMED}\ndone"),
            format!("false && {}{NAMED}{}; true", "(".repeat(16), ")".repeat(16)),
            format!(
                "{}false && (echo; {NAMED}){}",
                "(".repeat(16),
                ")".repeat(16)
            ),
            format!("true | (false && {NAMED}) | cat"),
            format!("(false && {NAMED}) | cat"),
            format!("false && ({NAMED}) &"),
            format!("(false && {NAMED}) &"),
            format!("false && echo |& cat && {NAMED}; true"),
            format!("! {NAMED}"),
            format!("! ({NAMED})"),
            format!("! echo | {NAMED}"),
            format!("(false && {NAMED}) || true"),
            format!("{{ false && {NAMED}; }} || true"),
            format!("false && {{ echo; {NAMED}; }}; true"),
            format!("f() {{ echo; {NAMED}; }}"),
            format!("function f\n{{\n {NAMED}\n}}"),
            format!("f () ({NAMED})"),
            format!("false && echo $({NAMED}); true"),
            format!("echo $(false && {NAMED})"),
            format!("exit 0; {NAMED}"),
            format!("test -f x && exit; {NAMED}"),
            format!("exec true; {NAMED}"),
        ] {
            assert!(found(&command, "").is_empty(), "{command}");
        }
        for command in [
            format!("{NAMED} || true"),
            format!("cd /work && {NAMED}"),
            format!("echo; cd /work && {NAMED} | head"),
            format!("a || b; {NAMED}"),
            format!("if true; then echo; fi; {NAMED}"),
            format!("true | (true && {NAMED})"),
            format!("echo | {NAMED} | cat"),
            format!("({NAMED}) | cat"),
            format!("{NAMED} &"),
            format!("({NAMED}) &"),
            format!("! false && {NAMED}"),
            format!("cd /work || exit; {NAMED}"),
            format!("test -d . || exit 1; {NAMED}"),
            format!("exec 2>&1; {NAMED}"),
            format!("f() {{ echo; }}; {NAMED}"),
            format!("a=(); {NAMED}"),
        ] {
            assert_eq!(found(&command, ""), [ISSUE], "{command}");
        }
    }

    #[test]
    fn what_a_subshell_exports_stays_in_it() {
        let origin = origin();
        let asked = |command: &str| found_in(command, "", Some(&origin));
        const OTHER: &str = "https://github.com/client-b/app/issues/317";
        for command in [
            "(export GH_REPO=client-b/app); gh issue view 317",
            "echo $(export GH_REPO=client-b/app); gh issue view 317",
            "echo \"$(export GH_HOST=ghe.client-b.test)\"; gh issue view 317",
            "(export GH_HOST=ghe.client-b.test)\n(gh issue view 317)",
            "export GH_REPO=client-b/app | cat; gh issue view 317",
        ] {
            assert_eq!(asked(command), [ISSUE], "{command}");
        }
        for command in [
            "export GH_REPO=client-b/app; (gh issue view 317)",
            "(export GH_REPO=client-b/app; gh issue view 317)",
            "export GH_REPO=client-b/app; (unset GH_REPO); gh issue view 317",
        ] {
            assert_eq!(asked(command), [OTHER], "{command}");
        }
    }

    #[test]
    fn a_group_runs_as_what_joins_it() {
        for command in [
            format!("true && ({NAMED})"),
            format!("cd /work && (echo; {NAMED})"),
            format!("true && (true && ({NAMED}))"),
            format!("({NAMED}) || true"),
        ] {
            assert_eq!(found(&command, ""), [ISSUE], "{command}");
        }
        for command in [
            format!("false && ({NAMED}); true"),
            format!("false && (echo; {NAMED}); true"),
            format!("(false && {NAMED}); true"),
            format!("true || (true && ({NAMED}))"),
            format!("true && (false && {NAMED}; true)"),
        ] {
            assert!(found(&command, "").is_empty(), "{command}");
        }
    }

    #[test]
    fn an_exported_repository_or_host_decides_what_a_number_means() {
        let origin = origin();
        let asked = |command: &str| found_in(command, "", Some(&origin));
        const OTHER: &str = "https://github.com/client-b/app/issues/317";
        for command in [
            "export GH_REPO=client-b/app; gh issue view 317",
            "export GH_REPO=client-b/app\necho; gh issue view 317",
        ] {
            assert_eq!(asked(command), [OTHER], "{command}");
        }
        for command in [
            "export GH_REPO=client-b/app; unset GH_REPO; gh issue view 317",
            "GH_HOST=github.com gh issue view 317",
            "gh issue view 317 -R github.com/client-a/app",
        ] {
            assert_eq!(asked(command), [ISSUE], "{command}");
        }
        for command in [
            "GH_REPO=client-b/app; gh issue view 317",
            "export GH_REPO; gh issue view 317",
            "true || export GH_REPO=client-b/app; gh issue view 317",
            "GH_HOST=ghe.client-a.test gh issue view 317 -R client-a/app",
            "GH_HOST=ghe.client-a.test gh issue view 317",
            "export GH_HOST=ghe.client-a.test; gh issue view 317 -R client-a/app",
        ] {
            assert!(asked(command).is_empty(), "{command}");
        }
        let environment = BTreeMap::from([("GH_HOST".into(), "ghe.client-a.test".into())]);
        let folder = Path::new("/work/client-a/app");
        assert!(looked_up(NAMED, None, folder, Some(&origin), &environment).is_empty());
    }

    #[test]
    fn a_number_means_the_named_repository() {
        for command in [
            NAMED,
            "gh issue view '#317' -R client-a/app --json title -q .title",
            "cd /work && GH_PAGER= gh issue view 317 --repo=client-a/app 2>&1",
            "echo start; gh issue comment 317 -R client-a/app --body \"see the 12 notes\"",
            "gh issue close -c 'done in 2' 317 --repo github.com/client-a/app",
            "GH_REPO=client-a/app gh issue view 317",
        ] {
            assert_eq!(found(command, ""), [ISSUE], "{command}");
        }
        assert_eq!(
            found("gh pr checks 7 --watch -i 30 -Rclient-a/app", ""),
            [PULL]
        );
        for command in [
            "gh issue view 317",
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
            "echo gh issue view 317 -R client-a/app",
            "grep 'gh issue view 317' notes.md",
            "cat <<EOF\ngh issue view 317 -R client-a/app\nEOF",
            "ls # ; gh issue view 317 -R client-a/app",
            // Only `<<-` lets its end be indented.
            "cat <<EOF\n\tEOF\ngh issue view 317 -R client-a/app\nEOF",
        ] {
            assert!(found(command, ISSUE).is_empty(), "{command}");
        }
        let after = "cat <<-EOF\n\tEOF\ngh issue view 317 -R client-a/app";
        assert_eq!(found(after, ""), [ISSUE]);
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
        assert_eq!(found("cd app && gh pr create --fill", PULL), [PULL]);
        let body = format!(
            "gh pr create --title t --body \"$(cat <<'EOF'\nCloses {ISSUE} \"now\" (1)\nEOF\n)\""
        );
        assert_eq!(found(&body, PULL), [ISSUE, PULL]);
        // The real address settles whether a number was an issue or a pull request.
        assert_eq!(
            found(
                "gh issue view 7 -R client-a/app",
                &format!("url:\t{PULL}\n")
            ),
            [PULL]
        );
    }

    #[test]
    fn what_another_command_prints_is_not_read() {
        // The file holds an address of its own, alone on a line.
        let output = format!("{ISSUE}\n{PULL}\n");
        for command in [
            "cat notes.md && gh pr create --fill",
            "gh pr create --fill; cat notes.md",
            "gh pr view 7 | head",
            "url=$(gh pr create --fill) && cat notes.md",
            "cat notes.md",
        ] {
            let urls = found(command, &output);
            assert!(!urls.iter().any(|url| url == ISSUE), "{command}: {urls:?}");
        }
    }

    #[test]
    fn a_number_alone_means_the_folders_origin() {
        let origin = Some(Origin::GitHub("client-a/app".into()));
        let origin = origin.as_ref();
        for command in [
            "gh issue view 317",
            "cd /work/client-a/app && gh issue view 317",
            "cd src; gh issue view 317",
        ] {
            assert_eq!(found_in(command, "", origin), [ISSUE], "{command}");
        }
        for command in [
            "cd /work/other && gh issue view 317",
            "cd .. && gh issue view 317",
            "pushd ~/x; gh issue view 317",
            "gh issue view 317 -R ghe.client-a.test/client-a/app",
        ] {
            assert!(found_in(command, "", origin).is_empty(), "{command}");
        }
    }

    #[test]
    fn a_create_that_ends_the_line_owns_its_last_line() {
        let theirs = "https://github.com/client-a/app/pull/99";
        let output = format!("{theirs}\nCreating pull request\n{PULL}\n\n");
        for command in [
            "cat notes.md && gh pr create",
            "git push -q && gh pr create --fill 2>&1",
            "git add .; gh pr create --body \"$(cat <<EOF\nx\nEOF\n)\"",
        ] {
            assert_eq!(found(command, &output), [PULL], "{command}");
        }
        for command in [
            "cat notes.md && gh pr create | tee out.log",
            "cat notes.md && gh pr create; echo done",
            "cat notes.md && gh pr create &",
            "cat notes.md && (gh pr create) &",
            "cat notes.md && gh pr create > url.txt",
            "cat notes.md && (gh pr create) >url.txt",
            "cat notes.md || gh pr create",
            "gh pr create && cat notes.md",
            "cat notes.md && gh pr view 7",
            // A pull request is not what making an issue prints.
            "cat notes.md && gh issue create",
            "cat notes.md && az repos pr create",
        ] {
            assert!(found(command, &output).is_empty(), "{command}");
        }
        assert!(found("cat notes.md && gh pr create", &format!("{PULL}\ndone")).is_empty());
        let issue = format!("{theirs}\n{ISSUE}\n");
        assert_eq!(found("git push && gh issue create -t x", &issue), [ISSUE]);
    }

    #[test]
    fn large_output_is_read_only_so_far() {
        let output = format!("{}\n{PULL}\n", "x".repeat(OUTPUT_LIMIT));
        assert!(found("gh pr create --fill", &output).is_empty());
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
