//! Links, issues, pull requests and files that appear in a conversation.

use serde_json::Value;
use std::path::Path;

use super::events::ArtifactKind;

#[derive(Debug, PartialEq, Eq)]
pub struct Found {
    pub kind: ArtifactKind,
    pub url: String,
    pub title: Option<String>,
    /// False when built from a bare number given to a command, which may turn out to be the
    /// other of an issue and a pull request.
    pub definitive: bool,
    /// The absolute path, for a file.
    pub path: Option<String>,
}

impl Found {
    /// What makes two finds the same artifact.
    pub fn key(&self) -> String {
        match &self.title {
            Some(title) => {
                let host = if self.url.starts_with("https://github.com/") {
                    "github"
                } else {
                    "azure-devops"
                };
                format!("{host}:{}", title.to_lowercase())
            }
            None => self.url.clone(),
        }
    }
}

const URL_LIMIT: usize = 2048;
/// The most artifacts one message, answer or tool field can add.
pub const LIMIT: usize = 200;
/// The most paths one answer can have looked up.
const CANDIDATE_LIMIT: usize = 1000;
/// The most files one conversation lists. The first ones found are the ones kept.
pub const FILE_LIMIT: usize = 200;
/// What the key of a file starts with, and no other artifact's does.
pub const FILE_KEY: &str = "file:";
/// The longest link target looked at. Longer ones are no path, and reading each of many nested
/// inside one another would cost the square of the line.
const TARGET_LIMIT: usize = 4096;

