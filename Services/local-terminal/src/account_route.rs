//! The requests of the account that the frontend answers itself, for relay and local clients
//! alike: the layout key, layout announcements, tunnels and files. None of them reaches the
//! session owner, so they work however old the owner is.

use crate::server::queue_frame;
use crate::tunnel::{Event, Tunnels};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use myterm_server::layout_key;

use crate::images::{self, Upload};
use crate::inventory::{Inventory, SESSION_DETAILS, SESSION_DETAILS_REPLY};
use crate::move_now::{self, Desk};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::VecDeque;
#[cfg(target_os = "macos")]
use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom};
use std::os::fd::AsRawFd;
#[cfg(target_os = "macos")]
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, Mutex, PoisonError};

pub const ACCOUNT_CAPABILITY: &[u8] = b"myterm-account-v1";

pub const CAPABILITIES: u8 = 16;
const END: u8 = 0x83;
pub const GET_LAYOUT_KEY: u8 = 51;
pub const LAYOUT_CHANGED: u8 = 53;
pub const PUT_IMAGE: u8 = 58;
const IMAGE_REPLY: u8 = 0xa7;
pub const TUNNEL_OPEN: u8 = 54;
pub const TUNNEL_DATA: u8 = 55;
pub const TUNNEL_END: u8 = 56;
pub const READ_FILE: u8 = 57;

const CAPABILITIES_REPLY: u8 = 0x89;
pub const LAYOUT_KEY_REPLY: u8 = 0xa1;
pub const LAYOUT_REVISION: u8 = 0xa2;
pub const TUNNEL_OPENED: u8 = 0xa3;
pub const TUNNEL_BYTES: u8 = 0xa4;
pub const TUNNEL_ENDED: u8 = 0xa5;
pub const TUNNEL_CREDIT: u8 = 59;
pub const TUNNEL_ROOM: u8 = 0xa8;
pub const FILE_CHUNK: u8 = 0xa6;
pub const MOVE_NOW: u8 = 60;
/// The owner answers this, apart from the time that there is more than one.
pub const RESTART_SERVER: u8 = 23;
pub const MOVE_NOW_REPLY: u8 = 0x93;
pub const BROWSER_MAILBOX_READ: u8 = 61;
pub const BROWSER_MAILBOX_WRITE: u8 = 62;
const BROWSER_MAILBOX_READ_REPLY: u8 = 0xa9;
const BROWSER_MAILBOX_WRITE_REPLY: u8 = 0xaa;

const MAX_READ: u64 = 32 * 1024;
/// Reads that have arrived together are answered together, up to this many.
const READS_AT_ONCE: usize = 32;
/// A tunnel is not read while this much is waiting for the client.
const REPLY_PAUSE: usize = 32 * 1024;

/// Whether a frame of this kind might be one of these, so that all of it is needed to tell.
/// 52 is not a request, and stays in the range so that a client's never reaches the owner,
/// where that number means something else. No client can set the layout key: it comes with
/// joining and through the account's inbox.
pub fn may_be_request(kind: u8) -> bool {
    kind == CAPABILITIES
        || kind == SESSION_DETAILS
        || (GET_LAYOUT_KEY..=BROWSER_MAILBOX_WRITE).contains(&kind)
}

pub fn is_request(kind: u8, payload: &[u8]) -> bool {
    match kind {
        CAPABILITIES => payload == ACCOUNT_CAPABILITY,
        kind => may_be_request(kind),
    }
}

/// The connection a tunnel frame is about, and the rest of the frame.
fn stream_of(payload: &[u8]) -> Option<(u32, &[u8])> {
    let (stream, rest) = payload.split_first_chunk::<4>()?;
    Some((u32::from_be_bytes(*stream), rest))
}

#[derive(Deserialize)]
struct Target {
    stream: u32,
    host: String,
    port: u16,
}

#[derive(Deserialize)]
struct FileRequest {
    path: PathBuf,
    /// Serve the file only from inside this folder, wherever links inside it lead.
    #[serde(default)]
    within: Option<PathBuf>,
    offset: u64,
    length: u64,
}

#[derive(Deserialize)]
struct MailboxReadRequest {
    key: String,
    generation: u32,
    #[serde(default)]
    offset: usize,
}

