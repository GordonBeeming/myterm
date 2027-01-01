use super::relay_lease_witness::LeaseWitness;
use super::relay_lease_clock::LeaseClock;
use super::relay_recovery_consent::{
    CommitRecoveryMoveInput, RecoveryConsentInput, RecoveryFinalApproval, RecoveryMoveCommit,
    RecoveryClockAcceptance, RecoveryFenceRequest, RecoveryInstallationInput, RecoveryMoveActivationRequest, RecoveryPreparationInput,
    RecoveryPrepared, RecoveryWriteFence, VerifiedRecoveryEvidence,
};
use super::{relay_location, relay_move, statements::valid_id};
use super::relay_write_lease::{
    self, RelayWriteLeaseAdoptionIntent, RelayWriteLeaseAdoptionRefreshRequest,
    RelayWriteLeaseRecoveryTicketRequest, RelayWriteLeaseRequest, RelayWriteLeaseResumeRequest,
    RelayWriteLeaseStatus,
    RelayWriteLeaseStatusRequest, RelayWriteLeaseStop, RelayWriteLeaseStopRequest,
};
use super::{
    AbortRelayMoveRequest, CommitMoveInput, ExportNativeMoveInput, ExportNativeMoveRequest,
    MoveCommit, MoveDestinationPin, MoveExportGrant,
    MoveFinalApproval, MovePrepared, MoveSourceAbort, MoveSourceAuthorization, MoveSourceFence,
    NativeMoveSections, NativeRecoverySections, RelayMoveTicket,
};
use super::{
    AccountGenesis, Admission, Credential, CredentialMode, EnrollmentRequest, Error, HolderProof,
    InitializeRelayLocation, IssueCredential, ManagementRequest, MembershipEvent,
    MembershipOperation, RelayRoutingCheckpoint, RelayRoutingRemoval, RelayRoutingRemovalPage,
    Result, Signed, SigningIdentity,
};
use super::{ClientAdmission, ClientApprovalProof};
use super::{DirectoryEpochProposal, DirectoryEpochReceipt, DirectoryKeyChallenge};
use super::{MoveActivationRequest, MoveInstallationInput, MoveInstallationRequest};
use super::{RelayLocation, RelayRoutingAuthorization, RelayRoutingRequest, RelayRoutingRole};
use ed25519_dalek::SigningKey;
use base64::{engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD}, Engine};
use rand::{rngs::OsRng, RngCore};
use rusqlite::{
    params, Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior,
};
use serde::Serialize;
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const EVENT_PAGE_SIZE: u32 = 128;
const ROUTING_REMOVAL_PAGE_SIZE: u32 = 64;
const MAX_SAFE_RELAY_SEQUENCE: i64 = 9_007_199_254_740_991;
const ADMISSIONS_PER_HOUR: i64 = 360;
const ADMISSION_WINDOW_SECONDS: i64 = 3_600;
const CLIENT_APPROVAL_MAX_AGE_SECONDS: i64 = 5 * 60;
const MAX_NATIVE_MOVE_EXPORT_BYTES: usize = 6 * 1024 * 1024;

pub struct Authority {
    connection: Connection,
    lease_witness: LeaseWitness,
    recovery_clock_acceptance: PathBuf,
    account: String,
    first_client: SigningIdentity,
    signer: SigningKey,
    signed_genesis: Signed,
    clock_start: i64,
    started_at: Instant,
}

impl Authority {
    pub fn open(
        directory: &Path,
        genesis: &Signed,
        account: String,
        signer: &SigningKey,
    ) -> Result<Self> {
        Self::open_database(directory, genesis, account, signer, true)
    }

    pub(super) fn reopen(
        directory: &Path,
        genesis: &Signed,
        account: String,
        signer: &SigningKey,
    ) -> Result<Self> {
        Self::open_database(directory, genesis, account, signer, false)
    }

