//! Images and files a client sends so that a terminal or its agent can read them from the server.
//! The server picks where each one goes. An image gets a name the server made up; a file keeps a
//! cleaned form of its own name, inside a folder the server named.
//!
//! What was sent for a conversation, or is named by one, is kept for as long as the
//! conversation is. The rest goes after a month.

use std::collections::VecDeque;
use std::fs::{self, File};
use std::io::{self, Write};
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, SystemTime};

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use rand::RngCore;
use rusqlite::{Connection, OpenFlags};
use serde::Deserialize;
use serde_json::{json, Value};

use myterm_server::conversation::free_space;
use myterm_server::conversation::store::logs;

use crate::inventory::Inventory;

const MAX_IMAGE: u64 = 20 * 1024 * 1024;
const MAX_FILE: u64 = 100 * 1024 * 1024;
const MAX_IMAGE_CHUNK: usize = 24_000;
const MAX_NAME: usize = 80;
/// The parts a client may send ahead of their answers. One at a time, a far-off server takes a
/// round trip for every part.
const WINDOW: u64 = 16;
/// How many finished uploads are remembered, for a client that lost the answer saying where.
const REMEMBERED: usize = 64;
/// How long an upload no conversation refers to is kept, such as one pasted into a terminal.
const UNREFERENCED_FOR: Duration = Duration::from_secs(30 * 24 * 60 * 60);
/// How long the parts of an upload that never finished are kept.
const PARTIAL_FOR: Duration = Duration::from_secs(24 * 60 * 60);
/// What every upload together may take.
const MAX_STORED: u64 = 10 * 1024 * 1024 * 1024;
/// What an upload has to leave free on the disk.
const KEPT_FREE: u64 = 1024 * 1024 * 1024;
/// Says which conversation each upload was sent for: an attachment of a message not yet sent is
/// named nowhere in a log.
const SENT_FOR: &str = ".sent-for";
const MAX_CONVERSATION_ID: usize = 128;

/// The conversations' folder, whose log says which uploads are still wanted.
static CONVERSATIONS: OnceLock<PathBuf> = OnceLock::new();

static FINISHED: Mutex<VecDeque<Finished>> = Mutex::new(VecDeque::new());

struct Finished {
    folder: PathBuf,
    client: Option<[u8; 16]>,
    id: String,
    session: Option<String>,
    kind: Kind,
    total: u64,
    path: PathBuf,
}

/// Says where the conversations are. Until this is said nothing is removed, because what they
/// refer to cannot be known.
pub fn conversations_are_in(state: &Path) {
    if CONVERSATIONS.set(state.to_owned()).is_err() {
        log_error!("The conversations' folder was named twice; the first is kept");
    }
}

#[derive(Clone, Copy, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum Kind {
    #[default]
    Image,
    File,
}

#[derive(Deserialize)]
pub struct Chunk {
    /// Absent for an image of a conversation, which has no terminal to control.
    #[serde(default)]
    session: Option<String>,
    #[serde(default)]
    kind: Kind,
    /// The conversation the upload is for, if it is for one.
    #[serde(default)]
    conversation: Option<String>,
    /// What the client calls a file. Only a cleaned form of its last part is used.
    #[serde(default)]
    name: Option<String>,
    upload: String,
    index: u64,
    total: u64,
    offset: u64,
    data: String,
    last: bool,
}

/// An upload that is partly here. Dropping it removes what there is of it.
pub struct Upload {
    id: String,
    session: Option<String>,
    kind: Kind,
    conversation: Option<String>,
    name: String,
    total: u64,
    received: u64,
    next: u64,
    head: Vec<u8>,
    file: tempfile::NamedTempFile,
}

/// Where the images of the server with this account folder are kept.
pub fn folder(account: &Path) -> Option<PathBuf> {
    account.parent().map(|parent| parent.join("server-images"))
}