#[derive(Deserialize)]
struct MailboxWriteRequest {
    action: String,
    id: String,
    key: String,
    expected: u64,
    generation: u32,
    total: usize,
    offset: usize,
    data: String,
    transient: bool,
}

struct MailboxStage {
    id: String,
    key: String,
    expected: u64,
    generation: u32,
    total: usize,
    transient: bool,
    data: Vec<u8>,
}

#[derive(Default)]
pub struct AccountRoute {
    /// The account folder. A server with none has no layout key.
    directory: Option<PathBuf>,
    inventory: Option<Arc<Inventory>>,
    /// What moves sessions to an updated server.
    desk: Option<Arc<Desk>>,
    /// The device a relay lane belongs to. A local client has none.
    client: Option<[u8; 16]>,
    /// The image being sent on this connection.
    upload: Arc<Mutex<Option<Upload>>>,
    /// The client has asked for something of the account, so it understands these replies and
    /// stays connected without a terminal.
    aware: bool,
    replies: VecDeque<u8>,
    /// Work on another thread that owes the client one frame. Requests after it wait their turn.
    job: Option<mpsc::Receiver<Vec<u8>>>,
    waiting: VecDeque<(u8, Vec<u8>)>,
    tunnels: Tunnels,
    /// A revision this client announced, for the others.
    announcement: Option<u64>,
    /// The newest revision this client is still to hear about.
    revision: Option<u64>,
    /// One connection owns at most one incomplete, bounded mailbox write.
    mailbox_stage: Arc<Mutex<Option<MailboxStage>>>,
}

impl AccountRoute {
    pub fn new(
        directory: Option<PathBuf>,
        inventory: Option<Arc<Inventory>>,
        desk: Option<Arc<Desk>>,
    ) -> Self {
        Self {
            directory,
            inventory,
            desk,
            ..Self::default()
        }
    }

    pub fn for_relay_client(&mut self, client: [u8; 16]) {
        self.client = Some(client);
    }

    pub fn is_aware(&self) -> bool {
        self.aware
    }

    pub fn has_tunnel(&self) -> bool {
        !self.tunnels.is_empty()
    }

    /// Whether no more should be read from the client for now.
    pub fn is_blocked(&self) -> bool {
        self.job.is_some() || !self.waiting.is_empty()
    }

    /// Whether something will finish that poll cannot see.
    pub fn is_waiting_on_a_thread(&self) -> bool {
        self.job.is_some() || self.tunnels.is_connecting()
    }

    pub fn has_unsent(&self) -> bool {
        !self.waiting.is_empty() || self.tunnels.has_unsent()
    }

    pub fn submit(&mut self, kind: u8, payload: Vec<u8>, has_terminal: bool) {
        // Every release asks for a restart, so that says nothing of what the client understands.
        self.aware |= kind != RESTART_SERVER;
        if self.job.is_some() || !self.waiting.is_empty() {
            self.waiting.push_back((kind, payload));
            return;
        }
        self.handle(kind, payload, has_terminal);
    }

