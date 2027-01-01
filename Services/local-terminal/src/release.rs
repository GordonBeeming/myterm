//! Which release a running part of the server is from.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// The version people see, of the bundle the process was started from. Nothing when it runs from
/// no bundle, or its bundle has gone.
pub fn of_process(pid: libc::pid_t) -> Option<String> {
    version(&program(pid)?)
}

fn program(pid: libc::pid_t) -> Option<PathBuf> {
    use std::os::unix::ffi::OsStringExt;
    let mut buffer = vec![0_u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let size = u32::try_from(buffer.len()).ok()?;
    // SAFETY: the buffer is writable for `size` bytes.
    let length = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), size) };
    buffer.truncate(usize::try_from(length).ok().filter(|length| *length > 0)?);
    Some(std::ffi::OsString::from_vec(buffer).into())
}

fn version(program: &Path) -> Option<String> {
    let folder = program.parent().filter(|folder| folder.ends_with("Contents/MacOS"))?;
    let output = Command::new("/usr/bin/plutil")
        .args(["-extract", "CFBundleShortVersionString", "raw", "-expect", "string", "-o", "-"])
        .arg(folder.with_file_name("Info.plist"))
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|output| output.status.success())?;
    let version = String::from_utf8(output.stdout).ok()?.trim().to_owned();
    let plain = |character: char| character.is_ascii_alphanumeric() || ".-+".contains(character);
    (!version.is_empty() && version.len() <= 32 && version.chars().all(plain)).then_some(version)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_version_is_read_from_the_bundle_around_the_program() {
        let root = tempfile::tempdir().unwrap();
        let contents = root.path().join("Server.app/Contents");
        std::fs::create_dir_all(contents.join("MacOS")).unwrap();
        let program = contents.join("MacOS/server");
        assert_eq!(version(&program), None);
        let write = |version: &str| {
            let text = format!(
                "<plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key>\
                 <string>{version}</string></dict></plist>"
            );
            std::fs::write(contents.join("Info.plist"), text).unwrap();
        };
        write("1.9.38");
        assert_eq!(version(&program).as_deref(), Some("1.9.38"));
        write("one, two");
        assert_eq!(version(&program), None);
        assert_eq!(version(&root.path().join("server")), None);
        let own = libc::pid_t::try_from(std::process::id()).unwrap();
        assert_eq!(self::program(own), std::env::current_exe().ok());
    }
}
