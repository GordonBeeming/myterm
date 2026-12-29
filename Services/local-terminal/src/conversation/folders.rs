//! The immediate subfolders of a folder, for picking a project.

use serde::Serialize;
use std::fs;
use std::path::{Path, PathBuf};

use super::protocol::{ErrorCode, Failure};

const LIMIT: usize = 200;
/// Entries looked at before giving up on a very large or slow folder.
const SCAN_LIMIT: usize = 10_000;
/// Far more than a `HEAD` or a worktree's pointer file holds.
const GIT_FILE_LIMIT: u64 = 4096;

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    name: String,
    is_repository: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    branch: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct Listing {
    path: String,
    entries: Vec<Entry>,
    truncated: bool,
}

pub fn list(path: &str, filter: Option<&str>) -> Result<Listing, Failure> {
    let directory = Path::new(path);
    if !directory.is_absolute() {
        return Err(Failure::invalid("The folder must be a full path."));
    }
    let read = fs::read_dir(directory).map_err(|error| {
        let code = if error.kind() == std::io::ErrorKind::NotFound {
            ErrorCode::NotFound
        } else {
            ErrorCode::Invalid
        };
        Failure::new(code, format!("Could not open the folder: {error}."))
    })?;
    let filter = filter.map(str::to_lowercase).unwrap_or_default();
    // A filter that starts with a dot is asking for the hidden folders.
    let hidden = filter.starts_with('.');
    let mut examined = 0;
    let mut names: Vec<String> = read
        .take(SCAN_LIMIT)
        .filter_map(|entry| {
            examined += 1;
            let entry = entry.ok()?;
            let name = entry.file_name().into_string().ok()?;
            ((hidden || !name.starts_with('.'))
                && name.to_lowercase().contains(&filter)
                && entry.path().is_dir())
            .then_some(name)
        })
        .collect();
    names.sort_by_key(|name| name.to_lowercase());
    let truncated = names.len() > LIMIT || examined == SCAN_LIMIT;
    names.truncate(LIMIT);
    Ok(Listing {
        path: path.to_owned(),
        entries: names
            .into_iter()
            .map(|name| {
                let git = directory.join(&name).join(".git");
                Entry {
                    is_repository: git.exists(),
                    branch: branch(&git),
                    name,
                }
            })
            .collect(),
        truncated,
    })
}

/// The branch from `.git/HEAD`, following the pointer file a worktree has instead.
fn branch(git: &Path) -> Option<String> {
    let directory = if git.is_file() {
        let pointer = small_file(git)?;
        let target = PathBuf::from(pointer.strip_prefix("gitdir:")?.trim());
        git.parent()?.join(target)
    } else {
        git.to_owned()
    };
    let head = small_file(&directory.join("HEAD"))?;
    Some(head.trim().strip_prefix("ref: refs/heads/")?.to_owned())
}

/// A regular file no larger than a git pointer can be. Anything else is not read.
fn small_file(path: &Path) -> Option<String> {
    let metadata = fs::metadata(path).ok()?;
    if !metadata.is_file() || metadata.len() > GIT_FILE_LIMIT {
        return None;
    }
    fs::read_to_string(path).ok()
}
