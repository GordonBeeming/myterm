//! Retire a session owner that cannot restart itself. An owner built before the restart request
//! existed still holds the shells, and the priority class they were started under, so the app asks
//! this command to leave the marker such an owner would have left and to stop it. The frontend
//! that outlives it then does what it does for any requested restart.

use crate::restart;
use std::ffi::OsString;
use std::io;
use std::path::{Path, PathBuf};

/// The names an owner's program has had, as the app recognises them.
const SERVER_PROGRAMS: [&str; 3] = ["myterm-server", "MyTerm Terminal Server", "myterm-local-terminal"];
const OWNER_ARGUMENT: &str = "session-owner";
/// Advertised by `--service-capabilities` so the app can tell a build that has the command.
pub const CAPABILITY: &str = "owner-retire-v1";

/// What the system says about a process, behind a seam so a test can describe a fixture.
pub trait Processes {
    fn user(&self, pid: u32) -> io::Result<u32>;
    /// When the process started, in seconds since the epoch. A number is reused, a start time with
    /// it is not.
    fn started(&self, pid: u32) -> io::Result<u64>;
    fn executable(&self, pid: u32) -> io::Result<PathBuf>;
    fn arguments(&self, pid: u32) -> io::Result<Vec<OsString>>;
}

pub struct System;

pub fn run(public: &Path, pid: u32, started: u64) -> io::Result<()> {
    retire(public, pid, started, &System)
}

pub fn retire(public: &Path, pid: u32, started: u64, processes: &dyn Processes) -> io::Result<()> {
    let owner = crate::handoff::owner_endpoint(public)?;
    verify(public, &owner, pid, started, processes)?;
    // A marker already there is an earlier retirement's, and still has to stand.
    let marker_was_there = restart::marker_is_from(&owner, pid);
    // The marker comes first: the frontend notices the owner leave as soon as the signal lands.
    restart::write_marker_as(&owner, pid)?;
    let signal_pid = libc::pid_t::try_from(pid).map_err(|_| refusal(pid, "its number is invalid"))?;
    // The number can have been reused while the marker was written.
    if let Err(error) = verify(public, &owner, pid, started, processes) {
        // SAFETY: signal 0 only checks that the process exists.
        let gone = unsafe { libc::kill(signal_pid, 0) } == -1
            && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
        if gone {
            stopped_after_marker();
            return Ok(());
        }
        if !marker_was_there {
            restart::remove_marker(&owner);
        }
        return Err(error);
    }
    // SAFETY: the process was verified to be this instance's owner an instant ago.
    if unsafe { libc::kill(signal_pid, libc::SIGTERM) } == -1 {
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::ESRCH) {
            // It left on its own, perhaps on an earlier retirement. The marker is written, so
            // the frontend restarts the server all the same.
            stopped_after_marker();
            return Ok(());
        }
        if !marker_was_there {
            restart::remove_marker(&owner);
        }
        return Err(io::Error::new(
            error.kind(),
            format!("Could not stop the session owner {pid}: {error}"),
        ));
    }
    log_error!("Retiring the session owner {pid} so that the server restarts.");
    Ok(())
}

/// Once the marker is written, an owner that has gone is the retirement the caller asked for.
fn stopped_after_marker() {
    log_error!("The session owner already stopped; the server is restarting.");
}

fn refusal(pid: u32, reason: &str) -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        format!("Process {pid} is not this server's session owner: {reason}."),
    )
}

/// Nothing is signalled that is not this instance's own owner, since the number comes from the
/// caller and a stale or mistyped one could name any process of the account.
fn verify(
    public: &Path,
    owner: &Path,
    pid: u32,
    started: u64,
    processes: &dyn Processes,
) -> io::Result<()> {
    if pid <= 1 || pid == std::process::id() {
        return Err(refusal(pid, "its number is not an owner's"));
    }
    let unreadable = |what: &str, error: io::Error| refusal(pid, &format!("{what} could not be read ({error})"));
    let user = processes.user(pid).map_err(|error| unreadable("its account", error))?;
    // SAFETY: geteuid has no preconditions.
    if user != unsafe { libc::geteuid() } {
        return Err(refusal(pid, "it belongs to another account"));
    }
    let began = processes
        .started(pid)
        .map_err(|error| unreadable("its start time", error))?;
    if began != started {
        return Err(refusal(pid, "it is not the process that was seen starting"));
    }
    let executable = processes
        .executable(pid)
        .map_err(|error| unreadable("its program", error))?;
    if !executable
        .file_name()
        .is_some_and(|name| SERVER_PROGRAMS.iter().any(|program| name == *program))
    {
        return Err(refusal(pid, "it is not the server program"));
    }
    let arguments = processes
        .arguments(pid)
        .map_err(|error| unreadable("its arguments", error))?;
    // An owner is started as `<program> session-owner <socket>` and as nothing else.
    let serves_socket = matches!(
        arguments.as_slice(),
        [_, mode, socket] if mode == OWNER_ARGUMENT && socket == public.as_os_str()
    );
    if !serves_socket {
        return Err(refusal(pid, "it does not serve this socket"));
    }
    if !crate::socket::lock_is_held(owner) {
        return Err(refusal(pid, "this server's owner lock is not held"));
    }
    Ok(())
}

