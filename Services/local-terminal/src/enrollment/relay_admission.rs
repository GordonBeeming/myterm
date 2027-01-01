use super::command::{provisioned_genesis_receipt, saved_server};
use super::relay_access::{selected_location_receipt, selected_receipt, transact};
use super::relay_delivery::{client, deliver_pending_opt_out, endpoint_proof, post};
use super::statements::{decode, valid_id};
use super::storage::{signing_key, validate_state_directory};
use super::{
    AccountGenesis, EnrollmentRequest, Error, RelayLocation, RelayRoutingAuthorization,
    RelayRoutingRequest, Result, Signed, SigningIdentity,
};
use ed25519_dalek::{SigningKey, VerifyingKey};
use reqwest::blocking::ClientBuilder;
use rusqlite::{OptionalExtension, Transaction};
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

const PURPOSE: &str = "canonical-route-admit";
const MAX_WORKER_SEQUENCE: i64 = 9_007_199_254_740_991;
const MAX_CHALLENGE_AGE_MILLIS: u64 = 120_000;

pub(super) struct ProvisionedAdmission<'a> {
    directory: &'a Path,
    enrollment: EnrollmentRequest,
    signer: SigningKey,
    genesis: Signed,
    authority: VerifyingKey,
}

#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct Claim {
    pub(super) request: Signed,
    expires_at: u64,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct AdmissionReceipt {
    endpoint_id: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ChallengeRequest<'a> {
    endpoint_id: &'a str,
    purpose: &'static str,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Challenge {
    nonce: String,
    expires_at: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Submission<'a> {
    endpoint_id: &'a str,
    signing_key: &'a SigningIdentity,
    genesis: &'a Signed,
    location: &'a Signed,
    authorization: &'a Signed,
}

#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Pending {
    location_digest: String,
    claim: Claim,
    packet: Option<Packet>,
}

#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Packet {
    authorization: Signed,
    signature: String,
    body: String,
}

struct Selection {
    location: RelayLocation,
    receipt: Signed,
    digest: String,
}

impl<'a> ProvisionedAdmission<'a> {
    pub(super) fn load(directory: &'a Path) -> Result<Self> {
        validate_state_directory(directory)?;
        let (_, enrollment, _) = saved_server(directory)?;
        let genesis = provisioned_genesis_receipt(directory, &enrollment.account)?;
        let signer = signing_key(&directory.join("server-signing.key"), false)?;
        Self::new(directory, enrollment, signer, genesis)
    }

    pub(super) fn new(
        directory: &'a Path,
        enrollment: EnrollmentRequest,
        signer: SigningKey,
        genesis: Signed,
    ) -> Result<Self> {
        if AccountGenesis::anchor(&genesis)? != enrollment.account {
            return Err(Error::WrongAccount);
        }
        if SigningIdentity::from_key(&signer) != enrollment.server {
            return Err(Error::IdentityConflict);
        }
        let binding: AccountGenesis = genesis.read()?;
        Ok(ProvisionedAdmission {
            directory,
            enrollment,
            signer,
            genesis,
            authority: binding.authority.key()?,
        })
    }

    pub(super) fn begin(&self) -> Result<Claim> {
        self.begin_with(client())
    }