/// Takes the next part of a lane's one upload. Anything wrong with it ends that upload, so
/// nothing of a refused one stays. A first part starts a new upload, whatever was left unfinished.
pub fn take(
    upload: &mut Option<Upload>,
    folder: &Path,
    chunk: Chunk,
    inventory: &Inventory,
    client: Option<[u8; 16]>,
) -> Result<Value, String> {
    let mut current = upload.take();
    if chunk.data.len() > MAX_IMAGE_CHUNK.div_ceil(3) * 4 {
        return Err("That part of the upload is too large.".into());
    }
    let data = URL_SAFE_NO_PAD
        .decode(&chunk.data)
        .map_err(|_| "That part of the upload could not be read.".to_owned())?;
    // An empty file is one part with nothing in it.
    let empty_file = chunk.kind == Kind::File && chunk.total == 0 && chunk.last;
    if (data.is_empty() && !empty_file) || data.len() > MAX_IMAGE_CHUNK {
        return Err("That part of the upload is empty or too large.".into());
    }
    if chunk.index == 0 {
        // Given up by the client, and removed with it.
        drop(current.take());
        // Sent again because the lane dropped before the answer arrived: a second copy would be
        // left behind for nothing to refer to.
        if let Some(path) = finished(folder, client, &chunk) {
            return Ok(json!({ "path": path }));
        }
        let (limit, refusal) = match chunk.kind {
            Kind::Image => (MAX_IMAGE, "The image is too large. The limit is 20 MB."),
            Kind::File => (MAX_FILE, "The file is too large. The limit is 100 MB."),
        };
        if (chunk.total == 0 && !empty_file) || chunk.total > limit {
            return Err(refusal.into());
        }
        if let Some(session) = &chunk.session {
            inventory.may_control(session, client)?;
        }
        if chunk.conversation.as_ref().is_some_and(|id| id.len() > MAX_CONVERSATION_ID) {
            return Err("That is not a conversation.".into());
        }
        prepare(folder).map_err(|error| stored(&error))?;
        room(chunk.total, stored_bytes(folder), free_space(folder))?;
        current = Some(start(folder, &chunk).map_err(|error| stored(&error))?);
    }
    let mut current = current.ok_or_else(|| "The upload has to be sent from its start.".to_owned())?;
    let length = data.len() as u64;
    if chunk.upload != current.id
        || chunk.session != current.session
        || chunk.kind != current.kind
        || chunk.total != current.total
        || chunk.index != current.next
        || chunk.offset != current.received
        || current.received + length > current.total
        || chunk.last != (current.received + length == current.total)
    {
        return Err("The parts of the upload did not arrive in order.".into());
    }
    let wanted = 16_usize.saturating_sub(current.head.len());
    current.head.extend(data.iter().take(wanted));
    if current.kind == Kind::Image
        && (current.head.len() >= 12 || chunk.last)
        && extension(&current.head).is_none()
    {
        return Err("Only PNG, JPEG, GIF, WebP and HEIC images can be sent.".into());
    }
    // Other uploads fill the same disk while this one is on its way.
    room(length, 0, free_space(folder))?;
    current.file.write_all(&data).map_err(|error| stored(&error))?;
    current.received += length;
    current.next += 1;
    if !chunk.last {
        let received = current.received;
        *upload = Some(current);
        return Ok(json!({ "received": received, "window": WINDOW }));
    }
    // Control may have moved while the parts were on their way.
    if let Some(session) = &current.session {
        inventory.may_control(session, client)?;
    }
    let (id, session) = (current.id.clone(), current.session.clone());
    let (kind, total) = (current.kind, current.total);
    let path = keep(folder, current).map_err(|error| stored(&error))?;
    // A list with nothing half done in it, whatever the thread that held it did.
    let mut finished = FINISHED.lock().unwrap_or_else(PoisonError::into_inner);
    if finished.len() >= REMEMBERED {
        finished.pop_front();
    }
    finished.push_back(Finished {
        folder: folder.to_owned(),
        client,
        id,
        session,
        kind,
        total,
        path: path.clone(),
    });
    Ok(json!({ "path": path }))
}

