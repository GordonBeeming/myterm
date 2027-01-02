//! Small opaque records shared by clients that have independently verified one another.
//!
//! The caller holds the account route's generation lock. SQLite serializes compare-and-swap
//! across local and relay lanes and keeps an encrypted snapshot intact across key rotations.

use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const MAX_VALUE: usize = 512 * 1024;
const DURABLE_TTL: u64 = 90 * 24 * 60 * 60;
const TRANSIENT_TTL: u64 = 5 * 60;
const MAX_RECORDS: u64 = 4_096;
const MAX_TOTAL_BYTES: u64 = 64 * 1024 * 1024;
static MAILBOX_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

#[derive(Debug, PartialEq, Eq, serde::Serialize)]
pub struct Value {
    pub revision: u64,
    pub generation: u32,
    pub data: Vec<u8>,
}

#[derive(Debug, PartialEq, Eq, serde::Serialize)]
#[serde(tag = "state", rename_all = "camelCase")]
pub enum Read {
    Empty { generation: u32 },
    Present(Value),
    Expired { revision: u64 },
}

fn database(directory: &Path) -> io::Result<Connection> {
    let metadata = fs::symlink_metadata(directory)?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() {
        return Err(io::Error::other("The account folder is unavailable."));
    }
    let path = directory.join("browser-mailbox.sqlite3");
    let connection = Connection::open(path).map_err(io::Error::other)?;
    connection
        .busy_timeout(Duration::from_secs(5))
        .map_err(io::Error::other)?;
    connection
        .execute_batch(
            "PRAGMA journal_mode=WAL;
         PRAGMA synchronous=FULL;
         CREATE TABLE IF NOT EXISTS mailbox (
           key TEXT PRIMARY KEY NOT NULL,
           revision INTEGER NOT NULL,
           generation INTEGER NOT NULL,
           data BLOB NOT NULL,
           transient INTEGER NOT NULL,
           expires_at INTEGER NOT NULL,
           expired INTEGER NOT NULL DEFAULT 0,
           last_access INTEGER NOT NULL DEFAULT 0
         );",
        )
        .map_err(io::Error::other)?;
    let columns = connection
        .prepare("PRAGMA table_info(mailbox)")
        .and_then(|mut statement| {
            statement
                .query_map([], |row| row.get::<_, String>(1))?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .map_err(io::Error::other)?;
    if !columns.iter().any(|column| column == "last_access") {
        connection
            .execute(
                "ALTER TABLE mailbox ADD COLUMN last_access INTEGER NOT NULL DEFAULT 0",
                [],
            )
            .map_err(io::Error::other)?;
    }
    Ok(connection)
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn valid_key(key: &str) -> bool {
    key.len() == 64
        && key
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub fn read(directory: &Path, key: &str, generation: u32) -> io::Result<Read> {
    if !valid_key(key) {
        return Err(io::Error::other("The mailbox key is invalid."));
    }
    let _guard = MAILBOX_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut db = database(directory)?;
    let tx = db
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(io::Error::other)?;
    let row: Option<(i64, i64, Vec<u8>, bool, i64, bool, i64)> = tx
        .query_row(
            "SELECT revision,generation,data,transient,expires_at,expired,last_access FROM mailbox WHERE key=?1",
            [key],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get::<_, i64>(3)? != 0,
                    row.get(4)?,
                    row.get::<_, i64>(5)? != 0,
                    row.get(6)?,
                ))
            },
        )
        .optional()
        .map_err(io::Error::other)?;
    let current_time = now() as i64;
    let result = match row {
        None => Read::Empty { generation },
        Some((_, _, _, true, expires_at, expired, _)) if expired || expires_at <= current_time => {
            // A polled pairing cannot keep itself alive. Deleting in this transaction lets the
            // next fresh offer use revision zero without racing a simultaneous reader.
            tx.execute("DELETE FROM mailbox WHERE key=?1 AND transient=1", [key])
                .map_err(io::Error::other)?;
            Read::Empty { generation }
        }
        Some((revision, stored_generation, data, true, _, false, _)) => Read::Present(Value {
            revision: revision as u64,
            generation: stored_generation as u32,
            data,
        }),
        Some((revision, stored_generation, data, true, _, true, _)) => Read::Present(Value {
            revision: revision as u64,
            generation: stored_generation as u32,
            data,
        }),
        Some((revision, _, _, false, expires_at, expired, _))
            if expired || expires_at <= current_time =>
        {
            tx.execute("UPDATE mailbox SET data=X'', expired=1 WHERE key=?1", [key])
                .map_err(io::Error::other)?;
            Read::Expired {
                revision: revision as u64,
            }
        }
        Some((revision, stored_generation, data, false, _, _, last_access)) => {
            if last_access <= current_time.saturating_sub(24 * 60 * 60) {
                tx.execute(
                    "UPDATE mailbox SET expires_at=?2,last_access=?3 WHERE key=?1 AND transient=0 AND last_access=?4",
                    params![key, current_time.saturating_add(DURABLE_TTL as i64), current_time, last_access],
                )
                .map_err(io::Error::other)?;
            }
            Read::Present(Value {
                revision: revision as u64,
                generation: stored_generation as u32,
                data,
            })
        }
    };
    tx.commit().map_err(io::Error::other)?;
    Ok(result)
}

/// Replaces only an expired durable snapshot, preserving its CAS revision history.
pub fn reset_expired(
    directory: &Path,
    key: &str,
    expected: u64,
    generation: u32,
    data: &[u8],
) -> io::Result<bool> {
    const MAX_RESET_VALUE: usize = 4 * 1024;
    if !valid_key(key) || expected > i64::MAX as u64 || data.len() > MAX_RESET_VALUE {
        return Err(io::Error::other(
            "The mailbox reset is invalid or too large.",
        ));
    }
    let _guard = MAILBOX_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut db = database(directory)?;
    let tx = db
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(io::Error::other)?;
    let current_time = now() as i64;
    tx.execute(
        "UPDATE mailbox SET data=X'',expired=1 WHERE transient=0 AND expired=0 AND expires_at<=?1",
        [current_time],
    )
    .map_err(io::Error::other)?;
    let marker: Option<(i64, bool, bool)> = tx
        .query_row(
            "SELECT revision,transient,expired FROM mailbox WHERE key=?1",
            [key],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get::<_, i64>(1)? != 0,
                    row.get::<_, i64>(2)? != 0,
                ))
            },
        )
        .optional()
        .map_err(io::Error::other)?;
    let Some((revision, transient, expired)) = marker else {
        tx.rollback().map_err(io::Error::other)?;
        return Ok(false);
    };
    if revision as u64 != expected {
        tx.rollback().map_err(io::Error::other)?;
        return Ok(false);
    }
    if transient || !expired {
        return Err(io::Error::other(
            "Only an expired durable snapshot can be reset.",
        ));
    }
    let next = expected
        .checked_add(1)
        .filter(|value| *value <= i64::MAX as u64)
        .ok_or_else(|| io::Error::other("The mailbox revision is exhausted."))?;
    let updated = tx
        .execute(
            "UPDATE mailbox SET revision=?2,generation=?3,data=?4,transient=0,expires_at=?5,expired=0,last_access=?6 WHERE key=?1 AND revision=?7 AND expired=1 AND transient=0",
            params![key, next as i64, generation, data, current_time.saturating_add(DURABLE_TTL as i64), current_time, expected as i64],
        )
        .map_err(io::Error::other)?;
    tx.commit().map_err(io::Error::other)?;
    Ok(updated == 1)
}