    pub(super) fn begin_with(&self, client: ClientBuilder) -> Result<Claim> {
        let selected = self.selection()?;
        if let Some(claim) =
            self.with_pending(&selected, |_, pending| self.live_claim(&selected, pending))?
        {
            return Ok(claim);
        }
        let endpoint_id = self.enrollment.server.id()?;
        let client = client
            .build()
            .map_err(|_| Error::RelayDeliveryUnavailable)?;
        let challenge: Challenge = post(
            client.post(format!("{}/endpoint-challenge", selected.scope())),
            encode(&ChallengeRequest {
                endpoint_id: &endpoint_id,
                purpose: PURPOSE,
            })?,
        )?;
        let expiry =
            expiry_from_nonce(&challenge.nonce).map_err(|_| Error::InvalidRelayResponse)?;
        let now = now_millis()?;
        if expiry != challenge.expires_at
            || expiry <= now
            || expiry - now > MAX_CHALLENGE_AGE_MILLIS
        {
            return Err(Error::InvalidRelayResponse);
        }
        self.with_pending(&selected, |tx, pending| {
            if let Some(claim) = self.live_claim(&selected, pending)? {
                return Ok(claim);
            }
            if expiry <= now_millis()? {
                return Err(Error::RelayAdmissionExpired);
            }
            let request = RelayRoutingRequest::sign_for_nonce(
                &self.enrollment,
                &self.signer,
                &self.authority,
                &selected.receipt,
                challenge.nonce,
            )?;
            let claim = Claim {
                request,
                expires_at: expiry,
            };
            save(
                tx,
                &Pending {
                    location_digest: selected.digest.clone(),
                    claim: claim.clone(),
                    packet: None,
                },
            )?;
            Ok(claim)
        })
    }

    pub(super) fn submit(&self, authorization: Signed) -> Result<AdmissionReceipt> {
        self.submit_with(authorization, client())
    }

    pub(super) fn submit_with(
        &self,
        authorization: Signed,
        client: ClientBuilder,
    ) -> Result<AdmissionReceipt> {
        let selected = self.selection()?;
        let endpoint_id = self.enrollment.server.id()?;
        let (submitted, request) = self.with_pending(&selected, |tx, pending| {
            let mut pending = pending.ok_or(Error::RelayAdmissionNotPending)?;
            if pending.location_digest != selected.digest {
                return Err(Error::RelayLocationChanged);
            }
            let request = self.verify_pending(&pending, &selected)?;
            let proof: RelayRoutingAuthorization = authorization.verify(&self.authority)?;
            if proof.request != request
                || proof.location_sequence != selected.location.sequence
                || proof.location_digest != selected.digest
                || proof.role != super::RelayRoutingRole::Server
                || !(1..=MAX_WORKER_SEQUENCE).contains(&proof.membership_sequence)
                || !valid_id(&proof.membership_head, 64)
                || proof.membership_head == self.enrollment.account
            {
                return Err(Error::InvalidArtifact);
            }
            if let Some(packet) = &pending.packet {
                if packet.authorization != authorization {
                    return Err(Error::IdentityConflict);
                }
            } else {
                let body = serde_json::to_string(&Submission {
                    endpoint_id: &endpoint_id,
                    signing_key: &self.enrollment.server,
                    genesis: &self.genesis,
                    location: &selected.receipt,
                    authorization: &authorization,
                })
                .map_err(|_| Error::InvalidArtifact)?;
                let signature = endpoint_proof(
                    &self.signer,
                    &selected.location,
                    &endpoint_id,
                    PURPOSE,
                    &request.challenge,
                    body.as_bytes(),
                )?;
                pending.packet = Some(Packet {
                    authorization,
                    signature,
                    body,
                });
                save(tx, &pending)?;
            }
            Ok((pending, request))
        })?;
        let packet = submitted.packet.as_ref().ok_or(Error::InvalidArtifact)?;
        let client = client
            .build()
            .map_err(|_| Error::RelayDeliveryUnavailable)?;
        if submitted.claim.expires_at <= now_millis()? {
            return Err(Error::RelayAdmissionExpired);
        }
        let receipt: AdmissionReceipt = post(
            client
                .post(format!("{}/actions/{PURPOSE}", selected.scope()))
                .header("MyTerm-Nonce", request.challenge)
                .header("MyTerm-Signature", &packet.signature),
            packet.body.as_bytes().to_vec(),
        )?;
        if receipt.endpoint_id != endpoint_id {
            return Err(Error::InvalidRelayResponse);
        }
        self.with_pending(&selected, |_, pending| {
            if pending.as_ref() != Some(&submitted) {
                return Err(Error::RelayLocationChanged);
            }
            Ok(())
        })?;
        // This explicit admission already contacted the selected relay. If a setting
        // receipt is lost, keep the pending notice for another permitted contact.
        let _ = deliver_pending_opt_out(
            self.directory,
            &self.enrollment,
            &self.authority,
            &self.signer,
            &selected.location,
            &client,
        );
        Ok(receipt)
    }

