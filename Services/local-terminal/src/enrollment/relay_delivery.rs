use super::relay_access::{acknowledge_delivery, pending_delivery, Delivery};
use super::statements::decode;
use super::{EnrollmentRequest, Error, RelayLocation, Result, SigningIdentity};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::{Signer, SigningKey, VerifyingKey};
use reqwest::blocking::{Client, ClientBuilder, RequestBuilder};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io::Read;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[cfg(test)]
#[path = "relay_delivery_tests.rs"]
mod tests;

pub(super) const PURPOSE: &str = "relay-setting";
const MAX_RESPONSE: u64 = 8 * 1024;

#[derive(Serialize)]
#[serde(rename_all = "kebab-case")]
pub(super) enum Outcome {
    NotPending,
    Delivered,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ChallengeRequest<'a> {
    endpoint_id: &'a str,
    purpose: &'static str,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Challenge {
    nonce: String,
    expires_at: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Setting<'a> {
    endpoint_id: &'a str,
    revision: i64,
    enabled: bool,
}

#[derive(Deserialize)]
pub(super) struct Receipt {
    revision: i64,
    enabled: bool,
}

impl<'a> Setting<'a> {
    pub(super) fn new(delivery: &'a Delivery) -> Self {
        let intent = &delivery.intent;
        Self {
            endpoint_id: &intent.endpoint_id,
            revision: intent.revision,
            enabled: intent.enabled,
        }
    }

    pub(super) fn body(&self) -> Result<Vec<u8>> {
        json(self)
    }
}

impl Receipt {
    pub(super) fn matches(&self, delivery: &Delivery) -> bool {
        self.revision == delivery.intent.revision && self.enabled == delivery.intent.enabled
    }
}

pub(super) fn deliver(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    signer: &SigningKey,
) -> Result<Outcome> {
    deliver_with(directory, enrollment, authority, signer, client())
}

pub(super) fn client() -> ClientBuilder {
    let builder = Client::builder()
        .https_only(true)
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .timeout(Duration::from_secs(10));
    #[cfg(not(feature = "production"))]
    let builder = local_relay(builder);
    builder
}

/// Lets tests reach a Worker on this machine under the relay's real name, so that signed origins
/// are unchanged. Release builds have no way to redirect the relay.
#[cfg(not(feature = "production"))]
fn local_relay(builder: ClientBuilder) -> ClientBuilder {
    struct Fixed(std::net::SocketAddr);
    impl reqwest::dns::Resolve for Fixed {
        fn resolve(&self, _: reqwest::dns::Name) -> reqwest::dns::Resolving {
            let address = self.0;
            Box::pin(std::future::ready(Ok(
                Box::new(std::iter::once(address)) as reqwest::dns::Addrs
            )))
        }
    }
    let address = std::env::var_os("MYTERM_TEST_RELAY_ADDRESS");
    let authority = std::env::var_os("MYTERM_TEST_RELAY_CA");
    if address.is_none() && authority.is_none() {
        return builder;
    }
    let certificate = authority
        .and_then(|path| std::fs::read(path).ok())
        .and_then(|pem| reqwest::Certificate::from_pem(&pem).ok());
    let address = address.and_then(|address| address.to_str()?.parse().ok());
    match (certificate, address) {
        (Some(certificate), Some(address)) => builder
            .add_root_certificate(certificate)
            .dns_resolver(std::sync::Arc::new(Fixed(address))),
        // A half-configured test must not fall through to the real relay.
        _ => builder.dns_resolver(std::sync::Arc::new(Fixed(([127, 0, 0, 1], 1).into()))),
    }
}

fn deliver_with(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    signer: &SigningKey,
    client: ClientBuilder,
) -> Result<Outcome> {
    if SigningIdentity::from_key(signer) != enrollment.server {
        return Err(Error::IdentityConflict);
    }
    let Some(delivery) = pending_delivery(directory, enrollment, authority)? else {
        return Ok(Outcome::NotPending);
    };
    let client = client
        .build()
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    deliver_setting(directory, enrollment, authority, signer, delivery, &client)?;
    Ok(Outcome::Delivered)
}

pub(super) fn deliver_pending_opt_out(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    signer: &SigningKey,
    admitted_location: &RelayLocation,
    client: &Client,
) -> Result<()> {
    if let Some(delivery) = pending_delivery(directory, enrollment, authority)? {
        if !delivery.intent.enabled && &delivery.selection.location == admitted_location {
            deliver_setting(directory, enrollment, authority, signer, delivery, client)?;
        }
    }
    Ok(())
}

