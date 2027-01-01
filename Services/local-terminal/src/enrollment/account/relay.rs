//! Signed requests to the account's relay, made with one of the account's endpoint keys.

use super::{Failure, Result};
use crate::enrollment::relay_delivery::{client, endpoint_proof};
use crate::enrollment::{RelayLocation, SigningIdentity};
use ed25519_dalek::SigningKey;
use reqwest::blocking::{Client, RequestBuilder};
use serde::{de::DeserializeOwned, Deserialize};
use std::io::Read;

const MAX_RESPONSE: u64 = 128 * 1024;

#[derive(Debug)]
pub(super) enum Refusal {
    /// The relay could not be reached or failed; the same request can be sent again.
    Unavailable,
    Status(u16),
    /// The inbox message was already read and acknowledged by its target.
    Acknowledged,
    Unreadable,
}

impl From<Refusal> for Failure {
    fn from(refusal: Refusal) -> Self {
        Failure::new(match refusal {
            Refusal::Unavailable => "The relay could not be reached.".to_owned(),
            Refusal::Status(status) => format!("The relay refused the request (HTTP {status})."),
            Refusal::Acknowledged => "That message was already received.".to_owned(),
            Refusal::Unreadable => "The relay returned an invalid response.".to_owned(),
        })
    }
}

pub(super) fn http() -> Result<Client> {
    client()
        .build()
        .map_err(|_| Failure::new("The relay connection could not be prepared."))
}

pub(super) fn send<Response: DeserializeOwned>(
    request: RequestBuilder,
    body: Vec<u8>,
) -> std::result::Result<Response, Refusal> {
    let response = request
        .header("Content-Type", "application/json")
        .header("Accept", "application/json")
        .body(body)
        .send()
        .map_err(|_| Refusal::Unavailable)?;
    let status = response.status();
    if status.is_server_error() {
        return Err(Refusal::Unavailable);
    }
    if !status.is_success() {
        #[derive(Deserialize)]
        struct Reason {
            error: String,
        }
        let mut body = Vec::new();
        // A refusal whose reason cannot be read is still a refusal with this status.
        let read = response.take(1024).read_to_end(&mut body).is_ok();
        let acknowledged = read
            && serde_json::from_slice::<Reason>(&body)
                .is_ok_and(|reason| reason.error == "pending_operation_already_acknowledged");
        return Err(match acknowledged {
            true => Refusal::Acknowledged,
            false => Refusal::Status(status.as_u16()),
        });
    }
    let mut bytes = Vec::new();
    response
        .take(MAX_RESPONSE + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| Refusal::Unavailable)?;
    if bytes.len() as u64 > MAX_RESPONSE {
        return Err(Refusal::Unreadable);
    }
    serde_json::from_slice(&bytes).map_err(|_| Refusal::Unreadable)
}

#[derive(Deserialize)]
struct Challenge {
    nonce: String,
}

/// One endpoint of the account at its relay.
pub(super) struct Endpoint<'a> {
    pub(super) client: &'a Client,
    pub(super) location: &'a RelayLocation,
    pub(super) key: &'a SigningKey,
}

impl Endpoint<'_> {
    pub(super) fn id(&self) -> Result<String> {
        Ok(SigningIdentity::from_key(self.key).id()?)
    }

    fn scope(&self) -> String {
        format!(
            "{}/v1/accounts/{}",
            self.location.relay_origin, self.location.relay_account_id
        )
    }

    /// Asks for a challenge and signs `body` with it. `session` is needed only before the relay
    /// knows this account's first endpoint.
    pub(super) fn act<Response: DeserializeOwned>(
        &self,
        purpose: &str,
        body: &impl serde::Serialize,
        session: Option<&str>,
    ) -> Result<std::result::Result<Response, Refusal>> {
        let endpoint = self.id()?;
        let body = serde_json::to_vec(body)
            .map_err(|_| Failure::new("The relay request could not be encoded."))?;
        let intent = serde_json::to_vec(
            &serde_json::json!({ "endpointId": endpoint, "purpose": purpose }),
        )
        .map_err(|_| Failure::new("The relay request could not be encoded."))?;
        let authorize = |request: RequestBuilder| match session {
            Some(session) => request.bearer_auth(session),
            None => request,
        };
        let request = authorize(self.client.post(format!("{}/endpoint-challenge", self.scope())));
        let challenge: Challenge = match send(request, intent) {
            Ok(challenge) => challenge,
            Err(refusal) => return Ok(Err(refusal)),
        };
        let proof = endpoint_proof(
            self.key,
            self.location,
            &endpoint,
            purpose,
            &challenge.nonce,
            &body,
        )?;
        let request = authorize(
            self.client
                .post(format!("{}/actions/{purpose}", self.scope()))
                .header("MyTerm-Nonce", challenge.nonce)
                .header("MyTerm-Signature", proof),
        );
        Ok(send(request, body))
    }
}