#[cfg(test)]
thread_local! {
    /// The bytes given to the steps that read text more closely than splitting it, so that
    /// tests can hold them to a bound.
    static WORKED: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

fn worked(_bytes: usize) {
    #[cfg(test)]
    WORKED.with(|worked| worked.set(worked.get() + _bytes));
}

/// Adds what a participant said to `found`, up to [`LIMIT`]. An issue or pull request counts
/// only as its whole URL, quoted or not: `#12` is as often a colour, an anchor or a heading.
/// Other links written as code are part of an example, so they are left out.
pub fn scan(text: &str, found: &mut Vec<Found>) {
    // Parentheses stay: an Azure project can have them, and `url_in` drops any it did not open.
    let mut addressed = false;
    for token in text.split(|c: char| c.is_whitespace() || "\"'<>|`[]".contains(c)) {
        if found.len() >= LIMIT {
            return;
        }
        addressed |= token.len() <= URL_LIMIT + 64 && token.contains("://");
        found.extend(url_in(token).and_then(item));
    }
    // With no address short enough to keep, there is nothing to tell apart from code.
    if !addressed {
        return;
    }
    let said = outside_code(text);
    for token in said.split(|c: char| c.is_whitespace() || "\"'<>|".contains(c)) {
        if found.len() >= LIMIT {
            return;
        }
        if let Some(url) = url_in(token) {
            if github_path(url).is_none() && azure_path(url).is_none() && !is_local(url) {
                found.push(link(url));
            }
        }
    }
}

/// The issue, work item or pull request `url` points at, or into, under its own address.
pub fn item(url: &str) -> Option<Found> {
    github_item(url).or_else(|| {
        let at = azure_path(url)?;
        azure_numbered(at.organization, at.project, at.repository, at.number)
    })
}

fn github_item(url: &str) -> Option<Found> {
    let (owner, repo, kind, number) = github_path(url)?;
    let repository = format!("{owner}/{repo}");
    (is_repository(&repository) && !is_placeholder(&repository))
        .then(|| numbered(&repository, kind, number, true))
}

fn github_path(url: &str) -> Option<(&str, &str, ArtifactKind, u64)> {
    let rest = url.strip_prefix("https://github.com/")?;
    // A query or fragment can spell anything, so only the path says what the page is.
    let mut parts = rest.split(['?', '#']).next()?.split('/');
    let (owner, repo, section, number) =
        (parts.next()?, parts.next()?, parts.next()?, parts.next()?);
    let kind = match section {
        "pull" => ArtifactKind::PullRequest,
        "issues" => ArtifactKind::Issue,
        _ => return None,
    };
    Some((owner, repo, kind, positive(number)?))
}

fn positive(digits: &str) -> Option<u64> {
    let plain = digits.bytes().all(|byte| byte.is_ascii_digit());
    digits.parse().ok().filter(|number| plain && *number > 0)
}

pub fn numbered(repository: &str, kind: ArtifactKind, number: u64, definitive: bool) -> Found {
    let section = if kind == ArtifactKind::PullRequest {
        "pull"
    } else {
        "issues"
    };
    Found {
        kind,
        url: format!("https://github.com/{repository}/{section}/{number}"),
        title: Some(format!("{repository}#{number}")),
        definitive,
        path: None,
    }
}

/// An Azure Boards work item, or with a repository a pull request. `project` and `repository`
/// are spelled as in a URL.
pub fn azure_numbered(
    organization: &str,
    project: &str,
    repository: Option<&str>,
    number: u64,
) -> Option<Found> {
    let placeholders = ["myorg", "contoso", "fabrikam", "{organization}", "example"];
    if organization.is_empty()
        || placeholders.contains(&organization.to_ascii_lowercase().as_str())
        || !organization
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-')
        || number == 0
    {
        return None;
    }
    let base = format!("https://dev.azure.com/{organization}/{project}");
    let name = format!("{organization}/{}", azure_name(project)?);
    let (kind, url, title) = match repository {
        Some(repository) => (
            ArtifactKind::PullRequest,
            format!("{base}/_git/{repository}/pullrequest/{number}"),
            format!("{name}/{}!{number}", azure_name(repository)?),
        ),
        None => (
            ArtifactKind::Issue,
            format!("{base}/_workitems/edit/{number}"),
            format!("{name}#{number}"),
        ),
    };
    (url.len() <= URL_LIMIT).then_some(Found {
        kind,
        url,
        title: Some(title),
        definitive: true,
        path: None,
    })
}

/// A project or repository as people write it, from how a URL spells it.
fn azure_name(spelled: &str) -> Option<String> {
    let name = percent_decoded(spelled)?;
    let usable = !name.is_empty()
        && !spelled.contains(['/', '?', '#', ' '])
        && !is_dots(&name)
        && !name.contains(|c: char| c.is_control() || "/\\{}".contains(c));
    usable.then_some(name)
}

struct AzurePath<'a> {
    organization: &'a str,
    project: &'a str,
    repository: Option<&'a str>,
    number: u64,
}

fn azure_path(url: &str) -> Option<AzurePath<'_>> {
    let rest = url.strip_prefix("https://")?;
    let end = rest.find(['?', '#']).unwrap_or(rest.len());
    let (path, after) = rest.split_at(end);
    let query = after
        .strip_prefix('?')
        .map_or("", |query| query.split('#').next().unwrap_or(query));
    let mut parts = path.split('/');
    let host = parts.next()?;
    let organization = if host.eq_ignore_ascii_case("dev.azure.com") {
        parts.next()?
    } else {
        host.strip_suffix(".visualstudio.com")?
    };
    let mut project = parts.next()?;
    if host != "dev.azure.com" && project.eq_ignore_ascii_case("DefaultCollection") {
        project = parts.next()?;
    }
    let parameter = |name: &str| {
        query
            .split('&')
            .filter_map(|pair| pair.split_once('='))
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .and_then(|(_, value)| positive(value))
    };
    let section = parts.next()?;
    let (repository, number) = match section {
        "_workitems" => match parts.next() {
            Some("edit") => (None, positive(parts.next()?)?),
            _ => (None, parameter("id")?),
        },
        "_boards" | "_backlogs" | "_sprints" => (None, parameter("workitem")?),
        "_git" => {
            let repository = parts.next()?;
            if parts.next()? != "pullrequest" {
                return None;
            }
            (Some(repository), positive(parts.next()?)?)
        }
        _ => return None,
    };
    Some(AzurePath {
        organization,
        project,
        repository,
        number,
    })
}