fn deliver_setting(
    directory: &Path,
    enrollment: &EnrollmentRequest,
    authority: &VerifyingKey,
    signer: &SigningKey,
    delivery: Delivery,
    client: &Client,
) -> Result<()> {
    let location = &delivery.selection.location;
    let intent = &delivery.intent;
    let scope = format!(
        "{}/v1/accounts/{}",
        location.relay_origin, location.relay_account_id
    );
    let challenge: Challenge = post(
        client.post(format!("{scope}/endpoint-challenge")),
        json(&ChallengeRequest {
            endpoint_id: &intent.endpoint_id,
            purpose: PURPOSE,
        })?,
    )?;
    if decode::<32>(&challenge.nonce).is_err() || !challenge_is_current(&challenge)? {
        return Err(Error::InvalidRelayResponse);
    }
    if pending_delivery(directory, enrollment, authority)?.as_ref() != Some(&delivery) {
        return Err(Error::RelayLocationChanged);
    }
    let body = Setting::new(&delivery).body()?;
    let proof = endpoint_proof(
        signer,
        location,
        &intent.endpoint_id,
        PURPOSE,
        &challenge.nonce,
        &body,
    )?;
    let receipt: Receipt = post(
        client
            .post(format!("{scope}/actions/{PURPOSE}"))
            .header("MyTerm-Nonce", challenge.nonce)
            .header("MyTerm-Signature", proof),
        body,
    )?;
    if !receipt.matches(&delivery) {
        return Err(Error::InvalidRelayResponse);
    }
    acknowledge_delivery(directory, enrollment, authority, &delivery)?;
    Ok(())
}

pub(super) fn endpoint_proof(
    signer: &SigningKey,
    location: &RelayLocation,
    endpoint_id: &str,
    purpose: &str,
    nonce: &str,
    body: &[u8],
) -> Result<String> {
    decode::<32>(nonce).map_err(|_| Error::InvalidRelayResponse)?;
    let transcript = [
        "myterm-relay-endpoint-v1",
        &location.relay_origin,
        &location.account,
        endpoint_id,
        purpose,
        nonce,
        &hex::encode(Sha256::digest(body)),
    ]
    .join("\n");
    Ok(URL_SAFE_NO_PAD.encode(signer.sign(transcript.as_bytes()).to_bytes()))
}

fn challenge_is_current(challenge: &Challenge) -> Result<bool> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Clock)?;
    Ok(u128::from(challenge.expires_at) > now.as_millis())
}

pub(super) fn endpoint_challenge(client: &Client, scope: &str, endpoint: &str, purpose: &'static str) -> Result<String> {
    let challenge: Challenge = post(client.post(format!("{scope}/endpoint-challenge")),
        json(&ChallengeRequest { endpoint_id: endpoint, purpose })?)?;
    if decode::<32>(&challenge.nonce).is_err() || !challenge_is_current(&challenge)? {
        return Err(Error::InvalidRelayResponse);
    }
    Ok(challenge.nonce)
}

pub(super) fn now_ms() -> Result<i64> {
    i64::try_from(SystemTime::now().duration_since(UNIX_EPOCH).map_err(|_| Error::Clock)?.as_millis())
        .map_err(|_| Error::Clock)
}

pub(super) fn post<Response: DeserializeOwned>(
    request: RequestBuilder,
    body: Vec<u8>,
) -> Result<Response> {
    post_bounded(request, body, MAX_RESPONSE)
}

pub(super) fn post_bounded<Response: DeserializeOwned>(
    request: RequestBuilder,
    body: Vec<u8>,
    limit: u64,
) -> Result<Response> {
    let response = request
        .header("Content-Type", "application/json")
        .header("Accept", "application/json")
        .body(body)
        .send()
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    if !response.status().is_success() {
        return Err(if response.status().is_server_error() {
            Error::RelayDeliveryUnavailable
        } else {
            Error::RelayDeliveryRejected
        });
    }
    let mut bytes = Vec::new();
    response
        .take(limit + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    if bytes.len() as u64 > limit {
        return Err(Error::InvalidRelayResponse);
    }
    serde_json::from_slice(&bytes).map_err(|_| Error::InvalidRelayResponse)
}

pub(super) fn json(value: &impl Serialize) -> Result<Vec<u8>> {
    serde_json::to_vec(value).map_err(|_| Error::InvalidArtifact)
}
