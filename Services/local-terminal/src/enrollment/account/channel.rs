//! One side of an approval rendezvous: numbered messages through the relay, the code-confirmed
//! TLS session inside them, and length-prefixed records inside that. The phone speaks the same
//! bytes, so their order and layout are fixed.

use super::relay::{Endpoint, Refusal};
use super::{Failure, Result};
use crate::enrollment::{
    ApprovalAttempt, ApprovalBinding, ApprovalTls, Error, RelayLocation, SigningIdentity,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::SigningKey;
use reqwest::blocking::Client;
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::time::{Duration, Instant};

const MAX_FRAME: usize = 69_632;
const MAX_PRIVATE_RECORD: usize = 48_000;
const MAX_RELAY_BYTES: usize = 2 * 1024 * 1024;
const MAX_FRAMES: u32 = 128;
const POLL: Duration = Duration::from_millis(300);
pub(super) const LIFETIME: Duration = Duration::from_secs(300);

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Hello {
    pub(super) identity: SigningIdentity,
    pub(super) agreement_key: String,
}

impl Hello {
    pub(super) fn encode(&self) -> Result<String> {
        let bytes = serde_json::to_vec(self)
            .map_err(|_| Failure::new("The approval could not be encoded."))?;
        Ok(URL_SAFE_NO_PAD.encode(bytes))
    }

    /// A participant's hello, checked against the endpoint the relay says sent it.
    pub(super) fn decode(encoded: &str, endpoint: &str) -> Result<Self> {
        let hello: Self = URL_SAFE_NO_PAD
            .decode(encoded)
            .ok()
            .filter(|bytes| bytes.len() <= 1024)
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .ok_or_else(invalid)?;
        if hello.identity.id()? != endpoint {
            return Err(Error::UntrustedEndpoint.into());
        }
        Ok(hello)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct State {
    pub(super) applicant: String,
    pub(super) applicant_hello: String,
    pub(super) closed: bool,
    pub(super) attempt: Option<u32>,
    pub(super) approver: Option<String>,
    pub(super) approver_hello: Option<String>,
}

#[derive(Deserialize)]
struct FrameReceipt {
    sequence: u32,
    frame: Option<String>,
}

fn invalid() -> Failure {
    Failure::new("The other side of this approval sent an invalid message.")
}

fn expired() -> Failure {
    Failure::new("The approval request expired. Start again on the new device.")
}

pub(super) struct Channel {
    pub(super) client: Client,
    pub(super) location: RelayLocation,
    pub(super) key: SigningKey,
    /// The sign-in session, which only the applicant holds.
    pub(super) session: Option<crate::enrollment::command::Secret>,
    pub(super) request: String,
    pub(super) attempt: u32,
    next_send: u32,
    next_receive: u32,
    relayed: usize,
    pub(super) deadline: Instant,
    tls: Option<ApprovalTls>,
}

impl Channel {
    pub(super) fn new(
        client: Client,
        location: RelayLocation,
        key: SigningKey,
        session: Option<crate::enrollment::command::Secret>,
        request: String,
    ) -> Self {
        Self {
            client,
            location,
            key,
            session,
            request,
            attempt: 0,
            next_send: 1,
            next_receive: 1,
            relayed: 0,
            deadline: Instant::now() + LIFETIME,
            tls: None,
        }
    }

    pub(super) fn call<Response: DeserializeOwned>(
        &self,
        operation: &str,
        mut body: serde_json::Value,
    ) -> Result<Response> {
        let endpoint = Endpoint { client: &self.client, location: &self.location, key: &self.key };
        let applicant = self.session.is_some();
        body["endpointId"] = endpoint.id()?.into();
        body["rendezvousId"] = self.request.as_str().into();
        body["operation"] = operation.into();
        if applicant {
            body["signingKey"] = serde_json::Value::String(
                URL_SAFE_NO_PAD.encode(self.key.verifying_key().as_bytes()),
            );
        }
        let purpose = if applicant { "approval-applicant" } else { "approval-approver" };
        let session = self.session.as_ref().map(|session| session.text());
        // The relay treats a repeated message as the same one, so a lost reply is safe to ask again.
        let mut lost = 0;
        loop {
            if Instant::now() >= self.deadline {
                return Err(expired());
            }
            match endpoint.act::<Response>(purpose, &body, session)? {
                Ok(response) => return Ok(response),
                Err(Refusal::Unavailable) if lost < 3 => {
                    lost += 1;
                    std::thread::sleep(POLL);
                }
                Err(Refusal::Status(404)) => {
                    return Err(Failure::new(
                        "That approval request is no longer available. Start again on the new device.",
                    ))
                }
                Err(refusal) => return Err(refusal.into()),
            }
        }
    }

    fn send(&mut self, bytes: &[u8]) -> Result<()> {
        if bytes.is_empty()
            || bytes.len() > MAX_FRAME
            || self.next_send > MAX_FRAMES
            || self.relayed + bytes.len() > MAX_RELAY_BYTES
        {
            return Err(Error::InvalidArtifact.into());
        }
        let receipt: FrameReceipt = self.call(
            "send",
            serde_json::json!({
                "attempt": self.attempt, "sequence": self.next_send,
                "frame": URL_SAFE_NO_PAD.encode(bytes),
            }),
        )?;
        if receipt.sequence != self.next_send {
            return Err(Refusal::Unreadable.into());
        }
        self.relayed += bytes.len();
        self.next_send += 1;
        Ok(())
    }

    fn receive(&mut self) -> Result<Vec<u8>> {
        if self.next_receive > MAX_FRAMES {
            return Err(Error::InvalidArtifact.into());
        }
        loop {
            let receipt: FrameReceipt = self.call(
                "receive",
                serde_json::json!({ "attempt": self.attempt, "sequence": self.next_receive }),
            )?;
            if receipt.sequence != self.next_receive {
                return Err(Refusal::Unreadable.into());
            }
            if let Some(frame) = receipt.frame {
                let bytes = URL_SAFE_NO_PAD.decode(frame).map_err(|_| invalid())?;
                if bytes.is_empty()
                    || bytes.len() > MAX_FRAME
                    || self.relayed + bytes.len() > MAX_RELAY_BYTES
                {
                    return Err(Error::InvalidArtifact.into());
                }
                self.relayed += bytes.len();
                self.next_receive += 1;
                return Ok(bytes);
            }
            std::thread::sleep(POLL);
        }
    }

    /// Proves both sides know the code, then opens TLS pinned to the two keys in the binding.
    pub(super) fn authenticate(
        &mut self,
        mut pake: ApprovalAttempt,
        binding: ApprovalBinding,
    ) -> Result<()> {
        let message = pake.begin_exchange(binding)?;
        self.send(&message)?;
        let peer = self.receive()?;
        let confirmation = pake.confirmation(&peer)?;
        self.send(&confirmation)?;
        let proof = self.receive()?;
        let confirmed = pake
            .verify_peer(&proof)
            .map_err(|_| Failure::new("The code does not match. Start again on the new device."))?;
        let mut tls = confirmed.open_tls(&self.key)?;
        let mut step = tls.pump(&[])?;
        for _ in 0..16 {
            if !step.plaintext.is_empty() || step.peer_closed {
                return Err(Error::UntrustedEndpoint.into());
            }
            if !step.outgoing.is_empty() {
                self.send(&step.outgoing)?;
            }
            if step.authenticated {
                self.tls = Some(tls);
                return Ok(());
            }
            let bytes = self.receive()?;
            step = tls.pump(&bytes)?;
        }
        Err(Error::InvalidArtifact.into())
    }

    fn tls(&mut self) -> Result<&mut ApprovalTls> {
        self.tls
            .as_mut()
            .ok_or_else(|| Failure::new("The approval is not authenticated yet."))
    }

    /// The first record an approver reads, which says whether a client or a server is asking.
    pub(super) fn receive_applicant(
        &mut self,
    ) -> Result<crate::enrollment::VerifiedApprovalApplicant> {
        loop {
            let bytes = self.receive()?;
            let step = self.tls()?.receive_applicant(&bytes)?;
            if !step.outgoing.is_empty() {
                self.send(&step.outgoing)?;
            }
            if let Some(applicant) = step.applicant {
                return Ok(applicant);
            }
        }
    }

    pub(super) fn send_record(&mut self, value: &impl Serialize) -> Result<()> {
        let body = serde_json::to_vec(value)
            .map_err(|_| Failure::new("The account details could not be encoded."))?;
        if body.is_empty() || body.len() > MAX_PRIVATE_RECORD {
            return Err(Failure::new("The account details are too large to send."));
        }
        let mut record = u32::try_from(body.len())
            .map_err(|_| Error::InvalidArtifact)?
            .to_be_bytes()
            .to_vec();
        record.extend_from_slice(&body);
        let tls = self.tls()?;
        tls.send(&record)?;
        let step = tls.pump(&[])?;
        self.send(&step.outgoing)
    }

    pub(super) fn receive_record<Value: DeserializeOwned>(&mut self) -> Result<Value> {
        let mut record = Vec::new();
        loop {
            let bytes = self.receive()?;
            let step = self.tls()?.pump(&bytes)?;
            if !step.outgoing.is_empty() {
                self.send(&step.outgoing)?;
            }
            if !step.authenticated
                || step.peer_closed
                || record.len() + step.plaintext.len() > MAX_PRIVATE_RECORD + 4
            {
                return Err(Error::InvalidArtifact.into());
            }
            record.extend_from_slice(&step.plaintext);
            let Some((prefix, body)) = record.split_first_chunk::<4>() else {
                continue;
            };
            let length = u32::from_be_bytes(*prefix) as usize;
            if length == 0 || length > MAX_PRIVATE_RECORD || body.len() > length {
                return Err(Error::InvalidArtifact.into());
            }
            if body.len() == length {
                return serde_json::from_slice(body).map_err(|_| invalid());
            }
        }
    }
}

/// Splits signed events into pages that each fit one record.
pub(super) fn pages(
    events: &[crate::enrollment::Signed],
) -> Result<Vec<&[crate::enrollment::Signed]>> {
    let mut pages = Vec::new();
    let (mut start, mut size) = (0, 0);
    for (index, signed) in events.iter().enumerate() {
        let length = serde_json::to_vec(signed)
            .map_err(|_| Error::InvalidArtifact)?
            .len()
            + 1;
        if index > start && (size + length > MAX_PRIVATE_RECORD - 4096 || index - start == 128) {
            pages.push(&events[start..index]);
            (start, size) = (index, 0);
        }
        size += length;
    }
    if start < events.len() {
        pages.push(&events[start..]);
    }
    Ok(pages)
}