fn link(url: &str) -> Found {
    Found {
        kind: ArtifactKind::Link,
        url: url.to_owned(),
        title: None,
        definitive: true,
        path: None,
    }
}

/// `text` without its code spans and code blocks.
fn outside_code(text: &str) -> String {
    worked(text.len());
    let mut prose = String::with_capacity(text.len());
    let mut fence: Option<(char, usize)> = None;
    // An indented block starts after a blank line, outside a list.
    let (mut blank, mut listed, mut indented) = (true, false, false);
    for line in text.lines() {
        let quoted = line.trim_start_matches(['>', ' ']);
        let mark = quoted.chars().next().filter(|c| *c == '`' || *c == '~');
        let run = mark.map_or(0, |mark| quoted.chars().take_while(|c| *c == mark).count());
        if let Some((open, length)) = fence {
            if mark == Some(open) && run >= length && quoted[run..].trim().is_empty() {
                fence = None;
            }
            continue;
        }
        let deep = line.starts_with("    ") || line.starts_with('\t');
        // Outside a list, a line indented that far is code or more of a paragraph, never a fence.
        if let Some(mark) = mark.filter(|mark| {
            (!deep || listed) && run >= 3 && (*mark == '~' || !quoted[run..].contains('`'))
        }) {
            fence = Some((mark, run));
            continue;
        }
        indented = deep && (indented || (blank && !listed));
        blank = line.trim().is_empty();
        if !blank && !deep {
            let item = line.trim_start();
            listed = item.starts_with(['-', '*', '+'])
                || item
                    .trim_start_matches(|c: char| c.is_ascii_digit())
                    .starts_with(['.', ')']);
        }
        if !indented {
            prose.push_str(line);
        }
        prose.push('\n');
    }
    without_spans(&prose)
}

/// A span opens with a run of backticks and closes with one of the same length, in the same
/// paragraph. A run that never closes is only text.
fn without_spans(prose: &str) -> String {
    let mut said = String::with_capacity(prose.len());
    let (mut from, mut at) = (0, 0);
    // A line with only spaces on it ends a paragraph as much as an empty one.
    for line in prose.split_inclusive('\n') {
        if line.trim().is_empty() {
            spans_out(&prose[from..at], &mut said);
            said.push_str(line);
            from = at + line.len();
        }
        at += line.len();
    }
    spans_out(&prose[from..], &mut said);
    said
}

fn spans_out(paragraph: &str, said: &mut String) {
    let mut rest = paragraph;
    while let Some(at) = rest.find('`') {
        let run = rest[at..].bytes().take_while(|byte| *byte == b'`').count();
        let after = &rest[at + run..];
        said.push_str(&rest[..at]);
        said.push(' ');
        let mut from = 0;
        let close = loop {
            let Some(next) = after[from..].find('`') else {
                break None;
            };
            let start = from + next;
            let length = after[start..]
                .bytes()
                .take_while(|byte| *byte == b'`')
                .count();
            if length == run {
                break Some(start + length);
            }
            from = start + length;
        };
        rest = close.map_or(after, |end| &after[end..]);
    }
    said.push_str(rest);
}

/// Names that stand for "some repository" in instructions and examples.
fn is_placeholder(repository: &str) -> bool {
    let repository = repository.to_ascii_lowercase();
    ["org/repo", "owner/repo", "user/repo"].contains(&repository.as_str())
        || repository.starts_with("example/")
}

