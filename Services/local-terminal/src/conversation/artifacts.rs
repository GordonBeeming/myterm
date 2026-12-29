//! Links, issue references and files that appear in a conversation.

use serde_json::Value;
use std::path::Path;

use super::events::ArtifactKind;

#[derive(Debug, PartialEq, Eq)]
pub struct Found {
    pub kind: ArtifactKind,
    pub url: String,
    pub title: Option<String>,
    /// False for a `#123` reference, which may turn out to be a pull request.
    pub definitive: bool,
    /// The absolute path, for a file.
    pub path: Option<String>,
}

impl Found {
    /// What makes two finds the same artifact.
    pub fn key(&self) -> String {
        match &self.title {
            Some(title) => format!("github:{}", title.to_lowercase()),
            None => self.url.clone(),
        }
    }
}

const URL_LIMIT: usize = 2048;
/// The most artifacts one message, answer or tool field can add.
pub const LIMIT: usize = 200;
/// The most files one conversation lists. The first ones found are the ones kept.
pub const FILE_LIMIT: usize = 200;
/// What the key of a file starts with, and no other artifact's does.
pub const FILE_KEY: &str = "file:";

/// Adds what `text` mentions to `found`, up to [`LIMIT`]. `origin` is the `owner/repo` that a
/// bare `#123` refers to.
pub fn scan(text: &str, origin: Option<&str>, found: &mut Vec<Found>) {
    for token in text.split(|c: char| c.is_whitespace() || "\"'<>`|".contains(c)) {
        if found.len() >= LIMIT {
            return;
        }
        if let Some(url) = url_in(token) {
            found.push(classify(url));
        } else {
            references(token, origin, found);
        }
    }
}

/// Scans every string inside a tool's input or output.
pub fn scan_value(value: &Value, origin: Option<&str>, found: &mut Vec<Found>) {
    match value {
        Value::String(text) => scan(text, origin, found),
        Value::Array(values) => {
            for value in values {
                if found.len() >= LIMIT {
                    return;
                }
                scan_value(value, origin, found);
            }
        }
        Value::Object(map) => {
            for value in map.values() {
                if found.len() >= LIMIT {
                    return;
                }
                scan_value(value, origin, found);
            }
        }
        _ => {}
    }
}

fn url_in(token: &str) -> Option<&str> {
    let start = ["https://", "http://"]
        .iter()
        .filter_map(|scheme| token.find(scheme))
        .min()?;
    let mut url = token[start..].split('\\').next()?;
    // Bounded before any work that grows with it, with room for punctuation that will go.
    if url.len() > URL_LIMIT + 64 {
        return None;
    }
    // A closing bracket belongs to the URL only if the URL opened it.
    let opened = url.matches('(').count();
    let mut closed = url.matches(')').count();
    loop {
        url = url.trim_end_matches(['.', ',', ';', ':', '!', '?', '*', ']', '}']);
        match url.strip_suffix(')') {
            Some(rest) if opened < closed => {
                url = rest;
                closed -= 1;
            }
            _ => break,
        }
    }
    let host = url.split_once("://")?.1;
    (!host.is_empty() && !host.starts_with('/') && url.len() <= URL_LIMIT).then_some(url)
}

fn classify(url: &str) -> Found {
    let github = url.strip_prefix("https://github.com/").and_then(|rest| {
        let mut parts = rest.split(['/', '?', '#']);
        let (owner, repo, section, number) =
            (parts.next()?, parts.next()?, parts.next()?, parts.next()?);
        let kind = match section {
            "pull" => ArtifactKind::PullRequest,
            "issues" => ArtifactKind::Issue,
            _ => return None,
        };
        number
            .parse::<u64>()
            .ok()
            .map(|number| (kind, format!("{owner}/{repo}#{number}")))
    });
    let (kind, title) = match github {
        Some((kind, title)) => (kind, Some(title)),
        None => (ArtifactKind::Link, None),
    };
    Found {
        kind,
        url: url.to_owned(),
        title,
        definitive: true,
        path: None,
    }
}

