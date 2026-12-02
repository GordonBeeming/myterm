use super::statements::{decode, Statement};
use super::{EnrollmentRequest, Error, RelayLocation, Result, Signed, SigningIdentity};
use ed25519_dalek::{SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayRoutingRequest {
    pub account: String,
    pub relay_origin: String,
    pub relay_account_id: String,
    pub endpoint: SigningIdentity,
    pub challenge: String,
}

impl Statement for RelayRoutingRequest {
    const PURPOSE: &'static str = "relay-routing-request";
}

impl RelayRoutingRequest {
    pub fn sign_for_nonce(
        enrollment: &EnrollmentRequest,
        signer: &SigningKey,
        authority: &VerifyingKey,
        location: &Signed,
        challenge: String,
    ) -> Result<Signed> {
        decode::<32>(&challenge)?;
        let endpoint = SigningIdentity::from_key(signer);
        if endpoint != enrollment.server {
            return Err(Error::UntrustedEndpoint);
        }
        let selected = RelayLocation::verify(location, &enrollment.account, authority)?;
        Signed::sign(
            signer,
            &Self {
                account: selected.account,
                relay_origin: selected.relay_origin,
                relay_account_id: selected.relay_account_id,
                endpoint,
                challenge,
            },
        )
    }

    pub(super) fn verify(signed: &Signed) -> Result<Self> {
        let unverified: Self = signed.read()?;
        let request: Self = signed.verify(&unverified.endpoint.key()?)?;
        decode::<32>(&request.challenge)?;
        Ok(request)
    }
}

/// A public routing authorization carries checkpoints without exposing the membership events.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayRoutingAuthorization {
    pub request: RelayRoutingRequest,
    pub membership_sequence: i64,
    pub membership_head: String,
    pub location_sequence: i64,
    pub location_digest: String,
    pub role: RelayRoutingRole,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RelayRoutingRole {
    Client,
    Server,
}

impl Statement for RelayRoutingAuthorization {
    const PURPOSE: &'static str = "relay-routing-authorization";
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayRoutingCheckpoint {
    pub digest: String,
    pub sequence: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayRoutingRemoval {
    pub endpoint_id: String,
    pub sequence: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayRoutingRemovalPage {
    pub account: String,
    pub after: RelayRoutingCheckpoint,
    pub location_digest: String,
    pub location_sequence: i64,
    pub removals: Vec<RelayRoutingRemoval>,
    pub through: RelayRoutingCheckpoint,
}

impl Statement for RelayRoutingRemovalPage {
    const PURPOSE: &'static str = "relay-routing-removal-page";
}