/// An address that means something only on the machine it was written on.
fn is_local(url: &str) -> bool {
    let after = url.split_once("://").map_or(url, |(_, after)| after);
    let authority = after.split(['/', '?', '#']).next().unwrap_or(after);
    let authority = authority.rsplit('@').next().unwrap_or(authority);
    let host = match authority.strip_prefix('[') {
        Some(bracketed) => bracketed.split(']').next().unwrap_or(bracketed),
        None => authority.split(':').next().unwrap_or(authority),
    };
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    host == "localhost"
        || host.ends_with(".localhost")
        || host == "::1"
        || host == "0.0.0.0"
        || host
            .parse::<std::net::Ipv4Addr>()
            .is_ok_and(|ip| ip.is_loopback())
}

pub fn url_in(token: &str) -> Option<&str> {
    let start = ["https://", "http://"]
        .iter()
        .filter_map(|scheme| token.find(scheme))
        .min()?;
    let mut url = token[start..].split('\\').next()?;
    // Bounded before any work that grows with it, with room for punctuation that will go.
    if url.len() > URL_LIMIT + 64 {
        return None;
    }
    worked(url.len());
    // A closing bracket belongs to the URL only if the URL opened it, and ends it otherwise.
    let mut open = 0usize;
    for (at, c) in url.char_indices() {
        match c {
            '(' => open += 1,
            ')' if open == 0 => {
                url = &url[..at];
                break;
            }
            ')' => open -= 1,
            _ => {}
        }
    }
    url = url.trim_end_matches(['.', ',', ';', ':', '!', '?', '*', ']', '}']);
    let host = url.split_once("://")?.1;
    (!host.is_empty() && !host.starts_with('/') && url.len() <= URL_LIMIT).then_some(url)
}

/// `.` and `..` move about a path instead of naming something in it.
fn is_dots(name: &str) -> bool {
    name == "." || name == ".."
}

pub fn is_repository(text: &str) -> bool {
    let Some((owner, name)) = text.split_once('/') else {
        return false;
    };
    !owner.is_empty()
        && !name.is_empty()
        && !is_dots(name)
        && owner.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
}

/// Adds the local files an answer points at: the targets of Markdown links, `file://` URLs, and
/// absolute paths in inline code. Fenced blocks are listings, not pointers, so they are skipped.
pub fn linked_files(text: &str, folder: &Path, found: &mut Vec<Found>) {
    let mut fenced = false;
    let mut tried = 0;
    for line in text.lines() {
        if line.trim_start().starts_with("```") {
            fenced = !fenced;
            continue;
        }
        if fenced {
            continue;
        }
        let links = link_targets(line);
        // An unpaired backtick opens no code span.
        let spans = line.split('`').count().saturating_sub(1) / 2;
        let code = line
            .split('`')
            .skip(1)
            .step_by(2)
            .take(spans)
            .filter(|code| code.starts_with('/'));
        let urls = line
            .split(|c: char| c.is_whitespace() || "\"'<>`|()[]".contains(c))
            .filter(|token| token.starts_with("file://"))
            .map(|token| token.trim_end_matches(['.', ',', ';', ':', '!', '?']));
        for candidate in links.into_iter().chain(code).chain(urls) {
            // Each one costs a look at the disk, whether or not anything is there.
            tried += 1;
            if tried > CANDIDATE_LIMIT {
                return;
            }
            if found.len() >= LIMIT {
                return;
            }
            found.extend(file(candidate, folder));
        }
    }
}

/// The targets of the Markdown links in `line`, read once however many are left open.
fn link_targets(line: &str) -> Vec<&str> {
    let mut targets = Vec::new();
    // Where each open parenthesis is, and whether it opens a link.
    let mut open: Vec<(usize, bool)> = Vec::new();
    let mut angled = None;
    let mut previous = ' ';
    for (at, c) in line.char_indices() {
        match c {
            '(' => open.push((at + 1, previous == ']')),
            '<' if previous == '(' && open.last().is_some_and(|(_, link)| *link) => {
                angled = Some(at + 1);
                open.pop();
            }
            '>' => {
                if let Some(from) = angled.take() {
                    targets.push(&line[from..at]);
                }
            }
            ')' => {
                if let Some((from, true)) = open.pop().filter(|(from, _)| at - from <= TARGET_LIMIT)
                {
                    worked(at - from);
                    let target = line[from..at].trim();
                    // `path "title"`
                    targets.push(match target.split_once(" \"") {
                        Some((path, title)) if title.ends_with('"') => path.trim_end(),
                        _ => target,
                    });
                }
            }
            _ => {}
        }
        previous = c;
    }
    targets
}