    fn handle(&mut self, kind: u8, payload: Vec<u8>, has_terminal: bool) {
        match kind {
            CAPABILITIES => self.reply(CAPABILITIES_REPLY, ACCOUNT_CAPABILITY),
            SESSION_DETAILS => {
                let inventory = self.inventory.clone();
                self.start_frame_job(move || {
                    let listed = match inventory {
                        Some(inventory) => inventory.details(&payload),
                        None => Err(io::Error::other("The sessions cannot be listed here.")),
                    };
                    match listed {
                        Ok(reply) => (SESSION_DETAILS_REPLY, reply),
                        Err(error) => {
                            log_error!("Could not list the terminal sessions: {error}");
                            (
                                END,
                                b"The sessions could not be listed. Try again.".to_vec(),
                            )
                        }
                    }
                });
            }
            RESTART_SERVER => {
                let desk = self.desk.clone();
                self.start_frame_job(move || {
                    let asked = desk
                        .ok_or_else(|| io::Error::other("there is nobody to ask"))
                        .and_then(|desk| desk.restart(&payload));
                    asked.unwrap_or_else(|error| {
                        log_error!("A request about restarting the server failed: {error}");
                        (
                            END,
                            b"The server could not handle the request. Try again.".to_vec(),
                        )
                    })
                });
            }
            MOVE_NOW => {
                let desk = self.desk.clone();
                self.start_job(MOVE_NOW_REPLY, move || {
                    let request: move_now::Request = parse(&payload)?;
                    desk.ok_or("This server cannot move sessions.")?
                        .move_now(&request)
                });
            }
            PUT_IMAGE => {
                let inventory = self.inventory.clone();
                let folder = self.directory.as_deref().and_then(images::folder);
                let upload = self.upload.clone();
                let client = self.client;
                self.start_job(IMAGE_REPLY, move || {
                    let (Some(inventory), Some(folder)) = (inventory, folder) else {
                        return Err("This server cannot keep images.".into());
                    };
                    let chunk = parse(&payload)?;
                    let mut upload = upload.lock().unwrap_or_else(PoisonError::into_inner);
                    images::take(&mut upload, &folder, chunk, &inventory, client)
                });
            }
            GET_LAYOUT_KEY => {
                let directory = self.directory.clone();
                self.start_job(LAYOUT_KEY_REPLY, move || {
                    layout_key_reply(directory.as_deref())
                });
            }
            BROWSER_MAILBOX_READ => {
                let directory = self.directory.clone();
                self.start_job(BROWSER_MAILBOX_READ_REPLY, move || {
                    let request: MailboxReadRequest = parse(&payload)?;
                    let directory = directory.ok_or("This server has no account folder.")?;
                    layout_key::with_current_generation(&directory, request.generation, || {
                        let result = crate::browser_mailbox::read(&directory, &request.key, request.generation)?;
                        Ok(match result {
                            crate::browser_mailbox::Read::Empty { generation } => json!({"state":"empty","generation":generation,"revision":0,"total":0,"offset":0,"data":""}),
                            crate::browser_mailbox::Read::Expired { revision } => json!({"state":"expired","generation":request.generation,"revision":revision,"total":0,"offset":0,"data":""}),
                            crate::browser_mailbox::Read::Present(value) => {
                                if request.offset > value.data.len() { return Err(io::Error::other("The mailbox page offset is invalid.")); }
                                let end = request.offset.saturating_add(24_000).min(value.data.len());
                                json!({"state":"present","generation":value.generation,"revision":value.revision,
                                    "total":value.data.len(),"offset":request.offset,
                                    "data":URL_SAFE_NO_PAD.encode(&value.data[request.offset..end])})
                            }
                        })
                    }).map_err(|_| "The browser mailbox could not be read.".to_owned())
                });
            }
            BROWSER_MAILBOX_WRITE => {
                let directory = self.directory.clone();
                let stage = Arc::clone(&self.mailbox_stage);
                self.start_job(BROWSER_MAILBOX_WRITE_REPLY, move || {
                    let request: MailboxWriteRequest = parse(&payload)?;
                    let directory = directory.ok_or("This server has no account folder.")?;
                    let operation =
                        layout_key::with_current_generation(&directory, request.generation, || {
                            let data = URL_SAFE_NO_PAD
                                .decode(&request.data)
                                .map_err(|_| io::Error::other("The mailbox value is invalid."))?;
                            if request.action == "reset" {
                                if !request.id.is_empty()
                                    || request.transient
                                    || request.offset != 0
                                    || request.total != data.len()
                                    || data.len() > 4 * 1024
                                {
                                    return Err(io::Error::other("The mailbox reset is invalid."));
                                }
                                let written = crate::browser_mailbox::reset_expired(
                                    &directory,
                                    &request.key,
                                    request.expected,
                                    request.generation,
                                    &data,
                                )?;
                                return Ok(json!({"written":written,"staged":false}));
                            }
                            let mut stage = stage.lock().unwrap_or_else(PoisonError::into_inner);
                            let result = match request.action.as_str() {
                                "begin" => {
                                    if request.id.len() != 32
                                        || !request.id.bytes().all(|byte| byte.is_ascii_hexdigit())
                                        || request.total > crate::browser_mailbox::MAX_VALUE
                                        || request.offset != 0
                                        || !data.is_empty()
                                    {
                                        return Err(io::Error::other(
                                            "The mailbox upload is invalid.",
                                        ));
                                    }
                                    *stage = Some(MailboxStage {
                                        id: request.id,
                                        key: request.key,
                                        expected: request.expected,
                                        generation: request.generation,
                                        total: request.total,
                                        transient: request.transient,
                                        data: Vec::with_capacity(request.total),
                                    });
                                    Ok(json!({"written":false,"staged":true}))
                                }
                                "chunk" => {
                                    let Some(current) = stage.as_mut() else {
                                        return Err(io::Error::other(
                                            "The mailbox upload expired.",
                                        ));
                                    };
                                    if current.id != request.id
                                        || current.key != request.key
                                        || current.generation != request.generation
                                        || current.expected != request.expected
                                        || current.transient != request.transient
                                        || current.total != request.total
                                        || request.offset != current.data.len()
                                        || data.is_empty()
                                        || data.len() > 24_000
                                        || current.data.len().saturating_add(data.len())
                                            > current.total
                                    {
                                        *stage = None;
                                        return Err(io::Error::other(
                                            "The mailbox upload is invalid.",
                                        ));
                                    }
                                    current.data.extend(data);
                                    Ok(json!({"written":false,"staged":true}))
                                }
                                "commit" => {
                                    let Some(current) = stage.take() else {
                                        return Err(io::Error::other(
                                            "The mailbox upload expired.",
                                        ));
                                    };
                                    if current.id != request.id
                                        || current.key != request.key
                                        || current.generation != request.generation
                                        || current.expected != request.expected
                                        || current.transient != request.transient
                                        || current.total != request.total
                                        || current.data.len() != current.total
                                        || request.offset != current.total
                                        || !data.is_empty()
                                    {
                                        return Err(io::Error::other(
                                            "The mailbox upload is invalid.",
                                        ));
                                    }
                                    let written = crate::browser_mailbox::write(
                                        &directory,
                                        &current.key,
                                        current.expected,
                                        current.generation,
                                        &current.data,
                                        current.transient,
                                    )
                                    .map_err(|_| {
                                        io::Error::other("The mailbox value could not be written.")
                                    })?;
                                    Ok(json!({"written": written,"staged":false}))
                                }
                                _ => Err(io::Error::other("The mailbox upload is invalid.")),
                            };
                            result
                        });
                    match operation {
                        Ok(value) => Ok(value),
                        Err(_) => {
                            *stage.lock().unwrap_or_else(PoisonError::into_inner) = None;
                            Err("The mailbox value could not be written.".into())
                        }
                    }
                });
            }
            LAYOUT_CHANGED => match <[u8; 8]>::try_from(payload.as_slice()) {
                Ok(bytes) => self.announcement = Some(u64::from_be_bytes(bytes)),
                // There is no reply to carry an error, and a wrong revision helps nobody.
                Err(_) => log_error!("A client announced a layout revision that is not one"),
            },
            TUNNEL_OPEN => match parse::<Target>(&payload) {
                Ok(target) => {
                    let opened = if has_terminal {
                        Err("This connection has a terminal. Use another for a tunnel.".to_owned())
                    } else {
                        self.tunnels.open(target.stream, target.host, target.port)
                    };
                    if let Err(error) = opened {
                        self.tell(Event::Ended(target.stream, Some(error)));
                    }
                }
                // Nothing says which connection this was to be, so there is nobody to tell.
                Err(error) => log_error!("A client's tunnel request was dropped: {error}"),
            },
            TUNNEL_DATA => match stream_of(&payload) {
                Some((stream, bytes)) => {
                    if let Some(event) = self.tunnels.send(stream, bytes) {
                        self.tell(event);
                    }
                }
                None => log_error!("A client's tunnel bytes named no connection"),
            },
            TUNNEL_CREDIT => match stream_of(&payload).and_then(|(stream, rest)| {
                Some((stream, u32::from_be_bytes(rest.try_into().ok()?)))
            }) {
                Some((stream, bytes)) => self.tunnels.allow(stream, bytes),
                None => log_error!("A client's tunnel credit could not be read"),
            },
            // Ending one that already ended has nothing left to say.
            TUNNEL_END => match stream_of(&payload) {
                Some((stream, _)) => self.tunnels.close(stream),
                None => log_error!("A client ended a tunnel without naming it"),
            },
            READ_FILE => {
                // A client reading a large file asks for many pieces at once. One thread answers
                // all that are here, rather than each waiting to be noticed in turn.
                let mut requests = vec![payload];
                while requests.len() < READS_AT_ONCE
                    && self
                        .waiting
                        .front()
                        .is_some_and(|(kind, _)| *kind == READ_FILE)
                {
                    requests.extend(self.waiting.pop_front().map(|(_, payload)| payload));
                }
                self.start_replies_job(move || {
                    let mut frames = VecDeque::new();
                    for payload in requests {
                        let body = parse(&payload)
                            .and_then(|request| read_file(&request))
                            .unwrap_or_else(|error| json!({ "error": error }));
                        queue_frame(&mut frames, FILE_CHUNK, body.to_string().as_bytes());
                    }
                    Vec::from(frames)
                });
            }
            _ => log_error!("An account request of an unknown kind was dropped"),
        }
    }