fn references(token: &str, origin: Option<&str>, found: &mut Vec<Found>) {
    let token = token.trim_start_matches(['(', '[', '{', '*']);
    let Some((before, after)) = token.split_once('#') else {
        return;
    };
    let digits: String = after.chars().take_while(char::is_ascii_digit).collect();
    let rest = &after[digits.len()..];
    if digits.is_empty()
        || digits.len() > 9
        || digits.starts_with('0')
        || rest.starts_with(|c: char| c.is_alphanumeric() || c == '_' || c == '-')
    {
        return;
    }
    let repository = if before.is_empty() {
        origin
    } else {
        is_repository(before).then_some(before)
    };
    if let Some(repository) = repository {
        found.push(Found {
            kind: ArtifactKind::Issue,
            url: format!("https://github.com/{repository}/issues/{digits}"),
            title: Some(format!("{repository}#{digits}")),
            definitive: false,
            path: None,
        });
    }
}

fn is_repository(text: &str) -> bool {
    let Some((owner, name)) = text.split_once('/') else {
        return false;
    };
    !owner.is_empty()
        && !name.is_empty()
        && owner.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
}

/// Adds the local files an answer points at: the targets of Markdown links, `file://` URLs, and
/// absolute paths in inline code. Fenced blocks are listings, not pointers, so they are skipped.
pub fn linked_files(text: &str, folder: &Path, found: &mut Vec<Found>) {
    let mut fenced = false;
    for line in text.lines() {
        if line.trim_start().starts_with("```") {
            fenced = !fenced;
            continue;
        }
        if fenced {
            continue;
        }
        let links = line
            .match_indices("](")
            .map(|(at, _)| target(&line[at + 2..]));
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
        for candidate in links.flatten().chain(code).chain(urls) {
            if found.len() >= LIMIT {
                return;
            }
            found.extend(file(candidate, folder));
        }
    }
}

/// The target of a Markdown link, given what follows its `](`.
fn target(rest: &str) -> Option<&str> {
    if let Some(angled) = rest.strip_prefix('<') {
        return angled.split_once('>').map(|(target, _)| target);
    }
    let mut depth = 0;
    let end = rest.char_indices().find(|(_, c)| {
        match c {
            '(' => depth += 1,
            ')' if depth == 0 => return true,
            ')' => depth -= 1,
            _ => {}
        }
        false
    })?;
    let target = rest[..end.0].trim();
    // `path "title"`
    Some(match target.split_once(" \"") {
        Some((path, title)) if title.ends_with('"') => path.trim_end(),
        _ => target,
    })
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

    fn urls(text: &str, origin: Option<&str>) -> Vec<String> {
        let mut found = Vec::new();
        scan(text, origin, &mut found);
        found.into_iter().map(|found| found.url).collect()
    }

    #[test]
    fn a_very_long_token_is_dropped_without_being_worked_over() {
        let token = format!("https://a.test/{}", ")".repeat(4 * 1024 * 1024));
        let started = std::time::Instant::now();
        assert!(urls(&token, None).is_empty());
        assert!(started.elapsed() < std::time::Duration::from_secs(2));
        assert_eq!(urls("(https://a.test/b)).", None), ["https://a.test/b"]);
    }

    #[test]
    fn stops_collecting_at_the_limit() {
        let mut found = Vec::new();
        let value = serde_json::json!(vec!["https://example.com/a ".repeat(LIMIT); 3]);
        scan_value(&value, None, &mut found);
        assert_eq!(found.len(), LIMIT);
    }

    #[test]
    fn finds_links_and_references() {
        assert_eq!(
            urls(
                "See (https://example.com/a_(b)). `o/r#1` then #2, not a#3 or #4th.",
                Some("me/here")
            ),
            [
                "https://example.com/a_(b)",
                "https://github.com/o/r/issues/1",
                "https://github.com/me/here/issues/2"
            ]
        );
        assert_eq!(urls("#2 and https://", None), Vec::<String>::new());
        assert_eq!(
            classify("https://github.com/o/r/pull/7").kind,
            ArtifactKind::PullRequest
        );
        assert_eq!(
            github_repository("git@github.com:o/r.git\n").as_deref(),
            Some("o/r")
        );
    }
}