    /// Forgets a claim the relay refused. A saved packet is replayed byte for byte, so a grant
    /// for a newer membership head could not be submitted until it expired.
    pub(super) fn discard_pending(&self) -> Result<()> {
        let selected = self.selection()?;
        self.with_pending(&selected, |tx, _| {
            tx.execute("DELETE FROM pending_relay_admission", [])?;
            Ok(())
        })
    }

    fn selection(&self) -> Result<Selection> {
        let receipt = selected_location_receipt(self.directory, &self.enrollment, &self.authority)?
            .ok_or(Error::RelayLocationRequired)?;
        Ok(Selection {
            location: RelayLocation::verify(&receipt, &self.enrollment.account, &self.authority)?,
            digest: receipt.digest::<RelayLocation>()?,
            receipt,
        })
    }

    fn with_pending<T>(
        &self,
        selected: &Selection,
        work: impl FnOnce(&Transaction<'_>, Option<Pending>) -> Result<T>,
    ) -> Result<T> {
        transact(self.directory, &self.enrollment, |tx, _| {
            if selected_receipt(tx)?.as_ref() != Some(&selected.receipt) {
                return Err(Error::RelayLocationChanged);
            }
            tx.execute_batch(
                "CREATE TABLE IF NOT EXISTS pending_relay_admission (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1), data BLOB NOT NULL) STRICT;",
            )?;
            let saved: Option<Vec<u8>> = tx
                .query_row(
                    "SELECT data FROM pending_relay_admission WHERE singleton = 1",
                    [],
                    |row| row.get(0),
                )
                .optional()?;
            let pending = saved
                .map(|data| serde_json::from_slice(&data).map_err(|_| Error::InvalidArtifact))
                .transpose()?;
            work(tx, pending)
        })
    }

    fn live_claim(&self, selected: &Selection, pending: Option<Pending>) -> Result<Option<Claim>> {
        match pending {
            Some(pending)
                if pending.location_digest == selected.digest
                    && pending.claim.expires_at > now_millis()? =>
            {
                self.verify_pending(&pending, selected)?;
                Ok(Some(pending.claim))
            }
            _ => Ok(None),
        }
    }

    fn verify_pending(
        &self,
        pending: &Pending,
        selected: &Selection,
    ) -> Result<RelayRoutingRequest> {
        if pending.claim.expires_at <= now_millis()? {
            return Err(Error::RelayAdmissionExpired);
        }
        let request = RelayRoutingRequest::verify(&pending.claim.request)?;
        if request.account != self.enrollment.account
            || request.endpoint != self.enrollment.server
            || request.relay_origin != selected.location.relay_origin
            || request.relay_account_id != selected.location.relay_account_id
            || expiry_from_nonce(&request.challenge)? != pending.claim.expires_at
        {
            return Err(Error::InvalidArtifact);
        }
        Ok(request)
    }
}

impl Selection {
    fn scope(&self) -> String {
        format!(
            "{}/v1/accounts/{}",
            self.location.relay_origin, self.location.relay_account_id
        )
    }
}

fn expiry_from_nonce(nonce: &str) -> Result<u64> {
    let bytes = decode::<32>(nonce)?;
    let mut expiry = [0; 8];
    expiry.copy_from_slice(&bytes[..8]);
    Ok(u64::from_be_bytes(expiry))
}

fn now_millis() -> Result<u64> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Clock)?;
    u64::try_from(now.as_millis()).map_err(|_| Error::Clock)
}

fn encode(value: &impl Serialize) -> Result<Vec<u8>> {
    serde_json::to_vec(value).map_err(|_| Error::InvalidArtifact)
}

fn save(tx: &Transaction<'_>, pending: &Pending) -> Result<()> {
    tx.execute("INSERT INTO pending_relay_admission VALUES (1, ?1) ON CONFLICT(singleton) DO UPDATE SET data = excluded.data",
        [encode(pending)?])?;
    Ok(())
}
