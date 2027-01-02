//! The conversation log on disk. One connection, one writer.

use rusqlite::{params, Connection, OptionalExtension};
use serde_json::Value;
use sha2::Digest;
use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fs::OpenOptions;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use super::agent::Input;
use super::events::{Delivery, Event, EventBody, Image, Sequenced, Summary};
use super::membership::{self, Membership};
use super::processes::Started;
use super::protocol::{ErrorCode, Failure};
use super::util::prefix;

/// Room is left under the wire's limit for the wrapper around an event.
pub const MAX_EVENT: usize = 1024 * 1024 - 8 * 1024;
pub const MAX_DETAIL: usize = 1024 * 1024;
const PAGE_EVENTS: u64 = 256;
const PAGE_BYTES: usize = 1024 * 1024 - 4 * 1024;
/// The most events the newest part of a log is sent with.
const LATEST_EVENTS: u64 = 1024;

#[derive(Debug, Clone)]
pub struct Record {
    pub summary: Summary,
    pub session_id: Option<String>,
    /// From the setup script, kept so a resumed agent gets it again. It can hold secrets.
    pub environment: BTreeMap<String, String>,
    /// The setup script still has to run, on the first message.
    pub needs_setup: bool,
    /// The person did not name it, so the first message will.
    pub untitled: bool,
    pub worktree: Option<bool>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Detail {
    pub input: Option<String>,
    pub output: Option<String>,
    pub text: Option<String>,
    pub truncated: bool,
}

#[derive(Debug, Clone)]
pub struct Message {
    pub message: String,
    pub text: String,
    pub images: Vec<Image>,
    pub delivery: Delivery,
}

impl Message {
    pub fn input(&self) -> Input<'_> {
        Input {
            text: &self.text,
            images: &self.images,
        }
    }
}

/// What is remembered of a session whose agent was cut off. A row is kept only while there is
/// something to remember: the default is no row.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Resume {
    /// Resumes tried since a turn last completed or a person last said something.
    pub attempts: u32,
    /// When the next try is due, in milliseconds since 1970. `None` when none is owed.
    pub due_ms: Option<u64>,
    /// The background work that ended with the agent, to tell it about.
    pub lost: String,
    /// A person asked the running turn to stop, so its end is not to be undone.
    pub stopped: bool,
    /// The agent itself ended its last turn as failed, so background work left over from it is
    /// not worth repeating.
    pub failed: bool,
}

impl Resume {
    fn forgettable(&self) -> bool {
        self.attempts == 0 && self.due_ms.is_none() && !self.stopped && !self.failed
    }
}

pub struct Store {
    connection: Connection,
    /// How many changes are open inside each other.
    depth: Cell<u32>,
    /// The host this log is open for, which sees and changes only the conversations it holds.
    /// Without one every conversation is seen.
    member: Option<Membership>,
}

/// Which log a host keeps its conversations in.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Log {
    /// The one that releases before the second log have. Such a host knows of no other host.
    First,
    #[default]
    Second,
}

/// A host as the others see it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Member {
    pub id: i64,
    pub process: libc::pid_t,
    pub version: Option<String>,
}

/// What a conversation was like just before its host was asked to give it up.
#[derive(Debug, Clone, PartialEq)]
pub struct Intent {
    pub conversation: String,
    /// Its last event.
    pub head: u64,
    pub summary: Summary,
    pub resume: Resume,
    /// It was asked, did not answer, and has the conversation again. It may still act on it.
    pub given_back: bool,
}

/// A message that went to an older host with its images as text, and how the client said it.
#[derive(Debug, Clone, PartialEq)]
pub struct Rewritten {
    pub fingerprint: String,
    pub sent: String,
    pub text: String,
    pub images: Vec<Image>,
}

const LOG: &str = "conversations.sqlite";
/// Each of its conversations belongs to the host that has this log, and the other log keeps the
/// ones that an earlier release may still be running.
const MOVED_LOG: &str = "conversations-2.sqlite";