/// The artifact for `candidate`, a path or `file://` URL, if it names a regular file now. Only
/// the file's metadata is read.
pub fn file(candidate: &str, folder: &Path) -> Option<Found> {
    if candidate.is_empty() || candidate.len() > URL_LIMIT {
        return None;
    }
    let (candidate, is_url) = match candidate.strip_prefix("file://") {
        Some(rest) => {
            let rest = rest.strip_prefix("localhost").unwrap_or(rest);
            if !rest.starts_with('/') {
                return None;
            }
            (rest, true)
        }
        None if candidate.contains("://") || candidate.starts_with('#') => return None,
        None => (candidate, false),
    };
    // Agents add `#L12` or `:12` to say where in the file, and either can be part of a name.
    let unanchored = candidate.split('#').next().unwrap_or(candidate);
    let mut unlined = unanchored;
    while let Some((before, number)) = unlined.rsplit_once(':') {
        if number.is_empty() || !number.bytes().all(|byte| byte.is_ascii_digit()) {
            break;
        }
        unlined = before;
    }
    let path = [candidate, unanchored, unlined]
        .into_iter()
        .filter(|spelling| !spelling.is_empty())
        .flat_map(|spelling| {
            let decoded = percent_decoded(spelling);
            // In a URL the escapes are always escapes.
            let literal = (!is_url).then(|| spelling.to_owned());
            literal.into_iter().chain(decoded)
        })
        .find_map(|spelling| {
            let path = folder.join(spelling).canonicalize().ok()?;
            path.metadata().ok()?.is_file().then_some(path)
        })?;
    let path = path.to_str()?.to_owned();
    Some(Found {
        kind: ArtifactKind::File,
        url: file_url(&path),
        title: None,
        definitive: true,
        path: Some(path),
    })
}

fn percent_decoded(text: &str) -> Option<String> {
    let mut bytes = Vec::with_capacity(text.len());
    let mut rest = text.as_bytes();
    while let Some((&byte, after)) = rest.split_first() {
        let escaped = (byte == b'%')
            .then(|| after.get(..2))
            .flatten()
            .and_then(|hex| std::str::from_utf8(hex).ok())
            .filter(|hex| hex.bytes().all(|byte| byte.is_ascii_hexdigit()))
            .and_then(|hex| u8::from_str_radix(hex, 16).ok());
        match escaped {
            Some(decoded) => {
                bytes.push(decoded);
                rest = &after[2..];
            }
            None => {
                bytes.push(byte);
                rest = after;
            }
        }
    }
    String::from_utf8(bytes).ok()
}

fn file_url(path: &str) -> String {
    let mut url = String::from("file://");
    for byte in path.bytes() {
        if byte.is_ascii_alphanumeric() || b"/-_.~".contains(&byte) {
            url.push(char::from(byte));
        } else {
            url.push_str(&format!("%{byte:02X}"));
        }
    }
    url
}

/// The files a finished tool call made. Edits to files that were already there are left out, so
/// that the list is not every source file an agent touched.
pub fn created_files(
    tool: &str,
    input: Option<&Value>,
    output: Option<&Value>,
    folder: &Path,
    found: &mut Vec<Found>,
) {
    let created: Vec<&str> = match tool {
        // Codex says what each change does.
        "apply_patch" => input
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter(|change| change["kind"]["type"] == "add")
            .filter_map(|change| change["path"].as_str())
            .collect(),
        // Claude's Write also overwrites, and only its result tells which it did.
        "Write"
            if output
                .and_then(|output| output.as_str().or_else(|| output[0]["text"].as_str()))
                .is_some_and(|said| said.starts_with("File created successfully")) =>
        {
            input
                .and_then(|input| input["file_path"].as_str())
                .into_iter()
                .collect()
        }
        _ => return,
    };
    for path in created {
        if found.len() >= LIMIT {
            return;
        }
        found.extend(file(path, folder));
    }
}