    fn open_database(
        directory: &Path,
        genesis: &Signed,
        account: String,
        signer: &SigningKey,
        initialize: bool,
    ) -> Result<Self> {
        if AccountGenesis::anchor(genesis)? != account {
            return Err(Error::WrongAccount);
        }
        let signed_genesis = genesis.clone();
        let genesis: AccountGenesis = genesis.read()?;
        if SigningIdentity::from_key(signer) != genesis.authority {
            return Err(Error::UntrustedEndpoint);
        }
        let mut flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW;
        if initialize {
            super::storage::prepare_state_directory(directory)?;
            flags |= OpenFlags::SQLITE_OPEN_CREATE;
        } else {
            super::storage::validate_state_directory(directory)?;
        }
        let directory = directory.canonicalize()?;
        let mut connection =
            Connection::open_with_flags(directory.join("enrollment.sqlite3"), flags)?;
        connection.busy_timeout(Duration::from_secs(5))?;
        connection.execute_batch(
            "PRAGMA journal_mode=DELETE; PRAGMA synchronous=EXTRA; PRAGMA fullfsync=ON;",
        )?;
        let transaction = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let version: i64 = transaction.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        if version == 0 && initialize {
            transaction.execute_batch(include_str!("enrollment.sql"))?;
            transaction.execute(
                "INSERT INTO account VALUES (1, ?1, ?1, 0, ?2)",
                params![account, wall_clock()?],
            )?;
        } else if version != 1 {
            return Err(Error::InvalidArtifact);
        }
        let (stored_account, last_clock): (String, i64) = transaction.query_row(
            "SELECT anchor, last_clock FROM account WHERE singleton = 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        if stored_account != account {
            return Err(Error::WrongAccount);
        }
        transaction.execute_batch(
            "CREATE TABLE IF NOT EXISTS relay_locations (
                sequence INTEGER PRIMARY KEY CHECK (sequence >= 0),
                receipt BLOB NOT NULL
            ) STRICT;
            CREATE TABLE IF NOT EXISTS client_names (
                endpoint_id TEXT PRIMARY KEY NOT NULL,
                name TEXT NOT NULL
            ) STRICT;
            CREATE TABLE IF NOT EXISTS client_admissions (
                id TEXT PRIMARY KEY NOT NULL,
                request_digest TEXT NOT NULL,
                sequence INTEGER NOT NULL
            ) STRICT;
            CREATE TABLE IF NOT EXISTS directory_agreement_keys (
                endpoint_id TEXT PRIMARY KEY NOT NULL,
                agreement_key TEXT NOT NULL UNIQUE
            ) STRICT;
            CREATE TABLE IF NOT EXISTS directory_epoch (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                epoch INTEGER NOT NULL,
                proposal_digest TEXT NOT NULL,
                receipt BLOB NOT NULL
            ) STRICT;
            CREATE TABLE IF NOT EXISTS relay_move_intents (
                request_id TEXT PRIMARY KEY NOT NULL,
                authorization BLOB NOT NULL,
                abort BLOB
            ) STRICT;
            CREATE TABLE IF NOT EXISTS relay_move_commits (
                request_id TEXT PRIMARY KEY NOT NULL,
                approval_digest TEXT NOT NULL,
                receipt BLOB NOT NULL
            ) STRICT;
            CREATE TABLE IF NOT EXISTS relay_move_commit_sections (
                request_id TEXT PRIMARY KEY NOT NULL REFERENCES relay_move_commits(request_id) ON DELETE CASCADE,
                membership_digest TEXT NOT NULL,
                allocation_digest TEXT NOT NULL,
                configuration_digest TEXT NOT NULL
            ) STRICT;
            CREATE TABLE IF NOT EXISTS relay_move_installations (
                request_id TEXT PRIMARY KEY NOT NULL,
                snapshot_digest TEXT NOT NULL,
                directory_receipt_digest TEXT NOT NULL
            ) STRICT;",
        )?;
        initialize_directory_possession(&transaction, &account, &signer.verifying_key())?;
        transaction.execute_batch(relay_write_lease::SCHEMA)?;
        transaction.commit()?;
        Ok(Self {
            connection,
            lease_witness: LeaseWitness::new(&directory),
            recovery_clock_acceptance: directory.join("relay-recovery-clock-acceptance.json"),
            account,
            first_client: genesis.first_client,
            signer: signer.clone(),
            signed_genesis,
            clock_start: wall_clock()?.max(last_clock),
            started_at: Instant::now(),
        })
    }

    /// What a device called itself. It only labels a list: nothing is decided by it.
    pub fn name_client(&mut self, endpoint_id: &str, name: &str) -> Result<()> {
        self.connection.execute(
            "INSERT OR REPLACE INTO client_names (endpoint_id, name) VALUES (?1, ?2)",
            [endpoint_id, name],
        )?;
        Ok(())
    }

    pub fn client_names(&self) -> Result<std::collections::HashMap<String, String>> {
        let mut statement = self.connection.prepare("SELECT endpoint_id, name FROM client_names")?;
        let rows = statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
        Ok(rows.collect::<std::result::Result<_, _>>()?)
    }

    pub fn relay_location(&self) -> Result<Option<Signed>> {
        Ok(relay_location::read(
            &self.connection,
            &self.account,
            &self.signer.verifying_key(),
        )?
        .map(|(_, receipt)| receipt))
    }

    pub fn initialize_relay_location(&mut self, signed: &Signed) -> Result<Signed> {
        let request: InitializeRelayLocation = signed.verify(&self.first_client.key()?)?;
        let location = request.into_location();
        location.validate(&self.account)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &self.first_client)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        if let Some((current, receipt)) =
            relay_location::read(&tx, &self.account, &self.signer.verifying_key())?
        {
            return if current == location {
                Ok(receipt)
            } else {
                Err(Error::IdentityConflict)
            };
        }
        let receipt = Signed::sign(&self.signer, &location)?;
        let bytes = serde_json::to_vec(&receipt).map_err(|_| Error::InvalidArtifact)?;
        tx.execute(
            "INSERT INTO relay_locations (sequence, receipt) VALUES (0, ?1)",
            [bytes],
        )?;
        tx.commit()?;
        Ok(receipt)
    }

    pub(super) fn relay_write_lease_adoption_origin(&mut self, signed: &Signed) -> Result<String> {
        let candidate: RelayWriteLeaseAdoptionIntent = signed.read()?;
        let request: RelayWriteLeaseAdoptionIntent = signed.verify(&candidate.actor.key()?)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let scope = selected_lease_scope(&tx, &self.account, &self.signer)?;
        relay_write_lease::validate_adoption_intent(&scope, &request)?;
        Ok(scope.location.relay_origin)
    }

    pub fn begin_relay_write_lease_adoption(
        &mut self,
        signed: &Signed,
        published_key: &SigningIdentity,
    ) -> Result<Signed> {
        let candidate: RelayWriteLeaseAdoptionIntent = signed.read()?;
        let request: RelayWriteLeaseAdoptionIntent = signed.verify(&candidate.actor.key()?)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let previous = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let scope = selected_lease_scope(&tx, &self.account, &self.signer)?;
        let receipt = relay_write_lease::begin_adoption(
            &tx,
            &scope,
            &self.signer,
            &request,
            signed.digest::<RelayWriteLeaseAdoptionIntent>()?,
            published_key,
        )?;
        self.lease_witness
            .publish_adoption(&tx, &self.account, &self.signer, previous)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn refresh_relay_write_lease_adoption(&mut self, signed: &Signed) -> Result<Signed> {
        let candidate: RelayWriteLeaseAdoptionRefreshRequest = signed.read()?;
        let request: RelayWriteLeaseAdoptionRefreshRequest = signed.verify(&candidate.actor.key()?)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let previous = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let scope = selected_lease_scope(&tx, &self.account, &self.signer)?;
        let refreshed = relay_write_lease::refresh_adoption(
            &tx,
            &scope,
            &self.signer,
            &request,
            signed.digest::<RelayWriteLeaseAdoptionRefreshRequest>()?,
            || relay_write_lease::clock_ms(&tx),
        )?;
        self.lease_witness
            .publish(&tx, &self.account, &self.signer, previous)?;
        tx.commit()?;
        Ok(refreshed)
    }

    pub fn record_relay_write_lease_adoption(&mut self, receipt: &Signed) -> Result<Signed> {
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let previous = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let scope = selected_lease_scope(&tx, &self.account, &self.signer)?;
        let recorded = relay_write_lease::record_adoption(&tx, &scope, &self.signer, receipt)?;
        self.lease_witness
            .publish(&tx, &self.account, &self.signer, previous)?;
        tx.commit()?;
        Ok(recorded)
    }

    pub fn issue_relay_write_lease(&mut self, signed: &Signed, offer: &Signed) -> Result<Signed> {
        let candidate: RelayWriteLeaseRequest = signed.read()?;
        let request: RelayWriteLeaseRequest = signed.verify(&candidate.actor.key()?)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let previous = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let scope = selected_lease_scope(&tx, &self.account, &self.signer)?;
        let lease = relay_write_lease::issue_lease(
            &tx,
            &scope,
            &self.signer,
            &request,
            signed.digest::<RelayWriteLeaseRequest>()?,
            offer,
        )?;
        self.lease_witness
            .publish(&tx, &self.account, &self.signer, previous)?;
        tx.commit()?;
        Ok(lease)
    }

    pub fn relay_write_lease_status(&mut self, signed: &Signed) -> Result<RelayWriteLeaseStatus> {
        let candidate: RelayWriteLeaseStatusRequest = signed.read()?;
        let request: RelayWriteLeaseStatusRequest = signed.verify(&candidate.actor.key()?)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let scope = selected_lease_scope(&tx, &self.account, &self.signer)?;
        relay_write_lease::status(&tx, &scope, &self.signer, &request)
    }

    pub(super) fn relay_write_lease_stop_destination(
        &mut self,
        signed: &Signed,
        ticket: &Signed,
        destination: &MoveDestinationPin,
    ) -> Result<Option<String>> {
        let candidate: RelayWriteLeaseStopRequest = signed.read()?;
        let request: RelayWriteLeaseStopRequest = signed.verify(&candidate.actor.key()?)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let (location, receipt) =
            relay_location::read(&tx, &self.account, &self.signer.verifying_key())?
                .ok_or(Error::RelayLocationRequired)?;
        let scope = relay_write_lease::Scope::new(location, &receipt)?;
        let digest = signed.digest::<RelayWriteLeaseStopRequest>()?;
        if relay_write_lease::replay_stop(&tx, &scope, &request, &digest, ticket, destination)?
            .is_some()
        {
            return Ok(None);
        }
        validate_lease_stop_ticket(
            ticket,
            destination,
            &scope,
            &receipt,
            &request,
            wall_clock_millis()?,
        )?;
        Ok(Some(destination.origin.clone()))
    }

    pub fn stop_relay_write_lease(
        &mut self,
        signed: &Signed,
        ticket: &Signed,
        destination: &MoveDestinationPin,
        published_key: Option<&SigningIdentity>,
    ) -> Result<Signed> {
        let candidate: RelayWriteLeaseStopRequest = signed.read()?;
        let request: RelayWriteLeaseStopRequest = signed.verify(&candidate.actor.key()?)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let previous = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let (location, receipt) =
            relay_location::read(&tx, &self.account, &self.signer.verifying_key())?
                .ok_or(Error::RelayLocationRequired)?;
        let scope = relay_write_lease::Scope::new(location, &receipt)?;
        let digest = signed.digest::<RelayWriteLeaseStopRequest>()?;
        if let Some(stop) =
            relay_write_lease::replay_stop(&tx, &scope, &request, &digest, ticket, destination)?
        {
            let prior: RelayWriteLeaseStop = stop.verify(&self.signer.verifying_key())?;
            validate_lease_stop_ticket(
                ticket,
                destination,
                &scope,
                &receipt,
                &request,
                prior.stopped_at,
            )?;
            return Ok(stop);
        }
        if !previous.as_ref().is_some_and(super::relay_lease_witness::WitnessState::protects_security) {
            return Err(Error::RelaySecurityWitnessRequired);
        }
        if published_key != Some(&destination.signing_key) {
            return Err(Error::IdentityConflict);
        }
        let now = relay_write_lease::clock_ms(&tx)?;
        validate_lease_stop_ticket(ticket, destination, &scope, &receipt, &request, now)?;
        let stop = relay_write_lease::stop(
            &tx,
            &scope,
            &self.signer,
            &request,
            digest,
            now,
            ticket,
            destination,
        )?;
        self.lease_witness
            .publish(&tx, &self.account, &self.signer, previous)?;
        tx.commit()?;
        Ok(stop)
    }

    /// Validate a current ticket for an active stop without changing either location.
    pub fn verify_relay_write_lease_recovery_ticket(
        &mut self,
        signed: &Signed,
        ticket: &Signed,
    ) -> Result<String> {
        self.with_verified_recovery_ticket(signed, ticket, |_, _, _, digest| Ok(digest))
    }

    /// Read native transfer inputs for an active stop and its pinned destination.
    pub fn export_native_recovery_sections(
        &mut self,
        signed: &Signed,
        ticket: &Signed,
    ) -> Result<NativeRecoverySections> {
        self.with_verified_recovery_ticket(signed, ticket, |tx, genesis, offer, ticket_digest| {
            let membership_checkpoint = tx.query_row(
                "SELECT sequence, head FROM account WHERE singleton = 1",
                [],
                |row| Ok(RelayRoutingCheckpoint { sequence: row.get(0)?, digest: row.get(1)? }),
            )?;
            Ok(NativeRecoverySections {
                membership_checkpoint,
                sections: native_sections(tx, genesis, &offer.required_features)?,
                ticket_digest,
            })
        })
    }

    /// Verify recovery evidence against the current native state without authorizing a move.
    pub fn verify_recovery_consent(&mut self, input: RecoveryConsentInput) -> Result<String> {
        self.verify_recovery_evidence(input, None)
    }

    pub fn verify_recovery_preparation(&mut self, input: RecoveryPreparationInput) -> Result<String> {
        self.verify_recovery_evidence(input.evidence, Some(&input.prepared))
    }

    pub fn issue_recovery_write_fence(&mut self, request: &Signed, ticket: &Signed) -> Result<Signed> {
        self.issue_recovery_write_fence_with_clock(request, ticket, LeaseClock::current)
    }

    fn issue_recovery_write_fence_with_clock(
        &mut self, signed: &Signed, ticket: &Signed, clock: impl FnOnce() -> Result<LeaseClock>,
    ) -> Result<Signed> {
        let candidate: RecoveryFenceRequest = signed.read()?;
        let request: RecoveryFenceRequest = signed.verify(&candidate.actor.key()?)?;
        if request.account != self.account || request.ticket_digest != ticket.digest::<RelayMoveTicket>()? {
            return Err(Error::InvalidArtifact);
        }
        let authority = self.signer.verifying_key();
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let previous = self.lease_witness.require_security(&tx, &self.account, &self.signer)?;
        let (offer, stop, now) = checked_recovery_ticket(&tx, &self.account, &self.signer, &request.stop_digest, ticket)?;
        let scope = selected_lease_scope(&tx, &self.account, &self.signer)?;
        let adopted = relay_write_lease::recovery_fence_adoption(&tx, &scope, &self.signer, &request.stop_digest, clock)?;
        let acceptance: Signed = super::storage::read_json(&self.recovery_clock_acceptance, 4096)
            .map_err(|_| Error::RelayRecoveryClockAcceptanceRequired)?;
        let reviewed: RecoveryClockAcceptance = acceptance.verify(&authority)
            .map_err(|_| Error::RelayRecoveryClockAcceptanceRequired)?;
        reviewed.check(&stop, &adopted, now)?;
        if let Some(saved) = recovery_fence_receipt(&tx, &request.stop_digest, &request.ticket_digest)? {
            let recorded: RecoveryWriteFence = saved.verify(&authority)?;
            recorded.check(&stop, &request.ticket_digest, now)?;
            return Ok(saved);
        }

        let fenced_at = relay_write_lease::clock_ms(&tx)?;
        if fenced_at >= offer.expires_at { return Err(Error::InvalidArtifact); }
        reviewed.check(&stop, &adopted, fenced_at)?;
        let fence = RecoveryWriteFence {
            account: stop.account.clone(), deadline: stop.deadline, fenced_at,
            location_digest: stop.location_digest.clone(), location_sequence: stop.location_sequence,
            relay_account_id: stop.relay_account_id.clone(), relay_origin: stop.relay_origin.clone(),
            request_id: stop.request_id.clone(), stop_digest: request.stop_digest.clone(), ticket_digest: request.ticket_digest.clone(),
        };
        fence.check(&stop, &request.ticket_digest, fenced_at)?;
        let receipt = Signed::sign(&self.signer, &fence)?;
        tx.execute("INSERT INTO relay_recovery_write_fences VALUES (?1, ?2, ?3, ?4)",
            params![request.stop_digest, request.ticket_digest, pack(&acceptance)?, pack(&receipt)?])?;
        self.lease_witness.publish(&tx, &self.account, &self.signer, Some(previous))?;
        tx.commit()?;
        Ok(receipt)
    }

    fn verify_recovery_evidence(&mut self, input: RecoveryConsentInput, prepared: Option<&Signed>) -> Result<String> {
        let authority = self.signer.verifying_key();
        let (evidence, ticket) = VerifiedRecoveryEvidence::verify(input, &self.account, &authority)?;
        self.with_recovery_ticket(&evidence.consent.actor, &evidence.fence.stop_digest, &ticket,
            |tx, genesis, offer, _, stop, now| {
                validate_recovery_sections(tx, genesis, &authority, &evidence, offer, stop, now)?;
                match prepared {
                    Some(receipt) => {
                        RecoveryPrepared::verify(receipt, offer, &evidence.consent,
                            evidence.consent_digest.clone(), &evidence.manifest)?;
                        receipt.digest::<RecoveryPrepared>()
                    }
                    None => Ok(evidence.consent.manifest_digest.clone()),
                }
            })
    }

    pub fn commit_recovery_move(&mut self, input: CommitRecoveryMoveInput) -> Result<Signed> {
        let authority = self.signer.verifying_key();
        let (evidence, signed_ticket) = VerifiedRecoveryEvidence::verify(input.preparation.evidence, &self.account, &authority)?;
        let approval: RecoveryFinalApproval = input.approval.verify(&evidence.consent.actor.key()?)?;
        let untrusted: RelayMoveTicket = signed_ticket.read()?;
        let ticket: RelayMoveTicket = signed_ticket.verify(&untrusted.signing_key.key()?)?;
        let signed_prepared = input.preparation.prepared;
        let prepared_digest = signed_prepared.digest::<RecoveryPrepared>()?;
        if approval.account != self.account
            || approval.actor != evidence.consent.actor
            || approval.consent_digest != evidence.consent_digest
            || approval.prepared_digest != prepared_digest
        {
            return Err(Error::InvalidArtifact);
        }
        let prepared = RecoveryPrepared::verify(&signed_prepared, &ticket, &evidence.consent,
            evidence.consent_digest.clone(), &evidence.manifest)?;
        let approval_digest = input.approval.digest::<RecoveryFinalApproval>()?;
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &approval.actor)?;
        let previous = self.lease_witness.require_security(&tx, &self.account, &self.signer)?;
        if let Some((saved_approval, receipt)) = committed_move(&tx, &ticket.request_id)? {
            if saved_approval != approval_digest {
                return Err(Error::IdentityConflict);
            }
            let _: RecoveryMoveCommit = receipt.verify(&authority)?;
            return Ok(receipt);
        }
        let (ticket, stop, now) = checked_recovery_ticket(&tx, &self.account, &self.signer,
            &evidence.fence.stop_digest, &signed_ticket)?;
        validate_recovery_sections(&tx, &self.signed_genesis, &authority, &evidence, &ticket, &stop, now)?;
        if relay_write_lease::clock_ms(&tx)? >= ticket.expires_at {
            return Err(Error::InvalidArtifact);
        }
        let destination = RelayLocation {
            account: self.account.clone(),
            sequence: stop.location_sequence + 1,
            previous: ticket.previous.clone(),
            relay_origin: ticket.destination_origin,
            relay_account_id: ticket.destination_account_id,
        };
        destination.validate(&self.account)?;
        let location_receipt = Signed::sign(&self.signer, &destination)?;
        let receipt = Signed::sign(&self.signer, &RecoveryMoveCommit {
            account: self.account.clone(),
            consent_digest: evidence.consent_digest,
            directory_receipt_digest: prepared.directory_receipt_digest,
            fence_digest: evidence.consent.fence_digest,
            inbox_generation: prepared.inbox_generation,
            location: location_receipt.clone(),
            manifest_digest: evidence.consent.manifest_digest,
            membership_head: evidence.consent.membership_head,
            membership_sequence: evidence.consent.membership_sequence,
            prepared_digest,
            previous: ticket.previous,
            request_id: ticket.request_id.clone(),
            snapshot_digest: prepared.snapshot_digest,
            ticket_digest: evidence.consent.ticket_digest,
        })?;
        tx.execute("INSERT INTO relay_locations (sequence, receipt) VALUES (?1, ?2)",
            params![destination.sequence, pack(&location_receipt)?])?;
        tx.execute("INSERT INTO relay_move_commits (request_id, approval_digest, receipt) VALUES (?1, ?2, ?3)",
            params![ticket.request_id, approval_digest, pack(&receipt)?])?;
        store_move_section_digests(&tx, &ticket.request_id, &MoveSectionDigests {
            membership: evidence.manifest.artifact("membership")?.digest.clone(),
            allocations: evidence.manifest.artifact("enrollmentAllocations")?.digest.clone(),
            configuration: evidence.manifest.artifact("relayConfiguration")?.digest.clone(),
        })?;
        self.lease_witness.publish(&tx, &self.account, &self.signer, Some(previous))?;
        tx.commit()?;
        Ok(receipt)
    }

    fn with_verified_recovery_ticket<T>(
        &mut self,
        signed: &Signed,
        ticket: &Signed,
        read: impl FnOnce(&Transaction, &Signed, &RelayMoveTicket, String) -> Result<T>,
    ) -> Result<T> {
        let candidate: RelayWriteLeaseRecoveryTicketRequest = signed.read()?;
        let request: RelayWriteLeaseRecoveryTicketRequest = signed.verify(&candidate.actor.key()?)?;
        let digest = ticket.digest::<RelayMoveTicket>()?;
        if request.account != self.account || request.ticket_digest != digest {
            return Err(Error::InvalidArtifact);
        }
        self.with_recovery_ticket(&request.actor, &request.stop_digest, ticket,
            |tx, genesis, offer, digest, _, _| read(tx, genesis, offer, digest))
    }

    fn with_recovery_ticket<T>(
        &mut self,
        actor: &SigningIdentity,
        stop_digest: &str,
        ticket: &Signed,
        read: impl FnOnce(&Transaction, &Signed, &RelayMoveTicket, String, &RelayWriteLeaseStop, i64) -> Result<T>,
    ) -> Result<T> {
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, actor)?;
        self.lease_witness.require_security(&tx, &self.account, &self.signer)?;
        let (offer, stop, now) = checked_recovery_ticket(&tx, &self.account, &self.signer, stop_digest, ticket)?;
        read(&tx, &self.signed_genesis, &offer, ticket.digest::<RelayMoveTicket>()?, &stop, now)
    }

    pub fn resume_relay_write_lease(&mut self, signed: &Signed) -> Result<Signed> {
        let candidate: RelayWriteLeaseResumeRequest = signed.read()?;
        let request: RelayWriteLeaseResumeRequest = signed.verify(&candidate.actor.key()?)?;
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let previous = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let scope = selected_lease_scope(&tx, &self.account, &self.signer)?;
        let resumed = relay_write_lease::resume(
            &tx,
            &scope,
            &self.signer,
            &request,
            signed.digest::<RelayWriteLeaseResumeRequest>()?,
        )?;
        self.lease_witness
            .publish(&tx, &self.account, &self.signer, previous)?;
        tx.commit()?;
        Ok(resumed)
    }

    pub fn verify_relay_move_ticket(
        &self,
        ticket: &Signed,
        destination: &MoveDestinationPin,
    ) -> Result<RelayMoveTicket> {
        let (source, receipt) = relay_location::read(
            &self.connection,
            &self.account,
            &self.signer.verifying_key(),
        )?
        .ok_or(Error::RelayLocationRequired)?;
        relay_move::verify(ticket, destination, &source, &receipt, wall_clock_millis()?)
    }

    pub fn authorize_relay_move_source(
        &mut self,
        ticket: &Signed,
        destination: &MoveDestinationPin,
        issuer: &SigningIdentity,
        signed_grant: &Signed,
    ) -> Result<Signed> {
        let grant: MoveExportGrant = signed_grant.verify(&issuer.key()?)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, issuer)?;
        let witnessed = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let (source, receipt) =
            relay_location::read(&tx, &self.account, &self.signer.verifying_key())?
                .ok_or(Error::RelayLocationRequired)?;
        let now = wall_clock_millis()?;
        let offer = relay_move::verify(ticket, destination, &source, &receipt, now)?;
        grant.verify_scope(&offer, ticket, &source, issuer, now)?;
        let (membership_sequence, membership_head): (i64, String) = tx.query_row(
            "SELECT sequence, head FROM account WHERE singleton = 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        if !(0..=MAX_SAFE_RELAY_SEQUENCE).contains(&membership_sequence) {
            return Err(Error::InvalidArtifact);
        }
        let authorization = MoveSourceAuthorization {
            account: self.account.clone(),
            challenge: grant.challenge,
            expires_at: grant.expires_at,
            grant_digest: signed_grant.digest::<MoveExportGrant>()?,
            inbox_generation: selected_inbox_generation(&tx, &source, &receipt, &self.signer.verifying_key())?,
            issuer_endpoint_id: grant.issuer_endpoint_id,
            issuer_key: issuer.clone(),
            membership_head,
            membership_sequence,
            previous: grant.previous,
            request_id: grant.request_id,
            source_account_id: grant.source_account_id,
            source_origin: grant.source_origin,
            ticket_digest: grant.ticket_digest,
        };
        if let Some((stored, aborted)) = move_intent(&tx, &authorization.request_id)? {
            let saved: MoveSourceAuthorization = stored.verify(&self.signer.verifying_key())?;
            return if aborted.is_none() && saved == authorization {
                Ok(stored)
            } else {
                Err(Error::IdentityConflict)
            };
        }
        if tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM relay_move_intents AS intents WHERE abort IS NULL
                AND NOT EXISTS (SELECT 1 FROM relay_move_commits AS commits WHERE commits.request_id = intents.request_id))",
            [],
            |row| row.get(0),
        )? {
            return Err(Error::IdentityConflict);
        }
        let receipt = Signed::sign(&self.signer, &authorization)?;
        tx.execute(
            "INSERT INTO relay_move_intents (request_id, authorization) VALUES (?1, ?2)",
            params![authorization.request_id, pack(&receipt)?],
        )?;
        self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn abort_relay_move_source(&mut self, signed: &Signed) -> Result<Signed> {
        let untrusted: AbortRelayMoveRequest = signed.read()?;
        let request: AbortRelayMoveRequest = signed.verify(&untrusted.actor.key()?)?;
        if request.account != self.account {
            return Err(Error::WrongAccount);
        }
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let witnessed = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        if committed_move(&tx, &request.request_id)?.is_some() {
            return Err(Error::RelayLocationChanged);
        }
        let (stored, prior_abort) =
            move_intent(&tx, &request.request_id)?.ok_or(Error::InvalidArtifact)?;
        let authority = self.signer.verifying_key();
        let saved: MoveSourceAuthorization = stored.verify(&authority)?;
        if saved.ticket_digest != request.ticket_digest || saved.request_id != request.request_id {
            return Err(Error::InvalidArtifact);
        }
        if let Some(receipt) = prior_abort {
            return Ok(receipt);
        }
        let (source, location) = relay_location::read(&tx, &self.account, &authority)?
            .ok_or(Error::RelayLocationRequired)?;
        if saved.account != source.account
            || saved.previous != location.digest::<RelayLocation>()?
        {
            return Err(Error::RelayLocationChanged);
        }
        let receipt = Signed::sign(
            &self.signer,
            &MoveSourceAbort {
                account: saved.account,
                previous: saved.previous,
                request_id: saved.request_id,
                source_account_id: saved.source_account_id,
                source_origin: saved.source_origin,
                ticket_digest: saved.ticket_digest,
            },
        )?;
        tx.execute(
            "UPDATE relay_move_intents SET abort = ?1 WHERE request_id = ?2",
            params![pack(&receipt)?, request.request_id],
        )?;
        self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn export_native_move_sections(&mut self, input: ExportNativeMoveInput) -> Result<NativeMoveSections> {
        let unverified: ExportNativeMoveRequest = input.request.read()?;
        let request: ExportNativeMoveRequest = input.request.verify(&unverified.actor.key()?)?;
        if request.account != self.account { return Err(Error::WrongAccount); }
        let fence: MoveSourceFence = input.source_fence.verify(&request.source_signing_key.key()?)?;
        if request.fence_digest != input.source_fence.digest::<MoveSourceFence>()? || request.ticket_digest != fence.ticket_digest
            || request.request_id != fence.request_id { return Err(Error::InvalidArtifact); }
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let (stored, aborted) = move_intent(&tx, &request.request_id)?.ok_or(Error::InvalidArtifact)?;
        if aborted.is_some() || committed_move(&tx, &request.request_id)?.is_some() { return Err(Error::RelayLocationChanged); }
        let authority = self.signer.verifying_key();
        let approved: MoveSourceAuthorization = stored.verify(&authority)?;
        let (source, location) = relay_location::read(&tx, &self.account, &authority)?.ok_or(Error::RelayLocationRequired)?;
        let ticket = relay_move::verify(&input.ticket, &input.destination, &source, &location, wall_clock_millis()?)?;
        let head: (i64, String) = tx.query_row("SELECT sequence, head FROM account WHERE singleton = 1", [],
            |row| Ok((row.get(0)?, row.get(1)?)))?;
        if approved.account != self.account || approved.issuer_key != request.actor || approved.request_id != request.request_id
            || approved.ticket_digest != request.ticket_digest || request.ticket_digest != input.ticket.digest::<RelayMoveTicket>()?
            || approved.previous != ticket.previous || approved.source_account_id != source.relay_account_id
            || approved.source_origin != source.relay_origin || (approved.membership_sequence, &approved.membership_head) != (head.0, &head.1)
            || fence.account != approved.account || fence.authorization_digest != stored.digest::<MoveSourceAuthorization>()?
            || fence.previous != approved.previous || fence.source_account_id != approved.source_account_id
            || fence.source_origin != approved.source_origin { return Err(Error::InvalidArtifact); }
        let sections = native_sections(&tx, &self.signed_genesis, &ticket.required_features)?;
        tx.commit()?;
        Ok(sections)
    }

    pub fn commit_relay_move(&mut self, input: CommitMoveInput) -> Result<Signed> {
        let untrusted: MoveFinalApproval = input.approval.read()?;
        let approval: MoveFinalApproval = input.approval.verify(&untrusted.actor.key()?)?;
        if approval.account != self.account {
            return Err(Error::WrongAccount);
        }
        let ticket: RelayMoveTicket = input.ticket.verify(&input.destination.signing_key.key()?)?;
        let _: MovePrepared = input.prepared.verify(&ticket.signing_key.key()?)?;
        let _: MoveSourceFence = input
            .source_fence
            .verify(&approval.source_signing_key.key()?)?;
        if approval.ticket_digest != input.ticket.digest::<RelayMoveTicket>()?
            || approval.prepared_digest != input.prepared.digest::<MovePrepared>()?
            || approval.fence_digest != input.source_fence.digest::<MoveSourceFence>()?
        {
            return Err(Error::InvalidArtifact);
        }
        let approval_digest = input.approval.digest::<MoveFinalApproval>()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &approval.actor)?;
        let previous = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        if let Some((saved_approval, receipt)) = committed_move(&tx, &approval.request_id)? {
            return if saved_approval == approval_digest {
                Ok(receipt)
            } else {
                Err(Error::IdentityConflict)
            };
        }
        let (authorization_receipt, aborted) =
            move_intent(&tx, &approval.request_id)?.ok_or(Error::InvalidArtifact)?;
        if aborted.is_some() {
            return Err(Error::RelayLocationChanged);
        }
        let authority = self.signer.verifying_key();
        let authorization: MoveSourceAuthorization = authorization_receipt.verify(&authority)?;
        let (source, source_receipt) = relay_location::read(&tx, &self.account, &authority)?
            .ok_or(Error::RelayLocationRequired)?;
        let now = wall_clock_millis()?;
        let ticket = relay_move::verify(
            &input.ticket,
            &input.destination,
            &source,
            &source_receipt,
            now,
        )?;
        let (membership_sequence, membership_head): (i64, String) = tx.query_row(
            "SELECT sequence, head FROM account WHERE singleton = 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        if authorization.account != self.account
            || authorization.previous != ticket.previous
            || authorization.ticket_digest != input.ticket.digest::<RelayMoveTicket>()?
            || authorization.inbox_generation != selected_inbox_generation(&tx, &source, &source_receipt, &authority)?
            || authorization.membership_sequence != membership_sequence
            || authorization.membership_head != membership_head
        {
            return Err(Error::InvalidArtifact);
        }
        let prepared = relay_move::verify_preparation(
            &input,
            &approval,
            &authorization,
            &authorization_receipt,
            &ticket,
            now,
        )?;
        let (directory, directory_receipt) = current_directory_receipt(&tx, &authority)?;
        if directory.proposal.account != self.account
            || !directory_proposal_current(&tx, &directory.proposal)?
            || prepared.directory_receipt_digest != directory_receipt.digest::<DirectoryEpochReceipt>()?
        {
            return Err(Error::InvalidArtifact);
        }
        let frozen = move_section_digests(&tx, &self.signed_genesis, &ticket.required_features)?;
        let location = RelayLocation {
            account: self.account.clone(),
            sequence: source.sequence + 1,
            previous: ticket.previous.clone(),
            relay_origin: ticket.destination_origin,
            relay_account_id: ticket.destination_account_id,
        };
        location.validate(&self.account)?;
        let location_receipt = Signed::sign(&self.signer, &location)?;
        let receipt = Signed::sign(
            &self.signer,
            &MoveCommit {
                account: self.account.clone(),
                directory_receipt_digest: prepared.directory_receipt_digest,
                fence_digest: prepared.fence_digest,
                inbox_generation: authorization.inbox_generation,
                location: location_receipt.clone(),
                manifest_digest: prepared.manifest_digest,
                membership_head,
                membership_sequence,
                prepared_digest: approval.prepared_digest,
                previous: ticket.previous,
                request_id: approval.request_id.clone(),
                snapshot_digest: prepared.snapshot_digest,
                ticket_digest: approval.ticket_digest,
            },
        )?;
        tx.execute(
            "INSERT INTO relay_locations (sequence, receipt) VALUES (?1, ?2)",
            params![location.sequence, pack(&location_receipt)?],
        )?;
        tx.execute("INSERT INTO relay_move_commits (request_id, approval_digest, receipt) VALUES (?1, ?2, ?3)",
            params![approval.request_id, approval_digest, pack(&receipt)?])?;
        store_move_section_digests(&tx, &approval.request_id, &frozen)?;
        if previous.is_some() {
            self.lease_witness
                .publish(&tx, &self.account, &self.signer, previous)?;
        }
        tx.commit()?;
        Ok(receipt)
    }

    pub fn issue_move_installation(&mut self, input: MoveInstallationInput) -> Result<Signed> {
        let unverified: MoveInstallationRequest = input.request.read()?;
        let request: MoveInstallationRequest = input.request.verify(&unverified.actor.key()?)?;
        let proof = request.proof;
        let authority = self.signer.verifying_key();
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let (commit, destination) = verified_current_move(&tx, &self.account, &authority, &input.commit)?;
        validate_move_authorization(&proof.account, &proof.commit_digest, &proof.destination_account_id,
            &proof.destination_origin, proof.membership_sequence, &proof.membership_head, &proof.challenge,
            proof.expires_at, &input.commit, &commit, &destination)?;
        let ticket: RelayMoveTicket = input.ticket.read()?;
        let ticket: RelayMoveTicket = input.ticket.verify(&ticket.signing_key.key()?)?;
        if input.ticket.digest::<RelayMoveTicket>()? != commit.ticket_digest || ticket.request_id != commit.request_id {
            return Err(Error::InvalidArtifact);
        }
        let kinds = ["currentState", "directory", "enrollmentAllocations", "inboxAcknowledgements", "membership",
            "pendingOperations", "relayConfiguration", "routingProjection"];
        if !proof.sections.iter().map(|section| section.kind.as_str()).eq(kinds)
            || !proof.sections.iter().all(|section| valid_id(&section.plaintext_digest, 64)) {
            return Err(Error::InvalidArtifact);
        }
        let frozen = committed_move_section_digests(&tx, &commit, &self.signed_genesis, &ticket.required_features)?;
        let directory_receipt_digest = verified_directory_section(&commit, &authority, &input.directory_section)?;
        for (name, digest) in [("directory", move_section_digest(&input.directory_section)),
            ("enrollmentAllocations", frozen.allocations),
            ("membership", frozen.membership),
            ("relayConfiguration", frozen.configuration)] {
            if !proof.sections.iter().any(|section| section.kind == name && section.plaintext_digest == digest) {
                return Err(Error::InvalidArtifact);
            }
        }
        let encoded = super::statements::canonical(&proof.sections)?;
        let mut hash = Sha256::new();
        hash.update(b"myterm-account-v1:relay-move-installation-sections\0");
        hash.update(encoded);
        let snapshot_digest = hex::encode(hash.finalize());
        if snapshot_digest != commit.snapshot_digest || directory_receipt_digest != commit.directory_receipt_digest {
            return Err(Error::InvalidArtifact);
        }
        record_move_installation_approval(&tx, &commit.request_id, &snapshot_digest, &directory_receipt_digest)?;
        let receipt = Signed::sign(&self.signer, &proof)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn issue_recovery_move_installation(&mut self, input: RecoveryInstallationInput) -> Result<Signed> {
        let candidate: MoveInstallationRequest = input.request.read()?;
        let request: MoveInstallationRequest = input.request.verify(&candidate.actor.key()?)?;
        let authority = self.signer.verifying_key();
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        self.lease_witness.require_security(&tx, &self.account, &self.signer)?;
        let (commit, destination) = verified_current_recovery_move(&tx, &self.account, &authority, &input.commit)?;
        let proof = request.proof;
        let manifest = input.manifest;
        let commit_digest = input.commit.digest::<RecoveryMoveCommit>()?;
        validate_move_proof_target(&proof.account, &proof.commit_digest, &proof.destination_account_id,
            &proof.destination_origin, &proof.challenge, proof.expires_at, &commit_digest, &destination)?;
        if proof.membership_head != commit.membership_head
            || proof.membership_sequence != commit.membership_sequence
            || manifest.account != commit.account
            || manifest.ticket_digest != commit.ticket_digest
            || manifest.validated_digest()? != commit.manifest_digest
            || manifest.membership_checkpoint.digest != commit.membership_head
            || manifest.membership_checkpoint.sequence != commit.membership_sequence
            || manifest.inbox_generation() != commit.inbox_generation
            || manifest.artifact("directory")?.provenance_digest != commit.directory_receipt_digest
            || manifest.snapshot_digest()? != commit.snapshot_digest
            || proof.sections != manifest.installation_sections()
        {
            return Err(Error::InvalidArtifact);
        }
        record_move_installation_approval(&tx, &commit.request_id, &commit.snapshot_digest, &commit.directory_receipt_digest)?;
        let receipt = Signed::sign(&self.signer, &proof)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn issue_move_activation(&mut self, signed: &Signed, signed_commit: &Signed) -> Result<Signed> {
        let unverified: MoveActivationRequest = signed.read()?;
        let request: MoveActivationRequest = signed.verify(&unverified.actor.key()?)?;
        let proof = request.proof;
        let authority = self.signer.verifying_key();
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let (commit, destination) = verified_current_move(&tx, &self.account, &authority, signed_commit)?;
        validate_move_authorization(&proof.account, &proof.commit_digest, &proof.destination_account_id,
            &proof.destination_origin, proof.membership_sequence, &proof.membership_head, &proof.challenge,
            proof.expires_at, signed_commit, &commit, &destination)?;
        let (snapshot_digest, directory_receipt_digest) = approved_move_installation(&tx, &commit.request_id)?.ok_or(Error::InvalidArtifact)?;
        if proof.location_digest != commit.location.digest::<RelayLocation>()?
            || proof.inbox_generation != commit.inbox_generation
            || proof.snapshot_digest != commit.snapshot_digest || snapshot_digest != commit.snapshot_digest
            || proof.directory_receipt_digest != commit.directory_receipt_digest || directory_receipt_digest != commit.directory_receipt_digest {
            return Err(Error::InvalidArtifact);
        }
        let receipt = Signed::sign(&self.signer, &proof)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn issue_recovery_move_activation(&mut self, signed: &Signed, signed_commit: &Signed) -> Result<Signed> {
        let candidate: RecoveryMoveActivationRequest = signed.read()?;
        let request: RecoveryMoveActivationRequest = signed.verify(&candidate.actor.key()?)?;
        let authority = self.signer.verifying_key();
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        self.lease_witness.require_security(&tx, &self.account, &self.signer)?;
        let (commit, destination) = verified_current_recovery_move(&tx, &self.account, &authority, signed_commit)?;
        let proof = &request.proof.activation;
        let commit_digest = signed_commit.digest::<RecoveryMoveCommit>()?;
        validate_move_proof_target(&proof.account, &proof.commit_digest, &proof.destination_account_id,
            &proof.destination_origin, &proof.challenge, proof.expires_at, &commit_digest, &destination)?;
        let (snapshot, directory) = approved_move_installation(&tx, &commit.request_id)?.ok_or(Error::InvalidArtifact)?;
        if request.proof.inbox_generation != commit.inbox_generation
            || proof.inbox_generation.is_some()
            || proof.location_digest != commit.location.digest::<RelayLocation>()?
            || proof.membership_head != commit.membership_head
            || proof.membership_sequence != commit.membership_sequence
            || proof.snapshot_digest != commit.snapshot_digest
            || proof.directory_receipt_digest != commit.directory_receipt_digest
            || snapshot != commit.snapshot_digest
            || directory != commit.directory_receipt_digest
        {
            return Err(Error::InvalidArtifact);
        }
        let receipt = Signed::sign(&self.signer, &request.proof)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn issue(&mut self, signed: &Signed) -> Result<Signed> {
        let untrusted: IssueCredential = signed.read()?;
        let request: IssueCredential = signed.verify(&untrusted.creator.key()?)?;
        let actor = request.creator.id()?;
        let holder = request.holder.id()?;
        self.check_request(&request.account, &request.operation)?;
        if request.creator == request.holder
            || request.holder == self.first_client
            || request.holder == SigningIdentity::from_key(&self.signer)
        {
            return Err(Error::InvalidCredential);
        }
        let ttl = request.mode.lifetime(request.lifetime_seconds)?;
        let request_digest = signed.digest::<IssueCredential>()?;
        let clock = (self.clock_start, self.started_at);
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let witnessed = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        require_actor(&tx, &self.first_client, &request.creator)?;
        if let Some(saved) = operation_result(&tx, &actor, &request.operation, &request_digest)? {
            return Ok(saved);
        }
        if identity_exists(&tx, &holder)?
            || client_exists(&tx, &holder)?
            || holder_exists(&tx, &holder)?
        {
            return Err(Error::InvalidCredential);
        }
        let now = record_clock(&tx, clock)?;
        let credential = Credential {
            account: self.account.clone(),
            id: request_digest.clone(),
            creator: request.creator,
            holder: request.holder,
            mode: request.mode,
            issued_at: now,
            expires_at: now.checked_add(ttl).ok_or(Error::InvalidCredential)?,
        };
        let certificate = Signed::sign(&self.signer, &credential)?;
        let id = credential.id.clone();
        let sequence = append(
            &tx,
            &self.signer,
            &self.account,
            MembershipOperation::Issue(credential),
        )?
        .0;
        tx.execute(
            "INSERT INTO credentials (id, holder, issue_sequence) VALUES (?1, ?2, ?3)",
            params![id, holder, sequence],
        )?;
        save_operation(
            &tx,
            &actor,
            &request.operation,
            &request_digest,
            &certificate,
        )?;
        self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
        tx.commit()?;
        Ok(certificate)
    }

    pub fn redeem(
        &mut self,
        certificate: &Signed,
        signed: &Signed,
        possession: &Signed,
    ) -> Result<Signed> {
        let credential =
            Credential::verify(certificate, &self.account, &self.signer.verifying_key())?;
        let request = EnrollmentRequest::verify(signed, &self.account)?;
        HolderProof::verify(possession, signed, &credential)?;
        if request.credential != credential.id {
            return Err(Error::InvalidCredential);
        }
        let admission = Admission {
            request,
            enrollment_digest: signed.digest::<EnrollmentRequest>()?,
            confirmed_by: None,
        };
        let clock = (self.clock_start, self.started_at);
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let witnessed = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let server = admission.request.server.id()?;
        check_server_role(
            &tx,
            &self.signer,
            &self.first_client,
            &admission.request.server,
            &server,
        )?;
        if let Some(existing) = admission_retry(&tx, &server, &admission.enrollment_digest)? {
            return Ok(existing);
        }
        let (revoked, allocated, window, count) = tx
            .query_row(
                "SELECT revoked, allocated, rate_window, rate_count FROM credentials WHERE id = ?1",
                [&credential.id],
                |row| {
                    Ok((
                        row.get::<_, bool>(0)?,
                        row.get::<_, Option<String>>(1)?,
                        row.get::<_, i64>(2)?,
                        row.get::<_, i64>(3)?,
                    ))
                },
            )
            .optional()?
            .ok_or(Error::InvalidCredential)?;
        if allocated.is_some() {
            return Err(Error::CredentialConsumed);
        }
        let now = record_clock(&tx, clock)?;
        if revoked || now < credential.issued_at || now >= credential.expires_at {
            // Persist the observed clock even though the credential could not be used.
            self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
            tx.commit()?;
            return Err(Error::FreshApprovalRequired);
        }
        let (window_start, rate_count) = if now - window < ADMISSION_WINDOW_SECONDS {
            (window, count)
        } else {
            (now, 0)
        };
        if rate_count >= ADMISSIONS_PER_HOUR {
            return Err(Error::AdmissionLimited);
        }
        let allocated = (credential.mode == CredentialMode::SingleUse).then_some(&server);
        tx.execute(
            "UPDATE credentials SET allocated = ?1, rate_window = ?2, rate_count = ?3 WHERE id = ?4",
            params![allocated, window_start, rate_count + 1, credential.id],
        )?;
        let receipt = admit(&tx, &self.signer, &self.account, &server, admission)?;
        self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn begin_directory_key_possession(&mut self, signed: &Signed) -> Result<Signed> {
        let unverified: ManagementRequest = signed.read()?;
        let request: ManagementRequest = signed.verify(&unverified.actor.key()?)?;
        self.check_request(&request.account, &request.operation)?;
        let MembershipOperation::RegisterDirectoryKey(registration) = request.change else {
            return Err(Error::InvalidArtifact);
        };
        if registration.endpoint != request.actor { return Err(Error::UntrustedEndpoint); }
        registration.validate()?;
        let actor = request.actor.id()?;
        let digest = signed.digest::<ManagementRequest>()?;
        let clock = (self.clock_start, self.started_at);
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let witnessed = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        let now = record_clock(&tx, clock)?;
        tx.execute("DELETE FROM directory_key_challenges WHERE expires_at <= ?1", [now])?;
        let prior: Option<(String, String, Vec<u8>)> = tx.query_row(
            "SELECT operation, request_digest, receipt FROM directory_key_challenges WHERE endpoint_id = ?1",
            [&actor], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        ).optional()?;
        if let Some((operation, previous, receipt)) = prior {
            if operation != request.operation || previous != digest { return Err(Error::IdentityConflict); }
            self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
            tx.commit()?;
            return unpack(receipt);
        }
        if tx.query_row("SELECT EXISTS(SELECT 1 FROM operations WHERE actor = ?1 AND operation = ?2)",
            params![actor, request.operation], |row| row.get(0))? { return Err(Error::IdentityConflict); }
        let mut nonce = Zeroizing::new([0; 32]);
        let mut challenge_id = [0; 32];
        OsRng.fill_bytes(&mut nonce[..]);
        OsRng.fill_bytes(&mut challenge_id);
        let expires_at = now.checked_add(120).ok_or(Error::Clock)?;
        let role = if request.actor == self.first_client || client_exists(&tx, &actor)? {
            RelayRoutingRole::Client
        } else { RelayRoutingRole::Server };
        let mut challenge = DirectoryKeyChallenge {
            account: request.account, endpoint: request.actor, role, operation: request.operation,
            agreement_key: registration.agreement_key, challenge_id: URL_SAFE_NO_PAD.encode(challenge_id),
            expires_at, encapsulated_key: String::new(), ciphertext: String::new(),
        };
        challenge.seal(&nonce)?;
        let receipt = Signed::sign(&self.signer, &challenge)?;
        let nonce_digest: [u8; 32] = Sha256::digest(&nonce[..]).into();
        tx.execute("INSERT INTO directory_key_challenges VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![actor, challenge.operation, digest, challenge.agreement_key, challenge.challenge_id,
                    nonce_digest.as_slice(), expires_at, pack(&receipt)?])?;
        self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn manage(&mut self, signed: &Signed) -> Result<Signed> {
        let untrusted: ManagementRequest = signed.read()?;
        let request: ManagementRequest = signed.verify(&untrusted.actor.key()?)?;
        let actor = request.actor.id()?;
        self.check_request(&request.account, &request.operation)?;
        let digest = signed.digest::<ManagementRequest>()?;
        let clock = (self.clock_start, self.started_at);
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let witnessed = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        require_actor(&tx, &self.first_client, &request.actor)?;
        if let Some(saved) = operation_result(&tx, &actor, &request.operation, &digest)? {
            return Ok(saved);
        }
        let receipt = match request.change {
            MembershipOperation::RevokeCredential(id) => {
                if !valid_id(&id, 64)
                    || tx.execute("UPDATE credentials SET revoked = 1 WHERE id = ?1", [&id])? == 0
                {
                    return Err(Error::InvalidCredential);
                }
                append(
                    &tx,
                    &self.signer,
                    &self.account,
                    MembershipOperation::RevokeCredential(id),
                )?
                .1
            }
            MembershipOperation::RemoveIdentity(target) => {
                if target == SigningIdentity::from_key(&self.signer) {
                    return Err(Error::UntrustedEndpoint);
                }
                let endpoint_id = target.id()?;
                tx.execute(
                    "INSERT INTO tombstones (id) VALUES (?1) ON CONFLICT DO NOTHING",
                    [&endpoint_id],
                )?;
                tx.execute("INSERT INTO retired_directory_agreement_keys SELECT agreement_key FROM directory_agreement_keys
                    WHERE endpoint_id = ?1 ON CONFLICT DO NOTHING", [&endpoint_id])?;
                tx.execute("DELETE FROM directory_key_challenges WHERE endpoint_id = ?1", [&endpoint_id])?;
                tx.execute("DELETE FROM verified_directory_key_possession WHERE endpoint_id = ?1", [&endpoint_id])?;
                tx.execute(
                    "DELETE FROM directory_agreement_keys WHERE endpoint_id = ?1",
                    [&endpoint_id],
                )?;
                append(
                    &tx,
                    &self.signer,
                    &self.account,
                    MembershipOperation::RemoveIdentity(target),
                )?
                .1
            }
            MembershipOperation::FreshApprove(enrollment) => {
                let proposed = EnrollmentRequest::verify(&enrollment, &self.account)?;
                let server = proposed.server.id()?;
                check_server_role(
                    &tx,
                    &self.signer,
                    &self.first_client,
                    &proposed.server,
                    &server,
                )?;
                let request_digest = enrollment.digest::<EnrollmentRequest>()?;
                if let Some(existing) = admission_retry(&tx, &server, &request_digest)? {
                    save_operation(&tx, &actor, &request.operation, &digest, &existing)?;
                    tx.commit()?;
                    return Ok(existing);
                }
                let (allocated, issuance): (Option<String>, Vec<u8>) = tx.query_row(
                    "SELECT credentials.allocated, events.receipt FROM credentials \
                     JOIN events ON events.sequence = credentials.issue_sequence WHERE credentials.id = ?1",
                    [&proposed.credential],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                ).optional()?.ok_or(Error::InvalidCredential)?;
                let issue: MembershipEvent =
                    unpack(issuance)?.verify(&self.signer.verifying_key())?;
                let MembershipOperation::Issue(credential) = issue.change else {
                    return Err(Error::InvalidCredential);
                };
                if allocated.is_some() {
                    return Err(Error::CredentialConsumed);
                }
                if credential.mode == CredentialMode::SingleUse {
                    tx.execute(
                        "UPDATE credentials SET allocated = ?1 WHERE id = ?2",
                        params![server, proposed.credential],
                    )?;
                }
                admit(
                    &tx,
                    &self.signer,
                    &self.account,
                    &server,
                    Admission {
                        request: proposed,
                        enrollment_digest: request_digest,
                        confirmed_by: Some(request.actor),
                    },
                )?
            }
            MembershipOperation::ApproveClient(proof) => approve_client(
                &tx,
                &self.signer,
                &self.first_client,
                &self.account,
                &request.actor,
                &proof,
                clock,
            )?,
            MembershipOperation::ProveDirectoryKey(proof) => {
                let registration = proof.registration;
                if registration.endpoint != request.actor {
                    return Err(Error::UntrustedEndpoint);
                }
                registration.validate()?;
                let nonce = Zeroizing::new(super::statements::decode::<32>(&proof.response)?);
                let nonce_digest: [u8; 32] = Sha256::digest(&nonce[..]).into();
                let now = record_clock(&tx, clock)?;
                let expected: Option<Vec<u8>> = tx.query_row("SELECT nonce_digest FROM directory_key_challenges
                    WHERE endpoint_id = ?1 AND operation = ?2 AND agreement_key = ?3 AND challenge_id = ?4 AND expires_at > ?5",
                    params![actor, request.operation, registration.agreement_key, proof.challenge_id, now], |row| row.get(0),
                ).optional()?;
                if !expected.is_some_and(|expected| bool::from(expected.as_slice().ct_eq(&nonce_digest))) {
                    return Err(Error::InvalidArtifact);
                }
                if tx.query_row("SELECT EXISTS(SELECT 1 FROM directory_agreement_keys WHERE agreement_key = ?1 AND endpoint_id <> ?2)
                    OR EXISTS(SELECT 1 FROM retired_directory_agreement_keys WHERE agreement_key = ?1)",
                    params![registration.agreement_key, actor], |row| row.get(0))? {
                    return Err(Error::IdentityConflict);
                }
                tx.execute("INSERT INTO retired_directory_agreement_keys SELECT agreement_key FROM directory_agreement_keys
                    WHERE endpoint_id = ?1 AND agreement_key <> ?2 ON CONFLICT DO NOTHING",
                    params![actor, registration.agreement_key])?;
                tx.execute("INSERT INTO directory_agreement_keys (endpoint_id, agreement_key) VALUES (?1, ?2)
                    ON CONFLICT(endpoint_id) DO UPDATE SET agreement_key = excluded.agreement_key",
                    params![actor, registration.agreement_key])?;
                tx.execute("DELETE FROM directory_key_challenges WHERE endpoint_id = ?1", [&actor])?;
                tx.execute("INSERT INTO verified_directory_key_possession VALUES (?1, ?2)
                    ON CONFLICT(endpoint_id) DO UPDATE SET agreement_key = excluded.agreement_key",
                    params![actor, registration.agreement_key])?;
                append(
                    &tx,
                    &self.signer,
                    &self.account,
                    MembershipOperation::RegisterDirectoryKey(registration),
                )?
                .1
            }
            _ => return Err(Error::InvalidArtifact),
        };
        save_operation(&tx, &actor, &request.operation, &digest, &receipt)?;
        self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn events_after(&self, sequence: i64) -> Result<Vec<Signed>> {
        if sequence < 0 {
            return Err(Error::InvalidArtifact);
        }
        read_events_after(&self.connection, sequence, EVENT_PAGE_SIZE)
    }

    pub fn issue_directory_epoch(&mut self, signed: &Signed) -> Result<Signed> {
        let candidate: DirectoryEpochProposal = signed.read()?;
        let proposal: DirectoryEpochProposal = signed.verify(&candidate.actor.key()?)?;
        if proposal.account != self.account {
            return Err(Error::WrongAccount);
        }
        if !(0..MAX_SAFE_RELAY_SEQUENCE).contains(&proposal.expected_epoch)
            || !valid_id(&proposal.snapshot_digest, 64)
        {
            return Err(Error::InvalidArtifact);
        }
        let digest = signed.digest::<DirectoryEpochProposal>()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let witnessed = self.lease_witness.check(&tx, &self.account, &self.signer)?;
        require_actor(&tx, &self.first_client, &proposal.actor)?;
        if !directory_proposal_current(&tx, &proposal)?
            || directory_recipients_digest(&tx, &self.first_client)? != proposal.recipients_digest
        {
            return Err(Error::InvalidArtifact);
        }
        let current: Option<(i64, String, Vec<u8>)> = tx
            .query_row(
                "SELECT epoch, proposal_digest, receipt FROM directory_epoch WHERE singleton = 1",
                [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()?;
        if let Some((_, prior_digest, receipt)) = &current {
            if prior_digest == &digest {
                return unpack(receipt.clone());
            }
        }
        if current.as_ref().map_or(0, |entry| entry.0) != proposal.expected_epoch {
            return Err(Error::InvalidArtifact);
        }
        let epoch = proposal.expected_epoch + 1;
        let receipt = Signed::sign(&self.signer, &DirectoryEpochReceipt { epoch, proposal })?;
        tx.execute("INSERT INTO directory_epoch VALUES (1, ?1, ?2, ?3) ON CONFLICT(singleton) DO UPDATE
            SET epoch=excluded.epoch, proposal_digest=excluded.proposal_digest, receipt=excluded.receipt",
            params![epoch, digest, pack(&receipt)?])?;
        self.lease_witness.publish_security_change(&tx, &self.account, &self.signer, witnessed)?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn directory_epoch(&self) -> Result<Option<Signed>> {
        let current: Option<Vec<u8>> = self
            .connection
            .query_row(
                "SELECT receipt FROM directory_epoch WHERE singleton = 1",
                [],
                |row| row.get(0),
            )
            .optional()?;
        let Some(bytes) = current else {
            return Ok(None);
        };
        let receipt = unpack(bytes)?;
        let _: DirectoryEpochReceipt = receipt.verify(&self.signer.verifying_key())?;
        Ok(Some(receipt))
    }

    pub fn authorize_relay_routing(&mut self, signed: &Signed) -> Result<Signed> {
        let request = RelayRoutingRequest::verify(signed)?;
        if request.account != self.account {
            return Err(Error::WrongAccount);
        }
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let (location, location_receipt) =
            super::relay_location::read(&tx, &self.account, &self.signer.verifying_key())?
                .ok_or(Error::UntrustedEndpoint)?;
        if request.relay_origin != location.relay_origin
            || request.relay_account_id != location.relay_account_id
        {
            return Err(Error::WrongAccount);
        }
        let endpoint = request.endpoint.id()?;
        if is_removed(&tx, &endpoint)? {
            return Err(Error::UntrustedEndpoint);
        }
        let role = if client_exists(&tx, &endpoint)?
            || (location.sequence > 0 && request.endpoint == self.first_client) {
            RelayRoutingRole::Client
        } else if identity_exists(&tx, &endpoint)? {
            RelayRoutingRole::Server
        } else {
            return Err(Error::UntrustedEndpoint);
        };
        if role == RelayRoutingRole::Client && request.endpoint != self.first_client &&
            !tx.query_row("SELECT EXISTS(SELECT 1 FROM directory_agreement_keys AS active
                JOIN verified_directory_key_possession AS verified USING (endpoint_id)
                WHERE active.endpoint_id = ?1 AND active.agreement_key = verified.agreement_key)",
                [&endpoint], |row| row.get(0))? {
            return Err(Error::UntrustedEndpoint);
        }
        let (membership_sequence, membership_head) = tx.query_row(
            "SELECT sequence, head FROM account WHERE singleton = 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        if !(1..=MAX_SAFE_RELAY_SEQUENCE).contains(&membership_sequence) {
            return Err(Error::InvalidArtifact);
        }
        let receipt = Signed::sign(
            &self.signer,
            &RelayRoutingAuthorization {
                request,
                membership_sequence,
                membership_head,
                location_sequence: location.sequence,
                location_digest: location_receipt.digest::<RelayLocation>()?,
                role,
            },
        )?;
        tx.commit()?;
        Ok(receipt)
    }

    pub fn relay_routing_removals(&mut self, after: RelayRoutingCheckpoint) -> Result<Signed> {
        if !(0..=MAX_SAFE_RELAY_SEQUENCE).contains(&after.sequence) || !valid_id(&after.digest, 64)
        {
            return Err(Error::InvalidArtifact);
        }
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        self.lease_witness.check(&tx, &self.account, &self.signer)?;
        let authority = self.signer.verifying_key();
        let (location, location_receipt) =
            super::relay_location::read(&tx, &self.account, &authority)?
                .ok_or(Error::UntrustedEndpoint)?;
        if membership_digest(&tx, &self.account, after.sequence)? != after.digest {
            return Err(Error::InvalidArtifact);
        }
        let mut through = after.clone();
        let mut removals = Vec::new();
        for receipt in read_events_after(&tx, after.sequence, ROUTING_REMOVAL_PAGE_SIZE)? {
            let event: MembershipEvent = receipt.verify(&authority)?;
            if event.account != self.account
                || event.sequence != through.sequence + 1
                || event.sequence > MAX_SAFE_RELAY_SEQUENCE
                || event.previous != through.digest
            {
                return Err(Error::InvalidArtifact);
            }
            through = RelayRoutingCheckpoint {
                digest: receipt.digest::<MembershipEvent>()?,
                sequence: event.sequence,
            };
            if let MembershipOperation::RemoveIdentity(target) = event.change {
                let endpoint_id = target.id()?;
                if !is_removed(&tx, &endpoint_id)? {
                    return Err(Error::InvalidArtifact);
                }
                removals.push(RelayRoutingRemoval {
                    endpoint_id,
                    sequence: event.sequence,
                });
            }
        }
        let receipt = Signed::sign(
            &self.signer,
            &RelayRoutingRemovalPage {
                account: self.account.clone(),
                after,
                location_digest: location_receipt.digest::<RelayLocation>()?,
                location_sequence: location.sequence,
                removals,
                through,
            },
        )?;
        tx.commit()?;
        Ok(receipt)
    }

    pub(super) fn events_after_checkpoint(
        &self,
        sequence: i64,
        account: &str,
        digest: &str,
    ) -> Result<Vec<Signed>> {
        if account != self.account {
            return Err(Error::WrongAccount);
        }
        if !valid_id(digest, 64) || sequence < 0 {
            return Err(Error::InvalidArtifact);
        }
        let checkpoint = membership_digest(&self.connection, &self.account, sequence)?;
        if digest != checkpoint {
            return Err(Error::InvalidArtifact);
        }
        self.events_after(sequence)
    }

    fn check_request(&self, account: &str, operation: &str) -> Result<()> {
        if account != self.account {
            return Err(Error::WrongAccount);
        }
        if !valid_id(operation, 32) {
            return Err(Error::InvalidArtifact);
        }
        Ok(())
    }
}

fn validate_lease_stop_ticket(
    ticket: &Signed,
    destination: &MoveDestinationPin,
    scope: &relay_write_lease::Scope,
    location: &Signed,
    request: &RelayWriteLeaseStopRequest,
    now: i64,
) -> Result<()> {
    let offer = relay_move::verify(ticket, destination, &scope.location, location, now)?;
    if offer.request_id != request.request_id
        || ticket.digest::<RelayMoveTicket>()? != request.ticket_digest
    {
        return Err(Error::InvalidArtifact);
    }
    Ok(())
}

fn selected_lease_scope(
    tx: &Transaction,
    account: &str,
    signer: &SigningKey,
) -> Result<relay_write_lease::Scope> {
    let (location, receipt) = relay_location::read(tx, account, &signer.verifying_key())?
        .ok_or(Error::RelayLocationRequired)?;
    relay_write_lease::Scope::new(location, &receipt)
}

fn membership_digest(connection: &Connection, account: &str, sequence: i64) -> Result<String> {
    if sequence == 0 {
        return Ok(account.into());
    }
    let receipt: Vec<u8> = connection
        .query_row(
            "SELECT receipt FROM events WHERE sequence = ?1",
            [sequence],
            |row| row.get(0),
        )
        .optional()?
        .ok_or(Error::InvalidArtifact)?;
    unpack(receipt)?.digest::<MembershipEvent>()
}

fn read_events_after(connection: &Connection, sequence: i64, limit: u32) -> Result<Vec<Signed>> {
    let mut statement = connection
        .prepare("SELECT receipt FROM events WHERE sequence > ?1 ORDER BY sequence LIMIT ?2")?;
    let receipts = statement.query_map(params![sequence, limit], |row| row.get::<_, Vec<u8>>(0))?;
    receipts.map(|receipt| unpack(receipt?)).collect()
}

fn initialize_directory_possession(tx: &Transaction, account: &str, signer: &ed25519_dalek::VerifyingKey) -> Result<()> {
    let present: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table'
        AND name = 'retired_directory_agreement_keys')", [], |row| row.get(0))?;
    tx.execute_batch("CREATE TABLE IF NOT EXISTS directory_key_challenges (
        endpoint_id TEXT PRIMARY KEY NOT NULL, operation TEXT NOT NULL, request_digest TEXT NOT NULL,
        agreement_key TEXT NOT NULL, challenge_id TEXT NOT NULL, nonce_digest BLOB NOT NULL,
        expires_at INTEGER NOT NULL, receipt BLOB NOT NULL
    ) STRICT;
    CREATE INDEX IF NOT EXISTS directory_key_challenge_expiry ON directory_key_challenges(expires_at);
    CREATE TABLE IF NOT EXISTS verified_directory_key_possession (endpoint_id TEXT PRIMARY KEY NOT NULL,
        agreement_key TEXT NOT NULL) STRICT;
    CREATE TABLE IF NOT EXISTS retired_directory_agreement_keys (agreement_key TEXT PRIMARY KEY NOT NULL) STRICT;")?;
    if !present {
        let mut events = tx.prepare("SELECT receipt FROM events ORDER BY sequence")?;
        for row in events.query_map([], |row| row.get::<_, Vec<u8>>(0))? {
            let event: MembershipEvent = unpack(row?)?.verify(signer)?;
            if event.account != account { return Err(Error::WrongAccount); }
            if let MembershipOperation::RegisterDirectoryKey(registration) = event.change {
                tx.execute("INSERT INTO retired_directory_agreement_keys SELECT ?1 WHERE NOT EXISTS(
                    SELECT 1 FROM directory_agreement_keys WHERE agreement_key = ?1 AND endpoint_id = ?2
                ) ON CONFLICT DO NOTHING", params![registration.agreement_key, registration.endpoint.id()?])?;
            }
        }
    }
    Ok(())
}

fn record_clock(tx: &Transaction, (started_wall, started_at): (i64, Instant)) -> Result<i64> {
    let elapsed = i64::try_from(started_at.elapsed().as_secs()).map_err(|_| Error::Clock)?;
    let projected = started_wall.checked_add(elapsed).ok_or(Error::Clock)?;
    let now = wall_clock()?.max(projected);
    Ok(tx.query_row(
        "UPDATE account SET last_clock = max(last_clock, ?1) WHERE singleton = 1 RETURNING last_clock",
        [now], |row| row.get(0),
    )?)
}

fn wall_clock() -> Result<i64> {
    let elapsed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Clock)?;
    i64::try_from(elapsed.as_secs()).map_err(|_| Error::Clock)
}

fn wall_clock_millis() -> Result<i64> {
    let elapsed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Clock)?;
    i64::try_from(elapsed.as_millis()).map_err(|_| Error::Clock)
}

fn committed_move(tx: &Transaction, request_id: &str) -> Result<Option<(String, Signed)>> {
    let row: Option<(String, Vec<u8>)> = tx
        .query_row(
            "SELECT approval_digest, receipt FROM relay_move_commits WHERE request_id = ?1",
            [request_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    row.map(|(approval, receipt)| Ok((approval, unpack(receipt)?)))
        .transpose()
}

fn selected_inbox_generation(
    tx: &Transaction, selected: &RelayLocation, location: &Signed, authority: &ed25519_dalek::VerifyingKey,
) -> Result<Option<String>> {
    if selected.sequence == 0 {
        return Ok(None);
    }
    // Both move paths record the commit alongside the selected location in the same transaction.
    let mut statement = tx.prepare("SELECT receipt FROM relay_move_commits ORDER BY rowid DESC")?;
    let rows = statement.query_map([], |row| row.get::<_, Vec<u8>>(0))?;
    for bytes in rows {
        let receipt = unpack(bytes?)?;
        if let Ok(recovered) = receipt.verify::<RecoveryMoveCommit>(authority) {
            if &recovered.location != location {
                continue;
            }
            if recovered.account != selected.account || !valid_id(&recovered.ticket_digest, 64)
                || recovered.inbox_generation != super::relay_recovery_consent::recovery_inbox_generation(&recovered.ticket_digest)
            {
                return Err(Error::RelayLocationChanged);
            }
            return Ok(Some(recovered.inbox_generation));
        }
        let live: MoveCommit = receipt.verify(authority)?;
        if &live.location != location {
            continue;
        }
        if live.account != selected.account
            || live.inbox_generation.as_ref().is_some_and(|value| !valid_id(value, 64))
        {
            return Err(Error::RelayLocationChanged);
        }
        return Ok(live.inbox_generation);
    }
    Err(Error::RelayLocationChanged)
}

#[cfg(test)]
#[path = "authority_recovery_tests.rs"]
mod recovery_tests;

fn checked_recovery_ticket(
    tx: &Transaction, account: &str, signer: &SigningKey, stop_digest: &str, ticket: &Signed,
) -> Result<(RelayMoveTicket, RelayWriteLeaseStop, i64)> {
    let (location, receipt) =
        relay_location::read(tx, account, &signer.verifying_key())?.ok_or(Error::RelayLocationRequired)?;
    let scope = relay_write_lease::Scope::new(location, &receipt)?;
    let (stop, mut pin) = relay_write_lease::recovery_destination(tx, &scope, signer, stop_digest)?;
    // A new reservation has a new request ID, while its destination remains pinned.
    pin.request_id = ticket.read::<RelayMoveTicket>()?.request_id;
    let now = relay_write_lease::checked_wall_clock_ms(tx)?;
    let offer = relay_move::verify(ticket, &pin, &scope.location, &receipt, now)?;
    Ok((offer, stop, now))
}

fn validate_recovery_sections(
    tx: &Transaction, genesis: &Signed, authority: &ed25519_dalek::VerifyingKey, evidence: &VerifiedRecoveryEvidence,
    ticket: &RelayMoveTicket, stop: &RelayWriteLeaseStop, now: i64,
) -> Result<()> {
    let consent = &evidence.consent;
    let manifest = &evidence.manifest;
    evidence.fence.check(stop, &consent.ticket_digest, now)?;
    let issued = recovery_fence_receipt(tx, &evidence.fence.stop_digest, &consent.ticket_digest)?
        .ok_or(Error::InvalidArtifact)?;
    if issued.digest::<RecoveryWriteFence>()? != consent.fence_digest {
        return Err(Error::InvalidArtifact);
    }
    let (directory, receipt) = current_directory_receipt(tx, authority)?;
    let checkpoint = &manifest.membership_checkpoint;
    if !directory_proposal_current(tx, &directory.proposal)?
        || directory.proposal.account != consent.account
        || directory.proposal.membership_sequence != checkpoint.sequence
        || directory.proposal.membership_head != checkpoint.digest
        || manifest.artifact("directory")?.provenance_digest != receipt.digest::<DirectoryEpochReceipt>()?
    {
        return Err(Error::InvalidArtifact);
    }
    let sections = native_sections(tx, genesis, &ticket.required_features)?;
    for (kind, bytes) in [
        ("membership", sections.membership),
        ("enrollmentAllocations", sections.enrollment_allocations),
        ("relayConfiguration", sections.relay_configuration),
    ] {
        if !manifest.artifact(kind)?.matches(&bytes, &checkpoint.digest) {
            return Err(Error::InvalidArtifact);
        }
    }
    Ok(())
}

fn recovery_fence_receipt(tx: &Transaction, stop_digest: &str, ticket_digest: &str) -> Result<Option<Signed>> {
    let bytes: Option<Vec<u8>> = tx.query_row(
        "SELECT receipt FROM relay_recovery_write_fences WHERE stop_digest = ?1 AND ticket_digest = ?2",
        params![stop_digest, ticket_digest], |row| row.get(0),
    ).optional()?;
    bytes.map(unpack).transpose()
}

fn verified_current_move(
    tx: &Transaction, account: &str, authority: &ed25519_dalek::VerifyingKey, signed: &Signed,
) -> Result<(MoveCommit, RelayLocation)> {
    let commit: MoveCommit = signed.verify(authority)?;
    let location = verified_ordered_move_location(tx, account, authority, signed, &commit.request_id,
        &commit.location, commit.membership_sequence, &commit.membership_head)?;
    if commit.account != account { return Err(Error::RelayLocationChanged); }
    Ok((commit, location))
}

fn verified_current_recovery_move(
    tx: &Transaction, account: &str, authority: &ed25519_dalek::VerifyingKey, signed: &Signed,
) -> Result<(RecoveryMoveCommit, RelayLocation)> {
    let commit: RecoveryMoveCommit = signed.verify(authority)?;
    let location = verified_ordered_move_location(tx, account, authority, signed, &commit.request_id,
        &commit.location, commit.membership_sequence, &commit.membership_head)?;
    if commit.account != account { return Err(Error::RelayLocationChanged); }
    Ok((commit, location))
}

fn verified_ordered_move_location(
    tx: &Transaction, account: &str, authority: &ed25519_dalek::VerifyingKey, signed: &Signed, request_id: &str,
    committed_location: &Signed, membership_sequence: i64, membership_head: &str,
) -> Result<RelayLocation> {
    let (_, stored) = committed_move(tx, request_id)?.ok_or(Error::InvalidArtifact)?;
    let (location, current) = relay_location::read(tx, account, authority)?.ok_or(Error::RelayLocationRequired)?;
    let (sequence, head) = live_membership_checkpoint(tx)?;
    if &stored != signed || &current != committed_location
        || sequence < membership_sequence
        || membership_digest(tx, account, membership_sequence)? != membership_head
        || membership_digest(tx, account, sequence)? != head {
        return Err(Error::RelayLocationChanged);
    }
    Ok(location)
}

fn live_membership_checkpoint(tx: &Transaction) -> Result<(i64, String)> {
    Ok(tx.query_row("SELECT sequence, head FROM account WHERE singleton = 1", [],
        |row| Ok((row.get(0)?, row.get(1)?)))?)
}

struct MoveSectionDigests {
    membership: String,
    allocations: String,
    configuration: String,
}

fn move_section_digest(section: &str) -> String {
    hex::encode(Sha256::digest(section.as_bytes()))
}

fn move_section_digests(tx: &Transaction, genesis: &Signed, features: &[String]) -> Result<MoveSectionDigests> {
    let sections = native_sections(tx, genesis, features)?;
    Ok(MoveSectionDigests {
        membership: move_section_digest(&sections.membership),
        allocations: move_section_digest(&sections.enrollment_allocations),
        configuration: move_section_digest(&sections.relay_configuration),
    })
}

fn store_move_section_digests(tx: &Transaction, request_id: &str, digests: &MoveSectionDigests) -> Result<()> {
    tx.execute("INSERT INTO relay_move_commit_sections VALUES (?1, ?2, ?3, ?4)",
        params![request_id, digests.membership, digests.allocations, digests.configuration])?;
    Ok(())
}

fn committed_move_section_digests(tx: &Transaction, commit: &MoveCommit, genesis: &Signed,
    features: &[String]) -> Result<MoveSectionDigests> {
    let saved = tx.query_row("SELECT membership_digest, allocation_digest, configuration_digest FROM relay_move_commit_sections WHERE request_id = ?1",
        [&commit.request_id], |row| Ok(MoveSectionDigests {
            membership: row.get(0)?, allocations: row.get(1)?, configuration: row.get(2)?,
        })).optional()?;
    if let Some(saved) = saved { return Ok(saved); }
    // An earlier commit can recover this evidence while its membership still describes the live export.
    if live_membership_checkpoint(tx)? != (commit.membership_sequence, commit.membership_head.clone()) {
        return Err(Error::InvalidArtifact);
    }
    let frozen = move_section_digests(tx, genesis, features)?;
    store_move_section_digests(tx, &commit.request_id, &frozen)?;
    Ok(frozen)
}

fn validate_move_authorization(account: &str, commit_digest: &str, destination_id: &str,
    destination_origin: &str, membership_sequence: i64, membership_head: &str, challenge: &str,
    expires_at: i64, signed_commit: &Signed, commit: &MoveCommit, destination: &RelayLocation) -> Result<()> {
    validate_move_proof_target(account, commit_digest, destination_id, destination_origin, challenge,
        expires_at, &signed_commit.digest::<MoveCommit>()?, destination)?;
    if account != commit.account || membership_sequence != commit.membership_sequence || membership_head != commit.membership_head {
        return Err(Error::InvalidArtifact);
    }
    Ok(())
}

fn validate_move_proof_target(account: &str, commit_digest: &str, destination_id: &str,
    destination_origin: &str, challenge: &str, expires_at: i64, expected_digest: &str, destination: &RelayLocation,
) -> Result<()> {
    let now = wall_clock_millis()?;
    if account != destination.account || commit_digest != expected_digest
        || destination_id != destination.relay_account_id || destination_origin != destination.relay_origin
        || expires_at <= now || expires_at.saturating_sub(now) > 60_000
        || super::statements::decode::<32>(challenge).is_err() {
        return Err(Error::InvalidArtifact);
    }
    Ok(())
}

fn record_move_installation_approval(
    tx: &Transaction, request_id: &str, snapshot_digest: &str, directory_receipt_digest: &str,
) -> Result<()> {
    tx.execute("INSERT INTO relay_move_installations VALUES (?1, ?2, ?3) ON CONFLICT DO NOTHING",
        params![request_id, snapshot_digest, directory_receipt_digest])?;
    let settled = approved_move_installation(tx, request_id)?.ok_or(Error::InvalidArtifact)?;
    if (settled.0.as_str(), settled.1.as_str()) != (snapshot_digest, directory_receipt_digest) {
        return Err(Error::IdentityConflict);
    }
    Ok(())
}

fn approved_move_installation(tx: &Transaction, request_id: &str) -> Result<Option<(String, String)>> {
    Ok(tx.query_row("SELECT snapshot_digest, directory_receipt_digest FROM relay_move_installations WHERE request_id = ?1",
        [request_id], |row| Ok((row.get(0)?, row.get(1)?))).optional()?)
}

fn current_directory_receipt(tx: &Transaction, authority: &ed25519_dalek::VerifyingKey) -> Result<(DirectoryEpochReceipt, Signed)> {
    let bytes: Vec<u8> = tx.query_row("SELECT receipt FROM directory_epoch WHERE singleton = 1", [], |row| row.get(0))
        .optional()?.ok_or(Error::InvalidArtifact)?;
    let receipt = unpack(bytes)?;
    Ok((receipt.verify(authority)?, receipt))
}

fn verified_directory_section(commit: &MoveCommit, authority: &ed25519_dalek::VerifyingKey, text: &str) -> Result<String> {
    #[derive(Serialize, serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Section { records: Vec<Record>, version: u8 }
    #[derive(Serialize, serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Record { ciphertext: String, epoch: i64 }
    #[derive(Serialize, serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Publication { receipt: Signed, snapshot: String }
    let section: Section = serde_json::from_str(text).map_err(|_| Error::InvalidArtifact)?;
    if section.version != 1 || section.records.len() != 1 || super::statements::canonical(&section)? != text.as_bytes() {
        return Err(Error::InvalidArtifact);
    }
    let record = &section.records[0];
    let publication_bytes = URL_SAFE_NO_PAD.decode(&record.ciphertext).map_err(|_| Error::InvalidArtifact)?;
    if URL_SAFE_NO_PAD.encode(&publication_bytes) != record.ciphertext { return Err(Error::InvalidArtifact); }
    let publication: Publication = serde_json::from_slice(&publication_bytes).map_err(|_| Error::InvalidArtifact)?;
    if super::statements::canonical(&publication)? != publication_bytes { return Err(Error::InvalidArtifact); }
    let snapshot = STANDARD.decode(&publication.snapshot).map_err(|_| Error::InvalidArtifact)?;
    let directory: DirectoryEpochReceipt = publication.receipt.verify(authority)?;
    let signed_digest = publication.receipt.digest::<DirectoryEpochReceipt>()?;
    if snapshot.is_empty() || snapshot.len() > 12 * 1024 * 1024 || STANDARD.encode(&snapshot) != publication.snapshot
        || signed_digest != commit.directory_receipt_digest || directory.epoch != record.epoch
        || directory.proposal.account != commit.account || directory.proposal.membership_sequence != commit.membership_sequence
        || directory.proposal.membership_head != commit.membership_head
        || directory.proposal.snapshot_digest != hex::encode(Sha256::digest(snapshot))
        { return Err(Error::InvalidArtifact); }
    Ok(signed_digest)
}

fn move_intent(tx: &Transaction, request_id: &str) -> Result<Option<(Signed, Option<Signed>)>> {
    let record: Option<(Vec<u8>, Option<Vec<u8>>)> = tx
        .query_row(
            "SELECT authorization, abort FROM relay_move_intents WHERE request_id = ?1",
            [request_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    record
        .map(|(authorization, abort)| Ok((unpack(authorization)?, abort.map(unpack).transpose()?)))
        .transpose()
}

fn require_actor(
    tx: &Transaction,
    first_client: &SigningIdentity,
    actor: &SigningIdentity,
) -> Result<()> {
    let id = actor.id()?;
    if is_removed(tx, &id)?
        || (actor != first_client && !identity_exists(tx, &id)? && !client_exists(tx, &id)?)
    {
        return Err(Error::UntrustedEndpoint);
    }
    Ok(())
}

fn identity_exists(tx: &Transaction, id: &str) -> Result<bool> {
    Ok(tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM admissions WHERE id = ?1)",
        [id],
        |row| row.get(0),
    )?)
}

fn directory_proposal_current(
    connection: &Connection,
    proposal: &DirectoryEpochProposal,
) -> Result<bool> {
    let current: (i64, String) = connection.query_row(
        "SELECT sequence, head FROM account WHERE singleton = 1",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    Ok(current.0 == proposal.membership_sequence && current.1 == proposal.membership_head)
}

fn directory_recipients_digest(tx: &Transaction, founder: &SigningIdentity) -> Result<String> {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Recipient {
        agreement_key: String,
        endpoint_id: String,
    }

    let mut statement = tx.prepare("WITH active(id) AS (SELECT id FROM admissions UNION SELECT id FROM client_admissions UNION SELECT ?1)
        SELECT directory_agreement_keys.agreement_key, active.id FROM active
        LEFT JOIN directory_agreement_keys ON directory_agreement_keys.endpoint_id = active.id
        WHERE NOT EXISTS(SELECT 1 FROM tombstones WHERE tombstones.id = active.id) ORDER BY active.id")?;
    let recipients = statement
        .query_map([founder.id()?], |row| {
            Ok(Recipient {
                agreement_key: row.get(0)?,
                endpoint_id: row.get(1)?,
            })
        })?
        .collect::<std::result::Result<Vec<_>, _>>()?;
    if recipients.is_empty() {
        return Err(Error::UntrustedEndpoint);
    }
    let encoded = serde_json::to_vec(&recipients).map_err(|_| Error::InvalidArtifact)?;
    let mut digest = Sha256::new();
    digest.update(b"myterm-account-v1:directory-recipients\0");
    digest.update(encoded);
    Ok(hex::encode(digest.finalize()))
}

fn native_sections(tx: &Transaction, genesis: &Signed, features: &[String]) -> Result<NativeMoveSections> {
    #[derive(Serialize)]
    struct Section<T> { records: T, version: u8 }
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Allocation { allocated_to: Option<String>, credential_id: String, issue_sequence: i64, revoked: bool }
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Configuration<'a> { required_features: &'a [String] }
    fn encode<T: Serialize>(records: T) -> Result<String> {
        String::from_utf8(super::statements::canonical(&Section { records, version: 1 })?)
            .map_err(|_| Error::InvalidArtifact)
    }
    let mut statement = tx.prepare("SELECT receipt FROM events ORDER BY sequence")?;
    let mut history = vec![genesis.clone()];
    let mut exported_bytes = pack(genesis)?.len();
    for row in statement.query_map([], |row| row.get::<_, Vec<u8>>(0))? {
        let receipt = row?;
        exported_bytes = exported_bytes.saturating_add(receipt.len() + 1);
        if exported_bytes > MAX_NATIVE_MOVE_EXPORT_BYTES { return Err(Error::InvalidArtifact); }
        history.push(unpack(receipt)?);
    }
    let mut statement = tx.prepare("SELECT allocated, id, issue_sequence, revoked FROM credentials ORDER BY id")?;
    let mut credentials = Vec::new();
    for row in statement.query_map([], |row| Ok(Allocation {
        allocated_to: row.get(0)?, credential_id: row.get(1)?, issue_sequence: row.get(2)?, revoked: row.get(3)?,
    }))? {
        let allocation = row?;
        exported_bytes = exported_bytes.saturating_add(serde_json::to_vec(&allocation).map_err(|_| Error::InvalidArtifact)?.len() + 1);
        if exported_bytes > MAX_NATIVE_MOVE_EXPORT_BYTES { return Err(Error::InvalidArtifact); }
        credentials.push(allocation);
    }
    Ok(NativeMoveSections {
        membership: encode(history)?, enrollment_allocations: encode(credentials)?,
        relay_configuration: encode([Configuration { required_features: features }])?,
    })
}

fn client_exists(tx: &Transaction, id: &str) -> Result<bool> {
    Ok(tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM client_admissions WHERE id = ?1)",
        [id],
        |row| row.get(0),
    )?)
}

fn holder_exists(tx: &Transaction, id: &str) -> Result<bool> {
    Ok(tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM credentials WHERE holder = ?1)",
        [id],
        |row| row.get(0),
    )?)
}

fn is_removed(tx: &Transaction, id: &str) -> Result<bool> {
    Ok(tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM tombstones WHERE id = ?1)",
        [id],
        |row| row.get(0),
    )?)
}

fn check_server_role(
    tx: &Transaction,
    authority: &SigningKey,
    first_client: &SigningIdentity,
    server: &SigningIdentity,
    id: &str,
) -> Result<()> {
    if is_removed(tx, id)? {
        return Err(Error::IdentityRemoved);
    }
    if server == first_client
        || server == &SigningIdentity::from_key(authority)
        || holder_exists(tx, id)?
        || client_exists(tx, id)?
    {
        return Err(Error::IdentityConflict);
    }
    Ok(())
}

fn approve_client(
    tx: &Transaction,
    signer: &SigningKey,
    founder: &SigningIdentity,
    account: &str,
    approver: &SigningIdentity,
    signed: &Signed,
    clock: (i64, Instant),
) -> Result<Signed> {
    let untrusted: ClientApprovalProof = signed.read()?;
    let proof: ClientApprovalProof = signed.verify(&untrusted.applicant.key()?)?;
    if proof.account != account {
        return Err(Error::WrongAccount);
    }
    if &proof.approver != approver
        || &proof.applicant == approver
        || !valid_id(&proof.transcript_digest, 64)
    {
        return Err(Error::InvalidArtifact);
    }
    let client = proof.applicant.id()?;
    if is_removed(tx, &client)? {
        return Err(Error::IdentityRemoved);
    }
    if &proof.applicant == founder
        || proof.applicant == SigningIdentity::from_key(signer)
        || identity_exists(tx, &client)?
        || holder_exists(tx, &client)?
    {
        return Err(Error::IdentityConflict);
    }
    let digest = signed.digest::<ClientApprovalProof>()?;
    let previous = tx.query_row(
        "SELECT a.request_digest, e.receipt FROM client_admissions a JOIN events e ON e.sequence = a.sequence WHERE a.id = ?1",
        [&client], |row| Ok((row.get::<_, String>(0)?, row.get::<_, Vec<u8>>(1)?)),
    ).optional()?;
    if let Some((previous_digest, receipt)) = previous {
        return if previous_digest == digest {
            unpack(receipt)
        } else {
            Err(Error::IdentityConflict)
        };
    }
    let now = record_clock(tx, clock)?;
    if proof.expires_at <= now || proof.expires_at - now > CLIENT_APPROVAL_MAX_AGE_SECONDS {
        return Err(Error::InvalidArtifact);
    }
    let (sequence, receipt) = append(
        tx,
        signer,
        account,
        MembershipOperation::AdmitClient(ClientAdmission {
            client: proof.applicant,
            approved_by: proof.approver,
            proof: signed.clone(),
        }),
    )?;
    tx.execute(
        "INSERT INTO client_admissions (id, request_digest, sequence) VALUES (?1, ?2, ?3)",
        params![client, digest, sequence],
    )?;
    Ok(receipt)
}

fn admission_retry(tx: &Transaction, id: &str, digest: &str) -> Result<Option<Signed>> {
    let prior = tx.query_row(
        "SELECT a.request_digest, e.receipt FROM admissions a JOIN events e ON e.sequence = a.sequence WHERE a.id = ?1",
        [id], |row| Ok((row.get::<_, String>(0)?, row.get::<_, Vec<u8>>(1)?)),
    ).optional()?;
    match prior {
        Some((previous, _)) if previous != digest => Err(Error::IdentityConflict),
        Some((_, receipt)) => Ok(Some(unpack(receipt)?)),
        None => Ok(None),
    }
}

fn admit(
    tx: &Transaction,
    signer: &SigningKey,
    account: &str,
    server: &str,
    admission: Admission,
) -> Result<Signed> {
    let digest = admission.enrollment_digest.clone();
    let (sequence, receipt) = append(tx, signer, account, MembershipOperation::Admit(admission))?;
    tx.execute(
        "INSERT INTO admissions (id, request_digest, sequence) VALUES (?1, ?2, ?3)",
        params![server, digest, sequence],
    )?;
    Ok(receipt)
}

fn append(
    tx: &Transaction,
    signer: &SigningKey,
    account: &str,
    change: MembershipOperation,
) -> Result<(i64, Signed)> {
    let (last_sequence, previous): (i64, String) = tx.query_row(
        "SELECT sequence, head FROM account WHERE singleton = 1",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    let sequence = last_sequence.checked_add(1).ok_or(Error::InvalidArtifact)?;
    let event = MembershipEvent {
        account: account.into(),
        sequence,
        previous,
        change,
    };
    let receipt = Signed::sign(signer, &event)?;
    tx.execute(
        "INSERT INTO events (sequence, receipt) VALUES (?1, ?2)",
        params![sequence, pack(&receipt)?],
    )?;
    tx.execute(
        "UPDATE account SET sequence = ?1, head = ?2 WHERE singleton = 1",
        params![sequence, receipt.digest::<MembershipEvent>()?],
    )?;
    Ok((sequence, receipt))
}

fn operation_result(
    tx: &Transaction,
    actor: &str,
    operation: &str,
    digest: &str,
) -> Result<Option<Signed>> {
    let prior = tx
        .query_row(
            "SELECT request_digest, result FROM operations WHERE actor = ?1 AND operation = ?2",
            [actor, operation],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, Vec<u8>>(1)?)),
        )
        .optional()?;
    match prior {
        Some((previous, _)) if previous != digest => Err(Error::IdentityConflict),
        Some((_, result)) => Ok(Some(unpack(result)?)),
        None => Ok(None),
    }
}

fn save_operation(
    tx: &Transaction,
    actor: &str,
    operation: &str,
    digest: &str,
    result: &Signed,
) -> Result<()> {
    tx.execute(
        "INSERT INTO operations (actor, operation, request_digest, result) VALUES (?1, ?2, ?3, ?4)",
        params![actor, operation, digest, pack(result)?],
    )?;
    Ok(())
}

fn pack(signed: &Signed) -> Result<Vec<u8>> {
    serde_json::to_vec(signed).map_err(|_| Error::InvalidArtifact)
}

fn unpack(bytes: Vec<u8>) -> Result<Signed> {
    serde_json::from_slice(&bytes).map_err(|_| Error::InvalidArtifact)
}