/// Where this client's upload was already kept, if it is still there.
fn finished(folder: &Path, client: Option<[u8; 16]>, chunk: &Chunk) -> Option<PathBuf> {
    let finished = FINISHED.lock().unwrap_or_else(PoisonError::into_inner);
    finished
        .iter()
        .find(|kept| {
            kept.folder == folder
                && kept.client == client
                && kept.id == chunk.upload
                && kept.session == chunk.session
                && kept.kind == chunk.kind
                && kept.total == chunk.total
        })
        .map(|kept| kept.path.clone())
        .filter(|path| path.is_file())
}

fn stored(error: &io::Error) -> String {
    if error.kind() == io::ErrorKind::StorageFull {
        return NO_SPACE.into();
    }
    log_error!("Could not keep a client's upload: {error}");
    "The server could not keep the upload.".into()
}

const NO_SPACE: &str = "There is not enough space on the server for this.";

/// Whether `wanted` more bytes may be stored. A disk that will not say how full it is gets the
/// benefit of the doubt, and fails the write if it has no room.
fn room(wanted: u64, stored: u64, free: Option<u64>) -> Result<(), String> {
    if stored.saturating_add(wanted) > MAX_STORED
        || free.is_some_and(|free| free < wanted.saturating_add(KEPT_FREE))
    {
        return Err(NO_SPACE.into());
    }
    Ok(())
}

fn stored_bytes(folder: &Path) -> u64 {
    let Ok(entries) = fs::read_dir(folder) else {
        return 0;
    };
    entries
        .flatten()
        .filter_map(|entry| {
            let found = entry.metadata().ok()?;
            Some(if found.is_dir() {
                stored_bytes(&entry.path())
            } else {
                found.len()
            })
        })
        .sum()
}

fn prepare(folder: &Path) -> io::Result<()> {
    crate::socket::prepare_private_directory(folder)?;
    if let Some(conversations) = CONVERSATIONS.get() {
        remove_old(folder, conversations, SystemTime::now());
    }
    Ok(())
}

fn start(folder: &Path, chunk: &Chunk) -> io::Result<Upload> {
    Ok(Upload {
        id: chunk.upload.clone(),
        session: chunk.session.clone(),
        kind: chunk.kind,
        conversation: chunk.conversation.clone(),
        name: clean(chunk.name.as_deref().unwrap_or_default()),
        total: chunk.total,
        received: 0,
        next: 0,
        head: Vec::new(),
        // Made for its owner alone, and never runnable.
        file: tempfile::Builder::new().prefix(".upload-").tempfile_in(folder)?,
    })
}

/// The last part of what a client called a file, in letters that are safe to type anywhere.
fn clean(name: &str) -> String {
    let last = name.rsplit(['/', '\\']).next().unwrap_or_default();
    let safe: String = last
        .chars()
        .map(|letter| match letter {
            'a'..='z' | 'A'..='Z' | '0'..='9' | '.' | '-' | '_' => letter,
            _ => '_',
        })
        .collect();
    let safe = safe.trim_start_matches('.');
    if safe.len() <= MAX_NAME {
        return if safe.is_empty() { "file".into() } else { safe.into() };
    }
    // The ending says what the file is, so it is what survives.
    let ending = safe
        .rfind('.')
        .map(|dot| &safe[dot..])
        .filter(|ending| ending.len() <= 16)
        .unwrap_or_default();
    format!("{}{ending}", &safe[..MAX_NAME - ending.len()])
}

