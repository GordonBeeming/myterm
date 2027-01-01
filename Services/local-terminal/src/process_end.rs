//! Whether a process can still run anything.
//!
//! macOS can keep a process that was told to end, for hours: it has exited, nothing collects it,
//! and signal 0 still reaches it. A wait for that signal to fail may never finish. Asking for
//! the process itself fails as it does for one that is not there, so that is what decides.

use std::io;
use std::time::{Duration, Instant};

/// How long a process that has ended may take to be collected before it is left uncollected.
pub const COLLECTED: Duration = Duration::from_secs(1);
const LOOK_AGAIN: Duration = Duration::from_millis(5);

/// True only when that is certain: a process of another account cannot be looked at, and counts as
/// running.
pub fn has_ended(pid: libc::pid_t) -> bool {
    if pid <= 0 {
        return false;
    }
    // SAFETY: signal 0 only asks whether the process exists.
    let unknown = unsafe { libc::kill(pid, 0) } == -1
        && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
    unknown || cannot_be_found(pid)
}

fn cannot_be_found(pid: libc::pid_t) -> bool {
    let mut info = std::mem::MaybeUninit::<libc::proc_bsdinfo>::uninit();
    let size = size_of::<libc::proc_bsdinfo>() as libc::c_int;
    // SAFETY: the kernel writes at most `size` bytes, and what it wrote is not read.
    let written = unsafe {
        libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, info.as_mut_ptr().cast(), size)
    };
    written <= 0 && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
}

/// Whether a process of the group may still run. One that cannot be told counts as running.
pub fn group_runs(group: libc::pid_t) -> bool {
    const PROC_PGRP_ONLY: u32 = 2;
    let Ok(kind) = u32::try_from(group) else {
        return true;
    };
    let mut pids: Vec<libc::pid_t> = vec![0; 256];
    loop {
        let size = libc::c_int::try_from(size_of_val(pids.as_slice())).unwrap_or(libc::c_int::MAX);
        // SAFETY: the buffer is `size` bytes long.
        let written = unsafe {
            libc::proc_listpids(PROC_PGRP_ONLY, kind, pids.as_mut_ptr().cast(), size)
        };
        let count = usize::try_from(written).unwrap_or(0) / size_of::<libc::pid_t>();
        if count == 0 {
            // An empty list and a failure look the same. The group itself tells them apart.
            // SAFETY: signal 0 only asks whether the group exists.
            return unsafe { libc::killpg(group, 0) } == 0
                || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH);
        }
        // A full buffer may have left some out.
        if count < pids.len() {
            return pids[..count].iter().any(|&pid| !has_ended(pid));
        }
        pids.resize(pids.len() * 2, 0);
    }
}

/// Collects a child that was told to end. One that has ended and still cannot be collected is left
/// after `COLLECTED`; one that runs is waited for.
pub fn collect(child: &mut std::process::Child) -> io::Result<()> {
    let pid = libc::pid_t::try_from(child.id()).map_err(io::Error::other)?;
    collected(pid, || child.try_wait().map(|status| status.is_some()))
}

fn collected(pid: libc::pid_t, mut is_collected: impl FnMut() -> io::Result<bool>) -> io::Result<()> {
    let mut ended: Option<Instant> = None;
    while !is_collected()? {
        if !has_ended(pid) {
            ended = None;
        } else if ended.get_or_insert_with(Instant::now).elapsed() >= COLLECTED {
            return Ok(());
        }
        std::thread::sleep(LOOK_AGAIN);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::process::CommandExt;
    use std::process::{Child, Command};

    /// A killed process that nobody has collected answers as one the kernel never finishes with:
    /// signal 0 reaches it, and it cannot be found.
    fn kept_by_the_kernel() -> (Child, libc::pid_t) {
        let child = Command::new("/bin/sleep").arg("60").process_group(0).spawn().unwrap();
        let pid = libc::pid_t::try_from(child.id()).unwrap();
        assert!(!has_ended(pid));
        assert!(group_runs(pid));
        // SAFETY: the process is this test's own and has not been collected.
        assert_eq!(unsafe { libc::kill(pid, libc::SIGKILL) }, 0);
        let deadline = Instant::now() + Duration::from_secs(10);
        while !cannot_be_found(pid) {
            assert!(Instant::now() < deadline, "the kill did not land");
            std::thread::sleep(LOOK_AGAIN);
        }
        (child, pid)
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
    fn a_process_the_kernel_keeps_after_it_ended_has_ended() {
        let (mut child, pid) = kept_by_the_kernel();
        // SAFETY: signal 0 only asks whether the process exists.
        assert_eq!(unsafe { libc::kill(pid, 0) }, 0, "signal 0 no longer reaches it");
        assert!(has_ended(pid));
        assert!(!group_runs(pid));
        let began = Instant::now();
        collected(pid, || Ok(false)).unwrap();
        assert!(began.elapsed() >= COLLECTED);
        child.wait().unwrap();
        assert!(has_ended(pid));
        assert!(!group_runs(pid));
    }

    #[test]
    fn a_process_of_another_account_counts_as_running() {
        // launchd is always there, and only root may look at it.
        assert!(!has_ended(1));
        assert!(!has_ended(0));
    }
}