#[cfg(target_os = "macos")]
impl System {
    fn bsd_info(&self, pid: u32) -> io::Result<libc::proc_bsdinfo> {
        let pid = libc::c_int::try_from(pid).map_err(io::Error::other)?;
        let mut info = std::mem::MaybeUninit::<libc::proc_bsdinfo>::zeroed();
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        // SAFETY: the buffer is `size` bytes long.
        let written = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, info.as_mut_ptr().cast(), size)
        };
        if written != size {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the call filled the whole structure.
        Ok(unsafe { info.assume_init() })
    }
}

#[cfg(target_os = "macos")]
impl Processes for System {
    fn user(&self, pid: u32) -> io::Result<u32> {
        Ok(self.bsd_info(pid)?.pbi_uid)
    }

    fn started(&self, pid: u32) -> io::Result<u64> {
        Ok(self.bsd_info(pid)?.pbi_start_tvsec)
    }

    fn executable(&self, pid: u32) -> io::Result<PathBuf> {
        let pid = libc::pid_t::try_from(pid).map_err(io::Error::other)?;
        crate::session::executable_path(pid)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no such process"))
    }

    fn arguments(&self, pid: u32) -> io::Result<Vec<OsString>> {
        use std::os::unix::ffi::OsStringExt;
        let pid = libc::c_int::try_from(pid).map_err(io::Error::other)?;
        let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
        let mut size = 0usize;
        // SAFETY: a null buffer only asks for the size.
        let sized = unsafe {
            libc::sysctl(mib.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0)
        };
        if sized == -1 {
            return Err(io::Error::last_os_error());
        }
        let mut buffer = vec![0u8; size];
        // SAFETY: the buffer is `size` bytes long.
        let read = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                3,
                buffer.as_mut_ptr().cast(),
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        if read == -1 {
            return Err(io::Error::last_os_error());
        }
        buffer.truncate(size);
        parse_arguments(&buffer)
            .map(|arguments| arguments.into_iter().map(OsString::from_vec).collect())
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "unreadable argument block"))
    }
}

#[cfg(not(target_os = "macos"))]
impl Processes for System {
    fn user(&self, _pid: u32) -> io::Result<u32> {
        Err(io::Error::from(io::ErrorKind::Unsupported))
    }
    fn started(&self, _pid: u32) -> io::Result<u64> {
        Err(io::Error::from(io::ErrorKind::Unsupported))
    }
    fn executable(&self, _pid: u32) -> io::Result<PathBuf> {
        Err(io::Error::from(io::ErrorKind::Unsupported))
    }
    fn arguments(&self, _pid: u32) -> io::Result<Vec<OsString>> {
        Err(io::Error::from(io::ErrorKind::Unsupported))
    }
}

/// The argument block of `KERN_PROCARGS2`: the count, the program's path, padding, then each
/// argument ending in a NUL.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn parse_arguments(block: &[u8]) -> Option<Vec<Vec<u8>>> {
    let (count, rest) = block.split_first_chunk::<4>()?;
    let count = usize::try_from(i32::from_ne_bytes(*count)).ok()?;
    let after_path = rest.iter().position(|byte| *byte == 0)?;
    let rest = &rest[after_path..];
    let start = rest.iter().position(|byte| *byte != 0)?;
    let mut arguments = Vec::new();
    for argument in rest[start..].split(|byte| *byte == 0).take(count) {
        arguments.push(argument.to_vec());
    }
    (arguments.len() == count).then_some(arguments)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_argument_block_is_split_after_the_path_and_padding() {
        let mut block = 3i32.to_ne_bytes().to_vec();
        block.extend_from_slice(b"/x/myterm-server\0\0\0myterm-server\0session-owner\0/tmp/s\0PATH=/usr/bin\0");
        let arguments = parse_arguments(&block).expect("a valid block");
        assert_eq!(
            arguments,
            [b"myterm-server".to_vec(), b"session-owner".to_vec(), b"/tmp/s".to_vec()]
        );
        assert!(parse_arguments(&4i32.to_ne_bytes()).is_none());
        assert!(parse_arguments(&[1, 2]).is_none());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_system_reads_this_process() -> io::Result<()> {
        let me = std::process::id();
        assert_eq!(System.user(me)?, unsafe { libc::geteuid() });
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(io::Error::other)?
            .as_secs();
        assert!((1..=now).contains(&System.started(me)?));
        assert!(System.executable(me)?.is_absolute());
        let arguments = System.arguments(me)?;
        assert!(!arguments.is_empty());
        Ok(())
    }
}
