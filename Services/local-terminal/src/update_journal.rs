//! Whether an update of the server has been accepted. Until then the updater can go back to the
//! previous release by itself, and that one would start again what had been moved to this one.

use serde::Deserialize;
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::time::Duration;

const NAME: &str = "activation.json";
/// The updater writes no more than this.
const LIMIT: u64 = 16 * 1024;

/// How long something new waits for an update to be settled, when there is no earlier server to give
/// it to. Kept only where the previous release does not look, it would be lost if that one came back.
pub const SETTLE_LIMIT: Duration = Duration::from_secs(15);
/// What is said once that has passed.
pub const UNFINISHED: &str = "The server update is not finished yet. Try again in a moment.";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Update {
    Accepted,
    /// It is being tried, or has to be repaired.
    Pending,
    /// Nobody can say, so nothing is to rely on it.
    Unreadable,
}

#[derive(Deserialize)]
struct Record {
    schema: u32,
    phase: String,
    /// The session owner that was there when the update began.
    #[serde(default)]
    owner: Option<Owner>,
    /// The release that was tried.
    #[serde(default)]
    candidate: Option<Generation>,
}

#[derive(Deserialize)]
struct Generation {
    /// As a file URL.
    executable: String,
}

impl Generation {
    fn is(&self, program: &Path) -> bool {
        let Some(path) = self.executable.strip_prefix("file://").and_then(decoded) else {
            return false;
        };
        let real = |path: &Path| fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
        real(&path) == real(program)
    }
}

/// The path of a URL without its percent signs.
fn decoded(path: &str) -> Option<PathBuf> {
    use std::os::unix::ffi::OsStringExt;
    let mut bytes = path.bytes();
    let mut found = Vec::new();
    while let Some(byte) = bytes.next() {
        found.push(match byte {
            b'%' => {
                let digits = [bytes.next()?, bytes.next()?];
                u8::from_str_radix(std::str::from_utf8(&digits).ok()?, 16).ok()?
            }
            byte => byte,
        });
    }
    Some(std::ffi::OsString::from_vec(found).into())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Owner {
    pid: libc::pid_t,
    start_seconds: u64,
    start_microseconds: u64,
}

impl Owner {
    fn is_running(&self) -> bool {
        // SAFETY: every field of the structure may be zero.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let Ok(size) = libc::c_int::try_from(size_of::<libc::proc_bsdinfo>()) else {
            return true;
        };
        // SAFETY: the call writes no more than `size` bytes to the structure.
        let read = unsafe {
            libc::proc_pidinfo(self.pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size)
        };
        read == size
            && (info.pbi_start_tvsec, info.pbi_start_tvusec)
                == (self.start_seconds, self.start_microseconds)
    }
}

/// For the server that keeps its sessions in `restore`. One that was never updated has no journal,
/// and one that is run without the updater has no folder for it.
pub fn state(restore: &Path) -> Update {
    let Some(journal) = journal_beside(restore) else {
        return Update::Accepted;
    };
    match read(&journal) {
        Ok(None) => Update::Accepted,
        Ok(Some(record)) if record.schema == 1 => match record.phase.as_str() {
            "activated" | "restored" | "retired" => Update::Accepted,
            // The updater only goes back while that owner runs. Without it the record can stay for
            // good, and holds nothing any more.
            "switching" | "repair" if record.owner.as_ref().is_some_and(|owner| !owner.is_running()) => {
                Update::Accepted
            }
            "switching" | "coldStarting" | "repair" => Update::Pending,
            _ => Update::Unreadable,
        },
        Ok(Some(_)) | Err(_) => Update::Unreadable,
    }
}

/// The same for the server this process belongs to. What is left of a release that was tried and
/// gone back from is never accepted by that, though the record then speaks of the earlier one.
pub fn of_this_server() -> Update {
    let Some(restore) = std::env::var_os("MYTERM_RESTORE_DIRECTORY").map(PathBuf::from) else {
        return Update::Accepted;
    };
    match std::env::current_exe() {
        Ok(program) if was_gone_back_from(&restore, &program) => Update::Pending,
        _ => state(&restore),
    }
}

/// Trying the same program again begins with a new record.
fn was_gone_back_from(restore: &Path, program: &Path) -> bool {
    let record = journal_beside(restore).map(|journal| read(&journal));
    let Some(Ok(Some(record))) = record else {
        return false;
    };
    record.schema == 1
        && record.phase == "restored"
        && record.candidate.is_some_and(|candidate| candidate.is(program))
}

