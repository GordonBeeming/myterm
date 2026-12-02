use super::relay_recovery_consent::{
    recovery_inbox_generation, RecoveryMoveActivation, RecoveryMoveCommit,
};
use super::statements::{canonical, valid_id, Statement};
use super::{
    Error, MoveCommit, RelayLocation, RelayRoutingCheckpoint, Result, Signed, SigningIdentity,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::{Signature, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

const VERSION: u8 = 1;
const HEADER_BYTES: usize = 65;
const MAX_FRAME_BYTES: usize = 8 * 1024;
const MAX_WIRE_INTEGER: i64 = 9_007_199_254_740_991;

/// The generation from a recovery commit for the independently selected location.
pub struct RecoveryInboxGeneration {
    account: String,
    generation: String,
    location: Signed,
    membership_sequence: i64,
    membership_head: String,
}

/// The public signed receipts returned by the destination's recovery discovery endpoint.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RecoveryContinuation {
    pub commit: Signed,
    pub activation: Signed,
    pub activation_receipt: Signed,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct RecoveryActivationReceipt {
    pub account: String,
    pub activated_at: i64,
    pub activation_digest: String,
    pub commit_digest: String,
    pub destination_account_id: String,
    pub destination_origin: String,
    pub directory_receipt_digest: String,
    pub inbox_generation: String,
    pub location_digest: String,
    pub location_sequence: i64,
    pub membership_head: String,
    pub membership_sequence: i64,
    pub snapshot_digest: String,
}

impl Statement for RecoveryActivationReceipt {
    const PURPOSE: &'static str = "relay-move-recovery-activated";
}

impl RecoveryContinuation {
    /// Verify the exact successor and activation. The destination key must come from its exact
    /// HTTPS origin or a previously trusted pin. Endpoint admission remains a separate operation.
    pub fn verify(
        &self,
        previous: &Signed,
        account: &str,
        authority: &VerifyingKey,
        destination_origin: &str,
        destination_key: &SigningIdentity,
        known_membership: &RelayRoutingCheckpoint,
    ) -> Result<(RelayLocation, RecoveryInboxGeneration)> {
        let ordered: RecoveryMoveCommit = self.commit.verify(authority)?;
        let scope = RecoveryInboxGeneration::verify_commit(
            &self.commit,
            &ordered.location,
            account,
            authority,
        )?;
        let prior = RelayLocation::verify(previous, account, authority)?;
        let next = RelayLocation::verify(&ordered.location, account, authority)?;
        if ordered.previous != previous.digest::<RelayLocation>()?
            || next.sequence != prior.sequence + 1
            || next.relay_origin != destination_origin
            || (next.relay_origin == prior.relay_origin
                && next.relay_account_id == prior.relay_account_id)
            || !valid_membership(account, known_membership.sequence, &known_membership.digest)
            || ordered.membership_sequence < known_membership.sequence
            || (ordered.membership_sequence == known_membership.sequence
                && ordered.membership_head != known_membership.digest)
            || [
                &ordered.consent_digest,
                &ordered.directory_receipt_digest,
                &ordered.fence_digest,
                &ordered.manifest_digest,
                &ordered.prepared_digest,
                &ordered.request_id,
                &ordered.snapshot_digest,
            ]
            .into_iter()
            .any(|digest| !valid_id(digest, 64))
        {
            return Err(Error::RelayLocationChanged);
        }
        let proof: RecoveryMoveActivation = self.activation.verify(authority)?;
        let receipt: RecoveryActivationReceipt =
            self.activation_receipt.verify(&destination_key.key()?)?;
        let approval = proof.activation;
        let commit_digest = self.commit.digest::<RecoveryMoveCommit>()?;
        let location_digest = ordered.location.digest::<RelayLocation>()?;
        if approval.account != account
            || receipt.account != account
            || approval.commit_digest != commit_digest
            || receipt.commit_digest != commit_digest
            || approval.destination_origin != next.relay_origin
            || receipt.destination_origin != next.relay_origin
            || approval.destination_account_id != next.relay_account_id
            || receipt.destination_account_id != next.relay_account_id
            || approval.directory_receipt_digest != ordered.directory_receipt_digest
            || receipt.directory_receipt_digest != ordered.directory_receipt_digest
            || approval.inbox_generation.is_some()
            || proof.inbox_generation != ordered.inbox_generation
            || receipt.inbox_generation != ordered.inbox_generation
            || approval.location_digest != location_digest
            || receipt.location_digest != location_digest
            || receipt.location_sequence != next.sequence
            || approval.membership_head != ordered.membership_head
            || receipt.membership_head != ordered.membership_head
            || approval.membership_sequence != ordered.membership_sequence
            || receipt.membership_sequence != ordered.membership_sequence
            || approval.snapshot_digest != ordered.snapshot_digest
            || receipt.snapshot_digest != ordered.snapshot_digest
            || !(1..approval.expires_at).contains(&receipt.activated_at)
            || receipt.activation_digest != self.activation.digest::<RecoveryMoveActivation>()?
        {
            return Err(Error::InvalidArtifact);
        }
        Ok((next, scope))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::SigningKey;

    #[test]
    fn recovery_inbox_checks_generation_metadata_and_approved_issuer() {
        let issuer = SigningIdentity::from_key(&SigningKey::from_bytes(&[0x11; 32]));
        let target = SigningIdentity::from_key(&SigningKey::from_bytes(&[0x22; 32]));
        let issuer_id = issuer.id().unwrap();
        let expires_at_ms = 2_000_000_000_000;
        let signature = hex::decode(concat!(
            "a23f4aa9e2c47d4e6ba3a01efb3bf2b41496866988f18856bd32ea655857770e6",
            "0e0828d14a0ab88dfbe58fcb1c78d1364d3e15c2162cad39782abccc2bda309"
        ))
        .unwrap();
        let mut frame = vec![VERSION];
        frame.extend(signature);
        frame.extend([0, 42, 255]);
        let authority = SigningKey::from_bytes(&[3; 32]);
        let location = Signed::sign(
            &authority,
            &RelayLocation {
                account: "a".repeat(64),
                sequence: 1,
                previous: "b".repeat(64),
                relay_origin: "https://relay.example".into(),
                relay_account_id: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49".into(),
            },
        )
        .unwrap();
        let generation = RecoveryInboxGeneration {
            account: "a".repeat(64),
            generation: "b".repeat(64),
            location: location.clone(),
            membership_sequence: 0,
            membership_head: "a".repeat(64),
        };
        let entry = |expires_at_ms| RecoveryInboxEntry {
            operation_id: &[0x33; 16],
            issuer_endpoint_id: &issuer_id,
            expires_at_ms,
            frame: &frame,
        };
        assert_eq!(
            generation
                .verify_entry(entry(expires_at_ms), &target, &issuer, 1)
                .unwrap(),
            &[0, 42, 255]
        );
        assert!(generation
            .verify_entry(entry(expires_at_ms + 1), &target, &issuer, 1)
            .is_err());
        assert!(generation
            .verify_entry(entry(expires_at_ms), &target, &issuer, expires_at_ms)
            .is_err());
        assert!(generation
            .verify_entry(entry(expires_at_ms), &issuer, &issuer, 1)
            .is_err());
        assert!(generation
            .verify_entry(entry(expires_at_ms), &target, &target, 1)
            .is_err());
        let other_generation = RecoveryInboxGeneration {
            account: "a".repeat(64),
            generation: "c".repeat(64),
            location: location.clone(),
            membership_sequence: 0,
            membership_head: "a".repeat(64),
        };
        assert!(other_generation
            .verify_entry(entry(expires_at_ms), &target, &issuer, 1)
            .is_err());
        let other_account = RecoveryInboxGeneration {
            account: "d".repeat(64),
            generation: "b".repeat(64),
            location,
            membership_sequence: 0,
            membership_head: "d".repeat(64),
        };
        assert!(other_account
            .verify_entry(entry(expires_at_ms), &target, &issuer, 1)
            .is_err());

        let previous = generation.location.digest::<RelayLocation>().unwrap();
        let next = Signed::sign(
            &authority,
            &RelayLocation {
                account: generation.account.clone(),
                sequence: 2,
                previous: previous.clone(),
                relay_origin: "https://successor.example".into(),
                relay_account_id: "eca6efbb-a4af-40a5-af20-8c34896149be".into(),
            },
        )
        .unwrap();
        let fixture_digest = "d".repeat(64);
        let move_commit = MoveCommit {
            account: generation.account.clone(),
            directory_receipt_digest: fixture_digest.clone(),
            fence_digest: fixture_digest.clone(),
            inbox_generation: Some(generation.generation.clone()),
            location: next.clone(),
            manifest_digest: fixture_digest.clone(),
            membership_head: generation.membership_head.clone(),
            membership_sequence: generation.membership_sequence,
            prepared_digest: fixture_digest.clone(),
            previous,
            request_id: fixture_digest.clone(),
            snapshot_digest: fixture_digest.clone(),
            ticket_digest: fixture_digest,
        };
        let signed = Signed::sign(&authority, &move_commit).unwrap();
        let continued = generation
            .follow_live_move(&signed, &next, &authority.verifying_key())
            .unwrap();
        assert_eq!(
            continued
                .verify_entry(entry(expires_at_ms), &target, &issuer, 1)
                .unwrap(),
            &[0, 42, 255]
        );
        assert!(continued
            .follow_live_move(&signed, &next, &authority.verifying_key())
            .is_err());
        assert!(generation
            .follow_live_move(&signed, &generation.location, &authority.verifying_key())
            .is_err());
        let foreign = Signed::sign(&SigningKey::from_bytes(&[4; 32]), &move_commit).unwrap();
        assert!(generation
            .follow_live_move(&foreign, &next, &authority.verifying_key())
            .is_err());
    }
}

pub struct RecoveryInboxEntry<'a> {
    pub operation_id: &'a [u8; 16],
    pub issuer_endpoint_id: &'a str,
    pub expires_at_ms: i64,
    pub frame: &'a [u8],
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Transcript<'a> {
    account: &'a str,
    expires_at: i64,
    generation: &'a str,
    issuer_endpoint_id: &'a str,
    operation_id: String,
    payload_digest: String,
    target_endpoint_id: &'a str,
}

impl RecoveryInboxGeneration {
    pub fn generation(&self) -> &str {
        &self.generation
    }

    pub(super) fn location_receipt(&self) -> &Signed {
        &self.location
    }

    pub(super) fn accepts_membership(&self, membership: &RelayRoutingCheckpoint) -> bool {
        valid_membership(&self.account, membership.sequence, &membership.digest)
            && membership.sequence >= self.membership_sequence
            && (membership.sequence != self.membership_sequence || membership.digest == self.membership_head)
    }

    pub fn verify_commit(
        signed: &Signed,
        selected_location: &Signed,
        account: &str,
        authority: &VerifyingKey,
    ) -> Result<Self> {
        let commit: RecoveryMoveCommit = signed.verify(authority)?;
        let selected = RelayLocation::verify(selected_location, account, authority)?;
        if commit.account != account
            || &commit.location != selected_location
            || commit.previous != selected.previous
            || selected.sequence < 1
            || !valid_id(&commit.ticket_digest, 64)
            || !valid_membership(
                &commit.account,
                commit.membership_sequence,
                &commit.membership_head,
            )
            || commit.inbox_generation != recovery_inbox_generation(&commit.ticket_digest)
        {
            return Err(Error::InvalidArtifact);
        }
        Ok(Self {
            account: account.into(),
            generation: commit.inbox_generation,
            location: selected_location.clone(),
            membership_sequence: commit.membership_sequence,
            membership_head: commit.membership_head,
        })
    }

    /// Advances the generation across one ordered live-source move. Verify destination activation
    /// independently before connecting to the returned location.
    pub fn follow_live_move(
        &self,
        signed: &Signed,
        selected_location: &Signed,
        authority: &VerifyingKey,
    ) -> Result<Self> {
        let ordered: MoveCommit = signed.verify(authority)?;
        let old = RelayLocation::verify(&self.location, &self.account, authority)?;
        let next = RelayLocation::verify(selected_location, &self.account, authority)?;
        if ordered.account != self.account
            || ordered.inbox_generation.as_deref() != Some(self.generation.as_str())
            || selected_location != &ordered.location
            || ordered.previous != self.location.digest::<RelayLocation>()?
            || next.previous != ordered.previous
            || next.sequence != old.sequence + 1
            || (next.relay_origin == old.relay_origin
                && next.relay_account_id == old.relay_account_id)
            || !valid_membership(
                &self.account,
                ordered.membership_sequence,
                &ordered.membership_head,
            )
            || ordered.membership_sequence < self.membership_sequence
            || (ordered.membership_sequence == self.membership_sequence
                && ordered.membership_head != self.membership_head)
            || [
                &ordered.directory_receipt_digest,
                &ordered.fence_digest,
                &ordered.manifest_digest,
                &ordered.prepared_digest,
                &ordered.request_id,
                &ordered.snapshot_digest,
                &ordered.ticket_digest,
            ]
            .into_iter()
            .any(|digest| !valid_id(digest, 64))
        {
            return Err(Error::RelayLocationChanged);
        }
        Ok(Self {
            account: self.account.clone(),
            generation: self.generation.clone(),
            location: selected_location.clone(),
            membership_sequence: ordered.membership_sequence,
            membership_head: ordered.membership_head,
        })
    }

    /// Returns the authenticated ciphertext. The caller supplies the active issuer key and must
    /// still authenticate the private operation, its membership evidence and its runtime target.
    pub fn verify_entry<'a>(
        &self,
        entry: RecoveryInboxEntry<'a>,
        target: &SigningIdentity,
        approved_issuer: &SigningIdentity,
        now_ms: i64,
    ) -> Result<&'a [u8]> {
        if entry.frame.first() != Some(&VERSION)
            || !(HEADER_BYTES + 1..=MAX_FRAME_BYTES).contains(&entry.frame.len())
            || !(1..=MAX_WIRE_INTEGER).contains(&now_ms)
            || !(now_ms + 1..=MAX_WIRE_INTEGER).contains(&entry.expires_at_ms)
            || approved_issuer.id()? != entry.issuer_endpoint_id
        {
            return Err(Error::InvalidArtifact);
        }
        let signature = Signature::from_slice(&entry.frame[1..HEADER_BYTES])
            .map_err(|_| Error::InvalidSignature)?;
        let ciphertext = &entry.frame[HEADER_BYTES..];
        let message = self.transcript(&entry, &target.id()?, ciphertext)?;
        approved_issuer
            .key()?
            .verify_strict(&message, &signature)
            .map_err(|_| Error::InvalidSignature)?;
        Ok(ciphertext)
    }

    fn transcript(
        &self,
        entry: &RecoveryInboxEntry<'_>,
        target: &str,
        ciphertext: &[u8],
    ) -> Result<Vec<u8>> {
        let fields = Transcript {
            account: &self.account,
            expires_at: entry.expires_at_ms,
            generation: &self.generation,
            issuer_endpoint_id: entry.issuer_endpoint_id,
            operation_id: URL_SAFE_NO_PAD.encode(entry.operation_id),
            payload_digest: hex::encode(Sha256::digest(ciphertext)),
            target_endpoint_id: target,
        };
        let mut bytes = b"myterm-account-v1:relay-recovery-inbox-entry\0".to_vec();
        bytes.extend(canonical(&fields)?);
        Ok(bytes)
    }
}

fn valid_membership(account: &str, sequence: i64, head: &str) -> bool {
    (0..=MAX_WIRE_INTEGER).contains(&sequence)
        && valid_id(head, 64)
        && ((sequence == 0) == (head == account))
}
