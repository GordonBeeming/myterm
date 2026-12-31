use crate::session::check;
use std::ffi::{CString, OsString};
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::ptr;
use std::time::UNIX_EPOCH;

type SocketIdentity = [u8; 28];

pub struct Socket {
    path: PathBuf,
    identity: SocketIdentity,
    pub listener: UnixListener,
    _lock: File,
}

pub struct Reservation {
    path: PathBuf,
    lock: File,
}

impl Socket {
    pub fn bind(path: &Path) -> io::Result<Self> {
        Self::reserve(path)?.publish()
    }

    pub fn reserve(path: &Path) -> io::Result<Reservation> {
        if !path.is_absolute() || path.file_name().is_none() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "An absolute local terminal socket path is required",
            ));
        }
        let parent = path
            .parent()
            .ok_or_else(|| io::Error::other("Local terminal socket directory is missing"))?;
        let directory = fs::symlink_metadata(parent)?;
        let uid = unsafe { libc::geteuid() };
        if !directory.is_dir() || directory.uid() != uid || directory.mode() & 0o077 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Local terminal socket directory must be private and owned by this user",
            ));
        }

        // Keep this lock inode until the server drops the socket. Unlinking the lock would
        // allow two launchers to flock different inodes while replacing the same socket.
        let mut lock_path = path.as_os_str().to_os_string();
        lock_path.push(".lock");
        let mut lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(lock_path)?;
        let metadata = lock.metadata()?;
        if !metadata.is_file() || metadata.uid() != uid || metadata.mode() & 0o077 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Local terminal socket lock is not a private file owned by this user",
            ));
        }
        check(unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) })?;

        clear_stale_socket(path, uid, &mut lock)?;
        Ok(Reservation {
            path: path.to_owned(),
            lock,
        })
    }
}

impl Reservation {
    pub fn publish(self) -> io::Result<Socket> {
        let Self { path, mut lock } = self;
        let parent = path
            .parent()
            .ok_or_else(|| io::Error::other("Local terminal socket directory is missing"))?;
        // Publish only after persisting the staged inode's identity. If the
        // process dies before publication, the advertised path stays empty.
        let staging = StagingSocket::new(parent)?;
        let listener = UnixListener::bind(&staging.path)?;
        fs::set_permissions(&staging.path, fs::Permissions::from_mode(0o600))?;
        listener.set_nonblocking(true)?;
        let identity = socket_identity(&fs::symlink_metadata(&staging.path)?)?;
        lock.set_len(0)?;
        lock.seek(SeekFrom::Start(0))?;
        lock.write_all(&identity)?;
        lock.sync_data()?;
        staging.publish(&path)?;

        Ok(Socket {
            path,
            identity,
            listener,
            _lock: lock,
        })
    }
}

impl Socket {
    /// Remove the socket's name so that nothing can connect, and keep the lock so that no other
    /// server takes the name before this one has finished.
    pub fn withdraw(&self) {
        self.remove_own_name();
    }

    fn remove_own_name(&self) {
        match fs::symlink_metadata(&self.path) {
            Ok(current)
                if socket_identity(&current).is_ok_and(|identity| identity == self.identity) =>
            {
                if let Err(error) = fs::remove_file(&self.path) {
                    log_error!("Could not remove local terminal socket: {error}");
                }
            }
            Ok(_) => log_error!("Local terminal socket was replaced while the server was running"),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => {
                log_error!("Could not inspect local terminal socket during cleanup: {error}")
            }
        }
    }
}

impl Drop for Socket {
    fn drop(&mut self) {
        self.remove_own_name();
    }
}

/// Whether a running server holds the lock of the socket at `path`.
pub fn lock_is_held(path: &Path) -> bool {
    let mut lock_path = path.as_os_str().to_os_string();
    lock_path.push(".lock");
    let Ok(lock) = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(lock_path)
    else {
        return false;
    };
    // SAFETY: the descriptor is the lock file this function just opened.
    let result = unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) };
    result == -1 && io::Error::last_os_error().kind() == io::ErrorKind::WouldBlock
}

fn clear_stale_socket(path: &Path, uid: u32, lock: &mut File) -> io::Result<()> {
    let existing = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
    };
    let occupied = || {
        io::Error::new(
            io::ErrorKind::AddrInUse,
            "Local terminal socket path is occupied by a file this service does not own",
        )
    };
    let mut recorded = SocketIdentity::default();
    if !existing.file_type().is_socket()
        || existing.uid() != uid
        || lock.metadata()?.len() != recorded.len() as u64
    {
        return Err(occupied());
    }
    lock.read_exact(&mut recorded)?;
    // The exclusive lock rules out a running owner of a recorded socket. A
    // connection probe could mistake a full backlog for an unlistened socket.
    if socket_identity(&existing)? != recorded
        || socket_identity(&fs::symlink_metadata(path)?)? != recorded
    {
        return Err(occupied());
    }
    fs::remove_file(path)
}

