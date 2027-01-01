//! MyTerm's shell start-up files, for the shells this server starts itself: for a phone, for another
//! computer, or on a machine that has no app. They are the app's own files, and a shell that the
//! app starts gets them from the app.

use sha2::{Digest, Sha256};
use std::ffi::{OsStr, OsString};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

use crate::restore::private_directory;

macro_rules! resource {
    ($name:literal) => {
        ($name, include_str!(concat!("../../../Resources/", $name)))
    };
}

const FILES: [(&str, &str); 12] = [
    resource!("zsh/.zshenv"),
    resource!("zsh/.zprofile"),
    resource!("zsh/.zshrc"),
    resource!("zsh/.zlogin"),
    resource!("zsh/.zlogout"),
    resource!("zsh/_myterm_common"),
    resource!("zsh/_myterm_startup"),
    resource!("myterm-fish-startup.fish"),
    resource!("myterm-bash-startup"),
    resource!("myterm-agent-hook"),
    resource!("myterm-agent-normalize.js"),
    resource!("myterm-antigravity-status"),
];

/// Tells a folder of MyTerm's zsh files from a person's own.
const ZSH_MARKER: &str = "# MyTerm zsh shim";
/// The line the app puts in a bash login profile. It does nothing outside MyTerm.
const BASH_HOOK: &str = r#"if [ -n "${BASH_VERSION:-}" ] && [ -n "${MYTERM_RESOURCE_DIR:-}" ] && [ -r "$MYTERM_RESOURCE_DIR/myterm-bash-startup" ]; then . "$MYTERM_RESOURCE_DIR/myterm-bash-startup"; fi # myterm-managed-bash-startup"#;

/// What a shell is started with besides what was asked for. `None` takes a variable away.
#[derive(Default)]
pub(crate) struct Additions {
    pub environment: Vec<(&'static str, Option<OsString>)>,
    pub arguments: Vec<String>,
}

#[derive(Clone, Debug)]
pub(crate) struct ShellIntegration {
    folder: PathBuf,
    /// The account's home, for a shell that is not told another one.
    home: Option<PathBuf>,
}

impl ShellIntegration {
    /// Writes the files under `parent`, in a folder named for what is in them. Shells write caches
    /// beside them long after they started, so a new version gets a folder of its own.
    pub fn install(parent: &Path, home: Option<PathBuf>) -> io::Result<Self> {
        let mut hash = Sha256::new();
        for (name, contents) in FILES {
            hash.update(name);
            hash.update(contents);
        }
        let all = parent.join("shell-integration");
        let integration = Self {
            folder: all.join(hex::encode(&hash.finalize()[..16])),
            home,
        };
        private_directory(parent)?;
        private_directory(&all)?;
        integration.write()?;
        Ok(integration)
    }

    /// Where the owner at `run_directory` keeps them: with the saved sessions, which last. The
    /// system clears its temporary folder of what has not been read for a few days, and a shell
    /// whose start-up files are gone would skip the person's own.
    pub fn parent(run_directory: &Path) -> PathBuf {
        std::env::var_os("MYTERM_RESTORE_DIRECTORY")
            .map(PathBuf::from)
            .filter(|directory| directory.is_absolute())
            .unwrap_or_else(|| run_directory.to_owned())
    }

    fn write(&self) -> io::Result<()> {
        private_directory(&self.folder)?;
        private_directory(&self.folder.join("zsh"))?;
        for (name, contents) in FILES {
            let path = self.folder.join(name);
            let current = fs::symlink_metadata(&path).is_ok_and(|found| found.is_file())
                && fs::read(&path).is_ok_and(|found| found == contents.as_bytes());
            if current {
                continue;
            }
            // Owners side by side may write the same file, and a shell may be reading it.
            let temporary = path.with_file_name(format!(".new-{}", hex::encode(rand::random::<[u8; 8]>())));
            let written = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&temporary)
                .and_then(|mut file| file.write_all(contents.as_bytes()))
                .and_then(|()| fs::rename(&temporary, &path));
            if let Err(error) = written {
                // Only the first failure says what went wrong.
                let _ = fs::remove_file(&temporary);
                return Err(error);
            }
        }
        Ok(())
    }

    /// The agent hooks and the bash and fish files, where a shell looks for them.
    pub fn resources(&self) -> &Path {
        &self.folder
    }