    /// Runs what may block, a file kept in the cloud included, away from the terminals.
    fn start_job(
        &mut self,
        kind: u8,
        work: impl FnOnce() -> Result<Value, String> + Send + 'static,
    ) {
        self.start_frame_job(move || {
            let body = work().unwrap_or_else(|error| json!({ "error": error }));
            (kind, body.to_string().into_bytes())
        });
    }

    fn start_frame_job(&mut self, work: impl FnOnce() -> (u8, Vec<u8>) + Send + 'static) {
        self.start_replies_job(move || {
            let (kind, body) = work();
            let mut frame = VecDeque::new();
            queue_frame(&mut frame, kind, &body);
            Vec::from(frame)
        });
    }

    /// `work` answers with whole frames.
    fn start_replies_job(&mut self, work: impl FnOnce() -> Vec<u8> + Send + 'static) {
        let (reply, result) = mpsc::sync_channel(1);
        let started = std::thread::Builder::new()
            .name("myterm-account-request".into())
            .spawn(move || {
                // The client may have gone by the time this answers.
                let _ = reply.send(work());
            });
        match started {
            Ok(_) => self.job = Some(result),
            Err(error) => {
                log_error!("Could not start work on a client's request: {error}");
                self.reply(END, b"The server could not handle the request. Try again.");
            }
        }
    }

