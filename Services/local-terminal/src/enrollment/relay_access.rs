use super::relay_recovery_follow::Forwarding;
use super::{EnrollmentRequest, Error, RecoveryInboxGeneration, RelayLocation, RelayRoutingCheckpoint, Result, Signed, SigningIdentity};
use ed25519_dalek::VerifyingKey;
use rusqlite::{
    params, Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior,
};
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::time::Duration;

// The relay reads revisions as JavaScript safe integers.
const MAX_REVISION: i64 = (1 << 53) - 1;

#[derive(Deserialize)]
#[serde(
    deny_unknown_fields,
    tag = "operation",
    rename_all = "kebab-case",
    rename_all_fields = "camelCase"
)]
pub(super) enum Operation {
    Status,
    Set {
        account: String,
        endpoint_id: String,
        revision: i64,
        enabled: bool,
    },
    Acknowledge {
        account: String,
        endpoint_id: String,
        revision: i64,
        enabled: bool,
    },
}

#[derive(Clone, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Intent {
    account: String,
    pub(super) endpoint_id: String,
    pub(super) revision: i64,
    pub(super) enabled: bool,
    pending_delivery: bool,
}

impl Intent {
    pub(super) fn permits_connection(&self) -> bool {
        self.enabled && !self.pending_delivery
    }
}

pub(super) fn apply(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    operation: Operation,
) -> Result<Intent> {
    transact(directory, enrollment, |tx, intent| {
        match operation {
            Operation::Status => {}
            Operation::Set {
                account,
                endpoint_id,
                revision,
                enabled,
            } => {
                intent.check_scope(&account, &endpoint_id)?;
                intent.set(revision, enabled)?;
            }
            Operation::Acknowledge {
                account,
                endpoint_id,
                revision,
                enabled,
            } => {
                intent.check_scope(&account, &endpoint_id)?;
                // A bound location requires its own authenticated relay receipt.
                if selected_receipt(tx)?.is_some() {
                    return Err(Error::InvalidRelayResponse);
                }
                intent.acknowledge(revision, enabled)?;
            }
        }
        Ok(intent.clone())
    })
}

#[derive(Eq, PartialEq)]
pub(super) struct SelectedLocation {
    pub(super) location: RelayLocation,
    digest: String,
}

#[derive(Eq, PartialEq)]
pub(super) struct Delivery {
    pub(super) intent: Intent,
    pub(super) selection: SelectedLocation,
}

#[derive(Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct FollowedRecovery {
    pub location: RelayLocation,
    pub inbox_generation: String,
}

pub(super) fn install_location(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    receipt: Signed,
) -> Result<RelayLocation> {
    let incoming = verify_location(&receipt, &enrollment.account, authority)?;
    transact(directory, enrollment, |tx, intent| {
        let prior = selected_location(tx, &enrollment.account, authority)?;
        if prior.as_ref() == Some(&incoming) {
            return Ok(incoming.location);
        }
        let (sequence, previous) = match &prior {
            Some(prior) => (prior.location.sequence + 1, prior.digest.as_str()),
            None => (0, enrollment.account.as_str()),
        };
        if incoming.location.sequence != sequence || incoming.location.previous != previous {
            return Err(Error::InvalidRelayLocation);
        }
        write_location(tx, intent, &receipt, prior.is_none())?;
        Ok(incoming.location)
    })
}

fn write_location(tx: &Transaction<'_>, intent: &mut Intent, receipt: &Signed, first: bool) -> Result<()> {
    let encoded = serde_json::to_vec(receipt).map_err(|_| Error::InvalidArtifact)?;
    tx.execute("INSERT INTO relay_location VALUES (1, ?1) ON CONFLICT(singleton) DO UPDATE SET receipt = excluded.receipt", [encoded])?;
    // Canonical admission starts disabled; retain an explicit local opt-in for authenticated delivery.
    if first && intent.revision == 0 && intent.enabled { intent.revision = 1; }
    intent.pending_delivery = intent.revision > 0;
    Ok(())
}

