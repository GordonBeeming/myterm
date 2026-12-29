//! What the status strip shows about a conversation's folder. No command here reaches a remote.

use std::collections::BTreeMap;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use super::artifacts::{self, Origin};
use super::events::Status;
use super::process;

fn git(folder: &Path, environment: &BTreeMap<String, String>, args: &[&str]) -> Option<String> {
    let mut command = Command::new("git");
    command.arg("-C").arg(folder).args(args);
    if let Some(path) = environment.get("PATH") {
        command.env("PATH", path);
    }
    // A folder that is not a repository is ordinary, so failures carry nothing to report.
    let output = process::run(&mut command, None, Duration::from_secs(2), 8 * 1024).ok()?;
    let text = String::from_utf8(output.stdout).ok()?.trim().to_owned();
    (output.status.success() && !text.is_empty()).then_some(text)
}

fn name(path: &Path) -> Option<String> {
    Some(path.file_name()?.to_str()?.to_owned())
}

/// Repository, worktree and branch.
pub fn folder(folder: &Path, environment: &BTreeMap<String, String>) -> Status {
    let Some(paths) = git(
        folder,
        environment,
        &[
            "rev-parse",
            "--path-format=absolute",
            "--show-toplevel",
            "--git-common-dir",
        ],
    ) else {
        return Status::default();
    };
    let mut lines = paths.lines().map(Path::new);
    let top = lines.next();
    let common = lines.next();
    Status {
        worktree: top.and_then(name),
        repository: common.and_then(|common| {
            if common.file_name().is_some_and(|file| file == ".git") {
                common.parent().and_then(name)
            } else {
                name(common)
            }
        }),
        branch: git(folder, environment, &["symbolic-ref", "--short", "HEAD"]),
        ..Status::default()
    }
}

/// Read with the rest of the folder's state, so that collecting artifacts never has to.
pub fn origin(folder: &Path, environment: &BTreeMap<String, String>) -> Option<Origin> {
    git(folder, environment, &["remote", "get-url", "origin"])
        .as_deref()
        .and_then(artifacts::remote_origin)
}
