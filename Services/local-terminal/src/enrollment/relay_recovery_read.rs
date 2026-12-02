use super::relay_access::{open_settings, read_intent, selected_receipt, selected_recovery_scope};
use super::relay_delivery::{
    client, endpoint_challenge, endpoint_proof, json, now_ms, post_bounded,
};
use super::relay_peers::{inbox_issuer, ready_inbox_membership};
use super::statements::{decode, valid_id};
use super::{
    EnrollmentRequest, Error, RecoveryInboxEntry, RecoveryInboxGeneration, RelayLocation,
    RelayRoutingCheckpoint, Result, SigningIdentity,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::{SigningKey, VerifyingKey};
use reqwest::blocking::Client;
use rusqlite::Transaction;
use serde::{Deserialize, Serialize};
use std::path::Path;

const PURPOSE: &str = "inbox-list";
const MAX_RESPONSE: u64 = 64 * 1024;
const MAX_OPERATION_BYTES: usize = 8 * 1024;
const MAX_PAGE: usize = 5;

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct ReadRequest {
    pub after: Option<Cursor>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct Cursor {
    location_digest: String,
    inbox_generation: String,
    position: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Page {
    pub location_digest: String,
    pub inbox_generation: String,
    pub membership_checkpoint: RelayRoutingCheckpoint,
    pub operations: Vec<Operation>,
    pub next: Option<Cursor>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct Operation {
    pub operation_id: String,
    pub issuer_endpoint_id: String,
    pub expires_at: i64,
    pub ciphertext: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct RelayPage {
    operations: Vec<Operation>,
    next: Option<String>,
}

struct Selection {
    location: RelayLocation,
    location_digest: String,
    inbox: RecoveryInboxGeneration,
    membership: RelayRoutingCheckpoint,
}

impl Selection {
    fn read(
        tx: &Transaction<'_>,
        enrollment: &EnrollmentRequest,
        authority: &VerifyingKey,
    ) -> Result<Self> {
        if !read_intent(tx, enrollment)?.permits_connection() {
            return Err(Error::FreshApprovalRequired);
        }
        let (location, inbox) = selected_recovery_scope(tx, enrollment, authority, None)?
            .ok_or(Error::RelayLocationRequired)?;
        let location_digest = inbox.location_receipt().digest::<RelayLocation>()?;
        let membership = ready_inbox_membership(tx, &location_digest)?;
        if !inbox.accepts_membership(&membership) {
            return Err(Error::FreshApprovalRequired);
        }
        Ok(Self {
            location,
            location_digest,
            inbox,
            membership,
        })
    }

    fn check(&self, tx: &Transaction<'_>, enrollment: &EnrollmentRequest) -> Result<()> {
        if !read_intent(tx, enrollment)?.permits_connection()
            || selected_receipt(tx)?.as_ref() != Some(self.inbox.location_receipt())
            || ready_inbox_membership(tx, &self.location_digest)? != self.membership
        {
            return Err(Error::RelayLocationChanged);
        }
        Ok(())
    }
}

pub(super) fn read(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    signer: &SigningKey,
    input: ReadRequest,
) -> Result<Page> {
    let client = client()
        .build()
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    read_with(directory, enrollment, authority, signer, input, &client)
}

pub(super) fn read_with(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    signer: &SigningKey,
    input: ReadRequest,
    client: &Client,
) -> Result<Page> {
    if SigningIdentity::from_key(signer) != enrollment.server {
        return Err(Error::IdentityConflict);
    }
    let mut db = open_settings(directory)?.ok_or(Error::RelayLocationRequired)?;
    let selection = {
        let tx = db.transaction()?;
        Selection::read(&tx, enrollment, authority)?
    };
    let after = if let Some(cursor) = input.after {
        if cursor.location_digest != selection.location_digest
            || cursor.inbox_generation != selection.inbox.generation()
            || !valid_position(&cursor.position)
        {
            return Err(Error::InvalidArtifact);
        }
        Some(cursor.position)
    } else {
        None
    };
    let endpoint = enrollment.server.id()?;
    let location = &selection.location;
    let base = format!(
        "{}/v1/accounts/{}",
        location.relay_origin, location.relay_account_id
    );
    let nonce = endpoint_challenge(client, &base, &endpoint, PURPOSE)?;
    {
        let tx = db.transaction()?;
        selection.check(&tx, enrollment)?;
    }
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct ListRequest<'a> {
        endpoint_id: &'a str,
        inbox_generation: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        after: Option<&'a str>,
    }
    let body = json(&ListRequest {
        endpoint_id: &endpoint,
        inbox_generation: selection.inbox.generation(),
        after: after.as_deref(),
    })?;
    let signature = endpoint_proof(signer, location, &endpoint, PURPOSE, &nonce, &body)?;
    let page: RelayPage = post_bounded(
        client
            .post(format!("{base}/actions/{PURPOSE}"))
            .header("MyTerm-Nonce", nonce)
            .header("MyTerm-Signature", signature),
        body,
        MAX_RESPONSE,
    )?;
    let tx = db.transaction()?;
    selection.check(&tx, enrollment)?;
    verify_page(
        page,
        &selection,
        &tx,
        &enrollment.server,
        after.as_deref(),
        now_ms()?,
    )
}

fn verify_page(
    page: RelayPage,
    selection: &Selection,
    tx: &Transaction<'_>,
    target: &SigningIdentity,
    after: Option<&str>,
    now: i64,
) -> Result<Page> {
    if page.operations.len() > MAX_PAGE {
        return Err(Error::InvalidRelayResponse);
    }
    let mut position = after.unwrap_or("").to_owned();
    let mut operations = Vec::with_capacity(page.operations.len());
    for mut record in page.operations {
        let key = format!("{}/{}", record.issuer_endpoint_id, record.operation_id);
        let operation =
            decode::<16>(&record.operation_id).map_err(|_| Error::InvalidRelayResponse)?;
        if key <= position
            || !valid_id(&record.issuer_endpoint_id, 64)
            || record.ciphertext.len() > (MAX_OPERATION_BYTES * 4).div_ceil(3)
        {
            return Err(Error::InvalidRelayResponse);
        }
        let frame = URL_SAFE_NO_PAD
            .decode(&record.ciphertext)
            .map_err(|_| Error::InvalidRelayResponse)?;
        if URL_SAFE_NO_PAD.encode(&frame) != record.ciphertext {
            return Err(Error::InvalidRelayResponse);
        }
        let issuer = inbox_issuer(tx, &record.issuer_endpoint_id)?;
        let ciphertext = selection.inbox.verify_entry(
            RecoveryInboxEntry {
                operation_id: &operation,
                issuer_endpoint_id: &record.issuer_endpoint_id,
                expires_at_ms: record.expires_at,
                frame: &frame,
            },
            target,
            &issuer,
            now,
        )?;
        record.ciphertext = URL_SAFE_NO_PAD.encode(ciphertext);
        operations.push(record);
        position = key;
    }
    let next = if let Some(next) = page.next {
        if !valid_position(&next) || next < position || next.as_str() <= after.unwrap_or("") {
            return Err(Error::InvalidRelayResponse);
        }
        Some(Cursor {
            location_digest: selection.location_digest.clone(),
            inbox_generation: selection.inbox.generation().into(),
            position: next,
        })
    } else {
        None
    };
    Ok(Page {
        location_digest: selection.location_digest.clone(),
        inbox_generation: selection.inbox.generation().into(),
        membership_checkpoint: selection.membership.clone(),
        operations,
        next,
    })
}

fn valid_position(position: &str) -> bool {
    position
        .split_once('/')
        .is_some_and(|(id, operation)| valid_id(id, 64) && decode::<16>(operation).is_ok())
}