pub(super) fn install_recovery_location(
    directory: &Path, enrollment: &EnrollmentRequest, authority: &VerifyingKey, previous: &Signed,
    evidence: Forwarding, destination: SigningIdentity,
) -> Result<FollowedRecovery> {
    transact(directory, enrollment, |tx, intent| {
        let selected = selected_receipt(tx)?.ok_or(Error::RelayLocationRequired)?;
        if &selected != previous {
            return replayed_recovery(tx, enrollment, authority, &previous.digest::<RelayLocation>()?)?
                .ok_or(Error::RelayLocationChanged);
        }
        let membership = super::relay_peers::recovery_membership_checkpoint(tx, &enrollment.account)?;
        evidence.check_fresh()?;
        let (location, inbox) = evidence.verify(previous, &enrollment.account, authority, &destination, &membership)?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS relay_recovery_continuation (
            singleton INTEGER PRIMARY KEY CHECK (singleton = 1), predecessor TEXT NOT NULL,
            forwarding BLOB NOT NULL, destination_key BLOB NOT NULL
        ) STRICT;")?;
        tx.execute("INSERT INTO relay_recovery_continuation VALUES (1, ?1, ?2, ?3)
            ON CONFLICT(singleton) DO UPDATE SET predecessor = excluded.predecessor, forwarding = excluded.forwarding,
            destination_key = excluded.destination_key",
            params![previous.digest::<RelayLocation>()?, serde_json::to_vec(&evidence).map_err(|_| Error::InvalidArtifact)?,
                serde_json::to_vec(&destination).map_err(|_| Error::InvalidArtifact)?])?;
        write_location(tx, intent, inbox.location_receipt(), false)?;
        Ok(FollowedRecovery { location, inbox_generation: inbox.generation().into() })
    })
}

pub(super) fn replay_recovery_location(
    directory: &Path, enrollment: &EnrollmentRequest, authority: &VerifyingKey, predecessor: &str,
) -> Result<Option<FollowedRecovery>> {
    let Some(mut connection) = open_settings(directory)? else { return Ok(None); };
    let tx = connection.transaction()?;
    read_intent(&tx, enrollment)?;
    replayed_recovery(&tx, enrollment, authority, predecessor)
}

fn replayed_recovery(
    tx: &Transaction<'_>, enrollment: &EnrollmentRequest, authority: &VerifyingKey, predecessor: &str,
) -> Result<Option<FollowedRecovery>> {
    Ok(selected_recovery_scope(tx, enrollment, authority, Some(predecessor))?.map(|(location, inbox)|
        FollowedRecovery { location, inbox_generation: inbox.generation().into() }))
}

pub(super) fn selected_recovery_scope(
    tx: &Transaction<'_>, enrollment: &EnrollmentRequest, authority: &VerifyingKey, expected_predecessor: Option<&str>,
) -> Result<Option<(RelayLocation, RecoveryInboxGeneration)>> {
    let exists: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema
        WHERE name = 'relay_recovery_continuation' AND type = 'table')", [], |row| row.get(0))?;
    if !exists { return Ok(None); }
    let row: Option<(String, Vec<u8>, Vec<u8>)> = tx.query_row(
        "SELECT predecessor, forwarding, destination_key FROM relay_recovery_continuation WHERE singleton = 1",
        [], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    ).optional()?;
    let Some((predecessor, forwarding, destination)) = row else { return Ok(None); };
    if expected_predecessor.is_some_and(|expected| expected != predecessor) { return Ok(None); }
    super::relay_peers::recovery_membership_checkpoint(tx, &enrollment.account)?;
    let evidence: Forwarding = serde_json::from_slice(&forwarding).map_err(|_| Error::InvalidArtifact)?;
    let key: SigningIdentity = serde_json::from_slice(&destination).map_err(|_| Error::InvalidArtifact)?;
    if evidence.source_location.digest::<RelayLocation>()? != predecessor { return Err(Error::InvalidArtifact); }
    // The original forwarding deadline and the recorded checkpoint were checked before installing.
    let anchor = RelayRoutingCheckpoint { sequence: 0, digest: enrollment.account.clone() };
    let (location, inbox) = evidence.verify(&evidence.source_location, &enrollment.account, authority, &key, &anchor)?;
    if selected_receipt(tx)?.as_ref() != Some(inbox.location_receipt()) { return Ok(None); }
    Ok(Some((location, inbox)))
}

