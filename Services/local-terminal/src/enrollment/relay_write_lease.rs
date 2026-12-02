use super::relay_lease_clock::LeaseClock;
use super::statements::{decode, valid_id, Statement};
use super::{Error, MoveDestinationPin, RelayLocation, Result, Signed, SigningIdentity};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::SigningKey;
use rand::{rngs::OsRng, RngCore};
use rusqlite::{params, OptionalExtension, Transaction};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::io::Read;
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_WIRE_INTEGER: i64 = 9_007_199_254_740_991;
pub(super) const LEASE_PROTOCOL: i64 = 1;
const OFFER_LIFETIME_MS: i64 = 60_000;
const LEASE_LIFETIME_MS: i64 = 600_000;
pub(super) const WAIT_MARGIN_MS: i64 = 60_000;

pub(super) const SCHEMA: &str = "
    CREATE TABLE IF NOT EXISTS relay_write_lease_clock (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        observed_ms INTEGER NOT NULL
    ) STRICT;
    INSERT OR IGNORE INTO relay_write_lease_clock VALUES (1, 0);
    CREATE TABLE IF NOT EXISTS relay_write_leases (
        location_sequence INTEGER PRIMARY KEY,
        location_digest TEXT NOT NULL UNIQUE,
        worker_key BLOB NOT NULL,
        adoption_intent_digest TEXT NOT NULL,
        adoption_request BLOB NOT NULL,
        adoption_receipt BLOB,
        renewal INTEGER NOT NULL DEFAULT 0,
        highest_expires_at INTEGER NOT NULL DEFAULT 0,
        renewal_request_digest TEXT,
        lease BLOB,
        stop_request_digest TEXT,
        stop BLOB,
        stop_ticket BLOB,
        stop_destination BLOB,
        stop_boot_id TEXT,
        stop_elapsed_ms INTEGER
    ) STRICT;
    CREATE TABLE IF NOT EXISTS relay_write_lease_resumes (
        location_sequence INTEGER NOT NULL,
        stop_digest TEXT NOT NULL,
        stop_request_id TEXT NOT NULL,
        stop_request_digest TEXT NOT NULL,
        stop BLOB NOT NULL,
        stop_ticket BLOB NOT NULL,
        stop_destination BLOB NOT NULL,
        stop_boot_id TEXT NOT NULL,
        stop_elapsed_ms INTEGER NOT NULL,
        operation_id TEXT NOT NULL,
        resume_request_digest TEXT NOT NULL,
        resume BLOB NOT NULL,
        PRIMARY KEY (location_sequence, stop_digest),
        UNIQUE (location_sequence, stop_request_id),
        UNIQUE (location_sequence, operation_id)
    ) STRICT;
    CREATE TABLE IF NOT EXISTS relay_recovery_write_fences (
        stop_digest TEXT NOT NULL,
        ticket_digest TEXT NOT NULL,
        acceptance BLOB NOT NULL,
        receipt BLOB NOT NULL,
        PRIMARY KEY (stop_digest, ticket_digest)
    ) STRICT;
    CREATE TABLE IF NOT EXISTS relay_write_lease_adoption_refreshes (
        location_sequence INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        operation_id TEXT NOT NULL,
        request_digest TEXT NOT NULL,
        receipt BLOB NOT NULL,
        PRIMARY KEY (location_sequence, expires_at),
        UNIQUE (location_sequence, operation_id)
    ) STRICT;";

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseAdoptionIntent {
    pub account: String,
    pub actor: SigningIdentity,
    pub lease_protocol: i64,
    pub location_digest: String,
    pub location_sequence: i64,
    pub operation_id: String,
    pub relay_account_id: String,
    pub relay_origin: String,
    pub worker_signing_key: SigningIdentity,
}

impl Statement for RelayWriteLeaseAdoptionIntent {
    const PURPOSE: &'static str = "relay-write-lease-adoption-intent";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseAdoptionRefreshRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub location_digest: String,
    pub location_sequence: i64,
    pub operation_id: String,
    pub original_request_digest: String,
    pub previous_request_digest: String,
    pub relay_account_id: String,
    pub relay_origin: String,
}

impl Statement for RelayWriteLeaseAdoptionRefreshRequest {
    const PURPOSE: &'static str = "relay-write-lease-adoption-refresh-request";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseAdoptionRequest {
    pub account: String,
    pub challenge: String,
    pub expires_at: i64,
    pub lease_protocol: i64,
    pub location_digest: String,
    pub location_sequence: i64,
    pub relay_account_id: String,
    pub relay_origin: String,
}

impl Statement for RelayWriteLeaseAdoptionRequest {
    const PURPOSE: &'static str = "relay-write-lease-adoption-request";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseAdoption {
    pub account: String,
    pub adopted_at: i64,
    pub challenge: String,
    pub lease_protocol: i64,
    pub location_digest: String,
    pub location_sequence: i64,
    pub relay_account_id: String,
    pub relay_origin: String,
}

impl Statement for RelayWriteLeaseAdoption {
    const PURPOSE: &'static str = "relay-write-lease-adoption";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseOffer {
    pub account: String,
    pub challenge: String,
    pub expires_at: i64,
    pub issued_at: i64,
    pub lease_expires_at: i64,
    pub location_digest: String,
    pub location_sequence: i64,
    pub relay_account_id: String,
    pub relay_origin: String,
}

impl Statement for RelayWriteLeaseOffer {
    const PURPOSE: &'static str = "relay-write-lease-offer";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub offer_digest: String,
    pub operation_id: String,
    pub renewal: i64,
}

