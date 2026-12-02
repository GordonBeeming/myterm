use super::statements::{canonical, valid_id, Statement};
use super::{
    Error, MoveActivation, MoveInstallationSection, RelayMoveTicket, RelayRoutingCheckpoint, RelayWriteLeaseStop,
    Result, Signed, SigningIdentity,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RecoveryClockAcceptance {
    pub account: String,
    pub adoption_digest: String,
    pub authority_clock: String,
    pub clock_evidence_digest: String,
    pub expires_at: i64,
    pub lease_protocol: i64,
    pub location_digest: String,
    pub maximum_authority_lead_ms: i64,
    pub reviewed_at: i64,
    pub restore_evidence_digest: String,
}

impl Statement for RecoveryClockAcceptance {
    const PURPOSE: &'static str = "relay-recovery-clock-acceptance";
}

impl RecoveryClockAcceptance {
    pub(super) fn check(&self, stop: &RelayWriteLeaseStop, adoption_digest: &str, now: i64) -> Result<()> {
        if self.account != stop.account || self.location_digest != stop.location_digest
            || self.adoption_digest != adoption_digest
            || self.authority_clock != "macos-boot-continuous-v1"
            || self.lease_protocol != super::relay_write_lease::LEASE_PROTOCOL
            || !valid_id(&self.clock_evidence_digest, 64) || !valid_id(&self.restore_evidence_digest, 64)
            || !(0..=super::relay_write_lease::WAIT_MARGIN_MS).contains(&self.maximum_authority_lead_ms)
            || !(1..=now).contains(&self.reviewed_at)
            || !(now + 1..=9_007_199_254_740_991).contains(&self.expires_at)
        {
            return Err(Error::RelayRecoveryClockAcceptanceRequired);
        }
        Ok(())
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RecoveryFenceRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub stop_digest: String,
    pub ticket_digest: String,
}

impl Statement for RecoveryFenceRequest {
    const PURPOSE: &'static str = "relay-write-fence-request";
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RecoveryConsentInput {
    pub consent: Signed,
    pub fence: Signed,
    pub manifest: RecoveryManifest,
    pub ticket: Signed,
}

pub(super) struct VerifiedRecoveryEvidence {
    pub consent: RecoveryConsent,
    pub consent_digest: String,
    pub fence: RecoveryWriteFence,
    pub manifest: RecoveryManifest,
}

impl VerifiedRecoveryEvidence {
    pub fn verify(input: RecoveryConsentInput, account: &str, authority: &ed25519_dalek::VerifyingKey) -> Result<(Self, Signed)> {
        let candidate: RecoveryConsent = input.consent.read()?;
        let consent: RecoveryConsent = input.consent.verify(&candidate.actor.key()?)?;
        let fence = input.fence.verify(authority)?;
        let manifest = input.manifest;
        if !consent.accepts_possible_loss_of_newer_updates
            || consent.account != account
            || manifest.account != account
            || consent.manifest_digest != manifest.validated_digest()?
            || consent.fence_digest != input.fence.digest::<RecoveryWriteFence>()?
            || consent.membership_head != manifest.membership_checkpoint.digest
            || consent.membership_sequence != manifest.membership_checkpoint.sequence
            || consent.ticket_digest != manifest.ticket_digest
            || consent.ticket_digest != input.ticket.digest::<RelayMoveTicket>()?
        {
            return Err(Error::InvalidArtifact);
        }
        Ok((Self {
            consent,
            consent_digest: input.consent.digest::<RecoveryConsent>()?,
            fence,
            manifest,
        }, input.ticket))
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RecoveryPreparationInput {
    pub evidence: RecoveryConsentInput,
    pub prepared: Signed,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct CommitRecoveryMoveInput {
    pub preparation: RecoveryPreparationInput,
    pub approval: Signed,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RecoveryInstallationInput {
    pub commit: Signed,
    pub manifest: RecoveryManifest,
    pub request: Signed,
}

#[derive(Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct RecoveryMoveActivation {
    pub activation: MoveActivation,
    pub inbox_generation: String,
}

impl Statement for RecoveryMoveActivation {
    const PURPOSE: &'static str = "relay-move-recovery-activation";
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct RecoveryMoveActivationRequest {
    pub actor: SigningIdentity,
    pub proof: RecoveryMoveActivation,
}

impl Statement for RecoveryMoveActivationRequest {
    const PURPOSE: &'static str = "relay-move-recovery-activation-request";
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct RecoveryFinalApproval {
    pub account: String,
    pub actor: SigningIdentity,
    pub consent_digest: String,
    pub prepared_digest: String,
}

impl Statement for RecoveryFinalApproval {
    const PURPOSE: &'static str = "relay-move-recovery-final-approval";
}

#[derive(Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct RecoveryMoveCommit {
    pub account: String,
    pub consent_digest: String,
    pub directory_receipt_digest: String,
    pub fence_digest: String,
    pub inbox_generation: String,
    pub location: Signed,
    pub manifest_digest: String,
    pub membership_head: String,
    pub membership_sequence: i64,
    pub prepared_digest: String,
    pub previous: String,
    pub request_id: String,
    pub snapshot_digest: String,
    pub ticket_digest: String,
}

impl Statement for RecoveryMoveCommit {
    const PURPOSE: &'static str = "relay-move-recovery-commit";
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RecoveryManifest {
    pub account: String,
    pub artifacts: Vec<Artifact>,
    pub membership_checkpoint: RelayRoutingCheckpoint,
    pub omitted_sections: Vec<String>,
    pub ticket_digest: String,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Artifact {
    byte_count: usize,
    pub(super) digest: String,
    format_version: u32,
    kind: String,
    pub(super) provenance_digest: String,
}

impl Artifact {
    pub(super) fn matches(&self, bytes: &str, provenance: &str) -> bool {
        self.provenance_digest == provenance
            && self.byte_count == bytes.len()
            && self.digest == hex::encode(Sha256::digest(bytes.as_bytes()))
    }
}

impl RecoveryManifest {
    pub(super) fn artifact(&self, kind: &str) -> Result<&Artifact> {
        self.artifacts
            .iter()
            .find(|entry| entry.kind == kind)
            .ok_or(Error::InvalidArtifact)
    }

    pub(super) fn validated_digest(&self) -> Result<String> {
        let mut required = [
            "directory",
            "enrollmentAllocations",
            "membership",
            "relayConfiguration",
        ]
        .to_vec();
        let mut omissions = vec![
            "inboxAcknowledgements",
            "pendingOperations",
            "routingProjection",
        ];
        if self
            .artifacts
            .first()
            .is_some_and(|entry| entry.kind == "currentState")
        {
            required.insert(0, "currentState");
        } else {
            omissions.insert(0, "currentState");
        }
        let checkpoint = &self.membership_checkpoint;
        if !valid_id(&self.account, 64)
            || !valid_id(&self.ticket_digest, 64)
            || !valid_id(&checkpoint.digest, 64)
            || !(0..=9_007_199_254_740_990).contains(&checkpoint.sequence)
            || (checkpoint.sequence == 0) != (checkpoint.digest == self.account)
            || self
                .artifacts
                .iter()
                .map(|entry| entry.kind.as_str())
                .ne(required)
            || self
                .omitted_sections
                .iter()
                .map(String::as_str)
                .ne(omissions)
            || self.artifacts.iter().any(|entry| {
                !(1..=6 * 1024 * 1024).contains(&entry.byte_count)
                    || entry.format_version != 1
                    || !valid_id(&entry.digest, 64)
                    || !valid_id(&entry.provenance_digest, 64)
            })
        {
            return Err(Error::InvalidArtifact);
        }
        let mut hash = Sha256::new();
        hash.update(b"myterm-account-v1:relay-move-recovery-manifest\0");
        hash.update(canonical(self)?);
        Ok(hex::encode(hash.finalize()))
    }

    pub(super) fn installation_sections(&self) -> Vec<MoveInstallationSection> {
        let mut sections: Vec<_> = self
            .artifacts
            .iter()
            .map(|artifact| MoveInstallationSection {
                kind: artifact.kind.clone(),
                plaintext_digest: artifact.digest.clone(),
            })
            .collect();
        let empty_records = hex::encode(Sha256::digest(br#"{"records":[],"version":1}"#));
        for kind in ["inboxAcknowledgements", "pendingOperations"] {
            sections.push(MoveInstallationSection {
                kind: kind.into(),
                plaintext_digest: empty_records.clone(),
            });
        }
        if self.omitted_sections.iter().any(|section| section == "currentState") {
            sections.push(MoveInstallationSection {
                kind: "currentState".into(),
                plaintext_digest: hex::encode(Sha256::digest(br#"{"record":null,"version":1}"#)),
            });
        }
        sections.sort_by(|a, b| a.kind.cmp(&b.kind));
        sections
    }

    pub(super) fn snapshot_digest(&self) -> Result<String> {
        let mut hash = Sha256::new();
        hash.update(b"myterm-account-v1:relay-move-installation-sections\0");
        hash.update(canonical(&self.installation_sections())?);
        Ok(hex::encode(hash.finalize()))
    }

    pub(super) fn inbox_generation(&self) -> String {
        recovery_inbox_generation(&self.ticket_digest)
    }
}

pub(super) fn recovery_inbox_generation(ticket_digest: &str) -> String {
    let mut hash = Sha256::new();
    hash.update(b"myterm-account-v1:relay-move-recovery-inbox-generation\0");
    hash.update(ticket_digest.as_bytes());
    hex::encode(hash.finalize())
}

#[derive(Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct RecoveryPrepared {
    account: String,
    consent_digest: String,
    destination_account_id: String,
    destination_origin: String,
    pub directory_receipt_digest: String,
    expires_at: i64,
    fence_digest: String,
    pub inbox_generation: String,
    manifest_digest: String,
    membership_head: String,
    membership_sequence: i64,
    previous: String,
    request_id: String,
    pub snapshot_digest: String,
    ticket_digest: String,
}

impl Statement for RecoveryPrepared {
    const PURPOSE: &'static str = "relay-move-recovery-prepared";
}

impl RecoveryPrepared {
    pub(super) fn verify(
        signed: &Signed,
        ticket: &RelayMoveTicket,
        consent: &RecoveryConsent,
        consent_digest: String,
        manifest: &RecoveryManifest,
    ) -> Result<Self> {
        let prepared: Self = signed.verify(&ticket.signing_key.key()?)?;
        let expected = Self {
            account: ticket.account.clone(),
            consent_digest,
            destination_account_id: ticket.destination_account_id.clone(),
            destination_origin: ticket.destination_origin.clone(),
            directory_receipt_digest: manifest.artifact("directory")?.provenance_digest.clone(),
            expires_at: ticket.expires_at,
            fence_digest: consent.fence_digest.clone(),
            inbox_generation: manifest.inbox_generation(),
            manifest_digest: consent.manifest_digest.clone(),
            membership_head: consent.membership_head.clone(),
            membership_sequence: consent.membership_sequence,
            previous: ticket.previous.clone(),
            request_id: ticket.request_id.clone(),
            snapshot_digest: manifest.snapshot_digest()?,
            ticket_digest: consent.ticket_digest.clone(),
        };
        if prepared != expected {
            return Err(Error::InvalidArtifact);
        }
        Ok(prepared)
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct RecoveryConsent {
    pub accepts_possible_loss_of_newer_updates: bool,
    pub account: String,
    pub actor: SigningIdentity,
    pub fence_digest: String,
    pub manifest_digest: String,
    pub membership_head: String,
    pub membership_sequence: i64,
    pub ticket_digest: String,
}

impl Statement for RecoveryConsent {
    const PURPOSE: &'static str = "relay-move-recovery-consent";
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct RecoveryWriteFence {
    pub account: String,
    pub deadline: i64,
    pub fenced_at: i64,
    pub location_digest: String,
    pub location_sequence: i64,
    pub relay_account_id: String,
    pub relay_origin: String,
    pub request_id: String,
    pub stop_digest: String,
    pub ticket_digest: String,
}

impl Statement for RecoveryWriteFence {
    const PURPOSE: &'static str = "relay-write-fence";
}

impl RecoveryWriteFence {
    pub(super) fn check(
        &self,
        stop: &RelayWriteLeaseStop,
        ticket_digest: &str,
        now: i64,
    ) -> Result<()> {
        let earliest = stop
            .deadline
            .max(stop.stopped_at)
            .checked_add(super::relay_write_lease::WAIT_MARGIN_MS + 1)
            .ok_or(Error::Clock)?;
        if self.account != stop.account
            || self.deadline != stop.deadline
            || self.location_digest != stop.location_digest
            || self.location_sequence != stop.location_sequence
            || self.relay_account_id != stop.relay_account_id
            || self.relay_origin != stop.relay_origin
            || self.request_id != stop.request_id
            || self.ticket_digest != ticket_digest
            || !(earliest..=now).contains(&self.fenced_at)
        {
            return Err(Error::InvalidArtifact);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_manifest_has_the_swift_digest_and_excludes_the_old_inbox() {
        let provenance = "d".repeat(64);
        let mut manifest = RecoveryManifest {
            account: "a".repeat(64),
            artifacts: [
                ("directory", "directory bytes"),
                ("enrollmentAllocations", "allocations"),
                ("membership", "membership"),
                ("relayConfiguration", "configuration"),
            ]
            .into_iter()
            .map(|(kind, bytes)| Artifact {
                byte_count: bytes.len(),
                digest: hex::encode(Sha256::digest(bytes)),
                format_version: 1,
                kind: kind.into(),
                provenance_digest: provenance.clone(),
            })
            .collect(),
            membership_checkpoint: RelayRoutingCheckpoint {
                digest: provenance,
                sequence: 1,
            },
            omitted_sections: [
                "currentState",
                "inboxAcknowledgements",
                "pendingOperations",
                "routingProjection",
            ]
            .map(str::to_owned)
            .to_vec(),
            ticket_digest: "b".repeat(64),
        };
        assert_eq!(
            manifest.validated_digest().unwrap(),
            "b5c7ce3746d1c15a5faeb9fc05db14d29487fb998b5f77d9c217d530919315a1"
        );
        let destination = ed25519_dalek::SigningKey::from_bytes(&[42; 32]);
        let ticket = RelayMoveTicket {
            account: manifest.account.clone(),
            destination_account_id: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49".into(),
            destination_origin: "https://destination.example".into(),
            expires_at: 800_000,
            previous: "e".repeat(64),
            request_id: "f".repeat(64),
            required_features: vec!["opaque-account-state-v1".into()],
            signing_key: SigningIdentity::from_key(&destination),
            source_origin: "https://source.example".into(),
            transfer_key: String::new(),
            transfer_suite: String::new(),
        };
        let consent = RecoveryConsent {
            accepts_possible_loss_of_newer_updates: true,
            account: manifest.account.clone(),
            actor: SigningIdentity::from_key(&destination),
            fence_digest: "a".repeat(64),
            manifest_digest: manifest.validated_digest().unwrap(),
            membership_head: manifest.membership_checkpoint.digest.clone(),
            membership_sequence: manifest.membership_checkpoint.sequence,
            ticket_digest: manifest.ticket_digest.clone(),
        };
        let mut prepared = RecoveryPrepared {
            account: ticket.account.clone(),
            consent_digest: "c".repeat(64),
            destination_account_id: ticket.destination_account_id.clone(),
            destination_origin: ticket.destination_origin.clone(),
            directory_receipt_digest: manifest.membership_checkpoint.digest.clone(),
            expires_at: ticket.expires_at,
            fence_digest: consent.fence_digest.clone(),
            inbox_generation: "3c32119d9be3269a749f7e66ba077c2e32fad90b149aff49d51abefce8459094".into(),
            manifest_digest: consent.manifest_digest.clone(),
            membership_head: consent.membership_head.clone(),
            membership_sequence: consent.membership_sequence,
            previous: ticket.previous.clone(),
            request_id: ticket.request_id.clone(),
            snapshot_digest: "df3ff9eb4f3ca9e108255baeaf25c33b242c4da1501ddcb2a19025f529ea32f1".into(),
            ticket_digest: consent.ticket_digest.clone(),
        };
        let receipt = Signed::sign(&destination, &prepared).unwrap();
        assert!(RecoveryPrepared::verify(&receipt, &ticket, &consent, "c".repeat(64), &manifest).is_ok());
        prepared.inbox_generation = "0".repeat(64);
        let wrong_generation = Signed::sign(&destination, &prepared).unwrap();
        assert!(RecoveryPrepared::verify(&wrong_generation, &ticket, &consent, "c".repeat(64), &manifest).is_err());
        manifest.artifacts[2].kind = "pendingOperations".into();
        assert!(manifest.validated_digest().is_err());
    }

    #[test]
    fn recovery_fence_matches_the_stopped_location_and_captured_deadline() {
        let stop = RelayWriteLeaseStop {
            account: "a".repeat(64),
            deadline: 700_000,
            location_digest: "b".repeat(64),
            location_sequence: 2,
            relay_account_id: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49".into(),
            relay_origin: "https://relay.example".into(),
            request_id: "c".repeat(64),
            stopped_at: 100_000,
            ticket_digest: "d".repeat(64),
        };
        let refreshed_ticket = "e".repeat(64);
        let mut fence = RecoveryWriteFence {
            account: stop.account.clone(),
            deadline: stop.deadline,
            fenced_at: 760_001,
            location_digest: stop.location_digest.clone(),
            location_sequence: stop.location_sequence,
            relay_account_id: stop.relay_account_id.clone(),
            relay_origin: stop.relay_origin.clone(),
            request_id: stop.request_id.clone(),
            stop_digest: "f".repeat(64),
            ticket_digest: refreshed_ticket.clone(),
        };
        assert!(fence.check(&stop, &refreshed_ticket, 760_001).is_ok());
        assert!(fence.check(&stop, &refreshed_ticket, 760_000).is_err());
        assert!(fence.check(&stop, &stop.ticket_digest, 760_001).is_err());
        fence.fenced_at -= 1;
        assert!(fence.check(&stop, &refreshed_ticket, 760_001).is_err());
        fence.fenced_at += 1;
        fence.deadline -= 1;
        assert!(fence.check(&stop, &refreshed_ticket, 760_001).is_err());
    }
}
