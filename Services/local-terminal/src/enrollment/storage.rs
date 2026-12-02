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
    validate_private(&file, StorageEntry::Directory)
}

pub(super) fn read(path: &Path, limit: u64) -> Result<Vec<u8>> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    validate_private(&file, StorageEntry::File)?;
    read_bounded(file, limit)
}

enum StorageEntry {
    Directory,
    File,
    StagedFile,
}

fn validate_private(file: &File, entry: StorageEntry) -> Result<()> {
    let info = file.metadata()?;
    let expected_type = match entry {
        StorageEntry::Directory => info.is_dir(),
        StorageEntry::File | StorageEntry::StagedFile => info.is_file(),
    };
    if !expected_type || info.uid() != unsafe { libc::geteuid() } || info.mode() & 0o077 != 0 {
        return Err(Error::UnsafeStatePermissions);
    }
    #[cfg(target_os = "macos")]
    macos::validate_permissions(file, matches!(entry, StorageEntry::StagedFile))?;
    Ok(())
}

#[cfg(target_os = "macos")]
mod macos {
    use super::{Error, File, Result};
    use std::io;
    use std::mem::MaybeUninit;
    use std::os::fd::AsRawFd;
    use std::ptr::{self, NonNull};

    const ACL_TYPE_EXTENDED: libc::c_uint = 0x100;
    const ACL_FIRST_ENTRY: libc::c_int = 0;
    const ACL_NEXT_ENTRY: libc::c_int = -1;
    const ACL_EXTENDED_DENY: libc::c_uint = 2;
    const ACL_DELETE: u64 = 1 << 4;

    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, acl_type: libc::c_uint) -> *mut libc::c_void;
        fn acl_free(acl: *mut libc::c_void) -> libc::c_int;
        fn acl_valid(acl: *mut libc::c_void) -> libc::c_int;
        fn acl_get_entry(
            acl: *mut libc::c_void,
            entry_id: libc::c_int,
            entry: *mut *mut libc::c_void,
        ) -> libc::c_int;
        fn acl_get_tag_type(entry: *mut libc::c_void, tag: *mut libc::c_uint) -> libc::c_int;
        fn acl_get_permset_mask_np(entry: *mut libc::c_void, mask: *mut u64) -> libc::c_int;
    }

    pub(super) fn validate_permissions(file: &File, staged: bool) -> Result<()> {
        let fd = file.as_raw_fd();
        let mut mount = MaybeUninit::<libc::statfs>::uninit();
        if unsafe { libc::fstatfs(fd, mount.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error().into());
        }
        if unsafe { mount.assume_init() }.f_flags & libc::MNT_IGNORE_OWNERSHIP as u32 != 0 {
            return Err(Error::UnsafeStatePermissions);
        }
        if let Some(acl) = NonNull::new(unsafe { acl_get_fd_np(fd, ACL_TYPE_EXTENDED) }) {
            let result = validate_acl(acl, staged);
            unsafe { acl_free(acl.as_ptr()) };
            return result;
        }
        // Darwin reports ENOENT when the descriptor has no extended ACL.
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::ENOENT) {
            return Err(error.into());
        }
        Ok(())
    }

    fn validate_acl(acl: NonNull<libc::c_void>, staged: bool) -> Result<()> {
        if unsafe { acl_valid(acl.as_ptr()) } != 0 {
            return Err(io::Error::last_os_error().into());
        }

        let mut entry_id = ACL_FIRST_ENTRY;
        loop {
            let mut entry = ptr::null_mut();
            if unsafe { acl_get_entry(acl.as_ptr(), entry_id, &mut entry) } != 0 {
                let error = io::Error::last_os_error();
                // For this validated ACL and these iterator IDs, Darwin uses EINVAL
                // to indicate that there is no next entry, including an empty ACL.
                return if error.raw_os_error() == Some(libc::EINVAL) {
                    Ok(())
                } else {
                    Err(error.into())
                };
            }
            let mut tag = 0;
            if unsafe { acl_get_tag_type(entry, &mut tag) } != 0 {
                return Err(io::Error::last_os_error().into());
            }
            // Only deny entries are safe to combine with the private mode bits.
            if tag != ACL_EXTENDED_DENY {
                return Err(Error::UnsafeStatePermissions);
            }
            if staged {
                let mut mask = 0;
                if unsafe { acl_get_permset_mask_np(entry, &mut mask) } != 0 {
                    return Err(io::Error::last_os_error().into());
                }
                // Publishing and cleaning up a staged inode both require deleting its old name.
                if mask & ACL_DELETE != 0 {
                    return Err(Error::UnpublishableStateFile);
                }
            }
            entry_id = ACL_NEXT_ENTRY;
        }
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
    // Reject inherited access grants before writing. Removing an ACL after creation
    // cannot invalidate a descriptor another user opened while it was in effect.
    validate_private(temporary.as_file(), StorageEntry::StagedFile)?;
    Ok(temporary)
}

pub(super) fn publish_file(
    temporary: tempfile::NamedTempFile,
    path: &Path,
    bytes: &[u8],
) -> Result<()> {
    persist_file(temporary, path, bytes, false)
}

fn persist_file(
    mut temporary: tempfile::NamedTempFile,
    path: &Path,
    bytes: &[u8],
    replace: bool,
) -> Result<()> {
    let directory = path.parent().ok_or(Error::UnsafeStatePermissions)?;
    temporary.write_all(bytes)?;
    temporary.as_file().sync_all()?;
    if replace {
        temporary.persist(path)
    } else {
        temporary.persist_noclobber(path)
    }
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

pub(super) fn replace_json<T: Serialize>(path: &Path, value: &T) -> Result<()> {
    let bytes = serde_json::to_vec(value).map_err(|_| Error::InvalidArtifact)?;
    persist_file(stage_file(path, ".tmp")?, path, &bytes, true)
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