/// Returns false only when another lane has already advanced the revision.
pub fn write(
    directory: &Path,
    key: &str,
    expected: u64,
    generation: u32,
    data: &[u8],
    transient: bool,
) -> io::Result<bool> {
    if !valid_key(key) || data.len() > MAX_VALUE || expected > i64::MAX as u64 {
        return Err(io::Error::other(
            "The mailbox value is invalid or too large.",
        ));
    }
    let _guard = MAILBOX_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut db = database(directory)?;
    let tx = db
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(io::Error::other)?;
    let current_time = now() as i64;
    // Keep expired durable records as small explicit markers, while removing expired temporary
    // pairing records so their namespace can be safely reused by a fresh offer.
    tx.execute(
        "UPDATE mailbox SET data=X'',expired=1 WHERE transient=0 AND expired=0 AND expires_at<=?1",
        [current_time],
    )
    .map_err(io::Error::other)?;
    tx.execute(
        "DELETE FROM mailbox WHERE transient=1 AND expires_at<=?1",
        [current_time],
    )
    .map_err(io::Error::other)?;
    let current: Option<(i64, bool)> = tx
        .query_row(
            "SELECT revision,expired FROM mailbox WHERE key=?1",
            [key],
            |row| Ok((row.get(0)?, row.get::<_, i64>(1)? != 0)),
        )
        .optional()
        .map_err(io::Error::other)?;
    let actual = current.map(|row| row.0 as u64).unwrap_or(0);
    if current.is_some_and(|row| row.1) {
        return Err(io::Error::other(
            "The mailbox snapshot expired and needs an explicit reset.",
        ));
    }
    if actual != expected {
        tx.rollback().map_err(io::Error::other)?;
        return Ok(false);
    }
    if current.is_none() {
        let (records, bytes): (i64, i64) = tx
            .query_row(
                "SELECT COUNT(*),COALESCE(SUM(length(data)),0) FROM mailbox WHERE expired=0",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(io::Error::other)?;
        if records >= MAX_RECORDS as i64
            || bytes.saturating_add(data.len() as i64) > MAX_TOTAL_BYTES as i64
        {
            return Err(io::Error::other("The browser mailbox is full."));
        }
    } else {
        let previous_size: i64 = tx
            .query_row(
                "SELECT length(data) FROM mailbox WHERE key=?1",
                [key],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        let total: i64 = tx
            .query_row(
                "SELECT COALESCE(SUM(length(data)),0) FROM mailbox WHERE expired=0",
                [],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        if total
            .saturating_sub(previous_size)
            .saturating_add(data.len() as i64)
            > MAX_TOTAL_BYTES as i64
        {
            return Err(io::Error::other("The browser mailbox is full."));
        }
    }
    let revision = expected
        .checked_add(1)
        .filter(|value| *value <= i64::MAX as u64)
        .ok_or_else(|| io::Error::other("The mailbox revision is exhausted."))?;
    let ttl = if transient {
        TRANSIENT_TTL
    } else {
        DURABLE_TTL
    };
    tx.execute(
        "INSERT INTO mailbox(key,revision,generation,data,transient,expires_at,expired,last_access) VALUES(?1,?2,?3,?4,?5,?6,0,?7)
         ON CONFLICT(key) DO UPDATE SET revision=excluded.revision,generation=excluded.generation,data=excluded.data,transient=excluded.transient,expires_at=excluded.expires_at,expired=0,last_access=excluded.last_access",
        params![key, revision as i64, generation, data, transient as i64, now().saturating_add(ttl) as i64, now() as i64],
    ).map_err(io::Error::other)?;
    tx.commit().map_err(io::Error::other)?;
    Ok(true)
}

#[allow(dead_code)]
fn _db_path(directory: &Path) -> PathBuf {
    directory.join("browser-mailbox.sqlite3")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Barrier};
    use std::thread;

    fn key(character: char) -> String {
        std::iter::repeat(character).take(64).collect()
    }

    #[test]
    fn reads_empty_then_cas_snapshot_survives_reopen() -> io::Result<()> {
        let folder = tempfile::tempdir()?;
        let directory = folder.path();
        let key = key('a');
        assert_eq!(read(directory, &key, 7)?, Read::Empty { generation: 7 });
        assert!(write(directory, &key, 0, 7, b"opaque ciphertext", false)?);
        assert!(!write(directory, &key, 0, 8, b"stale", false)?);
        assert_eq!(
            read(directory, &key, 8)?,
            Read::Present(Value {
                revision: 1,
                generation: 7,
                data: b"opaque ciphertext".to_vec(),
            })
        );
        Ok(())
    }

    #[test]
    fn concurrent_lanes_have_one_cas_winner() -> io::Result<()> {
        let folder = tempfile::tempdir()?;
        let directory = Arc::new(folder.path().to_path_buf());
        let gate = Arc::new(Barrier::new(3));
        let mut threads = Vec::new();
        for index in 0..2 {
            let directory = Arc::clone(&directory);
            let gate = Arc::clone(&gate);
            threads.push(thread::spawn(move || {
                gate.wait();
                write(&directory, &key('b'), 0, 3, &[index], false).expect("mailbox write")
            }));
        }
        gate.wait();
        let winners = threads
            .into_iter()
            .map(|task| task.join().expect("write thread"))
            .filter(|won| *won)
            .count();
        assert_eq!(winners, 1);
        Ok(())
    }

    #[test]
    fn validates_keys_and_refuses_oversized_values() -> io::Result<()> {
        let folder = tempfile::tempdir()?;
        assert!(read(folder.path(), "../cookies", 1).is_err());
        assert!(write(
            folder.path(),
            &key('c'),
            0,
            1,
            &vec![0; MAX_VALUE + 1],
            false
        )
        .is_err());
        Ok(())
    }

    #[test]
    fn polling_does_not_extend_transient_pairing_and_expiry_allows_fresh_cas() -> io::Result<()> {
        let folder = tempfile::tempdir()?;
        let key = key('e');
        assert!(write(folder.path(), &key, 0, 1, b"pairing", true)?);
        let db_path = folder.path().join("browser-mailbox.sqlite3");
        let original_expiry: i64 = Connection::open(&db_path)
            .map_err(io::Error::other)?
            .query_row(
                "SELECT expires_at FROM mailbox WHERE key=?1",
                [&key],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        for _ in 0..3 {
            assert!(matches!(read(folder.path(), &key, 1)?, Read::Present(_)));
        }
        let polled_expiry: i64 = Connection::open(&db_path)
            .map_err(io::Error::other)?
            .query_row(
                "SELECT expires_at FROM mailbox WHERE key=?1",
                [&key],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        assert_eq!(polled_expiry, original_expiry);
        Connection::open(&db_path)
            .map_err(io::Error::other)?
            .execute("UPDATE mailbox SET expires_at=0 WHERE key=?1", [&key])
            .map_err(io::Error::other)?;
        assert_eq!(read(folder.path(), &key, 1)?, Read::Empty { generation: 1 });
        assert!(write(folder.path(), &key, 0, 1, b"fresh pairing", true)?);
        assert_eq!(
            read(folder.path(), &key, 1)?,
            Read::Present(Value {
                revision: 1,
                generation: 1,
                data: b"fresh pairing".to_vec(),
            })
        );
        Ok(())
    }

    #[test]
    fn durable_page_reads_refresh_expiry_at_most_daily_and_writes_prune_expired_rows(
    ) -> io::Result<()> {
        let folder = tempfile::tempdir()?;
        let durable_key = key('f');
        assert!(write(
            folder.path(),
            &durable_key,
            0,
            1,
            b"snapshot",
            false
        )?);
        let db_path = folder.path().join("browser-mailbox.sqlite3");
        let initial_expiry: i64 = Connection::open(&db_path)
            .map_err(io::Error::other)?
            .query_row(
                "SELECT expires_at FROM mailbox WHERE key=?1",
                [&durable_key],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        assert!(matches!(
            read(folder.path(), &durable_key, 1)?,
            Read::Present(_)
        ));
        let daily_expiry: i64 = Connection::open(&db_path)
            .map_err(io::Error::other)?
            .query_row(
                "SELECT expires_at FROM mailbox WHERE key=?1",
                [&durable_key],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        assert_eq!(daily_expiry, initial_expiry);
        Connection::open(&db_path)
            .map_err(io::Error::other)?
            .execute(
                "UPDATE mailbox SET expires_at=0 WHERE key=?1",
                [&durable_key],
            )
            .map_err(io::Error::other)?;
        let fresh_key = key('9');
        assert!(write(
            folder.path(),
            &fresh_key,
            0,
            1,
            b"new snapshot",
            false
        )?);
        assert_eq!(
            read(folder.path(), &durable_key, 1)?,
            Read::Expired { revision: 1 }
        );
        assert!(write(
            folder.path(),
            &durable_key,
            1,
            1,
            b"unauthorized overwrite",
            false
        )
        .is_err());
        let expired_rows: i64 = Connection::open(&db_path)
            .map_err(io::Error::other)?
            .query_row(
                "SELECT COUNT(*) FROM mailbox WHERE expired=1 AND length(data)=0",
                [],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        assert_eq!(expired_rows, 1);
        assert!(!reset_expired(folder.path(), &durable_key, 0, 1, b"fresh").unwrap());
        assert!(reset_expired(
            folder.path(),
            &durable_key,
            1,
            1,
            b"encrypted empty snapshot"
        )?);
        assert_eq!(
            read(folder.path(), &durable_key, 1)?,
            Read::Present(Value {
                revision: 2,
                generation: 1,
                data: b"encrypted empty snapshot".to_vec(),
            })
        );
        assert!(!reset_expired(folder.path(), &durable_key, 1, 1, b"stale")?);
        assert!(reset_expired(folder.path(), &durable_key, 2, 1, &vec![0; 4 * 1024 + 1]).is_err());
        Ok(())
    }
}