/// What a folder's `origin` says a bare number or id there refers to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Origin {
    /// `owner/repo`.
    GitHub(String),
    /// Each spelled as in a URL.
    Azure {
        organization: String,
        project: String,
        repository: String,
    },
}

/// `None` for a remote on neither GitHub nor Azure DevOps.
pub fn remote_origin(remote: &str) -> Option<Origin> {
    github_repository(remote)
        .map(Origin::GitHub)
        .or_else(|| azure_repository(remote.trim().trim_end_matches('/')))
}

fn azure_repository(remote: &str) -> Option<Origin> {
    let ssh = [
        "git@ssh.dev.azure.com:v3/",
        "ssh://git@ssh.dev.azure.com/v3/",
    ]
    .iter()
    .find_map(|prefix| remote.strip_prefix(prefix))
    .or_else(|| Some(remote.split_once("@vs-ssh.visualstudio.com:v3/")?.1));
    let (organization, project, repository) = if let Some(path) = ssh {
        let mut parts = path.split('/');
        let found = (parts.next()?, parts.next()?, parts.next()?);
        parts.next().is_none().then_some(found)?
    } else {
        let rest = remote.strip_prefix("https://")?;
        let (host, path) = rest.split_once('/')?;
        let host = host.rsplit_once('@').map_or(host, |(_, host)| host);
        let mut parts = path.split('/');
        let organization = if host == "dev.azure.com" {
            parts.next()?
        } else {
            host.strip_suffix(".visualstudio.com")?
        };
        let mut project = parts.next()?;
        if host != "dev.azure.com" && project.eq_ignore_ascii_case("DefaultCollection") {
            project = parts.next()?;
        }
        if parts.next()? != "_git" {
            return None;
        }
        let repository = parts.next()?;
        parts.next().is_none().then_some(())?;
        (organization, project, repository)
    };
    (!organization.is_empty() && !project.is_empty() && !repository.is_empty()).then(|| {
        Origin::Azure {
            organization: organization.to_owned(),
            project: project.to_owned(),
            repository: repository.to_owned(),
        }
    })
}