fn keep(folder: &Path, upload: Upload) -> io::Result<PathBuf> {
    upload.file.as_file().sync_all()?;
    let mut name = [0_u8; 16];
    rand::rngs::OsRng.fill_bytes(&mut name);
    let name = hex::encode(name);
    // Before the upload has its name, so there is never one a clean up would not know about.
    if let Some(conversation) = &upload.conversation {
        let records = folder.join(SENT_FOR);
        crate::socket::prepare_private_directory(&records)?;
        let mut record = File::create(records.join(&name))?;
        record.write_all(conversation.as_bytes())?;
        record.sync_all()?;
        File::open(&records)?.sync_all()?;
    }
    let (parent, path) = match upload.kind {
        Kind::Image => {
            let extension = extension(&upload.head)
                .ok_or_else(|| io::Error::other("The image is not of a kind that is kept"))?;
            (folder.to_owned(), folder.join(format!("{name}.{extension}")))
        }
        Kind::File => {
            let own = folder.join(name);
            fs::DirBuilder::new().mode(0o700).create(&own)?;
            let path = own.join(&upload.name);
            (own, path)
        }
    };
    upload
        .file
        .persist_noclobber(&path)
        .map_err(|failure| failure.error)?;
    File::open(&parent)?.sync_all()?;
    File::open(folder)?.sync_all()?;
    Ok(path)
}

fn extension(head: &[u8]) -> Option<&'static str> {
    if head.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("png")
    } else if head.starts_with(&[0xff, 0xd8, 0xff]) {
        Some("jpg")
    } else if head.starts_with(b"GIF87a") || head.starts_with(b"GIF89a") {
        Some("gif")
    } else if head.starts_with(b"RIFF") && head.get(8..12) == Some(b"WEBP") {
        Some("webp")
    } else if head.get(4..8) == Some(b"ftyp")
        && head.get(8..12).is_some_and(|brand| {
            [b"heic", b"heix", b"heim", b"heis", b"hevc", b"hevx", b"mif1"]
                .iter()
                .any(|known| brand == *known)
        })
    {
        Some("heic")
    } else {
        None
    }
}

/// Removes uploads a month old that no conversation refers to, and parts left by a frontend that
/// stopped. When the conversations cannot be read, what they refer to is unknown, so nothing goes.
fn remove_old(folder: &Path, conversations: &Path, now: SystemTime) {
    if let Err(error) = try_remove_old(folder, conversations, now) {
        log_error!("Could not remove old uploads: {error}");
    }
}

fn try_remove_old(folder: &Path, conversations: &Path, now: SystemTime) -> io::Result<()> {
    let mut old = Vec::new();
    for entry in fs::read_dir(folder)? {
        let entry = entry?;
        let found = entry.metadata()?;
        let Ok(age) = now.duration_since(found.modified()?) else {
            continue;
        };
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with(".upload-") {
            if age > PARTIAL_FOR {
                fs::remove_file(entry.path())?;
            }
        } else if age > UNREFERENCED_FOR {
            old.push((entry.path(), found.is_dir(), name));
        }
    }
    if old.is_empty() {
        return Ok(());
    }
    // A conversation's messages may be in any of the logs, so what one of them does not name
    // another may. With none there is no conversation to refer to anything.
    let logs = logs(conversations)?
        .iter()
        .map(|log| open_log(log))
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(io::Error::other)?;
    // Every one is asked about before any is removed, so a log that fails half way costs nothing.
    let mut unwanted = Vec::new();
    for (path, directory, name) in old {
        // The part the server made up, which is all that has to be looked for.
        let stem = name.split('.').next().unwrap_or_default();
        // A name the server did not give is not the server's to remove.
        if stem.len() != 32 || !stem.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            continue;
        }
        let mut wanted = false;
        let record = folder.join(SENT_FOR).join(stem);
        let sent_for = match fs::read_to_string(&record) {
            Ok(id) => Some(id),
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            Err(error) => return Err(error),
        };
        for log in &logs {
            wanted |= refers_to(log, stem).map_err(io::Error::other)?;
            if let Some(id) = &sent_for {
                wanted |= holds(log, id).map_err(io::Error::other)?;
            }
        }
        if !wanted {
            unwanted.push((path, directory, sent_for.map(|_| record)));
        }
    }
    for (path, directory, record) in unwanted {
        if directory {
            fs::remove_dir_all(path)?;
        } else {
            fs::remove_file(path)?;
        }
        if let Some(record) = record {
            fs::remove_file(record)?;
        }
    }
    Ok(())
}