impl Statement for RelayWriteLeaseRequest {
    const PURPOSE: &'static str = "relay-write-lease-request";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLease {
    pub account: String,
    pub expires_at: i64,
    pub location_digest: String,
    pub location_sequence: i64,
    pub offer_digest: String,
    pub relay_account_id: String,
    pub relay_origin: String,
    pub renewal: i64,
}

impl Statement for RelayWriteLease {
    const PURPOSE: &'static str = "relay-write-lease";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseStatusRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub location_digest: String,
    pub location_sequence: i64,
    pub relay_account_id: String,
    pub relay_origin: String,
}

impl Statement for RelayWriteLeaseStatusRequest {
    const PURPOSE: &'static str = "relay-write-lease-status-request";
}

#[derive(Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RelayWriteLeaseStatus {
    pub adoption_request: Option<Signed>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub adoption_refresh: Option<Signed>,
    pub adoption_receipt: Option<Signed>,
    pub highest_expires_at: i64,
    pub lease: Option<Signed>,
    pub renewal: i64,
    pub stop: Option<Signed>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wait: Option<RelayWriteLeaseWait>,
}

/// Diagnostic only. Elapsed minimums are not authority to fence or move.
#[derive(Debug, Eq, PartialEq, Serialize)]
#[serde(tag = "state", rename_all = "kebab-case")]
pub enum RelayWriteLeaseWait {
    Waiting {
        #[serde(rename = "remainingMs")]
        remaining_ms: u64,
    },
    MinimumElapsed,
    ClockUnavailable,
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseStopRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub location_digest: String,
    pub location_sequence: i64,
    pub relay_account_id: String,
    pub relay_origin: String,
    pub request_id: String,
    pub ticket_digest: String,
}

impl Statement for RelayWriteLeaseStopRequest {
    const PURPOSE: &'static str = "relay-write-lease-stop-request";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseStop {
    pub account: String,
    pub deadline: i64,
    pub location_digest: String,
    pub location_sequence: i64,
    pub relay_account_id: String,
    pub relay_origin: String,
    pub request_id: String,
    pub stopped_at: i64,
    pub ticket_digest: String,
}

impl Statement for RelayWriteLeaseStop {
    const PURPOSE: &'static str = "relay-write-lease-stop";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseRecoveryTicketRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub stop_digest: String,
    pub ticket_digest: String,
}

impl Statement for RelayWriteLeaseRecoveryTicketRequest {
    const PURPOSE: &'static str = "relay-write-lease-recovery-ticket-request";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseResumeRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub location_digest: String,
    pub operation_id: String,
    pub stop_digest: String,
}

impl Statement for RelayWriteLeaseResumeRequest {
    const PURPOSE: &'static str = "relay-write-lease-resume-request";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayWriteLeaseResume {
    pub account: String,
    pub location_digest: String,
    pub operation_id: String,
    pub resumed_at: i64,
    pub stop_digest: String,
}

impl Statement for RelayWriteLeaseResume {
    const PURPOSE: &'static str = "relay-write-lease-resume";
}

pub(super) struct Scope {
    pub location: RelayLocation,
    pub digest: String,
}

impl Scope {
    pub(super) fn new(location: RelayLocation, receipt: &Signed) -> Result<Self> {
        Ok(Self {
            location,
            digest: receipt.digest::<RelayLocation>()?,
        })
    }

    fn matches(
        &self,
        account: &str,
        digest: &str,
        sequence: i64,
        relay_account_id: &str,
        origin: &str,
    ) -> bool {
        self.location.account == account
            && self.digest == digest
            && self.location.sequence == sequence
            && self.location.relay_account_id == relay_account_id
            && self.location.relay_origin == origin
    }
}

struct State {
    digest: String,
    worker_key: SigningIdentity,
    adoption_intent_digest: String,
    adoption_request: Signed,
    adoption_receipt: Option<Signed>,
    renewal: i64,
    highest_expires_at: i64,
    renewal_request_digest: Option<String>,
    lease: Option<Signed>,
    stop_request_digest: Option<String>,
    stop: Option<Signed>,
}

fn encode(value: &impl Serialize) -> Result<Vec<u8>> {
    serde_json::to_vec(value).map_err(|_| Error::InvalidArtifact)
}

fn unpack<T: DeserializeOwned>(bytes: &[u8]) -> Result<T> {
    serde_json::from_slice(bytes).map_err(|_| Error::InvalidArtifact)
}

fn state(tx: &Transaction, scope: &Scope) -> Result<Option<State>> {
    let read = tx.prepare("SELECT location_digest, worker_key, adoption_intent_digest, adoption_request, adoption_receipt,
        renewal, highest_expires_at, renewal_request_digest, lease, stop_request_digest, stop
        FROM relay_write_leases WHERE location_sequence = ?1")?
        .query_row([scope.location.sequence], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, Vec<u8>>(1)?, row.get(2)?, row.get::<_, Vec<u8>>(3)?,
                row.get::<_, Option<Vec<u8>>>(4)?, row.get(5)?, row.get(6)?, row.get(7)?, row.get::<_, Option<Vec<u8>>>(8)?,
                row.get(9)?, row.get::<_, Option<Vec<u8>>>(10)?))
        }).optional()?;
    let Some((
        digest,
        worker,
        adoption_intent_digest,
        adoption,
        adopted,
        renewal,
        highest_expires_at,
        renewal_request_digest,
        lease,
        stop_request_digest,
        stop,
    )) = read
    else {
        return Ok(None);
    };
    if digest != scope.digest {
        return Err(Error::InvalidArtifact);
    }
    Ok(Some(State {
        digest,
        worker_key: unpack(&worker)?,
        adoption_intent_digest,
        adoption_request: unpack(&adoption)?,
        adoption_receipt: adopted.as_deref().map(unpack).transpose()?,
        renewal,
        highest_expires_at,
        renewal_request_digest,
        lease: lease.as_deref().map(unpack).transpose()?,
        stop_request_digest,
        stop: stop.as_deref().map(unpack).transpose()?,
    }))
}