/// The updater keeps it with the profile for the server in the app, and with the installation for
/// one that runs without it.
fn journal_beside(restore: &Path) -> Option<PathBuf> {
    let parent = restore.parent()?;
    match restore.file_name()?.to_str()? {
        "restore-state" => Some(parent.join("server-activation").join(NAME)),
        "restore" if parent.file_name()? == "state" => Some(parent.parent()?.join(NAME)),
        _ => None,
    }
}

fn read(path: &Path) -> io::Result<Option<Record>> {
    let file = match fs::File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    let mut bytes = Vec::new();
    file.take(LIMIT).read_to_end(&mut bytes)?;
    serde_json::from_slice(&bytes).map(Some).map_err(io::Error::from)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_update_whose_owner_has_gone_holds_nothing() -> io::Result<()> {
        // SAFETY: as above.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let pid = libc::pid_t::try_from(std::process::id()).map_err(io::Error::other)?;
        let size = libc::c_int::try_from(size_of::<libc::proc_bsdinfo>()).map_err(io::Error::other)?;
        // SAFETY: as above.
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size) };
        let root = std::env::temp_dir().join(format!("myterm-journal-{}", rand::random::<u64>()));
        fs::create_dir_all(root.join("state"))?;
        for (later, expected) in [(0, Update::Pending), (1, Update::Accepted)] {
            for phase in ["switching", "repair"] {
                let text = serde_json::json!({"schema": 1, "phase": phase, "owner": {
                    "pid": pid, "startSeconds": info.pbi_start_tvsec + later,
                    "startMicroseconds": info.pbi_start_tvusec}});
                fs::write(root.join(NAME), text.to_string())?;
                assert_eq!(state(&root.join("state/restore")), expected, "{phase}");
            }
        }
        fs::remove_dir_all(root)
    }

    #[test]
    fn a_program_that_was_gone_back_from_is_told_from_the_one_that_serves() -> io::Result<()> {
        let root = std::env::temp_dir().join(format!("myterm journal {}", rand::random::<u64>()));
        let restore = root.join("state/restore");
        fs::create_dir_all(&restore)?;
        let (tried, earlier) = (root.join("tried"), root.join("earlier"));
        fs::write(&tried, "")?;
        fs::write(&earlier, "")?;
        let url = format!("file://{}", tried.display()).replace(' ', "%20");
        for (phase, url, expected) in [
            ("restored", url.as_str(), true),
            ("activated", &url, false),
            ("switching", &url, false),
            ("restored", "https://example.com/tried", false),
            ("restored", "file:///%zz", false),
        ] {
            let text = serde_json::json!({"schema": 1, "phase": phase,
                "candidate": {"executable": url, "manifest": null}});
            fs::write(root.join(NAME), text.to_string())?;
            assert_eq!(was_gone_back_from(&restore, &tried), expected, "{phase} {url}");
            assert!(!was_gone_back_from(&restore, &earlier));
        }
        fs::write(root.join(NAME), r#"{"schema":1,"phase":"restored"}"#)?;
        assert!(!was_gone_back_from(&restore, &tried), "the record does not say");
        fs::remove_dir_all(root)
    }

    #[test]
    fn only_an_accepted_update_or_none_lets_sessions_move() -> io::Result<()> {
        let root = std::env::temp_dir().join(format!("myterm-journal-{}", rand::random::<u64>()));
        for (restore, journal) in [
            ("restore-state", "server-activation/activation.json"),
            ("state/restore", "activation.json"),
        ] {
            let (restore, journal) = (root.join(restore), root.join(journal));
            fs::create_dir_all(journal.parent().ok_or(io::ErrorKind::NotFound)?)?;
            assert_eq!(state(&restore), Update::Accepted, "a first install moves nothing");
            for (text, expected) in [
                (r#"{"schema":1,"phase":"switching","owner":null}"#, Update::Pending),
                (r#"{"schema":1,"phase":"coldStarting"}"#, Update::Pending),
                (r#"{"schema":1,"phase":"repair"}"#, Update::Pending),
                (r#"{"schema":1,"phase":"activated"}"#, Update::Accepted),
                (r#"{"schema":1,"phase":"restored"}"#, Update::Accepted),
                (r#"{"schema":1,"phase":"retired"}"#, Update::Accepted),
                (r#"{"schema":1,"phase":"later"}"#, Update::Unreadable),
                (r#"{"schema":2,"phase":"activated"}"#, Update::Unreadable),
                ("", Update::Unreadable),
            ] {
                fs::write(&journal, text)?;
                assert_eq!(state(&restore), expected, "{text}");
            }
            fs::remove_file(&journal)?;
        }
        assert_eq!(state(Path::new("/somewhere/else")), Update::Accepted);
        fs::remove_dir_all(root)
    }
}