/// The conversation logs in a state folder, oldest first. Whoever decides by what a conversation
/// mentions has to read all of them.
pub fn logs(state_directory: &Path) -> std::io::Result<Vec<PathBuf>> {
    let mut found = Vec::new();
    for name in [LOG, MOVED_LOG] {
        let path = state_directory.join(name);
        match std::fs::symlink_metadata(&path) {
            Ok(_) => found.push(path),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    Ok(found)
}

fn failed(error: rusqlite::Error) -> Failure {
    Failure::internal(format!("The conversation log failed: {error}."))
}

fn encode(value: &impl serde::Serialize) -> Result<String, Failure> {
    serde_json::to_string(value)
        .map_err(|_| Failure::internal("A conversation record could not be encoded."))
}

fn decode<T: serde::de::DeserializeOwned>(text: &str) -> Result<T, Failure> {
    serde_json::from_str(text)
        .map_err(|_| Failure::internal("A conversation record could not be read."))
}

/// What an event's place in the log takes in a page, beside its body.
const LINE_BYTES: usize = 32;

fn body_length(row: &rusqlite::Row) -> Result<usize, Failure> {
    let body = row.get_ref(1).map_err(failed)?;
    Ok(body.as_bytes().map_err(|error| failed(error.into()))?.len())
}

fn bound(seq: u64) -> i64 {
    i64::try_from(seq).unwrap_or(i64::MAX)
}

fn sequenced(row: &rusqlite::Row) -> Result<Sequenced, Failure> {
    let body: String = row.get(1).map_err(failed)?;
    Ok(Sequenced {
        seq: row.get::<_, i64>(0).map_err(failed)?.unsigned_abs(),
        event: decode(&body)?,
    })
}

/// The messages that `events` report on without holding them.
fn named_messages(events: &[Sequenced]) -> BTreeSet<String> {
    let mut named = BTreeSet::new();
    let mut held = BTreeSet::new();
    for line in events {
        match line.event.body() {
            Some(EventBody::MessageUser { message, .. }) => held.insert(message.clone()),
            Some(EventBody::MessageDelivery { message, .. }) => named.insert(message.clone()),
            _ => false,
        };
    }
    named.retain(|message| !held.contains(message));
    named
}

impl Store {
    /// The log that hosts share, seen whole.
    pub fn open(state_directory: &Path) -> Result<Self, Failure> {
        Self::open_log(state_directory, Log::Second)
    }

    pub fn open_log(state_directory: &Path, log: Log) -> Result<Self, Failure> {
        let path = state_directory.join(match log {
            Log::First => LOG,
            Log::Second => MOVED_LOG,
        });
        // Created before SQLite sees it, so it is never readable by anyone else.
        let file = OpenOptions::new()
            .append(true)
            .create(true)
            .mode(0o600)
            .open(&path)
            .and_then(|file| file.set_permissions(std::fs::Permissions::from_mode(0o600)));
        file.map_err(|error| {
            Failure::internal(format!("Could not open the conversation log: {error}."))
        })?;
        let connection = Connection::open(path).map_err(failed)?;
        connection
            .execute_batch(
                // A checkpoint overwrites what was durable before it, so the drive has to have that
                // in its final place first.
                "PRAGMA journal_mode=WAL;
                 PRAGMA synchronous=NORMAL;
                 PRAGMA checkpoint_fullfsync=ON;
                 CREATE TABLE IF NOT EXISTS conversations (
                     id TEXT PRIMARY KEY, summary TEXT NOT NULL, session_id TEXT,
                     environment TEXT NOT NULL, needs_setup INTEGER NOT NULL,
                     untitled INTEGER NOT NULL, worktree INTEGER);
                 CREATE TABLE IF NOT EXISTS events (
                     conversation TEXT NOT NULL, seq INTEGER NOT NULL, body TEXT NOT NULL,
                     PRIMARY KEY (conversation, seq));
                 CREATE TABLE IF NOT EXISTS details (
                     conversation TEXT NOT NULL, item TEXT NOT NULL, input TEXT, output TEXT,
                     text TEXT, truncated INTEGER NOT NULL, PRIMARY KEY (conversation, item));
                 CREATE TABLE IF NOT EXISTS messages (
                     conversation TEXT NOT NULL, message TEXT NOT NULL, text TEXT NOT NULL,
                     delivery TEXT NOT NULL, position INTEGER NOT NULL,
                     PRIMARY KEY (conversation, message));
                 CREATE TABLE IF NOT EXISTS message_images (
                     conversation TEXT NOT NULL, message TEXT NOT NULL, images TEXT NOT NULL,
                     PRIMARY KEY (conversation, message));
                 CREATE TABLE IF NOT EXISTS prompts (
                     conversation TEXT NOT NULL, prompt TEXT NOT NULL,
                     PRIMARY KEY (conversation, prompt));
                 CREATE TABLE IF NOT EXISTS accepted_requests (
                     client TEXT NOT NULL, id TEXT NOT NULL, fingerprint TEXT NOT NULL,
                     result TEXT NOT NULL, PRIMARY KEY (client, id));
                 CREATE TABLE IF NOT EXISTS artifact_keys (
                     conversation TEXT NOT NULL, key TEXT NOT NULL, artifact TEXT NOT NULL,
                     definitive INTEGER NOT NULL, PRIMARY KEY (conversation, key));
                 CREATE TABLE IF NOT EXISTS open_work (
                     conversation TEXT NOT NULL, kind TEXT NOT NULL, id TEXT NOT NULL,
                     PRIMARY KEY (conversation, kind, id));
                 CREATE TABLE IF NOT EXISTS resumes (
                     conversation TEXT PRIMARY KEY, attempts INTEGER NOT NULL, due_ms INTEGER,
                     lost TEXT NOT NULL, stopped INTEGER NOT NULL, failed INTEGER NOT NULL);
                 CREATE TABLE IF NOT EXISTS agents (
                     conversation TEXT PRIMARY KEY, process INTEGER, started INTEGER);
                 CREATE INDEX IF NOT EXISTS queued_messages
                     ON messages (conversation, delivery, position);",
            )
            .map_err(failed)?;
        if log == Log::Second {
            connection
                .execute_batch(
                    "CREATE TABLE IF NOT EXISTS hosts (
                         id INTEGER PRIMARY KEY AUTOINCREMENT, process INTEGER NOT NULL,
                         version TEXT);
                     CREATE TABLE IF NOT EXISTS holders (
                         conversation TEXT PRIMARY KEY, host INTEGER);
                     CREATE TABLE IF NOT EXISTS moves (
                         conversation TEXT PRIMARY KEY, head INTEGER NOT NULL,
                         summary TEXT NOT NULL, attempts INTEGER NOT NULL, due_ms INTEGER,
                         lost TEXT NOT NULL, stopped INTEGER NOT NULL, failed INTEGER NOT NULL);
                     CREATE TABLE IF NOT EXISTS given_back (conversation TEXT PRIMARY KEY);
                     CREATE TABLE IF NOT EXISTS passed_creates (
                         client TEXT NOT NULL, id TEXT NOT NULL, PRIMARY KEY (client, id));
                     CREATE TABLE IF NOT EXISTS rewritten (
                         client TEXT NOT NULL, id TEXT NOT NULL, fingerprint TEXT NOT NULL,
                         sent TEXT NOT NULL, text TEXT NOT NULL, images TEXT NOT NULL,
                         PRIMARY KEY (client, id));",
                )
                .map_err(failed)?;
        }
        Ok(Self {
            connection,
            depth: Cell::new(0),
            member: None,
        })
    }

    /// The first log, for reading only, when there is one. A host of an earlier release may be
    /// writing it.
    pub fn view_first(state_directory: &Path) -> Result<Option<Self>, Failure> {
        let path = state_directory.join(LOG);
        match std::fs::symlink_metadata(&path) {
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => {
                return Err(Failure::internal(format!(
                    "Could not look at the earlier conversation log: {error}."
                )))
            }
        }
        let flags = rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
            | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let connection = Connection::open_with_flags(path, flags).map_err(failed)?;
        let view = Self {
            connection,
            depth: Cell::new(0),
            member: None,
        };
        // Made but not yet filled in by a host that is only just starting.
        Ok(view.has_table("conversations")?.then_some(view))
    }

    fn has_table(&self, name: &str) -> Result<bool, Failure> {
        self.connection
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)",
                [name],
                |row| row.get(0),
            )
            .map_err(failed)
    }

    /// Makes this the log of a new host, which from now on is the newest one.
    pub fn join(&mut self, state_directory: &Path, version: Option<&str>) -> Result<(), Failure> {
        let process = i64::from(std::process::id());
        let member = self.atomically(|| {
            self.connection
                .execute(
                    "INSERT INTO hosts (process, version) VALUES (?1, ?2)",
                    params![process, version],
                )
                .map_err(failed)?;
            // Held before anyone can read of it, so that it never looks gone while it starts.
            Membership::take(state_directory, self.connection.last_insert_rowid())
        })?;
        self.member = Some(member);
        Ok(())
    }

    /// Lets the others see that this host has gone.
    pub fn leave(&mut self) {
        if let Some(member) = &mut self.member {
            member.end();
        }
    }

    pub fn host(&self) -> Option<i64> {
        self.member.as_ref().map(Membership::id)
    }

    /// Whether no host has started since this one. Only the newest may take conversations.
    pub fn is_newest(&self) -> Result<bool, Failure> {
        let Some(own) = self.host() else {
            return Ok(true);
        };
        self.connection
            .query_row("SELECT COALESCE(MAX(id), 0) <= ?1 FROM hosts", [own], |row| {
                row.get(0)
            })
            .map_err(failed)
    }

    /// Narrows a condition on the conversation in `column` to what this host holds.
    fn held(&self, column: &str) -> String {
        self.host().map_or_else(String::new, |host| {
            format!(" AND {column} IN (SELECT conversation FROM holders WHERE host = {host})")
        })
    }

    /// The host that has a conversation: nobody's if it is not in this log.
    pub fn holder(&self, conversation: &str) -> Result<Option<i64>, Failure> {
        self.connection
            .prepare_cached("SELECT host FROM holders WHERE conversation = ?1")
            .and_then(|mut statement| {
                statement
                    .query_row([conversation], |row| row.get::<_, Option<i64>>(0))
                    .optional()
            })
            .map(Option::flatten)
            .map_err(failed)
    }

    pub fn has(&self, conversation: &str) -> Result<bool, Failure> {
        self.connection
            .prepare_cached("SELECT 1 FROM conversations WHERE id = ?1")
            .and_then(|mut statement| statement.exists([conversation]))
            .map_err(failed)
    }

    /// Every conversation in this log.
    pub fn known(&self) -> Result<HashSet<String>, Failure> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT id FROM conversations")
            .map_err(failed)?;
        let rows = statement
            .query_map([], |row| row.get(0))
            .map_err(failed)?;
        rows.map(|row| row.map_err(failed)).collect()
    }

    /// The other hosts that still run.
    pub fn others(&self, state_directory: &Path) -> Result<Vec<Member>, Failure> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT id, process, version FROM hosts ORDER BY id")
            .map_err(failed)?;
        let rows = statement
            .query_map([], |row| {
                Ok(Member {
                    id: row.get(0)?,
                    process: row.get(1)?,
                    version: row.get(2)?,
                })
            })
            .map_err(failed)?;
        let mut found = Vec::new();
        for row in rows {
            let other = row.map_err(failed)?;
            if Some(other.id) != self.host() && membership::is_running(state_directory, other.id)? {
                found.push(other);
            }
        }
        Ok(found)
    }

    /// Takes the conversations of every host that has gone, and says which they are. Nothing is
    /// taken once a newer host has started.
    pub fn claim(&self, state_directory: &Path) -> Result<Vec<String>, Failure> {
        let Some(own) = self.host() else {
            return Ok(Vec::new());
        };
        self.atomically(|| {
            if !self.is_newest()? {
                return Ok(Vec::new());
            }
            let mut running: Vec<_> = self
                .others(state_directory)?
                .into_iter()
                .map(|other| other.id)
                .collect();
            running.push(own);
            let running = running
                .iter()
                .map(i64::to_string)
                .collect::<Vec<_>>()
                .join(",");
            let claimed = {
                let mut statement = self
                    .connection
                    .prepare(&format!(
                        "SELECT id FROM conversations WHERE id NOT IN
                         (SELECT conversation FROM holders WHERE host IN ({running}))"
                    ))
                    .map_err(failed)?;
                let rows = statement
                    .query_map([], |row| row.get::<_, String>(0))
                    .map_err(failed)?;
                rows.map(|row| row.map_err(failed))
                    .collect::<Result<Vec<_>, _>>()?
            };
            for conversation in &claimed {
                self.hold(conversation, own)?;
            }
            let gone = {
                let mut statement = self
                    .connection
                    .prepare(&format!("SELECT id FROM hosts WHERE id NOT IN ({running})"))
                    .map_err(failed)?;
                let rows = statement
                    .query_map([], |row| row.get::<_, i64>(0))
                    .map_err(failed)?;
                rows.map(|row| row.map_err(failed))
                    .collect::<Result<Vec<_>, _>>()?
            };
            for host in gone {
                self.connection
                    .execute("DELETE FROM hosts WHERE id = ?1", [host])
                    .map_err(failed)?;
                membership::forget(state_directory, host);
            }
            Ok(claimed)
        })
    }

    fn hold(&self, conversation: &str, host: i64) -> Result<(), Failure> {
        self.connection
            .execute(
                "INSERT INTO holders (conversation, host) VALUES (?1, ?2)
                 ON CONFLICT (conversation) DO UPDATE SET host = excluded.host",
                params![conversation, host],
            )
            .map(|_| ())
            .map_err(failed)
    }

    /// Gives a conversation this host holds to a newer one. Refused unless that one is the newest.
    pub fn give(&self, conversation: &str, to: i64) -> Result<(), Failure> {
        self.durably(|| {
            let given = self
                .connection
                .execute(
                    "UPDATE holders SET host = ?2 WHERE conversation = ?1 AND host = ?3
                     AND ?2 > ?3 AND ?2 = (SELECT MAX(id) FROM hosts)",
                    params![conversation, to, self.host()],
                )
                .map_err(failed)?;
            if given == 1 {
                Ok(())
            } else {
                Err(Failure::invalid("That host cannot take the conversation."))
            }
        })
    }

    /// As `atomically`, and on the disk by the time it returns, whatever then happens to the
    /// computer. The log otherwise waits for its next checkpoint.
    pub fn durably<T>(&self, work: impl FnOnce() -> Result<T, Failure>) -> Result<T, Failure> {
        debug_assert_eq!(self.depth.get(), 0, "an open transaction keeps the mode it began with");
        let mode = |mode: &str| self.connection.execute_batch(mode).map_err(failed);
        // Without the second, macOS may leave it in the drive's own cache.
        mode("PRAGMA synchronous=FULL; PRAGMA fullfsync=ON")?;
        let result = self.atomically(work);
        // Left as it is, it is only slower.
        if let Err(failure) = mode("PRAGMA fullfsync=OFF; PRAGMA synchronous=NORMAL") {
            log_error!("{}", failure.message);
        }
        result
    }

    /// Records that a conversation's older host is about to be asked to stop it. Refused once a
    /// newer host has started, which then does the moving.
    pub fn intend(&self, intent: &Intent) -> Result<(), Failure> {
        self.durably(|| {
            if !self.is_newest()? {
                return Err(Failure::new(ErrorCode::Busy, "A newer server has started."));
            }
            self.withdraw(&intent.conversation)?;
            self.write_intent(intent)
        })
    }

    fn write_intent(&self, intent: &Intent) -> Result<(), Failure> {
        let resume = &intent.resume;
        self.connection
            .execute(
                "INSERT OR REPLACE INTO moves
                 (conversation, head, summary, attempts, due_ms, lost, stopped, failed)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    intent.conversation,
                    i64::try_from(intent.head).unwrap_or(i64::MAX),
                    encode(&intent.summary)?,
                    resume.attempts,
                    resume.due_ms.map(|due| i64::try_from(due).unwrap_or(i64::MAX)),
                    resume.lost,
                    resume.stopped,
                    resume.failed
                ],
            )
            .map(|_| ())
            .map_err(failed)
    }

    /// Leaves a conversation with its older host, which may still do what it was asked.
    pub fn give_back(&self, conversation: &str) -> Result<(), Failure> {
        self.durably(|| {
            self.connection
                .execute(
                    "INSERT OR IGNORE INTO given_back (conversation) VALUES (?1)",
                    [conversation],
                )
                .map(|_| ())
                .map_err(failed)
        })
    }

    /// Notes how a conversation that was given back has gone on, unless a person has archived it
    /// meanwhile.
    pub fn renew(&self, intent: &Intent) -> Result<(), Failure> {
        self.atomically(|| {
            let known = self.intent(&intent.conversation)?;
            match known.is_some_and(|known| known.given_back) {
                true => self.write_intent(intent),
                false => Ok(()),
            }
        })
    }

    pub fn intent(&self, conversation: &str) -> Result<Option<Intent>, Failure> {
        let mut intents = self.intents()?.into_iter();
        Ok(intents.find(|intent| intent.conversation == conversation))
    }

    pub fn intents(&self) -> Result<Vec<Intent>, Failure> {
        let mut statement = self
            .connection
            .prepare_cached(
                "SELECT conversation, head, summary, attempts, due_ms, lost, stopped, failed,
                 conversation IN (SELECT conversation FROM given_back)
                 FROM moves",
            )
            .map_err(failed)?;
        let rows = statement
            .query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, String>(2)?,
                    Resume {
                        attempts: row.get(3)?,
                        due_ms: row.get::<_, Option<i64>>(4)?.map(i64::unsigned_abs),
                        lost: row.get(5)?,
                        stopped: row.get(6)?,
                        failed: row.get(7)?,
                    },
                    row.get::<_, bool>(8)?,
                ))
            })
            .map_err(failed)?;
        rows.map(|row| {
            let (conversation, head, summary, resume, given_back) = row.map_err(failed)?;
            Ok(Intent {
                conversation,
                head: head.unsigned_abs(),
                summary: decode_summary(&summary)?,
                resume,
                given_back,
            })
        })
        .collect()
    }

    pub fn withdraw(&self, conversation: &str) -> Result<(), Failure> {
        for table in ["moves", "given_back"] {
            self.connection
                .execute(
                    &format!("DELETE FROM {table} WHERE conversation = ?1"),
                    [conversation],
                )
                .map_err(failed)?;
        }
        Ok(())
    }

    /// Copies a conversation out of the first log as it is there, makes it this host's, and then
    /// does `settle`: all of it or nothing. Says `false`, and does nothing, if it is here already.
    pub fn import(
        &self,
        state_directory: &Path,
        conversation: &str,
        settle: impl FnOnce() -> Result<(), Failure>,
    ) -> Result<bool, Failure> {
        let own = self
            .host()
            .ok_or_else(|| Failure::internal("No host is there to take the conversation."))?;
        let path = state_directory.join(LOG);
        // Attached for this only, so that nothing here keeps the older host's log open.
        self.connection
            .execute("ATTACH DATABASE ?1 AS old", [read_only_address(&path)])
            .map_err(failed)?;
        let result = self.durably(|| {
            if !self.is_newest()? {
                return Err(Failure::new(ErrorCode::Busy, "A newer server has started."));
            }
            if self.has(conversation)? {
                self.withdraw(conversation)?;
                return Ok(false);
            }
            self.copy_rows(conversation)?;
            self.hold(conversation, own)?;
            // That release does not say whether it left an agent running.
            self.expect_agent(conversation, None)?;
            self.restore_images(conversation)?;
            settle()?;
            self.withdraw(conversation)?;
            Ok(true)
        });
        let detached = self
            .connection
            .execute_batch("DETACH DATABASE old")
            .map_err(failed);
        let moved = result?;
        detached?;
        Ok(moved)
    }

    fn copy_rows(&self, conversation: &str) -> Result<(), Failure> {
        for (table, key) in [
            ("conversations", "id"),
            ("events", "conversation"),
            ("details", "conversation"),
            ("messages", "conversation"),
            ("message_images", "conversation"),
            ("prompts", "conversation"),
            ("artifact_keys", "conversation"),
            ("open_work", "conversation"),
            ("resumes", "conversation"),
        ] {
            let Some(columns) = self.first_log_columns(table)? else {
                continue;
            };
            self.connection
                .execute(
                    &format!(
                        "INSERT INTO main.{table} ({columns})
                         SELECT {columns} FROM old.{table} WHERE {key} = ?1"
                    ),
                    [conversation],
                )
                .map_err(failed)?;
        }
        // These name no conversation. Without them a request repeated after the move would be
        // carried out again.
        self.connection
            .execute_batch(
                "INSERT OR IGNORE INTO main.accepted_requests (client, id, fingerprint, result)
                     SELECT client, id, fingerprint, result FROM old.accepted_requests;
                 UPDATE main.accepted_requests SET fingerprint = (
                     SELECT fingerprint FROM rewritten
                     WHERE rewritten.client = accepted_requests.client
                     AND rewritten.id = accepted_requests.id)
                 WHERE EXISTS (
                     SELECT 1 FROM rewritten WHERE rewritten.client = accepted_requests.client
                     AND rewritten.id = accepted_requests.id);",
            )
            .map_err(failed)
    }

    /// The columns of a table in the attached log, or `None` where that release had no such table.
    fn first_log_columns(&self, table: &str) -> Result<Option<String>, Failure> {
        let mut statement = self
            .connection
            .prepare("SELECT name FROM pragma_table_info(?1, 'old')")
            .map_err(failed)?;
        let rows = statement
            .query_map([table], |row| row.get::<_, String>(0))
            .map_err(failed)?;
        let columns = rows
            .map(|row| row.map_err(failed))
            .collect::<Result<Vec<_>, _>>()?;
        Ok((!columns.is_empty()).then(|| columns.join(", ")))
    }

    /// Shows the images of messages that went to the older host as text as images again. A message
    /// is one of them if that very request of that client made it. That it reads the same is not
    /// enough: somebody may have quoted it.
    fn restore_images(&self, conversation: &str) -> Result<(), Failure> {
        let rewritten = {
            let mut statement = self
                .connection
                .prepare_cached("SELECT client, id, sent, text, images FROM rewritten")
                .map_err(failed)?;
            let rows = statement
                .query_map([], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, String>(4)?,
                    ))
                })
                .map_err(failed)?;
            rows.map(|row| row.map_err(failed))
                .collect::<Result<Vec<_>, _>>()?
        };
        for (client, id, sent, text, images) in rewritten {
            let messages = {
                let mut statement = self
                    .connection
                    .prepare_cached(
                        "SELECT message FROM messages WHERE conversation = ?1 AND text = ?2
                         AND message NOT IN
                         (SELECT message FROM message_images WHERE conversation = ?1)
                         AND message IN (
                             SELECT json_extract(body, '$.message') FROM events
                             WHERE conversation = ?1
                             AND json_extract(body, '$.type') = 'message.user'
                             AND json_extract(body, '$.request') = ?3
                             AND json_extract(body, '$.author.clientId') IN (?4, ?5))",
                    )
                    .map_err(failed)?;
                let forwarded = forwarded_client(&client);
                let rows = statement
                    .query_map([conversation, &sent, &id, &client, &forwarded], |row| {
                        row.get::<_, String>(0)
                    })
                    .map_err(failed)?;
                rows.map(|row| row.map_err(failed))
                    .collect::<Result<Vec<_>, _>>()?
            };
            for message in messages {
                self.connection
                    .execute(
                        "UPDATE messages SET text = ?3 WHERE conversation = ?1 AND message = ?2",
                        [conversation, &message, &text],
                    )
                    .and_then(|_| {
                        self.connection.execute(
                            "INSERT INTO message_images (conversation, message, images)
                             VALUES (?1, ?2, ?3)",
                            [conversation, &message, &images],
                        )
                    })
                    .and_then(|_| {
                        self.connection.execute(
                            "UPDATE events SET body = json_set(
                                 body, '$.text', ?3, '$.images', json(?4))
                             WHERE conversation = ?1
                             AND json_extract(body, '$.type') = 'message.user'
                             AND json_extract(body, '$.message') = ?2",
                            [conversation, &message, &text, &images],
                        )
                    })
                    .map_err(failed)?;
            }
        }
        Ok(())
    }

    /// Remembers how a message was put to an older host, before it goes there.
    pub fn rewrite(&self, client: &str, id: &str, rewritten: &Rewritten) -> Result<(), Failure> {
        self.durably(|| {
            self.connection
                .execute(
                    "INSERT INTO rewritten (client, id, fingerprint, sent, text, images)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![
                        client,
                        id,
                        rewritten.fingerprint,
                        rewritten.sent,
                        rewritten.text,
                        encode(&rewritten.images)?
                    ],
                )
                .map(|_| ())
                .map_err(failed)
        })
    }

    pub fn rewritten(&self, client: &str, id: &str) -> Result<Option<Rewritten>, Failure> {
        let found = self
            .connection
            .query_row(
                "SELECT fingerprint, sent, text, images FROM rewritten
                 WHERE client = ?1 AND id = ?2",
                [client, id],
                |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                    ))
                },
            )
            .optional()
            .map_err(failed)?;
        found
            .map(|(fingerprint, sent, text, images)| {
                Ok(Rewritten {
                    fingerprint,
                    sent,
                    text,
                    images: decode(&images)?,
                })
            })
            .transpose()
    }

    /// Roughly how many bytes a conversation takes.
    pub fn size(&self, conversation: &str) -> Result<u64, Failure> {
        self.connection
            .query_row(
                "SELECT
                 (SELECT COALESCE(SUM(LENGTH(body)), 0) FROM events WHERE conversation = ?1) +
                 (SELECT COALESCE(SUM(COALESCE(LENGTH(input), 0) + COALESCE(LENGTH(output), 0)
                     + COALESCE(LENGTH(text), 0)), 0) FROM details WHERE conversation = ?1)",
                [conversation],
                |row| row.get::<_, i64>(0),
            )
            .map(i64::unsigned_abs)
            .map_err(failed)
    }

    /// Drops the events after `head`.
    pub fn cut(&self, conversation: &str, head: u64) -> Result<(), Failure> {
        self.connection
            .execute(
                "DELETE FROM events WHERE conversation = ?1 AND seq > ?2",
                params![conversation, i64::try_from(head).unwrap_or(i64::MAX)],
            )
            .map(|_| ())
            .map_err(failed)
    }

    pub fn save(&self, record: &Record) -> Result<(), Failure> {
        self.atomically(|| {
            self.write_record(record)?;
            let Some(own) = self.host() else {
                return Ok(());
            };
            match self.holder(&record.summary.id)? {
                Some(holder) if holder == own => Ok(()),
                None => self.hold(&record.summary.id, own),
                Some(_) => Err(Failure::internal("Another server has this conversation now.")),
            }
        })
    }

    fn write_record(&self, record: &Record) -> Result<(), Failure> {
        self.connection
            .execute(
                "INSERT OR REPLACE INTO conversations
                 (id, summary, session_id, environment, needs_setup, untitled, worktree)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    record.summary.id,
                    encode(&record.summary)?,
                    record.session_id,
                    encode(&record.environment)?,
                    record.needs_setup,
                    record.untitled,
                    record.worktree
                ],
            )
            .map_err(failed)?;
        Ok(())
    }

    pub fn records(&self) -> Result<Vec<Record>, Failure> {
        self.select(
            &format!(
                "SELECT summary, session_id, environment, needs_setup, untitled, worktree
                 FROM conversations WHERE 1{}",
                self.held("id")
            ),
            [],
        )
    }

    pub fn record(&self, id: &str) -> Result<Record, Failure> {
        self.select(
            &format!(
                "SELECT summary, session_id, environment, needs_setup, untitled, worktree
                 FROM conversations WHERE id = ?1{}",
                self.held("id")
            ),
            [id],
        )?
        .pop()
        .ok_or_else(|| Failure::not_found("That conversation does not exist."))
    }

    fn select(&self, sql: &str, params: impl rusqlite::Params) -> Result<Vec<Record>, Failure> {
        let mut statement = self.connection.prepare_cached(sql).map_err(failed)?;
        let rows = statement
            .query_map(params, |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, Option<String>>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, bool>(3)?,
                    row.get::<_, bool>(4)?,
                    row.get::<_, Option<bool>>(5)?,
                ))
            })
            .map_err(failed)?;
        rows.map(|row| {
            let (summary, session_id, environment, needs_setup, untitled, worktree) =
                row.map_err(failed)?;
            Ok(Record {
                summary: decode_summary(&summary)?,
                session_id,
                environment: decode(&environment)?,
                needs_setup,
                untitled,
                worktree,
            })
        })
        .collect()
    }

    pub fn head(&self, conversation: &str) -> Result<u64, Failure> {
        self.connection
            .query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM events WHERE conversation = ?1",
                [conversation],
                |row| row.get::<_, i64>(0),
            )
            .map(i64::unsigned_abs)
            .map_err(failed)
    }

    /// Stores the next event of a conversation, refusing one too large to send.
    pub fn append(&self, conversation: &str, event: &Event) -> Result<u64, Failure> {
        self.atomically(|| self.insert(conversation, event))
    }

    /// Keeps every write `work` makes, or none of them. Nests.
    pub fn atomically<T>(&self, work: impl FnOnce() -> Result<T, Failure>) -> Result<T, Failure> {
        self.begin()?;
        match work().and_then(|value| self.commit().map(|()| value)) {
            Ok(value) => Ok(value),
            Err(failure) => {
                self.rollback();
                Err(failure)
            }
        }
    }

    pub fn begin(&self) -> Result<(), Failure> {
        // Writing from the start, because two hosts share the log: one that first reads and then
        // writes is refused when the other wrote in between.
        let sql = match self.depth.get() {
            0 => "BEGIN IMMEDIATE",
            _ => "SAVEPOINT work",
        };
        self.connection.execute_batch(sql).map_err(failed)?;
        self.depth.set(self.depth.get() + 1);
        Ok(())
    }

    pub fn commit(&self) -> Result<(), Failure> {
        let sql = match self.depth.get() {
            1 => "COMMIT",
            _ => "RELEASE work",
        };
        self.connection.execute_batch(sql).map_err(failed)?;
        self.depth.set(self.depth.get().saturating_sub(1));
        Ok(())
    }

    pub fn rollback(&self) {
        let depth = self.depth.get();
        self.depth.set(depth.saturating_sub(1));
        // SQLite ends the transaction itself after some errors, which leaves nothing to undo.
        if !self.connection.is_autocommit() {
            let sql = match depth {
                0 | 1 => "ROLLBACK",
                _ => "ROLLBACK TO work; RELEASE work",
            };
            if let Err(error) = self.connection.execute_batch(sql) {
                log_error!("Could not undo a conversation log change: {error}");
            }
        }
    }

    /// The turns, items and prompts that have started and not finished, as (kind, id).
    pub fn open_work(&self, conversation: &str) -> Result<Vec<(String, String)>, Failure> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT kind, id FROM open_work WHERE conversation = ?1")
            .map_err(failed)?;
        let rows = statement
            .query_map([conversation], |row| Ok((row.get(0)?, row.get(1)?)))
            .map_err(failed)?;
        rows.map(|row| row.map_err(failed)).collect()
    }

    /// Whether any turn, item or prompt is open, or any message is still on its way.
    pub fn busy(&self) -> Result<bool, Failure> {
        self.connection
            .query_row(
                &format!(
                    "SELECT EXISTS (SELECT 1 FROM open_work WHERE 1{held})
                     OR EXISTS (SELECT 1 FROM messages WHERE delivery IN (?1, ?2, ?3){held})",
                    held = self.held("conversation")
                ),
                [
                    encode(&Delivery::Queued)?,
                    encode(&Delivery::Sending)?,
                    encode(&Delivery::Steering)?,
                ],
                |row| row.get(0),
            )
            .map_err(failed)
    }

    /// Written with the event, so that what is open can never disagree with the log.
    fn track(&self, conversation: &str, event: &Event) -> Result<(), Failure> {
        let (opens, kind, id) = match event.body() {
            Some(EventBody::TurnStarted { turn }) => (true, "turn", turn),
            Some(EventBody::TurnCompleted { turn, .. }) => (false, "turn", turn),
            Some(EventBody::ItemStarted { item, .. }) => (true, "item", item),
            Some(EventBody::ItemCompleted { item, .. }) => (false, "item", item),
            Some(EventBody::PromptRequested { prompt, .. }) => (true, "prompt", prompt),
            Some(EventBody::PromptResolved { prompt, .. }) => (false, "prompt", prompt),
            _ => return Ok(()),
        };
        let sql = if opens {
            "INSERT OR IGNORE INTO open_work (conversation, kind, id) VALUES (?1, ?2, ?3)"
        } else {
            "DELETE FROM open_work WHERE conversation = ?1 AND kind = ?2 AND id = ?3"
        };
        self.connection
            .prepare_cached(sql)
            .and_then(|mut statement| statement.execute(params![conversation, kind, id]))
            .map(|_| ())
            .map_err(failed)
    }

    fn insert(&self, conversation: &str, event: &Event) -> Result<u64, Failure> {
        let body = encode(event)?;
        if body.len() > MAX_EVENT {
            return Err(Failure::new(
                ErrorCode::TooLarge,
                "That is too large to keep.",
            ));
        }
        if self.host().is_some()
            && self
                .holder(conversation)?
                .is_some_and(|holder| Some(holder) != self.host())
        {
            return Err(Failure::internal("Another server has this conversation now."));
        }
        let seq = self.head(conversation)? + 1;
        self.connection
            .prepare_cached("INSERT INTO events (conversation, seq, body) VALUES (?1, ?2, ?3)")
            .and_then(|mut statement| statement.execute(params![conversation, seq as i64, body]))
            .map_err(failed)?;
        self.track(conversation, event)?;
        Ok(seq)
    }

    /// Events after `after`, oldest first, as many as a page holds.
    pub fn after(&self, conversation: &str, after: u64) -> Result<Vec<Sequenced>, Failure> {
        self.page(
            "SELECT seq, body FROM events WHERE conversation = ?1 AND seq > ?2
             ORDER BY seq LIMIT ?3",
            conversation,
            after,
            PAGE_EVENTS,
            PAGE_BYTES,
        )
    }

    /// The newest events before `before`, oldest first.
    pub fn before(
        &self,
        conversation: &str,
        before: u64,
        limit: u64,
    ) -> Result<Vec<Sequenced>, Failure> {
        let mut events = self.page(
            "SELECT seq, body FROM events WHERE conversation = ?1 AND seq < ?2
             ORDER BY seq DESC LIMIT ?3",
            conversation,
            before,
            limit.min(PAGE_EVENTS),
            PAGE_BYTES / 2,
        )?;
        events.reverse();
        Ok(events)
    }

    /// The newest events, oldest first, and the earlier ones that what they show depends on.
    /// `None` when those do not fit beside them, so that nothing is ever left out unsaid.
    pub fn latest(
        &self,
        conversation: &str,
        limit: u64,
    ) -> Result<Option<(Vec<Sequenced>, Vec<Sequenced>)>, Failure> {
        let mut events = self.page(
            "SELECT seq, body FROM events WHERE conversation = ?1 AND seq <= ?2
             ORDER BY seq DESC LIMIT ?3",
            conversation,
            u64::MAX,
            limit.clamp(1, LATEST_EVENTS),
            PAGE_BYTES / 2,
        )?;
        events.reverse();
        let room = PAGE_BYTES.saturating_sub(encode(&events)?.len());
        let context = self.context(conversation, &events, room)?;
        Ok(context.map(|context| (events, context)))
    }

    /// What a reader of `events` alone would be missing: where the conversation stands, what was
    /// collected, the answer being written, and the prompts and messages that are open or named in
    /// them. `None` when it takes more than `most` bytes.
    fn context(
        &self,
        conversation: &str,
        events: &[Sequenced],
        most: usize,
    ) -> Result<Option<Vec<Sequenced>>, Failure> {
        let Some(first) = events.first().map(|line| line.seq).filter(|seq| *seq > 1) else {
            return Ok(Some(Vec::new()));
        };
        // The questions of a group are answered together, wherever the page begins.
        let groups: BTreeSet<_> = events
            .iter()
            .filter_map(|line| match line.event.body() {
                Some(EventBody::PromptRequested { group, .. }) => group.clone(),
                _ => None,
            })
            .collect();
        let mut messages = named_messages(events);
        for delivery in [Delivery::Queued, Delivery::Sending, Delivery::Steering] {
            let mut statement = self
                .connection
                .prepare_cached(
                    "SELECT message FROM messages WHERE conversation = ?1 AND delivery = ?2",
                )
                .map_err(failed)?;
            let waiting = statement
                .query_map(params![conversation, encode(&delivery)?], |row| row.get(0))
                .map_err(failed)?;
            for message in waiting {
                messages.insert(message.map_err(failed)?);
            }
        }
        self.earlier(
            "WITH earlier AS MATERIALIZED (
                 SELECT seq, json_extract(body, '$.type') AS type,
                        json_extract(body, '$.prompt') AS prompt,
                        json_extract(body, '$.group') AS asked,
                        json_extract(body, '$.message') AS message,
                        json_extract(body, '$.item') AS item,
                        json_extract(body, '$.kind') AS kind
                 FROM events WHERE conversation = ?1 AND seq < ?2),
             open AS (
                 SELECT prompt, asked FROM earlier WHERE type = 'prompt.requested' AND prompt IN (
                     SELECT id FROM open_work WHERE conversation = ?1 AND kind = 'prompt')),
             wanted AS (
                 SELECT prompt FROM earlier WHERE type = 'prompt.requested' AND (
                     prompt IN (SELECT prompt FROM open)
                     OR asked IN (SELECT asked FROM open WHERE asked IS NOT NULL)
                     OR asked IN (SELECT value FROM json_each(?4))))
             SELECT seq, body FROM events WHERE conversation = ?1 AND seq IN (
                 SELECT seq FROM earlier WHERE seq IN (SELECT MAX(seq) FROM earlier WHERE type IN (
                     'conversation.created', 'agent.session', 'status.changed', 'state.changed')
                     GROUP BY type)
                 OR type = 'artifact.added'
                 OR type = 'settings.changed' AND seq > COALESCE(
                     (SELECT MAX(seq) FROM earlier WHERE type = 'status.changed'), 0)
                 OR type IN ('prompt.requested', 'prompt.resolved')
                     AND prompt IN (SELECT prompt FROM wanted)
                 OR type IN ('message.user', 'message.delivery')
                     AND message IN (SELECT value FROM json_each(?3))
                 OR type = 'item.started' AND kind = 'text' AND item IN (
                     SELECT id FROM open_work WHERE conversation = ?1 AND open_work.kind = 'item'))
             ORDER BY seq",
            params![conversation, bound(first), encode(&messages)?, encode(&groups)?],
            most,
        )
    }

    /// The messages that `events` say something about and do not hold. None when they would not
    /// fit: they are in the page that has them.
    pub fn messages_named(
        &self,
        conversation: &str,
        events: &[Sequenced],
    ) -> Result<Vec<Sequenced>, Failure> {
        let messages = named_messages(events);
        let Some(first) = events.first().filter(|_| !messages.is_empty()) else {
            return Ok(Vec::new());
        };
        let found = self.earlier(
            "SELECT seq, body FROM events WHERE conversation = ?1 AND seq < ?2
                 AND json_extract(body, '$.type') IN ('message.user', 'message.delivery')
                 AND json_extract(body, '$.message') IN (SELECT value FROM json_each(?3))
             ORDER BY seq",
            params![conversation, bound(first.seq), encode(&messages)?],
            PAGE_BYTES / 3,
        )?;
        Ok(found.unwrap_or_default())
    }

    /// `None` when the events take more than `most` bytes.
    fn earlier(
        &self,
        sql: &str,
        values: &[&dyn rusqlite::ToSql],
        most: usize,
    ) -> Result<Option<Vec<Sequenced>>, Failure> {
        let mut statement = self.connection.prepare_cached(sql).map_err(failed)?;
        let mut rows = statement.query(values).map_err(failed)?;
        let mut events = Vec::new();
        let mut bytes = 0;
        while let Some(row) = rows.next().map_err(failed)? {
            bytes += body_length(row)? + LINE_BYTES;
            if bytes > most {
                return Ok(None);
            }
            events.push(sequenced(row)?);
        }
        Ok(Some(events))
    }

    fn page(
        &self,
        sql: &str,
        conversation: &str,
        bound: u64,
        limit: u64,
        most: usize,
    ) -> Result<Vec<Sequenced>, Failure> {
        // SQLite integers are signed, so an unbounded cursor is clamped.
        let bound = self::bound(bound);
        let limit = i64::try_from(limit).unwrap_or(i64::MAX);
        let mut statement = self.connection.prepare_cached(sql).map_err(failed)?;
        let mut rows = statement
            .query(params![conversation, bound, limit])
            .map_err(failed)?;
        let mut events = Vec::new();
        let mut bytes = 0;
        while let Some(row) = rows.next().map_err(failed)? {
            bytes += body_length(row)? + LINE_BYTES;
            if bytes > most && !events.is_empty() {
                break;
            }
            events.push(sequenced(row)?);
        }
        Ok(events)
    }

    /// Keeps what is not on the event, cut to the most that can be kept.
    pub fn save_detail(
        &self,
        conversation: &str,
        item: &str,
        mut detail: Detail,
    ) -> Result<(), Failure> {
        let fields = [&mut detail.input, &mut detail.output, &mut detail.text];
        for text in fields.into_iter().flatten() {
            if text.len() > MAX_DETAIL {
                *text = prefix(text, MAX_DETAIL).to_owned();
                detail.truncated = true;
            }
        }
        self.connection
            .execute(
                "INSERT OR REPLACE INTO details (conversation, item, input, output, text, truncated)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    conversation,
                    item,
                    detail.input,
                    detail.output,
                    detail.text,
                    detail.truncated
                ],
            )
            .map_err(failed)?;
        Ok(())
    }

    pub fn detail(&self, conversation: &str, item: &str) -> Result<Option<Detail>, Failure> {
        self.connection
            .query_row(
                "SELECT input, output, text, truncated FROM details
                 WHERE conversation = ?1 AND item = ?2",
                [conversation, item],
                |row| {
                    Ok(Detail {
                        input: row.get(0)?,
                        output: row.get(1)?,
                        text: row.get(2)?,
                        truncated: row.get(3)?,
                    })
                },
            )
            .optional()
            .map_err(failed)
    }

    pub fn add_message(
        &self,
        conversation: &str,
        message: &str,
        text: &str,
        images: &[Image],
    ) -> Result<(), Failure> {
        self.connection
            .execute(
                "INSERT INTO messages (conversation, message, text, delivery, position)
                 VALUES (?1, ?2, ?3, ?4,
                     (SELECT COALESCE(MAX(position), 0) + 1 FROM messages WHERE conversation = ?1))",
                params![conversation, message, text, encode(&Delivery::Queued)?],
            )
            .map_err(failed)?;
        if !images.is_empty() {
            self.connection
                .execute(
                    "INSERT INTO message_images (conversation, message, images) VALUES (?1, ?2, ?3)",
                    params![conversation, message, encode(&images)?],
                )
                .map_err(failed)?;
        }
        Ok(())
    }

    /// Queues a message ahead of everything already waiting.
    pub fn add_message_first(
        &self,
        conversation: &str,
        message: &str,
        text: &str,
    ) -> Result<(), Failure> {
        self.connection
            .execute(
                "INSERT INTO messages (conversation, message, text, delivery, position)
                 VALUES (?1, ?2, ?3, ?4, COALESCE(
                     (SELECT MIN(position) - 1 FROM messages
                      WHERE conversation = ?1 AND delivery = ?4),
                     (SELECT COALESCE(MAX(position), 0) + 1 FROM messages WHERE conversation = ?1)))",
                params![conversation, message, text, encode(&Delivery::Queued)?],
            )
            .map_err(failed)?;
        Ok(())
    }

    pub fn resume(&self, conversation: &str) -> Result<Resume, Failure> {
        // A release that never resumed an agent has no such table.
        if !self.has_table("resumes")? {
            return Ok(Resume::default());
        }
        self.connection
            .query_row(
                "SELECT attempts, due_ms, lost, stopped, failed FROM resumes WHERE conversation = ?1",
                [conversation],
                |row| {
                    Ok(Resume {
                        attempts: row.get(0)?,
                        due_ms: row.get::<_, Option<i64>>(1)?.map(i64::unsigned_abs),
                        lost: row.get(2)?,
                        stopped: row.get(3)?,
                        failed: row.get(4)?,
                    })
                },
            )
            .optional()
            .map(Option::unwrap_or_default)
            .map_err(failed)
    }

    /// Keeps what there is to remember, and drops the row once there is nothing.
    pub fn save_resume(&self, conversation: &str, resume: &Resume) -> Result<(), Failure> {
        let written = if resume.forgettable() {
            self.connection.execute(
                "DELETE FROM resumes WHERE conversation = ?1",
                [conversation],
            )
        } else {
            let due = resume
                .due_ms
                .map(|due| i64::try_from(due).unwrap_or(i64::MAX));
            self.connection.execute(
                "INSERT OR REPLACE INTO resumes (conversation, attempts, due_ms, lost, stopped, failed)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    conversation,
                    resume.attempts,
                    due,
                    resume.lost,
                    resume.stopped,
                    resume.failed
                ],
            )
        };
        written.map(|_| ()).map_err(failed)
    }

    /// The conversations that have something to be sent without anyone asking.
    pub fn waiting_to_send(&self) -> Result<Vec<String>, Failure> {
        let mut statement = self
            .connection
            .prepare_cached(&format!(
                "SELECT conversation FROM resumes WHERE due_ms IS NOT NULL{held}
                 UNION SELECT conversation FROM messages WHERE delivery = ?1{held}",
                held = self.held("conversation")
            ))
            .map_err(failed)?;
        let rows = statement
            .query_map([encode(&Delivery::Queued)?], |row| row.get(0))
            .map_err(failed)?;
        rows.map(|row| row.map_err(failed)).collect()
    }

    pub fn set_delivery(
        &self,
        conversation: &str,
        message: &str,
        delivery: Delivery,
    ) -> Result<(), Failure> {
        self.connection
            .execute(
                "UPDATE messages SET delivery = ?3 WHERE conversation = ?1 AND message = ?2",
                params![conversation, message, encode(&delivery)?],
            )
            .map_err(failed)?;
        Ok(())
    }

    /// Messages with this delivery state, in arrival order.
    pub fn messages(
        &self,
        conversation: &str,
        delivery: Delivery,
    ) -> Result<Vec<Message>, Failure> {
        self.select_messages(conversation, delivery, -1)
    }

    pub fn oldest_message(
        &self,
        conversation: &str,
        delivery: Delivery,
    ) -> Result<Option<Message>, Failure> {
        Ok(self.select_messages(conversation, delivery, 1)?.pop())
    }

    fn select_messages(
        &self,
        conversation: &str,
        delivery: Delivery,
        limit: i64,
    ) -> Result<Vec<Message>, Failure> {
        let mut statement = self
            .connection
            .prepare_cached(
                "SELECT message, text, images FROM messages
                 LEFT JOIN message_images USING (conversation, message)
                 WHERE conversation = ?1 AND delivery = ?2 ORDER BY position LIMIT ?3",
            )
            .map_err(failed)?;
        let rows = statement
            .query_map(params![conversation, encode(&delivery)?, limit], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get::<_, Option<String>>(2)?))
            })
            .map_err(failed)?;
        rows.map(|row| {
            let (message, text, images) = row.map_err(failed)?;
            Ok(Message {
                message,
                text,
                images: images.map_or_else(|| Ok(Vec::new()), |images| decode(&images))?,
                delivery,
            })
        })
        .collect()
    }

    pub fn add_prompt(&self, conversation: &str, prompt: &str) -> Result<(), Failure> {
        self.connection
            .execute(
                "INSERT OR IGNORE INTO prompts (conversation, prompt) VALUES (?1, ?2)",
                [conversation, prompt],
            )
            .map_err(failed)?;
        Ok(())
    }

    pub fn has_prompt(&self, conversation: &str, prompt: &str) -> Result<bool, Failure> {
        self.connection
            .query_row(
                "SELECT 1 FROM prompts WHERE conversation = ?1 AND prompt = ?2",
                [conversation, prompt],
                |_| Ok(()),
            )
            .optional()
            .map(|found| found.is_some())
            .map_err(failed)
    }

    /// The result already given for this request, or `None` if it is new. An id used before for
    /// something else is refused.
    pub fn replay(&self, request: &Request) -> Result<Option<Value>, Failure> {
        // An older host that it was passed on to knew the client by another id.
        let forwarded = forwarded_client(&request.client);
        let found: Option<(String, String)> = self
            .connection
            .query_row(
                "SELECT fingerprint, result FROM accepted_requests
                 WHERE client IN (?1, ?3) AND id = ?2",
                [&request.client, &request.id, &forwarded],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(failed)?;
        match found {
            Some((fingerprint, result)) if fingerprint == request.fingerprint => {
                decode(&result).map(Some)
            }
            // What the older host accepted was the message with its images as text.
            Some((_, result))
                if self
                    .rewritten(&request.client, &request.id)?
                    .is_some_and(|sent| sent.fingerprint == request.fingerprint) =>
            {
                decode(&result).map(Some)
            }
            Some(_) => Err(Failure::invalid(
                "That request id was already used for something else.",
            )),
            None => Ok(None),
        }
    }

    pub fn accept(&self, request: &Request, result: &Value) -> Result<(), Failure> {
        self.connection
            .execute(
                "INSERT INTO accepted_requests (client, id, fingerprint, result)
                 VALUES (?1, ?2, ?3, ?4)",
                [
                    &request.client,
                    &request.id,
                    &request.fingerprint,
                    &encode(result)?,
                ],
            )
            .map_err(failed)?;
        Ok(())
    }

    /// Records the result of a request that was accepted before its outcome was known.
    pub fn confirm(&self, request: &Request, result: &Value) -> Result<(), Failure> {
        self.connection
            .execute(
                "UPDATE accepted_requests SET result = ?3 WHERE client = ?1 AND id = ?2",
                [&request.client, &request.id, &encode(result)?],
            )
            .map(|_| ())
            .map_err(failed)
    }

    /// Gives up a request that turned out not to happen.
    pub fn forget(&self, request: &Request) -> Result<(), Failure> {
        self.connection
            .execute(
                "DELETE FROM accepted_requests WHERE client = ?1 AND id = ?2",
                [&request.client, &request.id],
            )
            .map(|_| ())
            .map_err(failed)
    }

    /// The artifact already listed under this key, and whether its URL and kind are certain.
    pub fn artifact(
        &self,
        conversation: &str,
        key: &str,
    ) -> Result<Option<(String, bool)>, Failure> {
        self.connection
            .query_row(
                "SELECT artifact, definitive FROM artifact_keys
                 WHERE conversation = ?1 AND key = ?2",
                [conversation, key],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(failed)
    }

    /// How many of a conversation's artifacts have a key starting with `prefix`.
    pub fn artifacts_under(&self, conversation: &str, prefix: &str) -> Result<usize, Failure> {
        self.connection
            .query_row(
                "SELECT COUNT(*) FROM artifact_keys
                 WHERE conversation = ?1 AND substr(key, 1, length(?2)) = ?2",
                [conversation, prefix],
                |row| row.get::<_, i64>(0),
            )
            .map_err(failed)
            .and_then(|count| {
                usize::try_from(count).map_err(|_| Failure::internal("An impossible count."))
            })
    }

    pub fn save_artifact(
        &self,
        conversation: &str,
        key: &str,
        artifact: &str,
        definitive: bool,
    ) -> Result<(), Failure> {
        self.connection
            .execute(
                "INSERT OR REPLACE INTO artifact_keys (conversation, key, artifact, definitive)
                 VALUES (?1, ?2, ?3, ?4)",
                params![conversation, key, artifact, definitive],
            )
            .map(|_| ())
            .map_err(failed)
    }

    /// Records that a host from before the second log is about to be asked for a new conversation.
    /// Whatever becomes of the answer, that host may have made it.
    pub fn pass_create(&self, request: &Request) -> Result<(), Failure> {
        self.connection
            .execute(
                "INSERT OR IGNORE INTO passed_creates (client, id) VALUES (?1, ?2)",
                [&request.client, &request.id],
            )
            .map(|_| ())
            .map_err(failed)
    }

    pub fn has_passed_create(&self, request: &Request) -> Result<bool, Failure> {
        self.connection
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM passed_creates WHERE client = ?1 AND id = ?2)",
                [&request.client, &request.id],
                |row| row.get(0),
            )
            .map_err(failed)
    }

    /// Records that an agent may be running for a conversation from now on, and as which process
    /// once that is known. It stays until the agent is known to have gone, whoever started it.
    pub fn expect_agent(&self, conversation: &str, process: Option<Started>) -> Result<(), Failure> {
        let (pid, at) = match process {
            Some(process) => (
                Some(process.pid),
                Some(i64::try_from(process.at).unwrap_or(i64::MAX)),
            ),
            None => (None, None),
        };
        self.connection
            .execute(
                "INSERT OR REPLACE INTO agents (conversation, process, started)
                 VALUES (?1, ?2, ?3)",
                params![conversation, pid, at],
            )
            .map(|_| ())
            .map_err(failed)
    }

    pub fn forget_agent(&self, conversation: &str) -> Result<(), Failure> {
        self.connection
            .execute("DELETE FROM agents WHERE conversation = ?1", [conversation])
            .map(|_| ())
            .map_err(failed)
    }

    /// Nothing if no agent can be running for a conversation, and otherwise what is known of it.
    pub fn expected_agent(&self, conversation: &str) -> Result<Option<Option<Started>>, Failure> {
        self.connection
            .query_row(
                "SELECT process, started FROM agents WHERE conversation = ?1",
                [conversation],
                |row| {
                    let (pid, at): (Option<libc::pid_t>, Option<i64>) = (row.get(0)?, row.get(1)?);
                    Ok(pid.zip(at).map(|(pid, at)| Started {
                        pid,
                        at: at.unsigned_abs(),
                    }))
                },
            )
            .optional()
            .map_err(failed)
    }

    /// The conversations this host has to see to for which an agent may be running: its own and,
    /// with no other host about, the ones whose creation was cut off.
    pub fn agents_expected(&self, alone: bool) -> Result<Vec<String>, Failure> {
        let mut statement = self
            .connection
            .prepare(&format!(
                "SELECT conversation FROM agents WHERE
                 (conversation IN (SELECT id FROM conversations){})
                 OR (?1 AND conversation NOT IN (SELECT id FROM conversations))",
                self.held("conversation")
            ))
            .map_err(failed)?;
        let rows = statement
            .query_map([alone], |row| row.get(0))
            .map_err(failed)?;
        rows.map(|row| row.map_err(failed)).collect()
    }

    /// Every conversation's summary, without what else is kept about it.
    pub fn summaries(&self) -> Result<Vec<Summary>, Failure> {
        let mut statement = self
            .connection
            .prepare_cached(&format!(
                "SELECT summary FROM conversations WHERE 1{}",
                self.held("id")
            ))
            .map_err(failed)?;
        let rows = statement
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(failed)?;
        rows.map(|row| decode_summary(&row.map_err(failed)?))
            .collect()
    }
}