pub(super) fn checked_wall_clock_ms(tx: &Transaction) -> Result<i64> {
    let now = i64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| Error::Clock)?
            .as_millis(),
    )
    .map_err(|_| Error::Clock)?;
    if !(1..=MAX_WIRE_INTEGER).contains(&now) {
        return Err(Error::Clock);
    }
    let saved: i64 = tx.query_row(
        "SELECT observed_ms FROM relay_write_lease_clock WHERE singleton = 1",
        [],
        |row| row.get(0),
    )?;
    if now < saved {
        return Err(Error::Clock);
    }
    Ok(now)
}

pub(super) fn clock_ms(tx: &Transaction) -> Result<i64> {
    let now = checked_wall_clock_ms(tx)?;
    tx.execute(
        "UPDATE relay_write_lease_clock SET observed_ms = ?1 WHERE singleton = 1",
        [now],
    )?;
    Ok(now)
}

pub(super) fn validate_adoption_intent(
    scope: &Scope,
    intent: &RelayWriteLeaseAdoptionIntent,
) -> Result<()> {
    if !scope.matches(
        &intent.account,
        &intent.location_digest,
        intent.location_sequence,
        &intent.relay_account_id,
        &intent.relay_origin,
    ) || intent.lease_protocol != LEASE_PROTOCOL
        || !valid_id(&intent.operation_id, 32)
    {
        return Err(Error::InvalidArtifact);
    }
    intent.worker_signing_key.key()?;
    Ok(())
}

pub(super) fn published_worker_key(origin: &str) -> Result<SigningIdentity> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields, rename_all = "camelCase")]
    struct PublishedIdentity {
        origin: String,
        signing_key: SigningIdentity,
    }

    const MAX_RESPONSE: u64 = 2048;
    let url = format!("{origin}/v1/move-identity");
    let response = super::relay_delivery::client()
        .build()
        .and_then(|client| client.get(&url).header("Accept", "application/json").send())
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    if response.status() != reqwest::StatusCode::OK || response.url().as_str() != url {
        return Err(Error::InvalidRelayResponse);
    }
    let mut bytes = Vec::new();
    response
        .take(MAX_RESPONSE + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    if bytes.len() as u64 > MAX_RESPONSE {
        return Err(Error::InvalidRelayResponse);
    }
    let identity: PublishedIdentity =
        serde_json::from_slice(&bytes).map_err(|_| Error::InvalidRelayResponse)?;
    if identity.origin != origin || identity.signing_key.key().is_err() {
        return Err(Error::InvalidRelayResponse);
    }
    Ok(identity.signing_key)
}

pub(super) fn begin_adoption(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    intent: &RelayWriteLeaseAdoptionIntent,
    digest: String,
    published_key: &SigningIdentity,
) -> Result<Signed> {
    validate_adoption_intent(scope, intent)?;
    if &intent.worker_signing_key != published_key {
        return Err(Error::IdentityConflict);
    }
    if let Some(existing) = state(tx, scope)? {
        if existing.worker_key != intent.worker_signing_key
            || existing.adoption_intent_digest != digest
        {
            return Err(Error::IdentityConflict);
        }
        return Ok(existing.adoption_request);
    }
    let now = clock_ms(tx)?;
    let limit = now
        .checked_add(OFFER_LIFETIME_MS)
        .filter(|limit| *limit <= MAX_WIRE_INTEGER)
        .ok_or(Error::Clock)?;
    let mut challenge = [0_u8; 32];
    OsRng.fill_bytes(&mut challenge);
    let location = &scope.location;
    let request = Signed::sign(
        signer,
        &RelayWriteLeaseAdoptionRequest {
            account: location.account.clone(),
            challenge: URL_SAFE_NO_PAD.encode(challenge),
            expires_at: limit,
            lease_protocol: LEASE_PROTOCOL,
            location_digest: scope.digest.clone(),
            location_sequence: location.sequence,
            relay_account_id: location.relay_account_id.clone(),
            relay_origin: location.relay_origin.clone(),
        },
    )?;
    tx.execute("INSERT INTO relay_write_leases(location_sequence, location_digest, worker_key, adoption_intent_digest, adoption_request)
        VALUES (?1, ?2, ?3, ?4, ?5)",
        params![location.sequence, scope.digest, encode(&intent.worker_signing_key)?, digest, encode(&request)?])?;
    Ok(request)
}

fn latest_adoption_refresh(tx: &Transaction, scope: &Scope) -> Result<Option<Signed>> {
    let bytes: Option<Vec<u8>> = tx
        .query_row(
            "SELECT receipt FROM relay_write_lease_adoption_refreshes
         WHERE location_sequence = ?1 ORDER BY expires_at DESC LIMIT 1",
            [scope.location.sequence],
            |row| row.get(0),
        )
        .optional()?;
    bytes.as_deref().map(unpack).transpose()
}

