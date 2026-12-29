//! The person's own session setup script.
//!
//! `options` fills the composer and must change nothing. `prepare` runs once the choices are made
//! and may create a worktree.

use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use super::events::Permissions;
use super::host::Config;
use super::process;
use super::protocol::Failure;

const STDOUT_LIMIT: usize = 256 * 1024;
const STATE_PATH_FILE: &str = "setup-script";
/// The app rewrites this one at launch.
const SOCKET_PATH_FILE: &str = "conversations.setup-script";

#[derive(Debug, Deserialize)]
pub struct Prepared {
    pub folder: String,
    #[serde(default)]
    pub environment: BTreeMap<String, String>,
    /// The profile the script picked, when the person left the choice to it.
    pub profile: Option<String>,
    pub model: Option<String>,
    pub reasoning: Option<String>,
    pub permissions: Option<Permissions>,
}

pub struct Script {
    path: PathBuf,
    timeout: Duration,
}

/// `None` when no script is configured. Read at each use, so a change needs no restart.
pub fn configured(config: &Config) -> Result<Option<Script>, Failure> {
    let path = match &config.setup_script {
        Some(path) => Some(path.clone()),
        None => match config
            .socket_directory
            .as_ref()
            .map(|directory| named_in(&directory.join(SOCKET_PATH_FILE)))
            .transpose()?
            .flatten()
        {
            Some(path) => Some(path),
            None => named_in(&config.state_directory.join(STATE_PATH_FILE))?,
        },
    };
    Ok(path.map(|path| Script {
        path,
        timeout: config.setup_timeout,
    }))
}

/// The script a one-line settings file names.
fn named_in(file: &Path) -> Result<Option<PathBuf>, Failure> {
    match fs::read_to_string(file) {
        Ok(text) => Ok(text
            .lines()
            .next()
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .map(PathBuf::from)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(Failure::invalid(format!(
            "Could not read the setup script setting: {error}."
        ))),
    }
}

impl Script {
    /// Says which of the usual mistakes it is, before the system can only report a number.
    fn check(&self) -> Result<(), Failure> {
        let path = self.path.display();
        let found = match fs::metadata(&self.path) {
            Ok(found) => found,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Err(Failure::invalid(format!(
                    "The setup script {path} does not exist."
                )))
            }
            Err(error) => return Err(Failure::invalid(self.cannot_run(&error))),
        };
        if found.is_file() && found.permissions().mode() & 0o111 == 0 {
            return Err(Failure::invalid(format!(
                "The setup script {path} is not executable."
            )));
        }
        Ok(())
    }

    fn cannot_run(&self, error: &std::io::Error) -> String {
        let reason = error.to_string();
        let reason = reason.split(" (os error").next().unwrap_or_default();
        format!(
            "Could not run the setup script {}: {reason}.",
            self.path.display()
        )
    }

    pub fn run(
        &self,
        verb: &str,
        input: &Value,
        environment: &BTreeMap<String, String>,
    ) -> Result<Value, Failure> {
        let input = serde_json::to_vec(input)
            .map_err(|_| Failure::internal("The setup script's input could not be encoded."))?;
        self.check()?;
        let mut command = Command::new(&self.path);
        command.arg(verb).env_clear().envs(environment);
        let output = process::run(&mut command, Some(input), self.timeout, STDOUT_LIMIT).map_err(
            |error| {
                Failure::invalid(if error.kind() == std::io::ErrorKind::TimedOut {
                    "The setup script took too long.".into()
                } else {
                    self.cannot_run(&error)
                })
            },
        )?;
        let last_error = || {
            String::from_utf8_lossy(&output.stderr)
                .lines()
                .rev()
                .map(str::trim)
                .find(|line| !line.is_empty())
                .map(|line| super::util::prefix(line, 500).to_owned())
        };
        if !output.status.success() {
            return Err(Failure::invalid(
                last_error().unwrap_or_else(|| "The setup script failed.".into()),
            ));
        }
        let unreadable = || {
            Failure::invalid(
                last_error()
                    .unwrap_or_else(|| "The setup script did not answer with valid JSON.".into()),
            )
        };
        if output.overflowed {
            return Err(Failure::invalid("The setup script answered with too much."));
        }
        serde_json::from_slice(&output.stdout).map_err(|_| unreadable())
    }
}
