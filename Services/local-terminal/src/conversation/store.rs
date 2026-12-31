//! The conversation log on disk. One connection, one writer.

use rusqlite::{params, Connection, OptionalExtension};
use serde_json::Value;
use std::collections::BTreeMap;
use std::fs::OpenOptions;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;

use super::agent::Input;
use super::events::{Delivery, Event, EventBody, Image, Sequenced, Summary};
use super::protocol::{ErrorCode, Failure};
use super::util::prefix;

/// Room is left under the wire's limit for the wrapper around an event.
pub const MAX_EVENT: usize = 1024 * 1024 - 8 * 1024;
pub const MAX_DETAIL: usize = 1024 * 1024;
const PAGE_EVENTS: u64 = 256;
const PAGE_BYTES: usize = 1024 * 1024 - 4 * 1024;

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

impl Store {
    pub fn open(state_directory: &Path) -> Result<Self, Failure> {
        let path = state_directory.join("conversations.sqlite");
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
                "PRAGMA journal_mode=WAL;
                 PRAGMA synchronous=NORMAL;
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
                 CREATE INDEX IF NOT EXISTS queued_messages
                     ON messages (conversation, delivery, position);",
            )
            .map_err(failed)?;
        Ok(Self { connection })
    }

    pub fn save(&self, record: &Record) -> Result<(), Failure> {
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
        self.select("SELECT summary, session_id, environment, needs_setup, untitled, worktree FROM conversations", [])
    }

    pub fn record(&self, id: &str) -> Result<Record, Failure> {
        self.select(
            "SELECT summary, session_id, environment, needs_setup, untitled, worktree
             FROM conversations WHERE id = ?1",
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
        self.connection
            .execute_batch("SAVEPOINT work")
            .map_err(failed)
    }

    pub fn commit(&self) -> Result<(), Failure> {
        self.connection
            .execute_batch("RELEASE work")
            .map_err(failed)
    }

    pub fn rollback(&self) {
        // SQLite ends the transaction itself after some errors, which leaves nothing to undo.
        if !self.connection.is_autocommit() {
            if let Err(error) = self
                .connection
                .execute_batch("ROLLBACK TO work; RELEASE work")
            {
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
                "SELECT EXISTS (SELECT 1 FROM open_work)
                     OR EXISTS (SELECT 1 FROM messages WHERE delivery IN (?1, ?2, ?3))",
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
        )?;
        events.reverse();
        Ok(events)
    }

    fn page(
        &self,
        sql: &str,
        conversation: &str,
        bound: u64,
        limit: u64,
    ) -> Result<Vec<Sequenced>, Failure> {
        // SQLite integers are signed, so an unbounded cursor is clamped.
        let bound = i64::try_from(bound).unwrap_or(i64::MAX);
        let limit = i64::try_from(limit).unwrap_or(i64::MAX);
        let mut statement = self.connection.prepare_cached(sql).map_err(failed)?;
        let mut rows = statement
            .query(params![conversation, bound, limit])
            .map_err(failed)?;
        let mut events = Vec::new();
        let mut bytes = 0;
        while let Some(row) = rows.next().map_err(failed)? {
            let body: String = row.get(1).map_err(failed)?;
            bytes += body.len() + 32;
            if bytes > PAGE_BYTES && !events.is_empty() {
                break;
            }
            events.push(Sequenced {
                seq: row.get::<_, i64>(0).map_err(failed)?.unsigned_abs(),
                event: decode(&body)?,
            });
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
            .prepare_cached(
                "SELECT conversation FROM resumes WHERE due_ms IS NOT NULL
                 UNION SELECT conversation FROM messages WHERE delivery = ?1",
            )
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
        let found: Option<(String, String)> = self
            .connection
            .query_row(
                "SELECT fingerprint, result FROM accepted_requests WHERE client = ?1 AND id = ?2",
                [&request.client, &request.id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(failed)?;
        match found {
            Some((fingerprint, result)) if fingerprint == request.fingerprint => {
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

    /// Every conversation's summary, without what else is kept about it.
    pub fn summaries(&self) -> Result<Vec<Summary>, Failure> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT summary FROM conversations")
            .map_err(failed)?;
        let rows = statement
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(failed)?;
        rows.map(|row| decode_summary(&row.map_err(failed)?))
            .collect()
    }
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
}