pub(super) fn pending_delivery(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
) -> Result<Option<Delivery>> {
    transact(directory, enrollment, |tx, intent| {
        if !intent.pending_delivery {
            return Ok(None);
        }
        let selection = selected_location(tx, &enrollment.account, authority)?
            .ok_or(Error::RelayLocationRequired)?;
        Ok(Some(Delivery {
            intent: intent.clone(),
            selection,
        }))
    })
}

pub(super) fn connection_settings(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
) -> Result<Option<Delivery>> {
    let Some(mut connection) = open_settings(directory)? else {
        return Ok(None);
    };
    let tx = connection.transaction()?;
    let intent = read_intent(&tx, enrollment)?;
    if !intent.permits_connection() {
        return Ok(None);
    }
    let selection = selected_location(&tx, &enrollment.account, authority)?
        .ok_or(Error::RelayLocationRequired)?;
    Ok(Some(Delivery { intent, selection }))
}

pub(super) fn selected_location_receipt(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
) -> Result<Option<Signed>> {
    let Some(mut connection) = open_settings(directory)? else {
        return Ok(None);
    };
    let tx = connection.transaction()?;
    read_intent(&tx, enrollment)?;
    let receipt = selected_receipt(&tx)?;
    if let Some(receipt) = &receipt {
        RelayLocation::verify(receipt, &enrollment.account, authority)?;
    }
    Ok(receipt)
}

pub(super) fn open_settings(directory: &Path) -> Result<Option<Connection>> {
    let path = directory.canonicalize()?.join("relay-access.sqlite3");
    match std::fs::symlink_metadata(&path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        other => {
            other?;
        }
    }
    let connection = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    connection.busy_timeout(Duration::from_millis(100))?;
    connection.pragma_update(None, "query_only", true)?;
    let version = connection.query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))?;
    match version {
        0 | 1 => Ok(None),
        2 => Ok(Some(connection)),
        _ => Err(Error::InvalidArtifact),
    }
}

pub(super) fn acknowledge_delivery(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    delivered: &Delivery,
) -> Result<()> {
    transact(directory, enrollment, |tx, intent| {
        if intent.revision != delivered.intent.revision
            || intent.enabled != delivered.intent.enabled
            || selected_location(tx, &enrollment.account, authority)?.as_ref()
                != Some(&delivered.selection)
        {
            return Err(Error::RelayLocationChanged);
        }
        intent.pending_delivery = false;
        Ok(())
    })
}

pub(super) fn selected_receipt(tx: &Transaction<'_>) -> Result<Option<Signed>> {
    let bytes: Option<Vec<u8>> = tx
        .query_row(
            "SELECT receipt FROM relay_location WHERE singleton = 1",
            [],
            |row| row.get(0),
        )
        .optional()?;
    bytes
        .as_deref()
        .map(serde_json::from_slice)
        .transpose()
        .map_err(|_| Error::InvalidArtifact)
}

fn selected_location(
    tx: &Transaction<'_>,
    account: &str,
    authority: &VerifyingKey,
) -> Result<Option<SelectedLocation>> {
    selected_receipt(tx)?
        .map(|receipt| verify_location(&receipt, account, authority))
        .transpose()
}

fn verify_location(
    receipt: &Signed,
    account: &str,
    authority: &VerifyingKey,
) -> Result<SelectedLocation> {
    let location = RelayLocation::verify(receipt, account, authority)?;
    Ok(SelectedLocation {
        location,
        digest: receipt.digest::<RelayLocation>()?,
    })
}

