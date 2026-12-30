//! Lets this server, and every shell and agent it starts, read files a cloud drive has evicted.
//!
//! launchd starts jobs with that turned off, and children inherit it. Reading such a file then
//! fails with "Resource deadlock avoided" where the same read from an app downloads the file, and
//! macOS shows nothing to say why.

use std::io;

// From <sys/resource.h>; the libc crate has none of these.
const IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES: libc::c_int = 3;
const IOPOL_SCOPE_PROCESS: libc::c_int = 0;
const IOPOL_MATERIALIZE_DATALESS_FILES_ON: libc::c_int = 2;

extern "C" {
    fn setiopolicy_np(kind: libc::c_int, scope: libc::c_int, policy: libc::c_int) -> libc::c_int;
}

fn set_policy(policy: libc::c_int) -> io::Result<()> {
    // SAFETY: takes three integers and touches no memory of ours.
    let result = unsafe {
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
            IOPOL_SCOPE_PROCESS,
            policy,
        )
    };
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

pub fn download_when_read() -> io::Result<()> {
    set_policy(IOPOL_MATERIALIZE_DATALESS_FILES_ON)
}

#[cfg(test)]
mod tests {
    use super::*;

    extern "C" {
        fn getiopolicy_np(kind: libc::c_int, scope: libc::c_int) -> libc::c_int;
    }

    #[test]
    fn a_process_started_with_downloads_off_turns_them_on() {
        const OFF: libc::c_int = 1;
        let policy = || {
            // SAFETY: takes two integers and touches no memory of ours.
            unsafe {
                getiopolicy_np(
                    IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                    IOPOL_SCOPE_PROCESS,
                )
            }
        };
        set_policy(OFF).unwrap();
        assert_eq!(policy(), OFF);
        download_when_read().unwrap();
        assert_eq!(policy(), IOPOL_MATERIALIZE_DATALESS_FILES_ON);
    }
}