/// The client id an older host is given for a client it did not meet itself. A release from before
/// the second log takes only 32 hexadecimal digits.
pub fn forwarded_client(client: &str) -> String {
    if client.len() == 32 && client.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return client.to_owned();
    }
    hex::encode(&sha2::Sha256::digest(client.as_bytes())[..16])
}

/// How SQLite is told to open a file for reading only, whatever its path holds.
fn read_only_address(path: &Path) -> String {
    use std::os::unix::ffi::OsStrExt;
    let mut address = String::from("file:");
    for &byte in path.as_os_str().as_bytes() {
        if byte.is_ascii_alphanumeric() || b"/-._~".contains(&byte) {
            address.push(char::from(byte));
        } else {
            address.push_str(&format!("%{byte:02X}"));
        }
    }
    address + "?mode=ro"
}

/// One stored before the starting folder was kept is taken to have started in its base folder.
fn decode_summary(stored: &str) -> Result<Summary, Failure> {
    let mut summary: Summary = decode(stored)?;
    if summary.start_folder.is_empty() {
        summary.start_folder.clone_from(&summary.base_folder);
    }
    Ok(summary)
}

/// Who asked for a change and exactly what they asked, so a repeat can be told from a reuse.
#[derive(Debug, Clone)]
pub struct Request {
    pub client: String,
    pub id: String,
    pub fingerprint: String,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn every_log_is_named_and_one_that_cannot_be_checked_is_not_left_out() {
        let directory = tempfile::tempdir().unwrap();
        assert!(logs(directory.path()).unwrap().is_empty());
        Store::open_log(directory.path(), Log::First).unwrap();
        let first = directory.path().join(LOG);
        assert_eq!(logs(directory.path()).unwrap(), [first.clone()]);
        let second = directory.path().join(MOVED_LOG);
        std::fs::write(&second, b"").unwrap();
        assert_eq!(logs(directory.path()).unwrap(), [first.clone(), second]);
        assert!(logs(&first).is_err());
    }

