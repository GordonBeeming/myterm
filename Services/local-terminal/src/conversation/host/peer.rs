//! Telling this server's frontend apart from a client.

use std::ffi::OsStr;
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};

/// Whether the peer is a process running the executable this process runs. A peer that cannot be
/// identified is not, and so has to authenticate as a client.
pub fn runs_this_executable(stream: &UnixStream) -> bool {
    let own = std::env::current_exe().and_then(std::fs::canonicalize);
    match (own, executable(stream)) {
        (Ok(own), Ok(peer)) => own == peer,
        _ => false,
    }
}

fn executable(stream: &UnixStream) -> io::Result<PathBuf> {
    let mut pid: libc::pid_t = 0;
    let mut length = size_of_val(&pid) as libc::socklen_t;
    // SAFETY: the option writes at most `length` bytes into `pid`.
    let result = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            (&mut pid as *mut libc::pid_t).cast(),
            &mut length,
        )
    };
    if result == -1 || pid <= 1 {
        return Err(io::Error::last_os_error());
    }
    let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: the call writes at most the buffer's length into it.
    let length =
        unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    let Ok(length @ 1..) = usize::try_from(length) else {
        return Err(io::Error::last_os_error());
    };
    std::fs::canonicalize(Path::new(OsStr::from_bytes(&buffer[..length])))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognises_a_peer_running_the_same_executable() {
        let (one, _two) = UnixStream::pair().expect("a socket pair");
        assert!(runs_this_executable(&one));
    }
}