pub(super) fn refresh_adoption(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    request: &RelayWriteLeaseAdoptionRefreshRequest,
    digest: String,
    clock: impl FnOnce() -> Result<i64>,
) -> Result<Signed> {
    if !scope.matches(
        &request.account,
        &request.location_digest,
        request.location_sequence,
        &request.relay_account_id,
        &request.relay_origin,
    ) || !valid_id(&request.operation_id, 32)
        || !valid_id(&request.original_request_digest, 64)
        || !valid_id(&request.previous_request_digest, 64)
    {
        return Err(Error::InvalidArtifact);
    }
    let row = state(tx, scope)?.ok_or(Error::InvalidArtifact)?;
    if row.adoption_receipt.is_some()
        || row.stop.is_some()
        || row
            .adoption_request
            .digest::<RelayWriteLeaseAdoptionRequest>()?
            != request.original_request_digest
    {
        return Err(Error::IdentityConflict);
    }
    let replay: Option<(String, Vec<u8>)> = tx
        .query_row(
            "SELECT request_digest, receipt FROM relay_write_lease_adoption_refreshes
         WHERE location_sequence = ?1 AND operation_id = ?2",
            params![scope.location.sequence, request.operation_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    if let Some((prior_digest, saved)) = replay {
        if prior_digest != digest {
            return Err(Error::IdentityConflict);
        }
        return unpack(&saved);
    }
    let previous = latest_adoption_refresh(tx, scope)?.unwrap_or(row.adoption_request);
    if previous.digest::<RelayWriteLeaseAdoptionRequest>()? != request.previous_request_digest {
        return Err(Error::IdentityConflict);
    }
    let mut refreshed: RelayWriteLeaseAdoptionRequest = previous.verify(&signer.verifying_key())?;
    let now = clock()?;
    if now < refreshed.expires_at {
        return Err(Error::IdentityConflict);
    }
    refreshed.expires_at = now
        .checked_add(OFFER_LIFETIME_MS)
        .filter(|limit| *limit <= MAX_WIRE_INTEGER)
        .ok_or(Error::Clock)?;
    let signed = Signed::sign(signer, &refreshed)?;
    tx.execute(
        "INSERT INTO relay_write_lease_adoption_refreshes
         (location_sequence, expires_at, operation_id, request_digest, receipt) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![scope.location.sequence, refreshed.expires_at, request.operation_id, digest, encode(&signed)?],
    )?;
    Ok(signed)
}

fn adopted_in_issued_window(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    original: &RelayWriteLeaseAdoptionRequest,
    adopted_at: i64,
) -> Result<bool> {
    if ((original.expires_at - OFFER_LIFETIME_MS)..original.expires_at).contains(&adopted_at) {
        return Ok(true);
    }
    let receipt: Option<Vec<u8>> = tx
        .query_row(
            "SELECT receipt FROM relay_write_lease_adoption_refreshes
         WHERE location_sequence = ?1 AND expires_at > ?2 AND expires_at - ?3 <= ?2",
            params![scope.location.sequence, adopted_at, OFFER_LIFETIME_MS],
            |row| row.get(0),
        )
        .optional()?;
    let Some(receipt) = receipt else {
        return Ok(false);
    };
    let mut interval: RelayWriteLeaseAdoptionRequest =
        unpack::<Signed>(&receipt)?.verify(&signer.verifying_key())?;
    if interval.expires_at <= original.expires_at
        || !((interval.expires_at - OFFER_LIFETIME_MS)..interval.expires_at).contains(&adopted_at)
    {
        return Ok(false);
    }
    interval.expires_at = original.expires_at;
    Ok(&interval == original)
}

pub(super) fn record_adoption(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    signed: &Signed,
) -> Result<Signed> {
    let row = state(tx, scope)?.ok_or(Error::InvalidArtifact)?;
    let receipt: RelayWriteLeaseAdoption = signed.verify(&row.worker_key.key()?)?;
    let pending: RelayWriteLeaseAdoptionRequest =
        row.adoption_request.verify(&signer.verifying_key())?;
    if !scope.matches(
        &receipt.account,
        &receipt.location_digest,
        receipt.location_sequence,
        &receipt.relay_account_id,
        &receipt.relay_origin,
    ) || receipt.lease_protocol != LEASE_PROTOCOL
        || receipt.challenge != pending.challenge
        || !adopted_in_issued_window(tx, scope, signer, &pending, receipt.adopted_at)?
    {
        return Err(Error::InvalidArtifact);
    }
    if let Some(adopted) = row.adoption_receipt {
        return if &adopted == signed {
            Ok(adopted)
        } else {
            Err(Error::IdentityConflict)
        };
    }
    tx.execute(
        "UPDATE relay_write_leases SET adoption_receipt = ?1 WHERE location_sequence = ?2",
        params![encode(signed)?, scope.location.sequence],
    )?;
    Ok(signed.clone())
}

pub(super) fn issue_lease(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    request: &RelayWriteLeaseRequest,
    request_digest: String,
    signed_offer: &Signed,
) -> Result<Signed> {
    let row = state(tx, scope)?.ok_or(Error::InvalidArtifact)?;
    if row.adoption_receipt.is_none()
        || request.account != scope.location.account
        || !valid_id(&request.operation_id, 32)
        || !(1..=MAX_WIRE_INTEGER).contains(&request.renewal)
    {
        return Err(Error::InvalidArtifact);
    }
    let offer: RelayWriteLeaseOffer = signed_offer.verify(&row.worker_key.key()?)?;
    let digest = signed_offer.digest::<RelayWriteLeaseOffer>()?;
    if request.offer_digest != digest
        || !scope.matches(
            &offer.account,
            &offer.location_digest,
            offer.location_sequence,
            &offer.relay_account_id,
            &offer.relay_origin,
        )
        || decode::<32>(&offer.challenge).is_err()
    {
        return Err(Error::InvalidArtifact);
    }
    if request.renewal == row.renewal
        && row.renewal_request_digest.as_deref() == Some(request_digest.as_str())
    {
        return row.lease.ok_or(Error::InvalidArtifact);
    }
    if row.stop.is_some() || row.renewal.checked_add(1) != Some(request.renewal) {
        return Err(Error::IdentityConflict);
    }
    let now = clock_ms(tx)?;
    if !(1..=now).contains(&offer.issued_at)
        || offer.expires_at <= now
        || offer.issued_at.checked_add(OFFER_LIFETIME_MS) != Some(offer.expires_at)
        || offer.issued_at.checked_add(LEASE_LIFETIME_MS) != Some(offer.lease_expires_at)
        || offer.lease_expires_at > MAX_WIRE_INTEGER
        || offer.lease_expires_at <= row.highest_expires_at
    {
        return Err(Error::InvalidArtifact);
    }
    let location = &scope.location;
    let lease = Signed::sign(
        signer,
        &RelayWriteLease {
            account: location.account.clone(),
            expires_at: offer.lease_expires_at,
            location_digest: row.digest,
            location_sequence: location.sequence,
            offer_digest: digest,
            relay_account_id: location.relay_account_id.clone(),
            relay_origin: location.relay_origin.clone(),
            renewal: request.renewal,
        },
    )?;
    let updated = tx.execute("UPDATE relay_write_leases SET renewal = ?1, highest_expires_at = ?2, renewal_request_digest = ?3, lease = ?4
        WHERE location_sequence = ?5 AND stop IS NULL",
        params![request.renewal, offer.lease_expires_at, request_digest, encode(&lease)?, location.sequence])?;
    if updated != 1 {
        return Err(Error::IdentityConflict);
    }
    Ok(lease)
}

pub(super) fn status(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    request: &RelayWriteLeaseStatusRequest,
) -> Result<RelayWriteLeaseStatus> {
    if !scope.matches(
        &request.account,
        &request.location_digest,
        request.location_sequence,
        &request.relay_account_id,
        &request.relay_origin,
    ) {
        return Err(Error::InvalidArtifact);
    }
    Ok(match state(tx, scope)? {
        Some(row) => {
            let wait = row
                .stop
                .as_ref()
                .map(|stop| stop_wait(tx, scope, signer, &row, stop))
                .transpose()?;
            RelayWriteLeaseStatus {
                adoption_request: Some(row.adoption_request),
                adoption_refresh: latest_adoption_refresh(tx, scope)?,
                adoption_receipt: row.adoption_receipt,
                highest_expires_at: row.highest_expires_at,
                lease: row.lease,
                renewal: row.renewal,
                stop: row.stop,
                wait,
            }
        }
        None => RelayWriteLeaseStatus {
            adoption_request: None,
            adoption_refresh: None,
            adoption_receipt: None,
            highest_expires_at: 0,
            lease: None,
            renewal: 0,
            stop: None,
            wait: None,
        },
    })
}

fn verified_stop(
    scope: &Scope,
    signer: &SigningKey,
    row: &State,
    signed: &Signed,
) -> Result<RelayWriteLeaseStop> {
    let stop: RelayWriteLeaseStop = signed.verify(&signer.verifying_key())?;
    if row.adoption_receipt.is_none()
        || stop.deadline != row.highest_expires_at
        || !scope.matches(
            &stop.account,
            &stop.location_digest,
            stop.location_sequence,
            &stop.relay_account_id,
            &stop.relay_origin,
        )
    {
        return Err(Error::InvalidArtifact);
    }
    Ok(stop)
}

pub(super) fn recovery_destination(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    stop_digest: &str,
) -> Result<(RelayWriteLeaseStop, MoveDestinationPin)> {
    let row = state(tx, scope)?.ok_or(Error::InvalidArtifact)?;
    let stop = row.stop.as_ref().ok_or(Error::InvalidArtifact)?;
    let verified = verified_stop(scope, signer, &row, stop)?;
    if stop.digest::<RelayWriteLeaseStop>()? != stop_digest {
        return Err(Error::InvalidArtifact);
    }
    let destination: Vec<u8> = tx.query_row(
        "SELECT stop_destination FROM relay_write_leases WHERE location_sequence = ?1",
        [scope.location.sequence],
        |row| row.get(0),
    )?;
    Ok((verified, unpack(&destination)?))
}

fn stop_wait(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    row: &State,
    signed: &Signed,
) -> Result<RelayWriteLeaseWait> {
    stop_wait_with_clock(tx, scope, signer, row, signed, LeaseClock::current)
}

fn stop_wait_with_clock(
    tx: &Transaction, scope: &Scope, signer: &SigningKey, row: &State, signed: &Signed,
    clock: impl FnOnce() -> Result<LeaseClock>,
) -> Result<RelayWriteLeaseWait> {
    let stop = verified_stop(scope, signer, row, signed)?;
    let (boot_id, elapsed_ms): (String, i64) = tx.query_row(
        "SELECT stop_boot_id, stop_elapsed_ms FROM relay_write_leases WHERE location_sequence = ?1",
        [scope.location.sequence],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    let Ok(elapsed_ms) = u64::try_from(elapsed_ms) else {
        return Ok(RelayWriteLeaseWait::ClockUnavailable);
    };
    Ok(wait_status(&stop, &boot_id, elapsed_ms, || {
        Ok((checked_wall_clock_ms(tx)?, clock()?))
    }))
}

pub(super) fn recovery_fence_adoption(
    tx: &Transaction, scope: &Scope, signer: &SigningKey, stop_digest: &str,
    clock: impl FnOnce() -> Result<LeaseClock>,
) -> Result<String> {
    let row = state(tx, scope)?.ok_or(Error::InvalidArtifact)?;
    let stop = row.stop.as_ref().ok_or(Error::InvalidArtifact)?;
    if stop.digest::<RelayWriteLeaseStop>()? != stop_digest {
        return Err(Error::InvalidArtifact);
    }
    let adopted = row.adoption_receipt.as_ref().ok_or(Error::InvalidArtifact)?;
    let receipt: RelayWriteLeaseAdoption = adopted.verify(&row.worker_key.key()?)?;
    if receipt.lease_protocol != LEASE_PROTOCOL || !scope.matches(&receipt.account, &receipt.location_digest,
        receipt.location_sequence, &receipt.relay_account_id, &receipt.relay_origin) {
        return Err(Error::InvalidArtifact);
    }
    match stop_wait_with_clock(tx, scope, signer, &row, stop, clock)? {
        RelayWriteLeaseWait::MinimumElapsed => adopted.digest::<RelayWriteLeaseAdoption>(),
        RelayWriteLeaseWait::Waiting { .. } => Err(Error::RelayRecoveryWaitIncomplete),
        RelayWriteLeaseWait::ClockUnavailable => Err(Error::Clock),
    }
}

fn wait_status(
    stop: &RelayWriteLeaseStop,
    boot_id: &str,
    elapsed_at_stop: u64,
    sample: impl FnOnce() -> Result<(i64, LeaseClock)>,
) -> RelayWriteLeaseWait {
    let Ok((now, clock)) = sample() else {
        return RelayWriteLeaseWait::ClockUnavailable;
    };
    let boot_start = if clock.boot_id == boot_id {
        elapsed_at_stop
    } else {
        0
    };
    let Some(elapsed) = clock.elapsed_ms.checked_sub(boot_start) else {
        return RelayWriteLeaseWait::ClockUnavailable;
    };
    if now < stop.stopped_at || boot_id.is_empty() || clock.boot_id.is_empty() {
        return RelayWriteLeaseWait::ClockUnavailable;
    }
    let Some(wall_floor) = stop
        .deadline
        .max(stop.stopped_at)
        .checked_add(WAIT_MARGIN_MS + 1)
    else {
        return RelayWriteLeaseWait::ClockUnavailable;
    };
    let wall_remaining = u64::try_from(wall_floor.saturating_sub(now)).unwrap_or(0);
    let monotonic_remaining = ((LEASE_LIFETIME_MS + WAIT_MARGIN_MS) as u64).saturating_sub(elapsed);
    match wall_remaining.max(monotonic_remaining) {
        0 => RelayWriteLeaseWait::MinimumElapsed,
        remaining_ms => RelayWriteLeaseWait::Waiting { remaining_ms },
    }
}

pub(super) fn resume(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    request: &RelayWriteLeaseResumeRequest,
    digest: String,
) -> Result<Signed> {
    let location = &scope.location;
    if request.account != location.account
        || request.location_digest != scope.digest
        || !valid_id(&request.operation_id, 32)
        || !valid_id(&request.stop_digest, 64)
    {
        return Err(Error::InvalidArtifact);
    }
    let prior: Option<(String, Vec<u8>)> = tx
        .query_row(
            "SELECT resume_request_digest, resume FROM relay_write_lease_resumes
         WHERE location_sequence = ?1 AND (operation_id = ?2 OR stop_digest = ?3)",
            params![location.sequence, request.operation_id, request.stop_digest],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    if let Some((recorded_digest, recorded)) = prior {
        if recorded_digest != digest {
            return Err(Error::IdentityConflict);
        }
        let signed: Signed = unpack(&recorded)?;
        let resumed: RelayWriteLeaseResume = signed.verify(&signer.verifying_key())?;
        if resumed.account != request.account
            || resumed.location_digest != request.location_digest
            || resumed.operation_id != request.operation_id
            || resumed.stop_digest != request.stop_digest
        {
            return Err(Error::InvalidArtifact);
        }
        return Ok(signed);
    }
    let row = state(tx, scope)?.ok_or(Error::IdentityConflict)?;
    let active = row.stop.as_ref().ok_or(Error::IdentityConflict)?;
    let stop = verified_stop(scope, signer, &row, active)?;
    if active.digest::<RelayWriteLeaseStop>()? != request.stop_digest {
        return Err(Error::IdentityConflict);
    }
    let resumed_at = clock_ms(tx)?;
    let signed = Signed::sign(
        signer,
        &RelayWriteLeaseResume {
            account: location.account.clone(),
            location_digest: scope.digest.clone(),
            operation_id: request.operation_id.clone(),
            resumed_at,
            stop_digest: request.stop_digest.clone(),
        },
    )?;
    tx.execute(
        "INSERT INTO relay_write_lease_resumes (location_sequence, stop_digest, stop_request_id,
             stop_request_digest, stop, stop_ticket, stop_destination, stop_boot_id, stop_elapsed_ms,
             operation_id, resume_request_digest, resume)
         SELECT location_sequence, ?1, ?2, stop_request_digest, stop, stop_ticket, stop_destination,
             stop_boot_id, stop_elapsed_ms, ?3, ?4, ?5 FROM relay_write_leases
         WHERE location_sequence = ?6",
        params![request.stop_digest, stop.request_id, request.operation_id, digest, encode(&signed)?, location.sequence],
    )?;
    tx.execute(
        "UPDATE relay_write_leases SET stop_request_digest = NULL, stop = NULL, stop_ticket = NULL,
             stop_destination = NULL, stop_boot_id = NULL, stop_elapsed_ms = NULL
         WHERE location_sequence = ?1",
        [location.sequence],
    )?;
    Ok(signed)
}

pub(super) fn replay_stop(
    tx: &Transaction,
    scope: &Scope,
    request: &RelayWriteLeaseStopRequest,
    digest: &str,
    ticket: &Signed,
    destination: &MoveDestinationPin,
) -> Result<Option<Signed>> {
    if !scope.matches(
        &request.account,
        &request.location_digest,
        request.location_sequence,
        &request.relay_account_id,
        &request.relay_origin,
    ) || !valid_id(&request.request_id, 64)
        || !valid_id(&request.ticket_digest, 64)
    {
        return Err(Error::InvalidArtifact);
    }
    let row = state(tx, scope)?
        .filter(|row| row.adoption_receipt.is_some())
        .ok_or(Error::InvalidArtifact)?;
    match row.stop {
        Some(stop) if row.stop_request_digest.as_deref() == Some(digest) => {
            let (saved_ticket, saved_destination): (Vec<u8>, Vec<u8>) = tx.query_row(
                "SELECT stop_ticket, stop_destination FROM relay_write_leases WHERE location_sequence = ?1",
                [scope.location.sequence],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            let saved_ticket = unpack::<Signed>(&saved_ticket)?;
            let saved_destination = unpack::<MoveDestinationPin>(&saved_destination)?;
            if &saved_ticket != ticket || &saved_destination != destination {
                return Err(Error::IdentityConflict);
            }
            Ok(Some(stop))
        }
        Some(_) => Err(Error::IdentityConflict),
        None => {
            let used = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM relay_write_lease_resumes
                 WHERE location_sequence = ?1 AND stop_request_id = ?2)",
                params![scope.location.sequence, request.request_id],
                |row| row.get::<_, bool>(0),
            )?;
            if used {
                Err(Error::IdentityConflict)
            } else {
                Ok(None)
            }
        }
    }
}

pub(super) fn stop(
    tx: &Transaction,
    scope: &Scope,
    signer: &SigningKey,
    request: &RelayWriteLeaseStopRequest,
    digest: String,
    now: i64,
    ticket: &Signed,
    destination: &MoveDestinationPin,
) -> Result<Signed> {
    let row = state(tx, scope)?.ok_or(Error::InvalidArtifact)?;
    let clock = LeaseClock::current()?;
    let elapsed_ms = i64::try_from(clock.elapsed_ms).map_err(|_| Error::Clock)?;
    let location = &scope.location;
    let stop = Signed::sign(
        signer,
        &RelayWriteLeaseStop {
            account: location.account.clone(),
            deadline: row.highest_expires_at,
            location_digest: scope.digest.clone(),
            location_sequence: location.sequence,
            relay_account_id: location.relay_account_id.clone(),
            relay_origin: location.relay_origin.clone(),
            request_id: request.request_id.clone(),
            stopped_at: now,
            ticket_digest: request.ticket_digest.clone(),
        },
    )?;
    let updated = tx.execute("UPDATE relay_write_leases SET stop_request_digest = ?1, stop = ?2, stop_boot_id = ?3, stop_elapsed_ms = ?4,
        stop_ticket = ?5, stop_destination = ?6 WHERE location_sequence = ?7 AND stop IS NULL",
        params![digest, encode(&stop)?, clock.boot_id, elapsed_ms, encode(ticket)?, encode(destination)?, location.sequence])?;
    if updated != 1 {
        return Err(Error::IdentityConflict);
    }
    Ok(stop)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refresh_keeps_original_challenge_and_witnesses_each_issued_window() {
        use super::super::relay_lease_witness::LeaseWitness;
        use rusqlite::{Connection, TransactionBehavior};

        let temporary = tempfile::tempdir().unwrap();
        let directory = temporary.path().join("authority");
        super::super::storage::prepare_state_directory(&directory).unwrap();
        let witness = LeaseWitness::new(&directory);
        let mut db = Connection::open_in_memory().unwrap();
        db.execute_batch(SCHEMA).unwrap();
        db.execute_batch(
            "CREATE TABLE relay_locations (sequence INTEGER PRIMARY KEY, receipt BLOB NOT NULL) STRICT;",
        ).unwrap();
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .unwrap();
        let signer = SigningKey::from_bytes(&[11; 32]);
        let worker = SigningKey::from_bytes(&[12; 32]);
        let actor = SigningIdentity::from_key(&signer);
        let key = SigningIdentity::from_key(&worker);
        let account = "a".repeat(64);
        let relay_account_id = "e5c488c8-090c-4e9d-aedd-65c1ad59fba9".to_string();
        let relay_origin = "https://relay.example.com".to_string();
        let location = RelayLocation {
            account: account.clone(),
            sequence: 0,
            previous: account.clone(),
            relay_origin: relay_origin.clone(),
            relay_account_id: relay_account_id.clone(),
        };
        let signed_location = Signed::sign(&signer, &location).unwrap();
        let scope = Scope::new(location, &signed_location).unwrap();
        let intent = RelayWriteLeaseAdoptionIntent {
            account: account.clone(),
            actor: actor.clone(),
            lease_protocol: 1,
            location_digest: scope.digest.clone(),
            location_sequence: 0,
            operation_id: "a".repeat(32),
            relay_account_id: relay_account_id.clone(),
            relay_origin: relay_origin.clone(),
            worker_signing_key: key.clone(),
        };
        let original =
            begin_adoption(&tx, &scope, &signer, &intent, "intent".into(), &key).unwrap();
        let adoption: RelayWriteLeaseAdoptionRequest =
            original.verify(&signer.verifying_key()).unwrap();
        let original_digest = original.digest::<RelayWriteLeaseAdoptionRequest>().unwrap();
        witness.publish(&tx, &account, &signer, None).unwrap();
        tx.commit().unwrap();

        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .unwrap();
        let previous = witness.check(&tx, &account, &signer).unwrap();
        let mut request = RelayWriteLeaseAdoptionRefreshRequest {
            account: account.clone(),
            actor: actor.clone(),
            location_digest: scope.digest.clone(),
            location_sequence: 0,
            operation_id: "b".repeat(32),
            original_request_digest: original_digest.clone(),
            previous_request_digest: original_digest,
            relay_account_id: relay_account_id.clone(),
            relay_origin: relay_origin.clone(),
        };
        let initial =
            |now| refresh_adoption(&tx, &scope, &signer, &request, "first".into(), || Ok(now));
        assert!(matches!(
            initial(adoption.expires_at - 1),
            Err(Error::IdentityConflict)
        ));
        let first_start = adoption.expires_at + 10;
        let first = initial(first_start).unwrap();
        assert_eq!(initial(adoption.expires_at).unwrap(), first);
        let first_expiry = first
            .read::<RelayWriteLeaseAdoptionRequest>()
            .unwrap()
            .expires_at;
        request.operation_id = "c".repeat(32);
        assert!(matches!(
            refresh_adoption(&tx, &scope, &signer, &request, "stale".into(), || Ok(
                first_expiry
            )),
            Err(Error::IdentityConflict)
        ));
        request.previous_request_digest = first.digest::<RelayWriteLeaseAdoptionRequest>().unwrap();
        let second = refresh_adoption(&tx, &scope, &signer, &request, "second".into(), || {
            Ok(first_expiry + 10)
        })
        .unwrap();
        let mut refreshed: RelayWriteLeaseAdoptionRequest =
            second.verify(&signer.verifying_key()).unwrap();
        assert_eq!(refreshed.expires_at, first_expiry + 10 + OFFER_LIFETIME_MS);
        refreshed.expires_at = adoption.expires_at;
        assert_eq!(refreshed, adoption);
        let status_request = RelayWriteLeaseStatusRequest {
            account: account.clone(),
            actor,
            location_digest: scope.digest.clone(),
            location_sequence: 0,
            relay_account_id,
            relay_origin,
        };
        let status = status(&tx, &scope, &signer, &status_request).unwrap();
        assert_eq!(status.adoption_request, Some(original));
        assert_eq!(status.adoption_refresh, Some(second));
        assert!(adopted_in_issued_window(&tx, &scope, &signer, &adoption, first_start).unwrap());
        assert!(!adopted_in_issued_window(
            &tx,
            &scope,
            &signer,
            &adoption,
            adoption.expires_at + 5
        )
        .unwrap());

        let worker_receipt = Signed::sign(
            &worker,
            &RelayWriteLeaseAdoption {
                account: account.clone(),
                adopted_at: adoption.expires_at - 1,
                challenge: adoption.challenge,
                lease_protocol: 1,
                location_digest: scope.digest.clone(),
                location_sequence: 0,
                relay_account_id: status_request.relay_account_id,
                relay_origin: status_request.relay_origin,
            },
        )
        .unwrap();
        assert_eq!(
            record_adoption(&tx, &scope, &signer, &worker_receipt).unwrap(),
            worker_receipt
        );
        assert!(matches!(
            refresh_adoption(&tx, &scope, &signer, &request, "second".into(), || Ok(
                first_expiry
            )),
            Err(Error::IdentityConflict)
        ));
        witness.publish(&tx, &account, &signer, previous).unwrap();
        tx.commit().unwrap();

        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .unwrap();
        assert!(witness.check(&tx, &account, &signer).unwrap().is_some());
        tx.execute("DELETE FROM relay_write_lease_adoption_refreshes", [])
            .unwrap();
        assert!(matches!(
            witness.check(&tx, &account, &signer),
            Err(Error::RelayLeaseWitness)
        ));
    }

    #[test]
    fn wait_requires_wall_and_monotonic_thresholds_across_boots() {
        let stop = RelayWriteLeaseStop {
            account: String::new(),
            deadline: 500_000,
            location_digest: String::new(),
            location_sequence: 0,
            relay_account_id: String::new(),
            relay_origin: String::new(),
            request_id: String::new(),
            stopped_at: 1_000,
            ticket_digest: String::new(),
        };
        let sample = |now, boot: &str, elapsed_ms| {
            wait_status(&stop, "old-boot", 2_000, || {
                Ok((
                    now,
                    LeaseClock {
                        boot_id: boot.into(),
                        elapsed_ms,
                    },
                ))
            })
        };
        assert_eq!(
            sample(2_000_000, "old-boot", 3_000),
            RelayWriteLeaseWait::Waiting {
                remaining_ms: 659_000
            }
        );
        assert_eq!(
            sample(560_000, "old-boot", 662_000),
            RelayWriteLeaseWait::Waiting { remaining_ms: 1 }
        );
        assert_eq!(
            sample(560_001, "old-boot", 662_000),
            RelayWriteLeaseWait::MinimumElapsed
        );
        assert_eq!(
            sample(2_000_000, "new-boot", 1),
            RelayWriteLeaseWait::Waiting {
                remaining_ms: 659_999
            }
        );
        assert_eq!(
            sample(2_000_000, "new-boot", 660_000),
            RelayWriteLeaseWait::MinimumElapsed
        );
        assert_eq!(
            sample(999, "new-boot", 660_000),
            RelayWriteLeaseWait::ClockUnavailable
        );
        assert_eq!(
            sample(2_000_000, "old-boot", 1_999),
            RelayWriteLeaseWait::ClockUnavailable
        );
        assert_eq!(
            wait_status(&stop, "old-boot", 2_000, || Err(Error::Clock)),
            RelayWriteLeaseWait::ClockUnavailable
        );
    }
}
