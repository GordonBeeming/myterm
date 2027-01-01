//! Whether this machine holds conversations, kept beside the account so that it outlives a boot,
//! an update and another join. Never chosen means on, so "off" needs a record of its own: a
//! missing file cannot mean both.

use super::{Failure, Result};
use std::fs::{self, DirBuilder};
use std::io::{self, Write};
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};

/// The supervisor puts this one beside the socket, which is what starts the conversation host.
const ENABLED: &str = "conversations.enabled";
/// Its presence is the owner's "no". The app writes it empty when its setting goes off, and keeps
/// conversations its saved panes still hold; `STOP` also takes the live marker away.
const DISABLED: &str = "conversations.disabled";
const STOP: &[u8] = b"stop\n";

fn switches(account: &Path) -> Result<PathBuf> {
    let parent = account
        .canonicalize()?
        .parent()
        .map(Path::to_owned)
        .ok_or_else(|| Failure::new("The account folder has no parent."))?;
    Ok(parent.join("conversation-switches"))
}

/// A server that has just taken on an account holds conversations, unless its owner said no.
/// Full access and approving everything are never turned on from here.
pub(super) fn on_unless_turned_off(account: &Path) -> Result<()> {
    let directory = switches(account)?;
    if directory.join(DISABLED).try_exists()? {
        return Ok(());
    }
    keep(&directory, ENABLED, b"")
}

/// The owner's own choice, at this machine.
pub(super) fn set(account: &Path, on: bool) -> Result<serde_json::Value> {
    let directory = switches(account)?;
    if on {
        // The marker first: stopping between the two leaves the choice as it was.
        keep(&directory, ENABLED, b"")?;
        remove(&directory.join(DISABLED))?;
    } else {
        // The record first, so that nothing turns them back on in between.
        keep(&directory, DISABLED, STOP)?;
        remove(&directory.join(ENABLED))?;
    }
    Ok(serde_json::json!({ "conversations": if on { "on" } else { "off" } }))
}

fn keep(directory: &Path, name: &str, contents: &[u8]) -> Result<()> {
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(directory)?;
    // Created readable by this account alone, and in place whole.
    let mut file = tempfile::NamedTempFile::new_in(directory)?;
    file.write_all(contents)?;
    file.persist(directory.join(name))
        .map_err(|failure| failure.error)?;
    Ok(())
}

fn remove(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error.into()),
        _ => Ok(()),
    }
}