pub(super) fn transact<T>(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    change: impl FnOnce(&Transaction<'_>, &mut Intent) -> Result<T>,
) -> Result<T> {
    let endpoint_id = enrollment.server.id()?;
    let mut connection = Connection::open_with_flags(
        directory.canonicalize()?.join("relay-access.sqlite3"),
        OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    connection.busy_timeout(Duration::from_secs(5))?;
    // The settings database uses SQLite's default rollback journal. Reassigning its mode here
    // would try to acquire an exclusive lock while the live carrier reads its current intent.
    connection.execute_batch("PRAGMA synchronous=EXTRA; PRAGMA fullfsync=ON;")?;
    let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let version = tx.query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))?;
    match version {
        0 => {
            tx.execute_batch(
                "CREATE TABLE relay_access (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    account TEXT NOT NULL,
                    endpoint_id TEXT NOT NULL,
                    revision INTEGER NOT NULL CHECK (revision BETWEEN 0 AND 9007199254740991),
                    enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
                    pending_delivery INTEGER NOT NULL CHECK (pending_delivery IN (0, 1))
                ) STRICT;",
            )?;
            // Keep explicit enrollment intent until a trusted relay location is installed.
            tx.execute(
                "INSERT INTO relay_access VALUES (1, ?1, ?2, 0, ?3, 0)",
                params![enrollment.account, endpoint_id, enrollment.relay_access],
            )?;
        }
        1 | 2 => {}
        _ => return Err(Error::InvalidArtifact),
    }
    if version < 2 {
        tx.execute_batch(
            "CREATE TABLE relay_location (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                receipt BLOB NOT NULL
             ) STRICT;
             PRAGMA user_version=2;",
        )?;
    }
    let mut intent = read_intent(&tx, enrollment)?;
    let prior = intent.clone();
    let result = change(&tx, &mut intent)?;
    if intent != prior {
        tx.execute(
            "UPDATE relay_access SET revision = ?1, enabled = ?2, pending_delivery = ?3 WHERE singleton = 1",
            params![intent.revision, intent.enabled, intent.pending_delivery],
        )?;
    }
    tx.commit()?;
    Ok(result)
}

pub(super) fn read_intent(
    connection: &Connection,
    enrollment: &EnrollmentRequest,
) -> Result<Intent> {
    let intent = connection.query_row(
        "SELECT account, endpoint_id, revision, enabled, pending_delivery FROM relay_access WHERE singleton = 1",
        [],
        |row| Ok(Intent {
            account: row.get(0)?,
            endpoint_id: row.get(1)?,
            revision: row.get(2)?,
            enabled: row.get(3)?,
            pending_delivery: row.get(4)?,
        }),
    )?;
    intent.check_scope(&enrollment.account, &enrollment.server.id()?)?;
    Ok(intent)
}

impl Intent {
    fn set(&mut self, revision: i64, enabled: bool) -> Result<()> {
        // Allow a repeat of the immediately preceding write after an uncertain result.
        if revision != self.revision
            && (revision < 0
                || revision.checked_add(1) != Some(self.revision)
                || enabled != self.enabled)
        {
            return Err(Error::StaleRelaySetting);
        }
        if enabled != self.enabled {
            if self.revision == MAX_REVISION {
                return Err(Error::RelayRevisionExhausted);
            }
            self.revision += 1;
            self.enabled = enabled;
            self.pending_delivery = true;
        }
        Ok(())
    }

    fn acknowledge(&mut self, revision: i64, enabled: bool) -> Result<()> {
        if revision < 0
            || revision > self.revision
            || (revision == self.revision && enabled != self.enabled)
        {
            return Err(Error::StaleRelaySetting);
        }
        if revision == self.revision {
            self.pending_delivery = false;
        }
        Ok(())
    }

    fn check_scope(&self, account: &str, endpoint_id: &str) -> Result<()> {
        if self.account != account {
            return Err(Error::WrongAccount);
        }
        if self.endpoint_id != endpoint_id {
            return Err(Error::IdentityConflict);
        }
        Ok(())
    }
}