fn open_log(path: &Path) -> rusqlite::Result<Connection> {
    // Writable because a log in write-ahead mode may need its index made to be read at all.
    let log = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
    log.busy_timeout(Duration::from_secs(2))?;
    Ok(log)
}

/// Whether this log has the conversation, archived or not.
fn holds(log: &Connection, conversation: &str) -> rusqlite::Result<bool> {
    log.query_row(
        "SELECT EXISTS (SELECT 1 FROM conversations WHERE lower(id) = lower(?1))",
        [conversation],
        |row| row.get(0),
    )
}

/// Whether any message of any conversation, archived ones included, names this upload.
fn refers_to(log: &Connection, stem: &str) -> rusqlite::Result<bool> {
    log.query_row(
        "SELECT EXISTS (SELECT 1 FROM message_images WHERE instr(images, ?1) > 0)
             OR EXISTS (SELECT 1 FROM messages WHERE instr(text, ?1) > 0)
             OR EXISTS (SELECT 1 FROM events WHERE instr(body, ?1) > 0)",
        [stem],
        |row| row.get(0),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::os::unix::net::UnixStream;
    use myterm_server::conversation::store::{Log, Store};

    const CLIENT: [u8; 16] = [7; 16];
    const SESSION: &str = "4b4b4b4b-4b4b-4b4b-4b4b-4b4b4b4b4b4b";

    /// An owner that says the given client, or nobody, has control.
    fn inventory(controller: [u8; 16]) -> Inventory {
        Inventory::new(
            move || {
                let (near, mut far) = UnixStream::pair()?;
                std::thread::spawn(move || {
                    let mut request = [0; 37];
                    if far.read_exact(&mut request).is_ok() {
                        let mut reply = vec![0x84, 0, 0, 0, 25];
                        reply.extend(controller);
                        reply.extend([0; 9]);
                        // The asker may have gone, which its own side reports.
                        let _ = far.write_all(&reply);
                    }
                });
                Ok(near)
            },
            1,
            Vec::new(),
        )
    }

    fn png(length: usize) -> Vec<u8> {
        let mut bytes = b"\x89PNG\r\n\x1a\n".to_vec();
        bytes.extend((0..length - bytes.len()).map(|index| (index % 251) as u8));
        bytes
    }

    fn chunk(bytes: &[u8], index: usize, size: usize) -> Chunk {
        let offset = index * size;
        let part = &bytes[offset..bytes.len().min(offset + size)];
        Chunk {
            session: Some(SESSION.into()),
            kind: Kind::Image,
            conversation: None,
            name: None,
            upload: "0b7b1f3e-0000-4000-8000-000000000001".into(),
            index: index as u64,
            total: bytes.len() as u64,
            offset: offset as u64,
            data: URL_SAFE_NO_PAD.encode(part),
            last: offset + part.len() == bytes.len(),
        }
    }

    fn files(folder: &Path) -> io::Result<usize> {
        match fs::read_dir(folder) {
            Ok(entries) => Ok(entries.count()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(0),
            Err(error) => Err(error),
        }
    }

    #[test]
    fn an_image_sent_in_parts_is_kept_as_it_was() -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let bytes = png(60_000);
        let owner = inventory(CLIENT);
        let mut upload = None;
        for index in 0..2 {
            let reply = take(&mut upload, &folder, chunk(&bytes, index, 24_000), &owner, Some(CLIENT))?;
            assert_eq!(reply["received"], (index + 1) * 24_000);
        }
        let reply = take(&mut upload, &folder, chunk(&bytes, 2, 24_000), &owner, Some(CLIENT))?;
        let path = PathBuf::from(reply["path"].as_str().ok_or("no path")?);
        assert_eq!(path.parent(), Some(folder.as_path()));
        assert_eq!(path.extension().and_then(|extension| extension.to_str()), Some("png"));
        assert_eq!(fs::read(&path)?, bytes);
        assert_eq!(files(&folder)?, 1);
        Ok(())
    }

    #[test]
    fn a_refused_or_abandoned_image_leaves_no_file() -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let owner = inventory(CLIENT);
        let mut upload = None;
        let script = b"#!/bin/sh\necho not an image at all\n".to_vec();
        let refused = take(&mut upload, &folder, chunk(&script, 0, 24_000), &owner, Some(CLIENT));
        assert!(refused.is_err_and(|error| error.contains("Only PNG")));
        assert_eq!(files(&folder)?, 0);

        let bytes = png(60_000);
        let mut large = chunk(&bytes, 0, 24_000);
        large.total = MAX_IMAGE + 1;
        assert!(take(&mut upload, &folder, large, &owner, Some(CLIENT)).is_err());
        assert_eq!(files(&folder)?, 0);

        take(&mut upload, &folder, chunk(&bytes, 0, 24_000), &owner, Some(CLIENT))?;
        assert!(take(&mut upload, &folder, chunk(&bytes, 2, 24_000), &owner, Some(CLIENT)).is_err());
        assert!(upload.is_none());
        assert_eq!(files(&folder)?, 0);

        // The lane goes away part way through.
        take(&mut upload, &folder, chunk(&bytes, 0, 24_000), &owner, Some(CLIENT))?;
        assert_eq!(files(&folder)?, 1);
        drop(upload.take());
        assert_eq!(files(&folder)?, 0);

        let other = inventory([9; 16]);
        let refused = take(&mut upload, &folder, chunk(&bytes, 0, 24_000), &other, Some(CLIENT));
        assert!(refused.is_err_and(|error| error.contains("Take control")));
        assert_eq!(files(&folder)?, 0);
        Ok(())
    }

    #[test]
    fn nothing_the_client_names_reaches_the_path() -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let bytes = png(64);
        let owner = inventory([0; 16]);
        let mut upload = None;
        let mut named = chunk(&bytes, 0, 24_000);
        named.upload = "../../escape".into();
        let reply = take(&mut upload, &folder, named, &owner, Some(CLIENT))?;
        let path = PathBuf::from(reply["path"].as_str().ok_or("no path")?);
        assert_eq!(path.parent(), Some(folder.as_path()));
        let name = path.file_stem().and_then(|name| name.to_str()).ok_or("no name")?;
        assert!(name.len() == 32 && name.bytes().all(|byte| byte.is_ascii_hexdigit()));
        Ok(())
    }

    #[test]
    fn a_finished_upload_sent_again_is_not_kept_twice() -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let bytes = png(60_000);
        let owner = inventory([0; 16]);
        let mut upload = None;
        let reply = take(&mut upload, &folder, chunk(&bytes, 0, 24_000), &owner, Some(CLIENT))?;
        assert_eq!(reply["window"], WINDOW);
        take(&mut upload, &folder, chunk(&bytes, 1, 24_000), &owner, Some(CLIENT))?;
        let kept = take(&mut upload, &folder, chunk(&bytes, 2, 24_000), &owner, Some(CLIENT))?;
        // The answer was lost, and the client starts over on a new lane.
        let again = take(&mut None, &folder, chunk(&bytes, 0, 24_000), &owner, Some(CLIENT))?;
        assert_eq!(again, kept);
        assert_eq!(files(&folder)?, 1);
        // Another client's upload of the same name is its own.
        let other = take(&mut None, &folder, chunk(&bytes, 0, 24_000), &owner, Some([8; 16]))?;
        assert_eq!(other["received"], 24_000);
        // Removed since, it is taken again.
        fs::remove_file(kept["path"].as_str().ok_or("no path")?)?;
        let anew = take(&mut None, &folder, chunk(&bytes, 0, 24_000), &owner, Some(CLIENT))?;
        assert_eq!(anew["received"], 24_000);
        Ok(())
    }

    fn upload_whole(
        folder: &Path,
        upload: &mut Option<Upload>,
        bytes: &[u8],
        name: Option<&str>,
    ) -> Result<PathBuf, String> {
        let owner = inventory([0; 16]);
        // Each its own upload, as a client names them.
        static UPLOADS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let id = UPLOADS.fetch_add(1, std::sync::atomic::Ordering::Relaxed).to_string();
        for index in 0.. {
            let mut part = chunk(bytes, index, MAX_IMAGE_CHUNK);
            part.upload = id.clone();
            // Of a conversation, which has no terminal session.
            part.session = None;
            part.kind = if name.is_some() { Kind::File } else { Kind::Image };
            part.name = name.map(str::to_owned);
            let last = part.last;
            let reply = take(upload, folder, part, &owner, Some(CLIENT))?;
            if last {
                return reply["path"].as_str().map(PathBuf::from).ok_or_else(|| "no path".into());
            }
        }
        Err("never finished".into())
    }

    #[test]
    fn what_a_conversation_refers_to_outlives_every_clean_up() -> Result<(), Box<dyn std::error::Error>> {
        use myterm_server::conversation::events::Image;
        use std::os::unix::fs::PermissionsExt;

        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let state = root.path().join("conversations");
        fs::create_dir(&state)?;
        let mut upload = None;
        let mut images = Vec::new();
        for index in 0..4 {
            let path = upload_whole(&folder, &mut upload, &png(30_000 + index), None)?;
            images.push(Image {
                name: format!("Image {index}"),
                path: path.to_string_lossy().into_owned(),
            });
        }
        let text = b"a,b\n1,2\n".repeat(4_000);
        let file = upload_whole(&folder, &mut upload, &text, Some("../../My report (final).csv"))?;
        assert_eq!(file.file_name().and_then(|name| name.to_str()), Some("My_report__final_.csv"));
        assert_eq!(file.parent().and_then(Path::parent), Some(folder.as_path()));
        assert_eq!(fs::metadata(&file)?.permissions().mode() & 0o777, 0o600);
        let unused = upload_whole(&folder, &mut upload, &png(64), None)?;
        let abandoned = upload_whole(&folder, &mut upload, &text, Some("unused.txt"))?;

        let store = Store::open(&state).map_err(|failure| failure.message)?;
        let said = format!("Look at these and {}", file.display());
        store
            .add_message("c", "m", &said, &images)
            .map_err(|failure| failure.message)?;
        drop(store);

        let later = |days: u64| SystemTime::now() + Duration::from_secs(days * 24 * 60 * 60);
        let all_there = || images.iter().all(|image| Path::new(&image.path).is_file()) && file.is_file();
        remove_old(&folder, &state, later(8));
        assert!(all_there() && unused.is_file() && abandoned.is_file());
        remove_old(&folder, &state, later(31));
        assert!(all_there());
        assert!(!unused.exists() && !abandoned.exists());
        remove_old(&folder, &state, later(400));
        assert!(all_there());
        assert_eq!(fs::read(&file)?, text);
        Ok(())
    }

    #[test]
    fn what_was_sent_for_a_conversation_that_still_exists_is_kept(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let state = root.path().join("conversations");
        fs::create_dir(&state)?;
        drop(Store::open_log(&state, Log::First).map_err(|failure| failure.message)?);
        Connection::open(state.join("conversations.sqlite"))?.execute(
            "INSERT INTO conversations (id, summary, environment, needs_setup, untitled)
             VALUES ('abc', '{}', '{}', 0, 0)",
            [],
        )?;
        let send = |conversation: &str| -> Result<PathBuf, Box<dyn std::error::Error>> {
            let bytes = png(64);
            let mut part = chunk(&bytes, 0, MAX_IMAGE_CHUNK);
            part.upload = conversation.into();
            part.session = None;
            // Clients and logs need not spell an identifier in the same case.
            part.conversation = Some(conversation.to_uppercase());
            let reply = take(&mut None, &folder, part, &inventory(CLIENT), Some(CLIENT))?;
            Ok(reply["path"].as_str().ok_or("no path")?.into())
        };
        let drafted = send("abc")?;
        let orphaned = send("gone")?;

        remove_old(&folder, &state, SystemTime::now() + Duration::from_secs(400 * 24 * 60 * 60));
        assert!(drafted.is_file());
        assert!(!orphaned.exists());
        // The record of the removed one went with it.
        assert_eq!(files(&folder.join(SENT_FOR))?, 1);
        Ok(())
    }

    #[test]
    fn an_upload_named_only_in_the_second_log_is_kept() -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let state = root.path().join("conversations");
        fs::create_dir(&state)?;
        let path = upload_whole(&folder, &mut None, &png(64), None)?;
        let moved = root.path().join("moved");
        fs::create_dir(&moved)?;
        let said = format!("Look at {}", path.display());
        Store::open_log(&moved, Log::First)
            .map_err(|failure| failure.message)?
            .add_message("c", "m", &said, &[])
            .map_err(|failure| failure.message)?;
        drop(Store::open_log(&state, Log::First).map_err(|failure| failure.message)?);
        let second = state.join("conversations-2.sqlite");
        fs::rename(moved.join("conversations.sqlite"), &second)?;

        let later = SystemTime::now() + Duration::from_secs(400 * 24 * 60 * 60);
        remove_old(&folder, &state, later);
        assert!(path.is_file());

        // Damaged, what it refers to is unknown, whatever the first log says.
        fs::write(&second, b"not a database, but long enough to be read as one")?;
        let unused = upload_whole(&folder, &mut None, &png(65), None)?;
        remove_old(&folder, &state, later);
        assert!(path.is_file() && unused.is_file());
        Ok(())
    }

    #[test]
    fn nothing_is_removed_when_the_conversations_cannot_be_read() -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let state = root.path().join("conversations");
        fs::create_dir(&state)?;
        let path = upload_whole(&folder, &mut None, &png(64), None)?;
        let later = SystemTime::now() + UNREFERENCED_FOR + Duration::from_secs(60);
        fs::write(state.join("conversations.sqlite"), b"not a database, but long enough to be read as one")?;
        remove_old(&folder, &state, later);
        assert!(path.is_file());
        fs::remove_file(state.join("conversations.sqlite"))?;
        remove_old(&folder, &state, later);
        assert!(!path.exists());
        Ok(())
    }

    #[test]
    fn an_upload_left_unfinished_does_not_block_the_next() -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let folder = root.path().join("server-images");
        let owner = inventory([0; 16]);
        let mut upload = None;
        take(&mut upload, &folder, chunk(&png(60_000), 0, 24_000), &owner, Some(CLIENT))?;
        upload_whole(&folder, &mut upload, &png(64), None)?;
        upload_whole(&folder, &mut upload, &png(65), None)?;
        assert_eq!(files(&folder)?, 2);
        let mut empty = chunk(&[], 0, MAX_IMAGE_CHUNK);
        empty.kind = Kind::File;
        empty.name = Some("empty.txt".into());
        let reply = take(&mut upload, &folder, empty, &owner, Some(CLIENT))?;
        let path = reply["path"].as_str().ok_or("no path")?;
        assert_eq!(fs::metadata(path)?.len(), 0);
        Ok(())
    }

    #[test]
    fn an_upload_that_would_fill_the_disk_is_refused() {
        assert!(room(MAX_FILE, 0, Some(MAX_FILE + KEPT_FREE)).is_ok());
        assert!(room(MAX_FILE, 0, Some(MAX_FILE + KEPT_FREE - 1)).is_err());
        assert!(room(1, MAX_STORED, None).is_err_and(|error| error.contains("not enough space")));
        assert_eq!(clean("..hidden"), "hidden");
        assert_eq!(clean("///"), "file");
        let long = clean(&format!("{}.tar.gz", "x".repeat(200)));
        assert!(long.len() == MAX_NAME && long.ends_with(".gz"), "{long}");
    }
}
