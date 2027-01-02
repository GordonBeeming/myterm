//! The account layout key a server keeps in `server-account/layout-key.json`, so that the clients
//! it approves can read and write the one copy of the workspaces.

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use zeroize::Zeroizing;

const FILE: &str = "layout-key.json";
const LOCK: &str = "layout-key.lock";
const KEY_BYTES: usize = 32;
const LIMIT: u64 = 4096;
/// How many replaced keys are kept, so that a device that missed a rotation can still read what
/// was written under the key it has.
const PREVIOUS_KEPT: usize = 8;

/// The file: the key in use and the ones it replaced, newest first.
#[derive(Serialize, Deserialize)]
struct Stored {
    #[serde(flatten)]
    current: LayoutKey,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    previous: Vec<LayoutKey>,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LayoutKey {
    pub generation: u32,
    /// Unpadded base64url of 32 bytes.
    pub key: String,
}

impl std::fmt::Debug for LayoutKey {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // The key itself never reaches a log.
        write!(formatter, "LayoutKey {{ generation: {} }}", self.generation)
    }
}

impl LayoutKey {
    fn generate(generation: u32) -> Self {
        let mut bytes = Zeroizing::new([0_u8; KEY_BYTES]);
        rand::rngs::OsRng.fill_bytes(bytes.as_mut());
        Self {
            generation,
            key: URL_SAFE_NO_PAD.encode(bytes.as_ref()),
        }
    }

    /// Refuses a key that could not be used, so that a bad offer never replaces a good file.
    pub fn validate(&self) -> io::Result<()> {
        let length = URL_SAFE_NO_PAD
            .decode(&self.key)
            .map(|bytes| Zeroizing::new(bytes).len())
            .map_err(|_| invalid("The layout key is not base64url"))?;
        if self.generation == 0 || length != KEY_BYTES {
            return Err(invalid(
                "The layout key needs a generation and exactly 32 bytes",
            ));
        }
        Ok(())
    }
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

/// The key in the account folder, or `None` when there is none yet.
pub fn load(account: &Path) -> io::Result<Option<LayoutKey>> {
    Ok(read(account)?.map(|stored| stored.current))
}

/// The keys the one in use replaced, newest first.
pub fn previous(account: &Path) -> io::Result<Vec<LayoutKey>> {
    Ok(read(account)?.map_or_else(Vec::new, |stored| stored.previous))
}

fn read(account: &Path) -> io::Result<Option<Stored>> {
    let mut file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(account.join(FILE))
    {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    let metadata = file.metadata()?;
    // SAFETY: geteuid has no preconditions.
    if !metadata.is_file()
        || metadata.uid() != unsafe { libc::geteuid() }
        || metadata.mode() & 0o077 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "The layout key is not a private file of this account",
        ));
    }
    let mut text = Zeroizing::new(String::new());
    (&mut file).take(LIMIT).read_to_string(&mut text)?;
    let stored: Stored =
        serde_json::from_str(&text).map_err(|_| invalid("The layout key file is damaged"))?;
    for key in std::iter::once(&stored.current).chain(&stored.previous) {
        key.validate()?;
    }
    Ok(Some(stored))
}

/// Keeps an offered key when there is none or an older one. Says whether it was kept.
pub fn offer(account: &Path, offered: &LayoutKey) -> io::Result<bool> {
    offered.validate()?;
    locked(account, |current| {
        Ok(match current {
            Some(current) if offered.generation <= current.current.generation => (None, false),
            current => (Some(replace(current, offered.clone())), true),
        })
    })
}

/// Adds replaced keys that another server of the account kept. Nothing here changes the key in
/// use, so without one there is nothing to add them to.
pub fn remember(account: &Path, older: &[LayoutKey]) -> io::Result<()> {
    for key in older {
        key.validate()?;
    }
    locked(account, |current| {
        let Some(mut stored) = current else {
            return Ok((None, ()));
        };
        for key in older {
            let known = stored
                .previous
                .iter()
                .any(|kept| kept.generation == key.generation);
            if key.generation < stored.current.generation && !known {
                stored.previous.push(key.clone());
            }
        }
        stored
            .previous
            .sort_by_key(|key| std::cmp::Reverse(key.generation));
        stored.previous.truncate(PREVIOUS_KEPT);
        Ok((Some(stored), ()))
    })
}

/// The key, made now as the first generation when the account folder has none.
pub fn create_if_missing(account: &Path) -> io::Result<LayoutKey> {
    locked(account, |current| {
        Ok(match current {
            Some(current) => (None, current.current),
            None => {
                let first = LayoutKey::generate(1);
                (Some(replace(None, first.clone())), first)
            }
        })
    })
}

