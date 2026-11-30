use super::{Error, Result};
use ed25519_dalek::SigningKey;
use rand::rngs::OsRng;
use serde::{de::DeserializeOwned, Serialize};
use std::fs::{DirBuilder, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::Path;
use zeroize::Zeroizing;

pub(super) fn prepare_state_directory(directory: &Path) -> Result<()> {
    match DirBuilder::new().mode(0o700).create(directory) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error.into()),
    }
    validate_state_directory(directory)
}

pub(super) fn validate_state_directory(directory: &Path) -> Result<()> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(directory)?;
    validate_private(&file, true)
}

pub(super) fn read(path: &Path, limit: u64) -> Result<Vec<u8>> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    validate_private(&file, false)?;
    read_bounded(file, limit)
}

fn validate_private(file: &File, directory: bool) -> Result<()> {
    let info = file.metadata()?;
    let expected_type = if directory {
        info.is_dir()
    } else {
        info.is_file()
    };
    if !expected_type || info.uid() != unsafe { libc::geteuid() } || info.mode() & 0o077 != 0 {
        return Err(Error::UnsafeStatePermissions);
    }
    #[cfg(target_os = "macos")]
    macos::validate_permissions(file)?;
    Ok(())
}

#[cfg(target_os = "macos")]
mod macos {
    use super::{Error, File, Result};
    use std::io;
    use std::mem::MaybeUninit;
    use std::os::fd::AsRawFd;

    const ACL_TYPE_EXTENDED: libc::c_uint = 0x100;

    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, acl_type: libc::c_uint) -> *mut libc::c_void;
        fn acl_free(acl: *mut libc::c_void) -> libc::c_int;
    }

    pub(super) fn validate_permissions(file: &File) -> Result<()> {
        let fd = file.as_raw_fd();
        let mut mount = MaybeUninit::<libc::statfs>::uninit();
        if unsafe { libc::fstatfs(fd, mount.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error().into());
        }
        if unsafe { mount.assume_init() }.f_flags & libc::MNT_IGNORE_OWNERSHIP as u32 != 0 {
            return Err(Error::UnsafeStatePermissions);
        }
        let acl = unsafe { acl_get_fd_np(fd, ACL_TYPE_EXTENDED) };
        if !acl.is_null() {
            unsafe { acl_free(acl) };
            return Err(Error::UnsafeStatePermissions);
        }
        // Darwin reports ENOENT when the descriptor has no extended ACL.
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::ENOENT) {
            return Err(error.into());
        }
        Ok(())
    }
}

pub(super) fn read_bounded(input: impl Read, limit: u64) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    input.take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit {
        return Err(Error::InvalidArtifact);
    }
    Ok(bytes)
}

pub(super) fn read_json<T: DeserializeOwned>(path: &Path, limit: u64) -> Result<T> {
    serde_json::from_slice(&read(path, limit)?).map_err(|_| Error::InvalidArtifact)
}

pub(super) fn stage_file(path: &Path, prefix: &str) -> Result<tempfile::NamedTempFile> {
    let directory = path.parent().ok_or(Error::UnsafeStatePermissions)?;
    let temporary = tempfile::Builder::new()
        .prefix(prefix)
        .tempfile_in(directory)?;
    // Reject inherited permissions before writing. Removing an ACL after creation
    // cannot invalidate a descriptor another user opened while it was in effect.
    validate_private(temporary.as_file(), false)?;
    Ok(temporary)
}

pub(super) fn publish_file(
    mut temporary: tempfile::NamedTempFile,
    path: &Path,
    bytes: &[u8],
) -> Result<()> {
    let directory = path.parent().ok_or(Error::UnsafeStatePermissions)?;
    temporary.write_all(bytes)?;
    temporary.as_file().sync_all()?;
    temporary
        .persist_noclobber(path)
        .map_err(|error| Error::Io(error.error))?;
    File::open(directory)?.sync_all()?;
    Ok(())
}

pub(super) fn install_once(path: &Path, bytes: &[u8]) -> Result<()> {
    publish_file(stage_file(path, ".tmp")?, path, bytes)
}

pub(super) fn install_json<T: Serialize>(path: &Path, value: &T) -> Result<()> {
    let bytes = serde_json::to_vec(value).map_err(|_| Error::InvalidArtifact)?;
    install_once(path, &bytes)
}

pub(super) fn signing_key(path: &Path, create: bool) -> Result<SigningKey> {
    fn load(path: &Path) -> Result<SigningKey> {
        let bytes = Zeroizing::new(read(path, 32)?);
        let seed: &[u8; 32] = bytes
            .as_slice()
            .try_into()
            .map_err(|_| Error::InvalidArtifact)?;
        File::open(path.parent().ok_or(Error::UnsafeStatePermissions)?)?.sync_all()?;
        Ok(SigningKey::from_bytes(seed))
    }

    match load(path) {
        Err(Error::Io(error)) if create && error.kind() == std::io::ErrorKind::NotFound => {
            let candidate = SigningKey::generate(&mut OsRng);
            match install_once(path, &Zeroizing::new(candidate.to_bytes())[..]) {
                Ok(()) => Ok(candidate),
                Err(Error::Io(error)) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                    load(path)
                }
                Err(error) => Err(error),
            }
        }
        result => result,
    }
}
