use super::command::{provisioned_genesis, saved_server};
use super::relay_access::{open_settings, read_intent, selected_receipt, transact};
use super::statements::{decode, valid_id};
use super::storage::validate_state_directory;
use super::{
    ClientApprovalProof, EnrollmentRequest, Error, MembershipEvent, MembershipOperation,
    RelayLocation, RelayRoutingAuthorization, RelayRoutingCheckpoint, RelayRoutingRole, Result,
    Signed, SigningIdentity,
};
use ed25519_dalek::VerifyingKey;
use rusqlite::{params, OptionalExtension};
use serde::Deserialize;
use std::path::Path;

const MAX_EVENTS: usize = 64;
const MAX_ATOMIC_EVENTS: usize = 512;
const MAX_SEQUENCE: i64 = 9_007_199_254_740_991;

pub(super) fn ready_inbox_membership(
    tx: &rusqlite::Transaction<'_>, location_digest: &str,
) -> Result<RelayRoutingCheckpoint> {
    let exists: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema
        WHERE name = 'relay_peer_checkpoint' AND type = 'table')", [], |row| row.get(0))?;
    if !exists { return Err(Error::FreshApprovalRequired); }
    tx.query_row("SELECT sequence, digest FROM relay_peer_checkpoint
        WHERE singleton = 1 AND location_digest = ?1 AND sequence = target_sequence
        AND digest = target_digest AND server_removed = 0", [location_digest],
        |row| Ok(RelayRoutingCheckpoint { sequence: row.get(0)?, digest: row.get(1)? }))
        .optional()?.ok_or(Error::FreshApprovalRequired)
}

pub(super) fn inbox_issuer(tx: &rusqlite::Transaction<'_>, id: &str) -> Result<SigningIdentity> {
    let bytes: Vec<u8> = tx.query_row("SELECT key FROM relay_peer_pins WHERE id = ?1", [id], |row| row.get(0))
        .optional()?.ok_or(Error::UntrustedEndpoint)?;
    let raw: [u8; 32] = bytes.try_into().map_err(|_| Error::InvalidArtifact)?;
    let key = VerifyingKey::from_bytes(&raw).map_err(|_| Error::InvalidArtifact)?;
    let identity = SigningIdentity::from_verifying_key(&key);
    if identity.id()? != id { return Err(Error::InvalidArtifact); }
    Ok(identity)
}

