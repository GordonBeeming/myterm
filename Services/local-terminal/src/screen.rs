//! What a session showed, on its way from one owner to another. It is on disk from before the old
//! shell is stopped until the new owner has it, and holds what people typed and read, so only this
//! account can open it.

use crate::restore::{self, Identifier};
use myterm_terminal_state::Geometry;
use serde::{Deserialize, Serialize};
use std::fs::OpenOptions;
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

const PREFIX: &str = "screen.";
const FORMAT_VERSION: u8 = 1;
/// More than a checkpoint can turn into, so a file beyond it is not one of these.
const LIMIT: u64 = 128 * 1024 * 1024;

pub(crate) struct SavedScreen {
    pub geometry: Geometry,
    /// Terminal output that shows it again.
    pub output: Vec<u8>,
}

/// The first line of the file. The output follows it.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Header {
    version: u8,
    columns: u16,
    rows: u16,
    cell_width: u16,
    cell_height: u16,
    size: usize,
}

fn path(directory: &Path, session: &Identifier) -> PathBuf {
    directory.join(format!("{PREFIX}{}", hex::encode(session)))
}

impl SavedScreen {
    /// On disk when this returns.
    pub(crate) fn save(&self, directory: &Path, session: &Identifier) -> io::Result<()> {
        let mut bytes = serde_json::to_vec(&Header {
            version: FORMAT_VERSION,
            columns: self.geometry.columns,
            rows: self.geometry.rows,
            cell_width: self.geometry.cell_width,
            cell_height: self.geometry.cell_height,
            size: self.output.len(),
        })
        .map_err(io::Error::other)?;
        bytes.push(b'\n');
        bytes.extend(&self.output);
        restore::replace_private(&path(directory, session), &bytes)
    }

    pub(crate) fn load(directory: &Path, session: &Identifier) -> io::Result<Self> {
        let damaged = || io::Error::new(io::ErrorKind::InvalidData, "The saved screen is damaged");
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path(directory, session))?;
        let mut bytes = Vec::new();
        file.take(LIMIT).read_to_end(&mut bytes)?;
        let end = bytes.iter().position(|byte| *byte == b'\n').ok_or_else(damaged)?;
        let header: Header = serde_json::from_slice(&bytes[..end]).map_err(|_| damaged())?;
        let output = bytes.split_off(end + 1);
        let geometry = Geometry {
            columns: header.columns,
            rows: header.rows,
            cell_width: header.cell_width,
            cell_height: header.cell_height,
        };
        if header.version != FORMAT_VERSION || header.size != output.len() {
            return Err(damaged());
        }
        geometry.validate()?;
        Ok(Self { geometry, output })
    }
}

pub(crate) fn remove(directory: &Path, session: &Identifier) {
    if let Err(error) = std::fs::remove_file(path(directory, session)) {
        if error.kind() != io::ErrorKind::NotFound {
            log_error!("Could not remove a saved screen: {error}");
        }
    }
}

/// The sessions with a saved screen.
pub(crate) fn saved(directory: &Path) -> io::Result<Vec<Identifier>> {
    let mut found = Vec::new();
    for entry in std::fs::read_dir(directory)? {
        let name = entry?.file_name();
        let id: Option<Identifier> = name
            .to_str()
            .and_then(|name| name.strip_prefix(PREFIX))
            .and_then(|id| hex::decode(id).ok())
            .and_then(|id| id.try_into().ok());
        found.extend(id);
    }
    Ok(found)
}