fn socket_identity(metadata: &Metadata) -> io::Result<SocketIdentity> {
    let created = metadata
        .created()?
        .duration_since(UNIX_EPOCH)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    let mut identity = SocketIdentity::default();
    identity[..8].copy_from_slice(&metadata.dev().to_be_bytes());
    identity[8..16].copy_from_slice(&metadata.ino().to_be_bytes());
    identity[16..24].copy_from_slice(&created.as_secs().to_be_bytes());
    identity[24..].copy_from_slice(&created.subsec_nanos().to_be_bytes());
    Ok(identity)
}

struct StagingSocket {
    directory: PathBuf,
    path: PathBuf,
}

impl StagingSocket {
    fn new(parent: &Path) -> io::Result<Self> {
        let template = parent.join(".s.XXXXXX");
        let mut template = CString::new(template.as_os_str().as_bytes())?.into_bytes_with_nul();
        if unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null() {
            return Err(io::Error::last_os_error());
        }
        template.pop();
        let directory = PathBuf::from(OsString::from_vec(template));
        Ok(Self {
            path: directory.join("s"),
            directory,
        })
    }

    fn publish(&self, path: &Path) -> io::Result<()> {
        let source = CString::new(self.path.as_os_str().as_bytes())?;
        let destination = CString::new(path.as_os_str().as_bytes())?;
        check(unsafe { libc::renamex_np(source.as_ptr(), destination.as_ptr(), libc::RENAME_EXCL) })
    }
}

impl Drop for StagingSocket {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_file(&self.path) {
            if error.kind() != io::ErrorKind::NotFound {
                log_error!("Could not remove staged local terminal socket: {error}");
            }
        }
        if let Err(error) = fs::remove_dir(&self.directory) {
            log_error!("Could not remove local terminal socket staging directory: {error}");
        }
    }
}

pub struct PeerEvents(OwnedFd);

impl PeerEvents {
    pub fn new(stream: &UnixStream) -> io::Result<Self> {
        let queue = Self::queue()?;
        queue.watch(stream)?;
        Ok(queue)
    }

    pub fn queue() -> io::Result<Self> {
        let descriptor = unsafe { libc::kqueue() };
        check(descriptor)?;
        let queue = unsafe { OwnedFd::from_raw_fd(descriptor) };
        check(unsafe { libc::fcntl(descriptor, libc::F_SETFD, libc::FD_CLOEXEC) })?;
        Ok(Self(queue))
    }

    pub fn watch(&self, stream: &impl AsRawFd) -> io::Result<()> {
        let source = libc::kevent {
            ident: stream.as_raw_fd() as libc::uintptr_t,
            filter: libc::EVFILT_READ,
            flags: libc::EV_ADD | libc::EV_CLEAR,
            fflags: 0,
            data: 0,
            udata: ptr::null_mut(),
        };
        check(unsafe {
            libc::kevent(
                self.0.as_raw_fd(),
                &source,
                1,
                ptr::null_mut(),
                0,
                ptr::null(),
            )
        })?;
        Ok(())
    }

    pub fn closed(&self) -> io::Result<bool> {
        Ok(self.next()?.is_some_and(|(_, closed)| closed))
    }

    pub fn next(&self) -> io::Result<Option<(libc::c_int, bool)>> {
        // Darwin poll can hide a disconnect when reads are paused. EV_EOF also
        // reports it when the socket still contains bytes from the closed peer.
        let ready_now = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        let mut event = std::mem::MaybeUninit::<libc::kevent>::uninit();
        let count = unsafe {
            libc::kevent(
                self.0.as_raw_fd(),
                ptr::null(),
                0,
                event.as_mut_ptr(),
                1,
                &ready_now,
            )
        };
        if count == -1 {
            let error = io::Error::last_os_error();
            return if error.kind() == io::ErrorKind::Interrupted {
                Ok(None)
            } else {
                Err(error)
            };
        }
        if count == 0 {
            return Ok(None);
        }
        let event = unsafe { event.assume_init() };
        if event.flags & libc::EV_ERROR != 0 {
            return Err(io::Error::from_raw_os_error(event.data as i32));
        }
        Ok(Some((
            event.ident as libc::c_int,
            event.flags & libc::EV_EOF != 0,
        )))
    }
}

pub fn peer_pid(stream: &UnixStream) -> io::Result<u32> {
    let mut pid: libc::pid_t = 0;
    let mut length = size_of_val(&pid) as libc::socklen_t;
    check(unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            (&mut pid as *mut libc::pid_t).cast(),
            &mut length,
        )
    })?;
    if length as usize != size_of_val(&pid) || pid <= 1 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Invalid local terminal peer PID",
        ));
    }
    Ok(pid as u32)
}

pub type PeerAuditToken = [u32; 8];

pub fn peer_audit_token(stream: &UnixStream) -> io::Result<PeerAuditToken> {
    let mut token = PeerAuditToken::default();
    let mut length = size_of_val(&token) as libc::socklen_t;
    check(unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERTOKEN,
            token.as_mut_ptr().cast(),
            &mut length,
        )
    })?;
    if length as usize != size_of_val(&token) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Invalid local terminal peer audit token",
        ));
    }
    Ok(token)
}