    pub fn poll_entries(&self) -> impl Iterator<Item = libc::pollfd> + '_ {
        self.tunnels.poll_entries(self.replies.len() < REPLY_PAUSE)
    }

    /// Moves what can be moved without waiting.
    pub fn advance(&mut self, has_terminal: bool) {
        if let Some(job) = &self.job {
            match job.try_recv() {
                Ok(frame) => {
                    self.replies.extend(frame);
                    self.job = None;
                }
                Err(mpsc::TryRecvError::Empty) => {}
                Err(mpsc::TryRecvError::Disconnected) => {
                    log_error!("A client's request ended without an answer");
                    self.job = None;
                }
            }
        }
        while self.job.is_none() {
            let Some((kind, payload)) = self.waiting.pop_front() else {
                break;
            };
            self.handle(kind, payload, has_terminal);
        }
        for event in self
            .tunnels
            .advance(REPLY_PAUSE.saturating_sub(self.replies.len()))
        {
            self.tell(event);
        }
    }

    fn tell(&mut self, event: Event) {
        match event {
            Event::Opened(stream) => self.reply(TUNNEL_OPENED, &stream.to_be_bytes()),
            Event::Data(stream, bytes) => {
                self.reply(TUNNEL_BYTES, &[&stream.to_be_bytes()[..], &bytes].concat());
            }
            Event::Credit(stream, bytes) => {
                self.reply(
                    TUNNEL_ROOM,
                    &[stream.to_be_bytes(), bytes.to_be_bytes()].concat(),
                );
            }
            Event::Ended(stream, error) => {
                let body = match error {
                    Some(error) => json!({ "stream": stream, "error": error }),
                    None => json!({ "stream": stream }),
                };
                self.reply_json(TUNNEL_ENDED, &body);
            }
        }
    }

    pub fn has_reply(&self) -> bool {
        !self.replies.is_empty() || self.revision.is_some()
    }

    /// The whole frames waiting for the client.
    pub fn take_replies(&mut self) -> VecDeque<u8> {
        if let Some(revision) = self.revision.take() {
            self.reply(LAYOUT_REVISION, &revision.to_be_bytes());
        }
        std::mem::take(&mut self.replies)
    }

    pub fn take_announcement(&mut self) -> Option<u64> {
        self.announcement.take()
    }

    /// Tells this client of a revision, unless it is one that would not understand.
    pub fn notify(&mut self, revision: u64) {
        if self.aware && !self.has_tunnel() {
            self.revision = Some(revision);
        }
    }

    fn reply(&mut self, kind: u8, payload: &[u8]) {
        queue_frame(&mut self.replies, kind, payload);
    }

    fn reply_json(&mut self, kind: u8, body: &Value) {
        self.reply(kind, body.to_string().as_bytes());
    }
}