pub(super) fn recovery_membership_checkpoint(
    tx: &rusqlite::Transaction<'_>, account: &str,
) -> Result<RelayRoutingCheckpoint> {
    let exists: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema
        WHERE name = 'relay_peer_checkpoint' AND type = 'table')", [], |row| row.get(0))?;
    if exists {
        let prior: Option<(i64, String, bool)> = tx.query_row(
            "SELECT target_sequence, target_digest, server_removed FROM relay_peer_checkpoint WHERE singleton = 1", [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        ).optional()?;
        if let Some((sequence, digest, removed)) = prior {
            if removed { return Err(Error::IdentityRemoved); }
            return Ok(RelayRoutingCheckpoint { sequence, digest });
        }
    }
    Ok(RelayRoutingCheckpoint { sequence: 0, digest: account.into() })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct MembershipPage {
    pub(super) authorization: Signed,
    pub(super) events: Vec<Signed>,
}

pub(super) fn apply(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    page: MembershipPage,
    require_complete: bool,
) -> Result<RelayRoutingCheckpoint> {
    let genesis = provisioned_genesis(directory, &enrollment.account)?;
    let authority = genesis.authority.key()?;
    let grant: RelayRoutingAuthorization = page.authorization.verify(&authority)?;
    let max_events = if require_complete { MAX_ATOMIC_EVENTS } else { MAX_EVENTS };
    if grant.request.account != enrollment.account
        || grant.request.endpoint != enrollment.server
        || grant.role != RelayRoutingRole::Server
        || !(1..=MAX_SEQUENCE).contains(&grant.membership_sequence)
        || !valid_id(&grant.membership_head, 64)
        || page.events.len() > max_events
    {
        return Err(Error::InvalidArtifact);
    }
    decode::<32>(&grant.request.challenge)?;
    transact(directory, enrollment, |tx, _| {
        let selected = selected_receipt(tx)?.ok_or(Error::RelayLocationRequired)?;
        let location = RelayLocation::verify(&selected, &enrollment.account, &authority)?;
        let digest = selected.digest::<RelayLocation>()?;
        if grant.location_sequence != location.sequence
            || grant.location_digest != digest
            || grant.request.relay_origin != location.relay_origin
            || grant.request.relay_account_id != location.relay_account_id
        {
            return Err(Error::RelayLocationChanged);
        }
        tx.execute_batch("CREATE TABLE IF NOT EXISTS relay_peer_checkpoint (
            singleton INTEGER PRIMARY KEY CHECK (singleton = 1), sequence INTEGER NOT NULL,
            digest TEXT NOT NULL, target_sequence INTEGER NOT NULL, target_digest TEXT NOT NULL,
            location_digest TEXT NOT NULL, server_removed INTEGER NOT NULL DEFAULT 0
        ) STRICT;
        CREATE TABLE IF NOT EXISTS relay_peer_pins (id TEXT PRIMARY KEY NOT NULL, key BLOB NOT NULL) STRICT;")?;
        let created = tx.execute("INSERT INTO relay_peer_checkpoint (singleton, sequence, digest, target_sequence, target_digest, location_digest)
            VALUES (1, 0, ?1, 0, ?1, ?2) ON CONFLICT DO NOTHING", params![enrollment.account, digest])?;
        if created == 1 {
            store_pin(tx, &genesis.first_client)?;
        }
        let (mut checkpoint, prior_target, prior_digest): (RelayRoutingCheckpoint, i64, String) = tx.query_row(
            "SELECT sequence, digest, target_sequence, target_digest FROM relay_peer_checkpoint WHERE singleton = 1", [],
            |row| Ok((RelayRoutingCheckpoint { sequence: row.get(0)?, digest: row.get(1)? }, row.get(2)?, row.get(3)?)),
        )?;
        if grant.membership_sequence < prior_target
            || (grant.membership_sequence == prior_target && grant.membership_head != prior_digest)
        {
            return Err(Error::InvalidArtifact);
        }
        for signed in page.events {
            let event: MembershipEvent = signed.verify(&authority)?;
            let event_digest = signed.digest::<MembershipEvent>()?;
            if event.account != enrollment.account {
                return Err(Error::WrongAccount);
            }
            if event.sequence == checkpoint.sequence && checkpoint.digest == event_digest {
                continue;
            }
            if event.sequence != checkpoint.sequence + 1
                || event.previous != checkpoint.digest
                || event.sequence > grant.membership_sequence
            {
                return Err(Error::InvalidArtifact);
            }
            apply_change(tx, enrollment, event.change)?;
            checkpoint = RelayRoutingCheckpoint {
                sequence: event.sequence,
                digest: event_digest,
            };
        }
        if (require_complete && checkpoint.sequence != grant.membership_sequence)
            || (checkpoint.sequence == grant.membership_sequence
                && checkpoint.digest != grant.membership_head)
        {
            return Err(Error::InvalidArtifact);
        }
        tx.execute(
            "UPDATE relay_peer_checkpoint SET sequence = ?1, digest = ?2, target_sequence = ?3,
            target_digest = ?4, location_digest = ?5 WHERE singleton = 1",
            params![
                checkpoint.sequence,
                checkpoint.digest,
                grant.membership_sequence,
                grant.membership_head,
                digest
            ],
        )?;
        Ok(checkpoint)
    })
}

fn apply_change(
    tx: &rusqlite::Transaction<'_>,
    enrollment: &EnrollmentRequest,
    change: MembershipOperation,
) -> Result<()> {
    match change {
        MembershipOperation::AdmitClient(value) => {
            let proof: ClientApprovalProof = value.proof.verify(&value.client.key()?)?;
            if proof.account != enrollment.account
                || proof.applicant != value.client
                || proof.approver != value.approved_by
                || !valid_id(&proof.transcript_digest, 64)
            {
                return Err(Error::InvalidArtifact);
            }
            store_pin(tx, &value.client)?;
        }
        MembershipOperation::RemoveIdentity(identity) => {
            tx.execute("DELETE FROM relay_peer_pins WHERE id = ?1", [identity.id()?])?;
            if identity == enrollment.server {
                tx.execute("UPDATE relay_peer_checkpoint SET server_removed = 1 WHERE singleton = 1", [])?;
            }
        }
        _ => {}
    }
    Ok(())
}

/// Applies events another server passed on. No routing grant comes with them: each one is signed
/// by the authority and chained to the one before, which is what makes it safe to take from anyone.
/// Events past a gap are left for a later delivery. Says whether anything changed.
pub(super) fn follow(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    mut events: Vec<Signed>,
) -> Result<bool> {
    let authority = provisioned_genesis(directory, &enrollment.account)?.authority.key()?;
    let mut ordered = Vec::with_capacity(events.len());
    for signed in events.drain(..) {
        let event: MembershipEvent = signed.verify(&authority)?;
        if event.account != enrollment.account {
            return Err(Error::WrongAccount);
        }
        ordered.push((signed.digest::<MembershipEvent>()?, event));
    }
    ordered.sort_by_key(|(_, event)| event.sequence);
    transact(directory, enrollment, |tx, _| {
        // Only a server that has completed its first sync has pins to add to.
        let exists: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema
            WHERE name = 'relay_peer_checkpoint' AND type = 'table')", [], |row| row.get(0))?;
        if !exists {
            return Err(Error::FreshApprovalRequired);
        }
        let (mut checkpoint, target): (RelayRoutingCheckpoint, i64) = tx.query_row(
            "SELECT sequence, digest, target_sequence FROM relay_peer_checkpoint WHERE singleton = 1", [],
            |row| Ok((RelayRoutingCheckpoint { sequence: row.get(0)?, digest: row.get(1)? }, row.get(2)?)),
        )?;
        let start = checkpoint.sequence;
        for (digest, event) in ordered {
            if event.sequence != checkpoint.sequence + 1 || event.previous != checkpoint.digest {
                continue;
            }
            apply_change(tx, enrollment, event.change)?;
            checkpoint = RelayRoutingCheckpoint { sequence: event.sequence, digest };
        }
        if checkpoint.sequence == start {
            return Ok(false);
        }
        tx.execute("UPDATE relay_peer_checkpoint SET sequence = ?1, digest = ?2 WHERE singleton = 1",
            params![checkpoint.sequence, checkpoint.digest])?;
        if checkpoint.sequence >= target {
            tx.execute("UPDATE relay_peer_checkpoint SET target_sequence = ?1, target_digest = ?2 WHERE singleton = 1",
                params![checkpoint.sequence, checkpoint.digest])?;
        }
        Ok(true)
    })
}

pub(super) fn installed_checkpoint(
    directory: &Path,
    enrollment: &EnrollmentRequest,
) -> Result<RelayRoutingCheckpoint> {
    let initial = RelayRoutingCheckpoint { sequence: 0, digest: enrollment.account.clone() };
    let Some(mut connection) = open_settings(directory)? else { return Ok(initial); };
    let tx = connection.transaction()?;
    read_intent(&tx, enrollment)?;
    let exists: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema
        WHERE name = 'relay_peer_checkpoint' AND type = 'table')", [], |row| row.get(0))?;
    if !exists { return Ok(initial); }
    Ok(tx.query_row("SELECT sequence, digest FROM relay_peer_checkpoint WHERE singleton = 1", [],
        |row| Ok(RelayRoutingCheckpoint { sequence: row.get(0)?, digest: row.get(1)? }))
        .optional()?.unwrap_or(initial))
}

