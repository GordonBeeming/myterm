use super::relay_location::{valid_relay_account_id, valid_relay_origin};
use super::statements::{decode, valid_id, Statement};
use super::{Error, RelayLocation, Result, Signed, SigningIdentity};
use serde::{Deserialize, Serialize};

const MAX_TICKET_LIFETIME_MILLIS: i64 = 10 * 60 * 1_000;
const TRANSFER_SUITE: &str = "HPKE-P256-HKDF-SHA256-AES-256-GCM";

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveDestinationPin {
    pub origin: String,
    pub relay_account_id: String,
    pub signing_key: SigningIdentity,
    pub request_id: String,
    pub required_features: Vec<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayMoveTicket {
    pub account: String,
    pub destination_account_id: String,
    pub destination_origin: String,
    pub expires_at: i64,
    pub previous: String,
    pub request_id: String,
    pub required_features: Vec<String>,
    pub signing_key: SigningIdentity,
    pub source_origin: String,
    pub transfer_key: String,
    pub transfer_suite: String,
}

impl Statement for RelayMoveTicket {
    const PURPOSE: &'static str = "relay-move-ticket";
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveExportGrant {
    pub account: String,
    pub challenge: String,
    pub expires_at: i64,
    pub issuer_endpoint_id: String,
    pub previous: String,
    pub request_id: String,
    pub source_account_id: String,
    pub source_origin: String,
    pub ticket_digest: String,
}

impl Statement for MoveExportGrant {
    const PURPOSE: &'static str = "relay-move-export";
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveSourceAuthorization {
    pub account: String,
    pub challenge: String,
    pub expires_at: i64,
    pub grant_digest: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inbox_generation: Option<String>,
    pub issuer_endpoint_id: String,
    pub issuer_key: SigningIdentity,
    pub membership_head: String,
    pub membership_sequence: i64,
    pub previous: String,
    pub request_id: String,
    pub source_account_id: String,
    pub source_origin: String,
    pub ticket_digest: String,
}

impl Statement for MoveSourceAuthorization {
    const PURPOSE: &'static str = "relay-move-source-authorization";
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct AbortRelayMoveRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub request_id: String,
    pub ticket_digest: String,
}

impl Statement for AbortRelayMoveRequest {
    const PURPOSE: &'static str = "abort-relay-move";
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveSourceAbort {
    pub account: String,
    pub previous: String,
    pub request_id: String,
    pub source_account_id: String,
    pub source_origin: String,
    pub ticket_digest: String,
}

impl Statement for MoveSourceAbort {
    const PURPOSE: &'static str = "relay-move-source-abort";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveSourceFence {
    pub account: String,
    pub authorization_digest: String,
    pub pending_operations: i64,
    pub previous: String,
    pub request_id: String,
    pub source_account_id: String,
    pub source_origin: String,
    pub state_revision: i64,
    pub ticket_digest: String,
}

impl Statement for MoveSourceFence {
    const PURPOSE: &'static str = "relay-move-source-fence";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MovePrepared {
    pub account: String,
    pub authorization_digest: String,
    pub destination_account_id: String,
    pub destination_origin: String,
    pub directory_receipt_digest: String,
    pub expires_at: i64,
    pub fence_digest: String,
    pub manifest_digest: String,
    pub membership_head: String,
    pub membership_sequence: i64,
    pub previous: String,
    pub request_id: String,
    pub snapshot_digest: String,
    pub ticket_digest: String,
}

impl Statement for MovePrepared {
    const PURPOSE: &'static str = "relay-move-prepared";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveFinalApproval {
    pub account: String,
    pub actor: SigningIdentity,
    pub fence_digest: String,
    pub manifest_digest: String,
    pub prepared_digest: String,
    pub previous: String,
    pub request_id: String,
    pub source_signing_key: SigningIdentity,
    pub ticket_digest: String,
}

impl Statement for MoveFinalApproval {
    const PURPOSE: &'static str = "relay-move-final-approval";
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveCommit {
    pub account: String,
    pub directory_receipt_digest: String,
    pub fence_digest: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inbox_generation: Option<String>,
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

impl Statement for MoveCommit {
    const PURPOSE: &'static str = "relay-move-commit";
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct CommitMoveInput {
    pub ticket: Signed,
    pub destination: MoveDestinationPin,
    pub source_fence: Signed,
    pub prepared: Signed,
    pub approval: Signed,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct ExportNativeMoveInput {
    pub ticket: Signed,
    pub destination: MoveDestinationPin,
    pub source_fence: Signed,
    pub request: Signed,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct ExportNativeMoveRequest {
    pub account: String,
    pub actor: SigningIdentity,
    pub fence_digest: String,
    pub request_id: String,
    pub source_signing_key: SigningIdentity,
    pub ticket_digest: String,
}

impl Statement for ExportNativeMoveRequest {
    const PURPOSE: &'static str = "relay-move-native-export";
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NativeMoveSections {
    pub enrollment_allocations: String,
    pub membership: String,
    pub relay_configuration: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NativeRecoverySections {
    pub membership_checkpoint: super::RelayRoutingCheckpoint,
    pub sections: NativeMoveSections,
    pub ticket_digest: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveInstallationSection {
    pub kind: String,
    pub plaintext_digest: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveInstallation {
    pub account: String,
    pub challenge: String,
    pub commit_digest: String,
    pub destination_account_id: String,
    pub destination_origin: String,
    pub expires_at: i64,
    pub membership_head: String,
    pub membership_sequence: i64,
    pub sections: Vec<MoveInstallationSection>,
}

impl Statement for MoveInstallation {
    const PURPOSE: &'static str = "relay-move-installation";
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MoveInstallationRequest {
    pub actor: SigningIdentity,
    pub proof: MoveInstallation,
}

impl Statement for MoveInstallationRequest {
    const PURPOSE: &'static str = "relay-move-installation-request";
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveInstallationInput {
    pub commit: Signed,
    pub directory_section: String,
    pub request: Signed,
    pub ticket: Signed,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct MoveActivation {
    pub account: String,
    pub challenge: String,
    pub commit_digest: String,
    pub destination_account_id: String,
    pub destination_origin: String,
    pub directory_receipt_digest: String,
    pub expires_at: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inbox_generation: Option<String>,
    pub location_digest: String,
    pub membership_head: String,
    pub membership_sequence: i64,
    pub snapshot_digest: String,
}

impl Statement for MoveActivation {
    const PURPOSE: &'static str = "relay-move-activation";
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MoveActivationRequest {
    pub actor: SigningIdentity,
    pub proof: MoveActivation,
}

impl Statement for MoveActivationRequest {
    const PURPOSE: &'static str = "relay-move-activation-request";
}

pub(super) fn verify_preparation(
    input: &CommitMoveInput,
    approval: &MoveFinalApproval,
    authorization: &MoveSourceAuthorization,
    authorization_receipt: &Signed,
    ticket: &RelayMoveTicket,
    now: i64,
) -> Result<MovePrepared> {
    let fence: MoveSourceFence = input
        .source_fence
        .verify(&approval.source_signing_key.key()?)?;
    let prepared: MovePrepared = input
        .prepared
        .verify(&input.destination.signing_key.key()?)?;
    let authorization_digest = authorization_receipt.digest::<MoveSourceAuthorization>()?;
    let fence_digest = input.source_fence.digest::<MoveSourceFence>()?;
    if fence.account != authorization.account
        || fence.authorization_digest != authorization_digest
        || fence.previous != authorization.previous
        || fence.request_id != authorization.request_id
        || fence.source_origin != authorization.source_origin
        || fence.source_account_id != authorization.source_account_id
        || fence.ticket_digest != authorization.ticket_digest
        || !(0..=512).contains(&fence.pending_operations)
        || !(0..=9_007_199_254_740_991).contains(&fence.state_revision)
        || prepared.account != fence.account
        || prepared.authorization_digest != fence.authorization_digest
        || prepared.previous != fence.previous
        || prepared.request_id != fence.request_id
        || prepared.ticket_digest != fence.ticket_digest
        || prepared.fence_digest != fence_digest
        || prepared.destination_origin != ticket.destination_origin
        || prepared.destination_account_id != ticket.destination_account_id
        || prepared.membership_head != authorization.membership_head
        || prepared.membership_sequence != authorization.membership_sequence
        || prepared.expires_at > ticket.expires_at
        || prepared.expires_at <= now
        || !valid_id(&prepared.manifest_digest, 64)
        || !valid_id(&prepared.directory_receipt_digest, 64)
        || !valid_id(&prepared.snapshot_digest, 64)
        || approval.manifest_digest != prepared.manifest_digest
        || approval.fence_digest != fence_digest
        || approval.prepared_digest != input.prepared.digest::<MovePrepared>()?
        || approval.previous != fence.previous
        || approval.ticket_digest != fence.ticket_digest
        || approval.request_id != fence.request_id
    {
        return Err(Error::InvalidArtifact);
    }
    Ok(prepared)
}

impl MoveExportGrant {
    pub(super) fn verify_scope(
        &self,
        ticket: &RelayMoveTicket,
        signed: &Signed,
        source: &RelayLocation,
        issuer: &SigningIdentity,
        now_millis: i64,
    ) -> Result<()> {
        if self.account != source.account
            || self.previous != ticket.previous
            || self.source_account_id != source.relay_account_id
            || self.source_origin != source.relay_origin
            || self.request_id != ticket.request_id
            || self.ticket_digest != signed.digest::<RelayMoveTicket>()?
            || self.issuer_endpoint_id != issuer.id()?
            || self.expires_at <= now_millis
            || self.expires_at > ticket.expires_at
            || decode::<32>(&self.challenge).is_err()
        {
            return Err(Error::InvalidArtifact);
        }
        Ok(())
    }
}

pub(super) fn verify(
    signed: &Signed,
    pin: &MoveDestinationPin,
    source: &RelayLocation,
    source_receipt: &Signed,
    now_millis: i64,
) -> Result<RelayMoveTicket> {
    let ticket: RelayMoveTicket = signed.verify(&pin.signing_key.key()?)?;
    if ticket.account != source.account
        || ticket.source_origin != source.relay_origin
        || ticket.previous != source_receipt.digest::<RelayLocation>()?
    {
        return Err(Error::WrongAccount);
    }
    if ticket.destination_origin != pin.origin
        || ticket.destination_account_id != pin.relay_account_id
        || ticket.signing_key != pin.signing_key
        || ticket.request_id != pin.request_id
        || ticket.required_features != pin.required_features
        || (ticket.destination_origin == source.relay_origin
            && ticket.destination_account_id == source.relay_account_id)
        || !valid_relay_origin(&ticket.destination_origin)
        || !valid_relay_account_id(&ticket.destination_account_id)
        || !valid_id(&ticket.request_id, 64)
        || ticket.expires_at <= now_millis
        || ticket.expires_at.saturating_sub(now_millis) > MAX_TICKET_LIFETIME_MILLIS
        || ticket.transfer_suite != TRANSFER_SUITE
        || decode::<65>(&ticket.transfer_key)?[0] != 4
        || !(1..=2).contains(&ticket.required_features.len())
        || ticket
            .required_features
            .windows(2)
            .any(|pair| pair[0] >= pair[1])
        || ticket.required_features.iter().any(|feature| {
            !matches!(
                feature.as_str(),
                "opaque-account-state-v1" | "pending-operation-inbox-v1"
            )
        })
    {
        return Err(Error::InvalidArtifact);
    }
    Ok(ticket)
}