fn parse<T: serde::de::DeserializeOwned>(payload: &[u8]) -> Result<T, String> {
    serde_json::from_slice(payload).map_err(|_| "The request could not be read.".to_owned())
}

fn layout_key_reply(directory: Option<&Path>) -> Result<Value, String> {
    let Some(directory) = directory else {
        return Ok(json!({}));
    };
    let Some(key) = layout_key::load(directory).map_err(|error| error.to_string())? else {
        return Ok(json!({}));
    };
    let previous = layout_key::previous(directory).map_err(|error| error.to_string())?;
    let mut reply = serde_json::to_value(key).map_err(|error| error.to_string())?;
    reply["browserMailboxVersion"] = json!(1);
    if !previous.is_empty() {
        reply["previous"] = serde_json::to_value(previous).map_err(|error| error.to_string())?;
    }
    Ok(reply)
}

/// A path clicked in a shell may start at this account's home folder.
fn full_path(path: &Path) -> Result<PathBuf, String> {
    let path = match path.strip_prefix("~") {
        Ok(rest) => std::env::var_os("HOME")
            .map(|home| PathBuf::from(home).join(rest))
            .ok_or("This server does not know its home folder.")?,
        Err(_) => path.to_path_buf(),
    };
    if !path.is_absolute() {
        return Err("The file needs a full path.".into());
    }
    Ok(path)
}

/// Where an open file actually is, which is not where its name led a moment ago.
#[cfg(target_os = "macos")]
fn opened_path(file: &File) -> io::Result<PathBuf> {
    let mut buffer = vec![0_u8; libc::PATH_MAX as usize];
    // SAFETY: the descriptor is open, and `F_GETPATH` writes at most `PATH_MAX` bytes.
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buffer.as_mut_ptr()) } < 0 {
        return Err(io::Error::last_os_error());
    }
    let length = buffer.iter().position(|&byte| byte == 0).unwrap_or(0);
    buffer.truncate(length);
    Ok(PathBuf::from(OsString::from_vec(buffer)))
}

#[cfg(not(target_os = "macos"))]
fn opened_path(file: &File) -> io::Result<PathBuf> {
    std::fs::read_link(format!("/proc/self/fd/{}", file.as_raw_fd()))
}

/// A part of a regular file, as far as this account may read it.
fn read_file(request: &FileRequest) -> Result<Value, String> {
    let path = full_path(&request.path)?;
    if request.length > MAX_READ {
        return Err("Too much of the file was asked for at once.".into());
    }
    let describe = |error: io::Error| error.to_string();
    // Without waiting, so that a pipe with no writer is refused below rather than waited on.
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(&path)
        .map_err(describe)?;
    if let Some(folder) = &request.within {
        // Asked of what was opened, so that a link changed at any moment cannot have one file
        // checked and another read.
        let folder = File::open(full_path(folder)?)
            .and_then(|folder| opened_path(&folder))
            .map_err(describe)?;
        if !opened_path(&file).map_err(describe)?.starts_with(&folder) {
            return Err("That file is outside the folder that was opened.".into());
        }
    }
    let metadata = file.metadata().map_err(describe)?;
    // Said in these words, which a client looks for to open a folder instead.
    if metadata.is_dir() {
        return Err("That is a folder.".into());
    }
    if !metadata.is_file() {
        return Err("Only regular files can be read.".into());
    }
    file.seek(SeekFrom::Start(request.offset))
        .map_err(describe)?;
    let mut data = Vec::new();
    (&file)
        .take(request.length)
        .read_to_end(&mut data)
        .map_err(describe)?;
    // Taken after reading, so a write that landed during this part shows in it.
    let metadata = file.metadata().map_err(describe)?;
    Ok(json!({
        "size": metadata.len(),
        // Lets a client tell that the parts it holds are all of one file.
        "version": format!(
            "{}-{}-{}-{}.{}",
            metadata.dev(),
            metadata.ino(),
            metadata.len(),
            metadata.mtime(),
            metadata.mtime_nsec()
        ),
        "offset": request.offset,
        "data": URL_SAFE_NO_PAD.encode(data),
    }))
}