    #[test]
    fn a_durable_change_reaches_the_drive_and_the_next_ones_are_as_fast_as_before() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        let mode = || {
            ["synchronous", "fullfsync", "checkpoint_fullfsync"].map(|name| {
                let value = store.connection.pragma_query_value(None, name, |row| row.get(0));
                value.unwrap_or(-1_i64)
            })
        };
        assert_eq!(mode(), [1, 0, 1]);
        assert_eq!(store.durably(|| Ok(mode())), Ok([2, 1, 1]));
        assert_eq!(mode(), [1, 0, 1]);
        let refused = store.durably(|| Err::<(), _>(Failure::invalid("no")));
        assert!(refused.is_err());
        assert_eq!(mode(), [1, 0, 1]);
    }

    #[test]
    fn refuses_large_events_and_cuts_large_detail() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let store = Store::open(directory.path()).expect("a store");
        let event = Event::new(EventBody::Error {
            message: "x".repeat(MAX_EVENT),
            code: None,
        })
        .expect("an event");
        let refused = store.append("c", &event).expect_err("too large");
        assert_eq!(refused.code, ErrorCode::TooLarge);
        assert_eq!(store.head("c"), Ok(0));
        let detail = Detail {
            output: Some("é".repeat(MAX_DETAIL)),
            ..Detail::default()
        };
        store.save_detail("c", "i", detail).expect("saved");
        let kept = store.detail("c", "i").expect("read").expect("kept");
        assert!(kept.truncated);
        assert_eq!(kept.output.map(|text| text.len()), Some(MAX_DETAIL));
    }

    fn log(store: &Store, events: &[Value]) {
        for event in events {
            store.append("c", &Event::from_value(event.clone())).unwrap();
        }
    }

    fn seqs(events: &[Sequenced]) -> Vec<u64> {
        events.iter().map(|line| line.seq).collect()
    }

    fn message(id: &str) -> Value {
        json!({"type": "message.user", "message": id, "text": id, "delivery": "queued",
            "author": {"clientId": "a", "name": "A", "kind": "mac"}})
    }

    fn prompt(id: &str, group: &str) -> Value {
        json!({"type": "prompt.requested", "prompt": id, "turn": "t", "kind": "question",
            "title": id, "options": [], "blocking": true, "group": group})
    }

    #[test]
    fn the_newest_part_comes_with_what_it_depends_on() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        log(
            &store,
            &[
                json!({"type": "agent.session", "sessionId": "old"}),
                json!({"type": "agent.session", "sessionId": "new"}),
                json!({"type": "settings.changed", "model": "before the status"}),
                json!({"type": "status.changed", "model": "one"}),
                json!({"type": "settings.changed", "model": "two"}),
                json!({"type": "artifact.added", "artifact": "a", "kind": "link", "url": "u"}),
                message("delivered-later"),
                message("finished"),
                json!({"type": "message.delivery", "message": "finished", "delivery": "delivered"}),
                prompt("answered-sibling", "g"),
                prompt("open", "g"),
                json!({"type": "prompt.resolved", "prompt": "answered-sibling", "outcome": "answered"}),
                prompt("closed", "h"),
                json!({"type": "prompt.resolved", "prompt": "closed", "outcome": "answered"}),
                json!({"type": "state.changed", "state": {"kind": "idle"}}),
                json!({"type": "state.changed", "state": {"kind": "working"}}),
                json!({"type": "message.delivery", "message": "delivered-later", "delivery": "delivered"}),
                json!({"type": "turn.started", "turn": "t"}),
            ],
        );
        let (events, context) = store.latest("c", 2).unwrap().unwrap();
        assert_eq!(seqs(&events), [17, 18]);
        assert_eq!(seqs(&context), [2, 4, 5, 6, 7, 10, 11, 12, 16]);
        // All of it needs nothing else.
        let (events, context) = store.latest("c", 500).unwrap().unwrap();
        assert_eq!(seqs(&events), (1..=18).collect::<Vec<_>>());
        assert!(context.is_empty());
        let (events, context) = store.latest("none", 5).unwrap().unwrap();
        assert!(events.is_empty() && context.is_empty());
    }

    #[test]
    fn the_newest_part_comes_with_an_answer_being_written_and_the_rest_of_its_questions() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        let item = |id: &str, kind: &str| json!({"type": "item.started", "item": id, "turn": "t", "kind": kind, "headline": ""});
        log(
            &store,
            &[
                json!({"type": "turn.started", "turn": "t"}),
                item("written", "text"),
                json!({"type": "item.completed", "item": "written", "status": "ok", "headline": "", "durationMs": 1, "text": "x"}),
                item("writing", "text"),
                item("running", "tool"),
                prompt("answered", "g"),
                json!({"type": "prompt.resolved", "prompt": "answered", "outcome": "answered"}),
                prompt("open", "g"),
            ],
        );
        let (events, context) = store.latest("c", 1).unwrap().unwrap();
        assert_eq!(seqs(&events), [8]);
        assert_eq!(seqs(&context), [4, 6, 7]);
    }

    #[test]
    fn an_earlier_page_comes_with_the_messages_it_reports_on() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        log(
            &store,
            &[
                message("m"),
                json!({"type": "turn.started", "turn": "t"}),
                json!({"type": "message.delivery", "message": "m", "delivery": "delivered"}),
            ],
        );
        let page = store.before("c", 4, 1).unwrap();
        assert_eq!(seqs(&page), [3]);
        assert_eq!(seqs(&store.messages_named("c", &page).unwrap()), [1]);
        let page = store.before("c", 4, 3).unwrap();
        assert!(store.messages_named("c", &page).unwrap().is_empty());
    }

    #[test]
    fn the_newest_part_is_not_sent_without_something_it_depends_on() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        let url = "u".repeat(PAGE_BYTES / 3);
        let artifacts: Vec<_> = (0..4)
            .map(|id| json!({"type": "artifact.added", "artifact": format!("{id}"), "kind": "link", "url": url}))
            .collect();
        log(&store, &artifacts);
        assert!(store.latest("c", 1).unwrap().is_none());
    }
}