    /// What `shell` needs for its integration, given the environment it would otherwise have. An
    /// error means it has to start without.
    pub fn prepare(
        &self,
        shell: &Path,
        inherited: impl Fn(&str) -> Option<OsString>,
    ) -> io::Result<Additions> {
        // Files that went missing since the last shell are put back, because zsh pointed at a
        // folder without them would read none of the person's own either.
        self.write()?;
        let mut additions = Additions::default();
        match shell.file_name().and_then(OsStr::to_str) {
            Some("zsh") => {
                let zsh = self.folder.join("zsh");
                additions.environment = vec![
                    (
                        "MYTERM_ORIGINAL_ZDOTDIR",
                        original_zdotdir(&zsh, &inherited).map(OsString::from),
                    ),
                    ("ZDOTDIR", Some(zsh.into())),
                ];
            }
            Some("fish") => {
                let script = self.folder.join("myterm-fish-startup.fish");
                let script = script
                    .to_str()
                    .ok_or_else(|| io::Error::other("The folder of the fish start-up file is not text"))?
                    .replace('\\', "\\\\")
                    .replace('\'', "\\'");
                additions.arguments = vec!["--init-command".into(), format!("source '{script}'")];
            }
            Some("bash") => {
                let home = inherited("HOME").map(PathBuf::from).filter(|home| home.is_absolute());
                match home.as_ref().or(self.home.as_ref()) {
                    Some(home) => hook_bash_profile(home)?,
                    None => return Err(io::Error::other("bash has no home folder")),
                }
            }
            _ => {}
        }
        Ok(additions)
    }

    /// Why a shell that this server starts will never announce its prompt.
    pub fn missing(&self, shell: &Path, home: Option<&str>) -> Option<String> {
        let inherited = |name: &str| home.filter(|_| name == "HOME").map(OsString::from);
        self.prepare(shell, inherited)
            .err()
            .map(|error| format!("MyTerm's shell start-up files are unavailable: {error}"))
    }
}

/// The person's own ZDOTDIR. A server started from a MyTerm terminal inherits MyTerm's, and taking
/// that for theirs would run their files through another copy, or through this one for ever.
fn original_zdotdir(ours: &Path, inherited: impl Fn(&str) -> Option<OsString>) -> Option<PathBuf> {
    let found = ["MYTERM_ORIGINAL_ZDOTDIR", "ZDOTDIR"]
        .into_iter()
        .filter_map(inherited)
        .find(|value| !value.is_empty())
        .map(PathBuf::from)?;
    let is_shim = fs::read(found.join("_myterm_common")).is_ok_and(|text| {
        text.split(|byte| *byte == b'\n').next() == Some(ZSH_MARKER.as_bytes())
    });
    (found != ours && !is_shim).then_some(found)
}

/// Bash has no folder to point elsewhere: a login shell reads the first of three files, and only
/// a line in that one is sure to run.
fn hook_bash_profile(home: &Path) -> io::Result<()> {
    let candidates = [".bash_profile", ".bash_login", ".profile"].map(|name| home.join(name));
    let profile = candidates
        .iter()
        .find(|path| fs::File::open(path).is_ok())
        .unwrap_or(&candidates[0]);
    let existing = match fs::read(profile) {
        Ok(existing) => existing,
        Err(error) if error.kind() == io::ErrorKind::NotFound => Vec::new(),
        Err(error) => return Err(error),
    };
    if existing
        .split(|byte| *byte == b'\n')
        .any(|line| line == BASH_HOOK.as_bytes())
    {
        return Ok(());
    }
    let separator = if existing.is_empty() || existing.ends_with(b"\n") { "" } else { "\n" };
    // One write at the end leaves everything else in the file, its permissions and a link to it
    // as they are.
    OpenOptions::new()
        .append(true)
        .create(true)
        .open(profile)?
        .write_all(format!("{separator}{BASH_HOOK}\n").as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_lines_that_both_programs_look_for_are_the_same() {
        let app = include_str!("../../../Sources/MyTermPlatform/BashStartupIntegration.swift");
        assert!(app.contains(&["#\"", BASH_HOOK, "\"#"].concat()));
        let common = FILES.iter().find(|(name, _)| *name == "zsh/_myterm_common");
        assert!(common.is_some_and(|(_, text)| text.starts_with(&format!("{ZSH_MARKER}\n"))));
    }
}
