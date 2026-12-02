use super::relay_access::{self, FollowedRecovery};
use super::relay_delivery::{
    client, endpoint_challenge, endpoint_proof, json, now_ms, post_bounded,
};
use super::relay_recovery_consent::{RecoveryMoveCommit, RecoveryWriteFence};
use super::statements::valid_id;
use super::{
    EnrollmentRequest, Error, MoveDestinationPin, RecoveryContinuation, RecoveryInboxGeneration,
    RelayLocation, RelayMoveTicket, RelayRoutingCheckpoint, RelayWriteLeaseStop, Result, Signed,
    SigningIdentity,
};
use ed25519_dalek::{SigningKey, VerifyingKey};
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use std::path::Path;

const PURPOSE: &str = "move-forwarding-read";
const MAX_FORWARDING_RESPONSE: u64 = 16 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct FollowRequest {
    pub previous: String,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct Forwarding {
    expires_at: i64,
    ticket: Signed,
    pub source_location: Signed,
    stop: Signed,
    fence: Signed,
    commit: Signed,
    activation: Signed,
    activation_receipt: Signed,
}

impl Forwarding {
    fn destination(
        &self,
        previous: &Signed,
        account: &str,
        authority: &VerifyingKey,
    ) -> Result<RelayLocation> {
        let commit: RecoveryMoveCommit = self.commit.verify(authority)?;
        let source = RelayLocation::verify(previous, account, authority)?;
        let target = RelayLocation::verify(&commit.location, account, authority)?;
        let digest = previous.digest::<RelayLocation>()?;
        if &self.source_location != previous
            || commit.account != account
            || commit.previous != digest
            || target.previous != digest
            || target.sequence != source.sequence + 1
            || (target.relay_origin == source.relay_origin
                && target.relay_account_id == source.relay_account_id)
        {
            return Err(Error::RelayLocationChanged);
        }
        Ok(target)
    }

    pub(super) fn verify(
        &self,
        previous: &Signed,
        account: &str,
        authority: &VerifyingKey,
        destination_key: &SigningIdentity,
        membership: &RelayRoutingCheckpoint,
    ) -> Result<(RelayLocation, RecoveryInboxGeneration)> {
        let target = self.destination(previous, account, authority)?;
        let ordered: RecoveryMoveCommit = self.commit.verify(authority)?;
        let source = RelayLocation::verify(previous, account, authority)?;
        let cut: RelayWriteLeaseStop = self.stop.verify(authority)?;
        let fence: RecoveryWriteFence = self.fence.verify(authority)?;
        let candidate: RelayMoveTicket = self.ticket.read()?;
        let pin = MoveDestinationPin {
            origin: target.relay_origin.clone(),
            relay_account_id: target.relay_account_id,
            signing_key: destination_key.clone(),
            request_id: ordered.request_id,
            required_features: candidate.required_features,
        };
        // Historical forwarding must verify the ticket at the signed fence time, when it still had to be valid.
        super::relay_move::verify(&self.ticket, &pin, &source, previous, fence.fenced_at)?;
        if self.ticket.digest::<RelayMoveTicket>()? != ordered.ticket_digest
            || cut.account != account
            || cut.location_digest != ordered.previous
            || cut.location_sequence != source.sequence
            || cut.relay_origin != source.relay_origin
            || cut.relay_account_id != source.relay_account_id
            || !valid_id(&cut.request_id, 64)
            || !valid_id(&cut.ticket_digest, 64)
            || self.stop.digest::<RelayWriteLeaseStop>()? != fence.stop_digest
            || self.fence.digest::<RecoveryWriteFence>()? != ordered.fence_digest
        {
            return Err(Error::InvalidArtifact);
        }
        fence.check(&cut, &ordered.ticket_digest, now_ms()?)?;
        RecoveryContinuation {
            commit: self.commit.clone(),
            activation: self.activation.clone(),
            activation_receipt: self.activation_receipt.clone(),
        }
        .verify(
            previous,
            account,
            authority,
            &target.relay_origin,
            destination_key,
            membership,
        )
    }

    pub(super) fn check_fresh(&self) -> Result<()> {
        if self.expires_at <= now_ms()? || self.expires_at > 9_007_199_254_740_991 {
            return Err(Error::InvalidRelayResponse);
        }
        Ok(())
    }
}

pub(super) fn follow(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    signer: &SigningKey,
    request: FollowRequest,
) -> Result<FollowedRecovery> {
    let client = client()
        .build()
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    follow_with(
        directory,
        enrollment,
        authority,
        signer,
        request,
        &client,
        super::relay_write_lease::published_worker_key,
    )
}

pub(super) fn follow_with(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    signer: &SigningKey,
    request: FollowRequest,
    client: &Client,
    resolve_key: impl FnOnce(&str) -> Result<SigningIdentity>,
) -> Result<FollowedRecovery> {
    if SigningIdentity::from_key(signer) != enrollment.server || !valid_id(&request.previous, 64) {
        return Err(Error::InvalidArtifact);
    }
    let previous = relay_access::selected_location_receipt(directory, enrollment, authority)?
        .ok_or(Error::RelayLocationRequired)?;
    if previous.digest::<RelayLocation>()? != request.previous {
        return relay_access::replay_recovery_location(
            directory,
            enrollment,
            authority,
            &request.previous,
        )?
        .ok_or(Error::RelayLocationChanged);
    }
    let location = RelayLocation::verify(&previous, &enrollment.account, authority)?;
    let endpoint = enrollment.server.id()?;
    let base = format!(
        "{}/v1/accounts/{}",
        location.relay_origin, location.relay_account_id
    );
    let nonce = endpoint_challenge(client, &base, &endpoint, PURPOSE)?;
    if relay_access::selected_location_receipt(directory, enrollment, authority)?.as_ref()
        != Some(&previous)
    {
        return Err(Error::RelayLocationChanged);
    }
    let body = json(&serde_json::json!({ "endpointId": endpoint }))?;
    let signature = endpoint_proof(signer, &location, &endpoint, PURPOSE, &nonce, &body)?;
    let evidence: Forwarding = post_bounded(
        client
            .post(format!("{base}/actions/{PURPOSE}"))
            .header("MyTerm-Nonce", nonce)
            .header("MyTerm-Signature", signature),
        body,
        MAX_FORWARDING_RESPONSE,
    )?;
    evidence.check_fresh()?;
    let destination = evidence.destination(&previous, &enrollment.account, authority)?;
    let destination_key = resolve_key(&destination.relay_origin)?;
    relay_access::install_recovery_location(
        directory,
        enrollment,
        authority,
        &previous,
        evidence,
        destination_key,
    )
}
