//! The environment agents run in. A service manager's `PATH` has neither agent on it, so the
//! person's login shell is asked once.

use std::collections::BTreeMap;
use std::ffi::{CStr, OsString};
use std::os::unix::ffi::OsStringExt;
use std::path::PathBuf;
use std::process::Command;
use std::time::Duration;

use super::process;

pub fn current() -> BTreeMap<String, String> {
    // Variables that are not UTF-8 cannot be passed through the protocol's types.
    std::env::vars_os()
        .filter_map(|(key, value)| Some((key.into_string().ok()?, value.into_string().ok()?)))
        .collect()
}

pub fn login_shell() -> BTreeMap<String, String> {
    let mut environment = current();
    let mut command = Command::new(user_shell());
    command.args(["-lc", "/usr/bin/env -0"]);
    match process::run(&mut command, None, Duration::from_secs(5), 1024 * 1024) {
        Ok(output) if output.status.success() && !output.overflowed => {
            environment.extend(parse(&output.stdout));
        }
        Ok(_) => log_error!("The login shell did not give its environment. Using the server's."),
        Err(error) => {
            log_error!("Could not run the login shell: {error}. Using the server's environment.")
        }
    }
    environment
}

fn parse(bytes: &[u8]) -> impl Iterator<Item = (String, String)> + '_ {
    bytes.split(|byte| *byte == 0).filter_map(|entry| {
        let entry = std::str::from_utf8(entry).ok()?;
        // A login script's own output can precede the first variable.
        let (key, value) = entry.split_once('=')?;
        let key = key.rsplit('\n').next()?;
        (!key.is_empty()).then(|| (key.to_owned(), value.to_owned()))
    })
}

fn user_shell() -> PathBuf {
    let mut buffer = vec![0; 16_384];
    let mut entry = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut result = std::ptr::null_mut();
    // SAFETY: every pointer refers to storage owned by this function for the whole call.
    let status = unsafe {
        libc::getpwuid_r(
            libc::geteuid(),
            entry.as_mut_ptr(),
            buffer.as_mut_ptr(),
            buffer.len(),
            &mut result,
        )
    };
    if status == 0 && !result.is_null() {
        // SAFETY: a successful lookup initialised the entry, whose strings live in `buffer`.
        let shell = unsafe { CStr::from_ptr(entry.assume_init().pw_shell) };
        if !shell.is_empty() {
            return PathBuf::from(OsString::from_vec(shell.to_bytes().to_vec()));
        }
    }
    PathBuf::from("/bin/zsh")
}