/// A new key one generation up, for when a device is removed.
pub fn rotate(account: &Path) -> io::Result<LayoutKey> {
    locked(account, |current| {
        let generation = current
            .as_ref()
            .map_or(0, |stored| stored.current.generation)
            .checked_add(1)
            .ok_or_else(|| invalid("The layout key has no generations left"))?;
        let next = LayoutKey::generate(generation);
        Ok((Some(replace(current, next.clone())), next))
    })
}

fn replace(stored: Option<Stored>, next: LayoutKey) -> Stored {
    let mut previous = stored.map_or_else(Vec::new, |stored| {
        let mut previous = stored.previous;
        previous.insert(0, stored.current);
        previous
    });
    previous.truncate(PREVIOUS_KEPT);
    Stored {
        current: next,
        previous,
    }
}

/// Runs one read and replace with the other processes of this account held off.
fn locked<T>(
    account: &Path,
    change: impl FnOnce(Option<Stored>) -> io::Result<(Option<Stored>, T)>,
) -> io::Result<T> {
    let _lock = account_lock(account)?;
    let (replacement, result) = change(read(account)?)?;
    if let Some(replacement) = replacement {
        write(account, &replacement)?;
    }
    Ok(result)
}

/// Runs mailbox work while layout-key rotation is held off and the requested key is current.
pub fn with_current_generation<T>(
    account: &Path,
    generation: u32,
    work: impl FnOnce() -> io::Result<T>,
) -> io::Result<T> {
    let _lock = account_lock(account)?;
    let stored =
        read(account)?.ok_or_else(|| io::Error::other("The account layout key is unavailable."))?;
    if stored.current.generation != generation {
        return Err(io::Error::other("The account layout key changed."));
    }
    work()
}

fn account_lock(account: &Path) -> io::Result<fs::File> {
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(account.join(LOCK))?;
    // Held only for a read and a rename, so waiting for it is brief.
    lock.lock()?;
    Ok(lock)
}

fn write(account: &Path, stored: &Stored) -> io::Result<()> {
    let text = Zeroizing::new(serde_json::to_vec(stored).map_err(io::Error::other)?);
    // Created private, and renamed whole so that a reader never sees a part of it.
    let mut file = tempfile::NamedTempFile::new_in(account)?;
    file.write_all(&text)?;
    file.as_file().sync_all()?;
    file.persist(account.join(FILE))
        .map_err(|failure| failure.error)?;
    fs::File::open(account)?.sync_all()
}

/// Where the key file is, for callers that report it.
pub fn path(account: &Path) -> PathBuf {
    account.join(FILE)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn only_a_newer_usable_key_replaces_the_one_kept() -> io::Result<()> {
        let account = tempfile::tempdir()?;
        assert_eq!(load(account.path())?, None);
        let first = create_if_missing(account.path())?;
        assert_eq!(first.generation, 1);
        assert_eq!(create_if_missing(account.path())?, first);
        assert!(!offer(account.path(), &LayoutKey::generate(1))?);
        let third = LayoutKey::generate(3);
        assert!(offer(account.path(), &third)?);
        assert_eq!(load(account.path())?, Some(third));
        let short = LayoutKey {
            generation: 9,
            key: "c2hvcnQ".into(),
        };
        assert!(offer(account.path(), &short).is_err());
        assert_eq!(rotate(account.path())?.generation, 4);
        let mode = fs::metadata(path(account.path()))?.permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
        Ok(())
    }

    #[test]
    fn replaced_keys_are_kept_newest_first_and_only_so_many() -> io::Result<()> {
        let account = tempfile::tempdir()?;
        let first = create_if_missing(account.path())?;
        let second = rotate(account.path())?;
        assert_eq!(previous(account.path())?, vec![first.clone()]);
        let fifth = LayoutKey::generate(5);
        assert!(offer(account.path(), &fifth)?);
        assert_eq!(
            previous(account.path())?,
            vec![second.clone(), first.clone()]
        );
        let fourth = LayoutKey::generate(4);
        remember(
            account.path(),
            &[first.clone(), fourth.clone(), LayoutKey::generate(9)],
        )?;
        assert_eq!(previous(account.path())?, vec![fourth, second, first]);
        assert_eq!(load(account.path())?, Some(fifth));
        for _ in 0..PREVIOUS_KEPT + 2 {
            rotate(account.path())?;
        }
        assert_eq!(previous(account.path())?.len(), PREVIOUS_KEPT);
        Ok(())
    }

    #[test]
    fn a_key_others_can_read_is_refused() -> io::Result<()> {
        let account = tempfile::tempdir()?;
        create_if_missing(account.path())?;
        fs::set_permissions(path(account.path()), fs::Permissions::from_mode(0o644))?;
        assert!(load(account.path()).is_err());
        Ok(())
    }
}