#[cfg(test)]
mod read_file_tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;
    use std::sync::atomic::{AtomicBool, Ordering};

    fn folder(name: &str) -> PathBuf {
        let folder =
            std::env::temp_dir().join(format!("myterm-read-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        fs::create_dir_all(&folder).unwrap();
        folder
    }

    fn part(path: &Path, within: Option<&Path>) -> Result<Value, String> {
        read_file(&FileRequest {
            path: path.to_path_buf(),
            within: within.map(Path::to_path_buf),
            offset: 0,
            length: 64,
        })
    }

    #[test]
    fn a_link_changed_while_a_file_is_opened_leads_nowhere_outside() {
        let root = folder("swap");
        let (inside, outside) = (root.join("inside"), root.join("outside"));
        fs::create_dir_all(inside.join("real")).unwrap();
        fs::create_dir_all(&outside).unwrap();
        fs::write(inside.join("real/file"), "inside").unwrap();
        fs::write(outside.join("file"), "outside").unwrap();
        let current = inside.join("current");
        symlink(inside.join("real"), &current).unwrap();

        let done = Arc::new(AtomicBool::new(false));
        let swapping = {
            let (done, root, inside, outside) =
                (done.clone(), root.clone(), inside.clone(), outside.clone());
            std::thread::spawn(move || {
                // Replaces the directory the file is in with a link out of the folder, and back.
                let (real, aside, link) =
                    (inside.join("real"), root.join("aside"), root.join("link"));
                while !done.load(Ordering::Relaxed) {
                    symlink(&outside, &link).unwrap();
                    fs::rename(&real, &aside).unwrap();
                    fs::rename(&link, &real).unwrap();
                    fs::remove_file(&real).unwrap();
                    fs::rename(&aside, &real).unwrap();
                }
            })
        };
        let leaked = (0..20_000).any(|_| {
            part(&current.join("file"), Some(&inside))
                .is_ok_and(|body| body["data"] == URL_SAFE_NO_PAD.encode("outside"))
        });
        done.store(true, Ordering::Relaxed);
        swapping.join().unwrap();
        assert!(!leaked, "a file outside the folder was served");
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn parts_of_a_replaced_or_rewritten_file_say_so() {
        let root = folder("version");
        let path = root.join("file");
        fs::write(&path, "first").unwrap();
        let first = part(&path, Some(&root)).unwrap();
        assert_eq!(part(&path, None).unwrap()["version"], first["version"]);

        // The same length, so only the version can tell them apart.
        fs::write(root.join("new"), "again").unwrap();
        fs::rename(root.join("new"), &path).unwrap();
        let replaced = part(&path, None).unwrap();
        assert_eq!(replaced["size"], first["size"]);
        assert_ne!(replaced["version"], first["version"]);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_file_outside_the_folder_is_refused() {
        let root = folder("outside");
        let inside = root.join("inside");
        fs::create_dir_all(&inside).unwrap();
        fs::write(root.join("file"), "outside").unwrap();
        symlink(root.join("file"), inside.join("link")).unwrap();
        let refusal = part(&inside.join("link"), Some(&inside)).unwrap_err();
        assert_eq!(refusal, "That file is outside the folder that was opened.");
        fs::remove_dir_all(root).unwrap();
    }
}

#[cfg(test)]
mod browser_mailbox_route_tests {
    use super::*;

    fn response(route: &mut AccountRoute, kind: u8, payload: Vec<u8>) -> Value {
        route.handle(kind, payload, false);
        let frame = route
            .job
            .take()
            .expect("request job")
            .recv()
            .expect("reply frame");
        serde_json::from_slice(&frame[5..]).expect("JSON reply")
    }

    fn request(value: Value) -> Vec<u8> {
        serde_json::to_vec(&value).expect("request JSON")
    }

    #[test]
    fn paged_read_and_staged_write_keep_the_snapshot_atomic() {
        let folder = tempfile::tempdir().unwrap();
        myterm_server::layout_key::create_if_missing(folder.path()).unwrap();
        let mut route = AccountRoute::new(Some(folder.path().to_path_buf()), None, None);
        let key = "a".repeat(64);

        let empty = response(
            &mut route,
            BROWSER_MAILBOX_READ,
            request(json!({"key":key,"generation":1,"offset":0})),
        );
        assert_eq!(empty["state"], "empty");
        assert_eq!(empty["generation"], 1);
        assert_eq!(empty["total"], 0);

        let bytes: Vec<u8> = (0..30_000).map(|index| (index % 251) as u8).collect();
        let id = "b".repeat(32);
        let begin = json!({"action":"begin","id":id,"key":key,"expected":0,"generation":1,
            "total":bytes.len(),"offset":0,"data":"","transient":false});
        assert_eq!(
            response(&mut route, BROWSER_MAILBOX_WRITE, request(begin))["staged"],
            true
        );
        for offset in [0, 24_000] {
            let end = (offset + 24_000).min(bytes.len());
            let chunk = URL_SAFE_NO_PAD.encode(&bytes[offset..end]);
            let part = json!({"action":"chunk","id":id,"key":key,"expected":0,"generation":1,
                "total":bytes.len(),"offset":offset,"data":chunk,"transient":false});
            response(&mut route, BROWSER_MAILBOX_WRITE, request(part));
        }
        let commit = json!({"action":"commit","id":id,"key":key,"expected":0,"generation":1,
            "total":bytes.len(),"offset":bytes.len(),"data":"","transient":false});
        assert_eq!(
            response(&mut route, BROWSER_MAILBOX_WRITE, request(commit))["written"],
            true
        );

        let first = response(
            &mut route,
            BROWSER_MAILBOX_READ,
            request(json!({"key":key,"generation":1,"offset":0})),
        );
        let second = response(
            &mut route,
            BROWSER_MAILBOX_READ,
            request(json!({"key":key,"generation":1,"offset":24_000})),
        );
        assert_eq!(first["revision"], 1);
        assert_eq!(first["total"], bytes.len());
        assert_eq!(
            URL_SAFE_NO_PAD
                .decode(first["data"].as_str().unwrap())
                .unwrap(),
            bytes[..24_000]
        );
        assert_eq!(
            URL_SAFE_NO_PAD
                .decode(second["data"].as_str().unwrap())
                .unwrap(),
            bytes[24_000..]
        );
        rusqlite::Connection::open(folder.path().join("browser-mailbox.sqlite3"))
            .unwrap()
            .execute("UPDATE mailbox SET expires_at=0 WHERE key=?1", [&key])
            .unwrap();
        let expired = response(
            &mut route,
            BROWSER_MAILBOX_READ,
            request(json!({"key":key,"generation":1,"offset":0})),
        );
        assert_eq!(expired["state"], "expired");
        assert_eq!(expired["revision"], 1);
        assert_eq!(expired["total"], 0);

        let reset_value = b"encrypted empty snapshot";
        let reset = response(
            &mut route,
            BROWSER_MAILBOX_WRITE,
            request(
                json!({"action":"reset","id":"","key":key,"expected":1,"generation":1,
                "total":reset_value.len(),"offset":0,"data":URL_SAFE_NO_PAD.encode(reset_value),"transient":false}),
            ),
        );
        assert_eq!(reset["written"], true);
        let recovered = response(
            &mut route,
            BROWSER_MAILBOX_READ,
            request(json!({"key":key,"generation":1,"offset":0})),
        );
        assert_eq!(recovered["state"], "present");
        assert_eq!(recovered["revision"], 2);
    }

    #[test]
    fn generation_mismatch_clears_an_interrupted_upload() {
        let folder = tempfile::tempdir().unwrap();
        myterm_server::layout_key::create_if_missing(folder.path()).unwrap();
        let mut route = AccountRoute::new(Some(folder.path().to_path_buf()), None, None);
        let begin = json!({"action":"begin","id":"c".repeat(32),"key":"d".repeat(64),"expected":0,
            "generation":1,"total":1,"offset":0,"data":"","transient":false});
        response(&mut route, BROWSER_MAILBOX_WRITE, request(begin));
        let stale = json!({"action":"chunk","id":"c".repeat(32),"key":"d".repeat(64),"expected":0,
            "generation":2,"total":1,"offset":0,"data":"eA","transient":false});
        assert!(response(&mut route, BROWSER_MAILBOX_WRITE, request(stale))
            .get("error")
            .is_some());
        assert!(route.mailbox_stage.lock().unwrap().is_none());
    }
}