/// Returns a canonical client pin only after this server has caught up to its signed membership head.
pub fn approved_client_pin(directory: &Path, endpoint: &[u8; 32]) -> Result<Option<[u8; 32]>> {
    validate_state_directory(directory)?;
    let (_, enrollment, _) = saved_server(directory)?;
    let authority = provisioned_genesis(directory, &enrollment.account)?
        .authority
        .key()?;
    let Some(mut connection) = open_settings(directory)? else {
        return Ok(None);
    };
    let tx = connection.transaction()?;
    read_intent(&tx, &enrollment)?;
    let Some(selected) = selected_receipt(&tx)? else {
        return Ok(None);
    };
    RelayLocation::verify(&selected, &enrollment.account, &authority)?;
    if !tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE name = 'relay_peer_checkpoint' AND type = 'table')", [],
        |row| row.get::<_, bool>(0))? { return Ok(None); }
    let key: Option<Vec<u8>> = tx.query_row("SELECT key FROM relay_peer_pins JOIN relay_peer_checkpoint
        ON singleton = 1 WHERE sequence = target_sequence AND digest = target_digest AND server_removed = 0
        AND location_digest = ?1 AND id = ?2", params![selected.digest::<RelayLocation>()?, hex::encode(endpoint)],
        |row| row.get(0)).optional()?;
    key.map(|bytes| {
        let key: [u8; 32] = bytes.try_into().map_err(|_| Error::InvalidArtifact)?;
        VerifyingKey::from_bytes(&key).map_err(|_| Error::InvalidArtifact)?;
        Ok(key)
    })
    .transpose()
}

fn store_pin(tx: &rusqlite::Transaction<'_>, identity: &SigningIdentity) -> Result<()> {
    tx.execute(
        "INSERT INTO relay_peer_pins (id, key) VALUES (?1, ?2)",
        params![identity.id()?, identity.key()?.as_bytes().as_slice()],
    )?;
    Ok(())
}
