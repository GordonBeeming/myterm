//! Which conversation hosts are running, told by a lock that each holds for as long as it does.
//! A process number would be used again after a while, and a lock goes with its process.

use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

use super::protocol::Failure;

const FOLDER: &str = "hosts";

pub struct Membership {
    id: i64,
    /// Given up when the host leaves.
    lock: Option<File>,
}

fn path(state_directory: &Path, id: i64) -> PathBuf {
    state_directory.join(FOLDER).join(format!("{id}.lock"))
}

fn failed(error: io::Error) -> Failure {
    Failure::internal(format!("Could not tell which conversation hosts run: {error}."))
}

fn lock(file: &File, how: libc::c_int) -> io::Result<()> {
    // SAFETY: the descriptor is open for as long as `file` is.
    match unsafe { libc::flock(file.as_raw_fd(), how | libc::LOCK_NB) } {
        -1 => Err(io::Error::last_os_error()),
        _ => Ok(()),
    }
}

impl Membership {
    pub fn take(state_directory: &Path, id: i64) -> Result<Self, Failure> {
        DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(state_directory.join(FOLDER))
            .map_err(failed)?;
        let file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path(state_directory, id))
            .map_err(failed)?;
        lock(&file, libc::LOCK_EX).map_err(failed)?;
        Ok(Self {
            id,
            lock: Some(file),
        })
    }

    pub fn id(&self) -> i64 {
        self.id
    }

    pub fn end(&mut self) {
        if let Some(file) = self.lock.take() {
            // Said, and not left to the file being closed: a program that is just being started has
            // a copy of it for a moment.
            if let Err(error) = lock(&file, libc::LOCK_UN) {
                log_error!("Could not give up a conversation host's lock: {error}");
            }
        }
    }
}

impl Drop for Membership {
    fn drop(&mut self) {
        self.end();
    }
}

/// Whether the host still runs. One that cannot be checked counts as running: taking what it has
/// would start its agents a second time.
pub fn is_running(state_directory: &Path, id: i64) -> Result<bool, Failure> {
    let file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path(state_directory, id))
    {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(failed(error)),
    };
    match lock(&file, libc::LOCK_SH) {
        Ok(()) => Ok(false),
        Err(error) if error.kind() == io::ErrorKind::WouldBlock => Ok(true),
        Err(error) => Err(failed(error)),
    }
}

/// Clears away after a host that has gone.
pub fn forget(state_directory: &Path, id: i64) {
    match fs::remove_file(path(state_directory, id)) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => {
            log_error!("Could not remove what a conversation host left behind: {error}");
        }
        _ => {}
    }
}