/// `owner/repo` of a GitHub remote.
pub fn github_repository(remote: &str) -> Option<String> {
    let rest = [
        "git@github.com:",
        "ssh://git@github.com/",
        "https://github.com/",
        "http://github.com/",
    ]
    .iter()
    .find_map(|prefix| remote.trim().strip_prefix(prefix))?;
    let rest = rest.trim_end_matches('/').trim_end_matches(".git");
    is_repository(rest).then(|| rest.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn urls(text: &str) -> Vec<String> {
        let mut found = Vec::new();
        scan(text, &mut found);
        found.into_iter().map(|found| found.url).collect()
    }

    fn collected(text: &str) -> Vec<String> {
        let mut found = Vec::new();
        scan(text, &mut found);
        found.into_iter().map(|found| found.url).collect()
    }

    #[test]
    fn parentheses_a_url_opened_stay_in_it() {
        let item = "https://dev.azure.com/client-a/App(Project)/_workitems/edit/5";
        for text in [
            item.to_owned(),
            format!("[five]({item})"),
            format!("(see {item})."),
            format!("({item})and more"),
        ] {
            assert_eq!(collected(&text), [item], "{text}");
        }
    }

    #[test]
    fn an_indented_line_is_not_a_fence() {
        let link = "https://client-a.test/page";
        for text in [
            format!("Example:\n\n    ```\n    code\n\n{link}"),
            format!("More of this\n    ```\n{link}"),
        ] {
            assert_eq!(collected(&text), [link], "{text}");
        }
        let fenced = format!("- step\n\n    ```\n    {link}\n    ```");
        assert!(collected(&fenced).is_empty());
    }

    #[test]
    fn a_blank_line_with_spaces_ends_a_paragraph() {
        let link = "https://client-a.test/page";
        let text = format!("an odd ` mark\n  \t\n{link}\n\nand ` another");
        assert_eq!(collected(&text), [link]);
    }

    #[test]
    fn a_very_long_token_is_dropped_without_being_worked_over() {
        let token = format!("https://a.test/{}", ")".repeat(4 * 1024 * 1024));
        WORKED.set(0);
        assert!(urls(&token).is_empty());
        // Its end is found and its length is seen; nothing reads it again.
        assert_eq!(WORKED.get(), 0);
        assert_eq!(urls("(https://a.test/b))."), ["https://a.test/b"]);
    }

    #[test]
    fn stops_collecting_at_the_limit() {
        let text = "https://client-a.test/a ".repeat(LIMIT * 3);
        assert_eq!(urls(&text).len(), LIMIT);
    }

    #[test]
    fn a_number_alone_is_never_an_issue() {
        let text = "Green #166534, fixes #12, see client-a/app#3 and docs/page.md#4.";
        assert!(urls(text).is_empty());
    }

    #[test]
    fn leaves_out_code_local_addresses_and_placeholders() {
        let text = "``x ` y`` `https://client-a.test/no`\n\
            ```\nhttps://client-a.test/fenced\n```\n\
            \n    https://client-a.test/indented\n\n\
            http://localhost:17877/browse http://127.0.0.1/a http://[::1]:8/ \
            http://app.localhost/ file:///tmp/a \
            https://github.com/org/repo/issues/9 https://github.com/example/thing/pull/4";
        assert!(urls(text).is_empty(), "{:?}", urls(text));
        // A backtick that never closes hides nothing.
        assert_eq!(urls("a ` then https://client-a.test/a").len(), 1);
    }

    #[test]
    fn issues_and_pull_requests_are_named_by_their_own_address() {
        let text = "`https://github.com/client-a/app/issues/3#issuecomment-9` and \
            [this](https://github.com/client-a/app/pull/7/files?w=1).\n\
            ```\ngh pr view https://github.com/client-a/app/pull/8\n```";
        assert_eq!(
            urls(text),
            [
                "https://github.com/client-a/app/issues/3",
                "https://github.com/client-a/app/pull/7",
                "https://github.com/client-a/app/pull/8"
            ]
        );
        assert_eq!(
            urls("See (https://example.com/a_(b))."),
            ["https://example.com/a_(b)"]
        );
        assert_eq!(
            github_repository("git@github.com:o/r.git\n").as_deref(),
            Some("o/r")
        );
    }

    #[test]
    fn azure_devops_work_items_and_pull_requests() {
        let base = "https://dev.azure.com/client-a/App%20Project";
        let items = |text: &str| {
            let mut found = Vec::new();
            scan(text, &mut found);
            found
                .into_iter()
                .map(|found| (found.url.clone(), found.title.unwrap_or_default()))
                .collect::<Vec<_>>()
        };
        let work = (
            format!("{base}/_workitems/edit/5"),
            "client-a/App Project#5".to_owned(),
        );
        for spelled in [
            format!("{base}/_workitems/edit/5/"),
            format!("`{base}/_workitems?id=5&_a=edit`"),
            format!("{base}/_boards/board/t/Team/Stories?workitem=5"),
            "https://client-a.visualstudio.com/App%20Project/_workitems/edit/5".to_owned(),
            "https://client-a.visualstudio.com/DefaultCollection/App%20Project/_workitems/edit/5"
                .to_owned(),
        ] {
            assert_eq!(items(&spelled), std::slice::from_ref(&work), "{spelled}");
        }
        assert_eq!(
            items(&format!(
                "```\n{base}/_git/app/pullrequest/7?_a=files#x\n```"
            )),
            [(
                format!("{base}/_git/app/pullrequest/7"),
                "client-a/App Project/app!7".to_owned()
            )]
        );
        for placeholder in [
            "myorg",
            "Contoso",
            "fabrikam",
            "%7Borganization%7D",
            "example",
        ] {
            let url = format!("https://dev.azure.com/{placeholder}/app/_workitems/edit/5");
            assert!(items(&url).is_empty(), "{url}");
        }
        // Other pages there are ordinary links.
        assert_eq!(items(&format!("{base}/_git/app")).len(), 1);
    }

    #[test]
    fn only_the_path_of_an_address_says_what_it_is() {
        for url in [
            "https://github.com/client-a/app?issues/42",
            "https://github.com/client-a/app#pull/42",
            "https://github.com/client-a/app/issues/0",
            "https://github.com/client-a/app/issues/+4",
            "https://github.com/client-a/../issues/4",
            "https://github.com.evil.test/client-a/app/issues/4",
            "https://user@github.com/client-a/app/issues/4",
            "https://github.com:8443/client-a/app/issues/4",
            "https://github.com./client-a/app/issues/4",
            "https://g\u{0456}thub.com/client-a/app/issues/4",
            "https://dev.azure.com.evil.test/client-a/app/_workitems/edit/4",
            "https://user@dev.azure.com/client-a/app/_workitems/edit/4",
            "https://dev.azure.com:8443/client-a/app/_workitems/edit/4",
            "https://dev.azure.com./client-a/app/_workitems/edit/4",
            "https://evil.test.visualstudio.com/app/_workitems/edit/4",
            "https://client-a.visualstudio.com.evil.test/app/_workitems/edit/4",
            "https://dev.azure.com/client-a/app?x=/_workitems/edit/4",
            "https://dev.azure.com/client-a/%2E%2E/_workitems/edit/4",
            "https://dev.azure.com/client-a/app/_workitems/edit/+4",
        ] {
            assert!(item(url).is_none(), "{url}");
        }
    }

    #[test]
    fn links_left_open_are_read_once() {
        let mut found = Vec::new();
        let nested = format!("{}{}", "](".repeat(300_000), ")".repeat(300_000));
        let lines = ["](", "](<", "](a)"].map(|piece| piece.repeat(300_000));
        for line in lines.iter().chain([&nested]) {
            WORKED.set(0);
            linked_files(line, Path::new("/nowhere"), &mut found);
            // Targets are read at most once each, apart from the few short ones nested.
            assert!(WORKED.get() <= line.len().max(TARGET_LIMIT * TARGET_LIMIT));
        }
        assert!(found.is_empty());
    }

    #[test]
    fn a_remote_says_where_a_number_belongs() {
        let azure = Some(Origin::Azure {
            organization: "client-a".into(),
            project: "App%20Project".into(),
            repository: "app".into(),
        });
        for remote in [
            "https://client-a@dev.azure.com/client-a/App%20Project/_git/app",
            "git@ssh.dev.azure.com:v3/client-a/App%20Project/app",
            "https://client-a.visualstudio.com/DefaultCollection/App%20Project/_git/app\n",
            "client-a@vs-ssh.visualstudio.com:v3/client-a/App%20Project/app",
        ] {
            assert_eq!(remote_origin(remote), azure, "{remote}");
        }
        assert_eq!(
            remote_origin("git@github.com:client-a/app.git"),
            Some(Origin::GitHub("client-a/app".into()))
        );
        for remote in [
            "https://dev.azure.com.evil.test/client-a/p/_git/app",
            "git@github.com.evil.test:client-a/app.git",
            "/srv/git/app.git",
        ] {
            assert_eq!(remote_origin(remote), None, "{remote}");
        }
    }
}
