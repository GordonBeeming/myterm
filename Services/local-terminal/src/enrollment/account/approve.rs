//! The approving side of adding a device or a server, with this server as the approver. For a
//! phone it is the counterpart of `completeAsApplicant`; for a server, of `join-account`.

use super::channel::{pages, Channel, Hello, State, LIFETIME};
use super::enroll::{directory_key_registered, random_bytes, Server};
use super::join::{Admission, Credential, History, Possession, Question, Read};
use super::relay::http;
use super::{lock, Failure, Result};
use crate::enrollment::command::AccountBinding;
use crate::enrollment::directory_possession::DirectoryAgreementKey;
use crate::enrollment::statements::decode;
use crate::enrollment::{
    ApprovalAttempt, ApprovalBinding, ApprovalRole, ApproverRole, CredentialMode, Error,
    IssueCredential, JoinRequest, MembershipEvent, RelayRoutingCheckpoint, RelayRoutingRole,
    Signed, SigningIdentity, VerifiedApprovalApplicant,
};
use serde::Serialize;
use std::io;
use std::path::Path;
use std::time::Instant;
use zeroize::Zeroizing;

fn read_code() -> Result<[u8; 8]> {
    let mut line = Zeroizing::new(String::new());
    io::stdin().read_line(&mut line)?;
    line.trim()
        .as_bytes()
        .try_into()
        .ok()
        .filter(|code: &[u8; 8]| code.iter().all(u8::is_ascii_digit))
        .ok_or_else(|| Failure::new("Enter the 8-digit code shown on the new device."))
}

struct Approved {
    device: SigningIdentity,
    name: Option<String>,
}

pub(super) fn approve(account: &Path, request: &str) -> Result<serde_json::Value> {
    decode::<32>(request).map_err(|_| Failure::new("The approval request identifier is not valid."))?;
    let code = Zeroizing::new(read_code()?);
    let _lock = lock(account)?;
    let approved = approve_with(account, request, *code)?;
    let id = approved.device.id()?;
    let name = approved.name.unwrap_or_else(|| format!("Device {}", &id[..8]));
    Ok(serde_json::json!({ "device": id, "name": name }))
}

fn approve_with(account: &Path, request: &str, code: [u8; 8]) -> Result<Approved> {
    let mut server = Server::open(account)?;
    server.publish_membership()?;
    let identity = SigningIdentity::from_key(&server.signer);
    let agreement_key = DirectoryAgreementKey::load(&server.record.server_directory, true)?
        .registration(identity.clone())?
        .agreement_key;
    let hello = Hello { identity: identity.clone(), agreement_key: agreement_key.clone() }.encode()?;
    let mut channel = Channel::new(
        http()?,
        server.location.clone(),
        server.signer.clone(),
        None,
        request.to_owned(),
    );
    channel.deadline = Instant::now() + LIFETIME;
    let state: State = channel.call("join", serde_json::json!({ "hello": hello }))?;
    let attempt = state.attempt.filter(|attempt| (1..=5).contains(attempt));
    let (Some(attempt), false) = (attempt, state.closed) else {
        return Err(Failure::new("That approval request is closed. Start again on the new device."));
    };
    if state.approver.as_deref() != Some(identity.id()?.as_str())
        || state.approver_hello.as_deref() != Some(hello.as_str())
    {
        return Err(Error::UntrustedEndpoint.into());
    }
    channel.attempt = attempt;
    let applicant = Hello::decode(&state.applicant_hello, &state.applicant)?;
    let binding = ApprovalBinding {
        account_anchor: server.record.anchor.clone(),
        approver_agreement_key: agreement_key,
        approver_public_key: identity,
        approver_role: ApproverRole::Server,
        new_agreement_key: applicant.agreement_key,
        new_public_key: applicant.identity.clone(),
        relay_account_id: server.location.relay_account_id.clone(),
        relay_origin: server.location.relay_origin.clone(),
        request: request.to_owned(),
        role: "client".to_owned(),
    };
    let pake = ApprovalAttempt::new(ApprovalRole::Approver, code, request.to_owned())?;
    channel.authenticate(pake, binding)?;
    let verified = channel.receive_applicant()?;
    let name = match verified.server() {
        Some(join) => {
            admit_server(account, &mut server, &mut channel, &applicant.identity, join)?;
            Some(join.name.clone())
        }
        None => {
            admit_client(&mut server, &mut channel, &verified)?;
            let name = verified.device_name();
            if let Some(name) = &name {
                // The device is already in by now, so a lost label is not a failed approval.
                if let Err(error) = server.authority.name_client(&applicant.identity.id()?, name) {
                    crate::log_error!("The new device is listed without its name: {error}");
                }
            }
            name
        }
    };
    // This server's own copy of the history, which its device pins come from.
    server.sync_local_membership()?;
    super::notify::tell_other_servers(account, &server);
    Ok(Approved { device: applicant.identity, name })
}

fn admit_client(
    server: &mut Server,
    channel: &mut Channel,
    applicant: &VerifiedApprovalApplicant,
) -> Result<()> {
    let pending = applicant.register(&mut server.authority, &server.signer)?;

    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Bootstrap<'a> {
        account: &'a AccountBinding,
        location: &'a Signed,
        directory_challenge: &'a Signed,
        #[serde(rename = "serverEndpointID")]
        server_endpoint_id: String,
    }
    channel.send_record(&Bootstrap {
        account: &server.binding,
        location: &server.location_receipt,
        directory_challenge: &pending.challenge,
        server_endpoint_id: server.enrollment.server.id()?,
    })?;
    let possession: Signed = channel.receive_record()?;
    let registered = pending.complete(&mut server.authority, &possession)?;
    let mut checkpoint: RelayRoutingCheckpoint = channel.receive_record()?;

    #[derive(Serialize)]
    struct Page<'a> {
        events: &'a [Signed],
        complete: bool,
    }
    let events = server.events(checkpoint.sequence, i64::MAX)?;
    for signed in &events {
        let event: MembershipEvent = signed.verify(&server.key)?;
        if event.sequence != checkpoint.sequence + 1 || event.previous != checkpoint.digest {
            return Err(Error::InvalidArtifact.into());
        }
        checkpoint = RelayRoutingCheckpoint {
            sequence: event.sequence,
            digest: signed.digest::<MembershipEvent>()?,
        };
    }
    for page in pages(&events)? {
        channel.send_record(&Page { events: page, complete: false })?;
    }
    channel.send_record(&Page { events: &[], complete: true })?;

    let claim: Signed = channel.receive_record()?;
    let grant = registered.authorize_routing(&mut server.authority, &claim)?;
    let authorized: crate::enrollment::RelayRoutingAuthorization = grant.verify(&server.key)?;
    if server.publish_membership()? != checkpoint
        || authorized.membership_sequence != checkpoint.sequence
        || authorized.membership_head != checkpoint.digest
    {
        return Err(Failure::new("The account changed during approval. Start again on the new device."));
    }
    // The device can connect as soon as it is told it is approved, so its pin goes in first.
    server.sync_local_membership()?;
    channel.send_record(&grant)
}

/// Enrolls a server through the approval channel: the same credential, redemption, directory key,
/// location and routing grant this server got from its own files.
fn admit_server(
    account: &Path,
    server: &mut Server,
    channel: &mut Channel,
    identity: &SigningIdentity,
    join: &JoinRequest,
) -> Result<()> {
    crate::enrollment::EnrollmentRequest::validate_name(&join.name)?;
    let redeemed = match &join.presentation {
        Some(presentation) => match redeem(server, identity, presentation) {
            Ok(()) => true,
            Err(Error::FreshApprovalRequired) => false,
            Err(error) => return Err(error.into()),
        },
        None => false,
    };
    let credential = if redeemed {
        None
    } else {
        let request = Signed::sign(
            &server.founder,
            &IssueCredential {
                account: server.record.anchor.clone(),
                operation: hex::encode(random_bytes::<16>()),
                creator: SigningIdentity::from_key(&server.founder),
                holder: join.holder.clone(),
                mode: CredentialMode::SingleUse,
                lifetime_seconds: None,
            },
        )?;
        Some(server.authority.issue(&request)?)
    };
    channel.send_record(&Credential {
        account: server.binding.clone(),
        location: server.location_receipt.clone(),
        credential,
    })?;
    if !redeemed {
        let presentation = channel.receive_record()?;
        redeem(server, identity, &presentation)?;
    }
    let registered = directory_key_registered(&server.authority, &join.directory_registration)?;
    let challenge = match registered {
        true => None,
        false => Some(
            server
                .authority
                .begin_directory_key_possession(&join.directory_registration)?,
        ),
    };
    channel.send_record(&Possession { challenge })?;
    if !registered {
        let possession: Signed = channel.receive_record()?;
        server.authority.manage(&possession)?;
    }
    server.publish_membership()?;
    channel.send_record(&Admission { published: true })?;

    loop {
        match channel.receive_record()? {
            Question::Claim { claim } => {
                let request: crate::enrollment::RelayRoutingRequest = claim.read()?;
                if &request.endpoint != identity {
                    return Err(Error::UntrustedEndpoint.into());
                }
                let grant = server.authority.authorize_relay_routing(&claim)?;
                let value: crate::enrollment::RelayRoutingAuthorization = grant.read()?;
                if value.role != RelayRoutingRole::Server {
                    return Err(Error::UntrustedEndpoint.into());
                }
                // The relay admits only at the head it was last told about.
                server.publish_membership()?;
                channel.send_record(&grant)?;
            }
            Question::Membership { request } => {
                let claim: crate::enrollment::RelayRoutingRequest = request.read()?;
                if &claim.endpoint != identity {
                    return Err(Error::UntrustedEndpoint.into());
                }
                let authorization = server.authority.authorize_relay_routing(&request)?;
                let grant: crate::enrollment::RelayRoutingAuthorization =
                    authorization.verify(&server.key)?;
                let events = server.events(0, grant.membership_sequence)?;
                let pages = pages(&events)?;
                for page in &pages {
                    channel.send_record(&History::Page { events: page.to_vec() })?;
                }
                let layout_key = crate::layout_key::load(account)?;
                let previous = crate::layout_key::previous(account)?;
                channel.send_record(&History::Complete { authorization, layout_key, previous })?;
            }
            // The joining server closes the request, so it waits to hear this was read.
            Question::Done { .. } => return channel.send_record(&Read { read: true }),
        }
    }
}

fn redeem(
    server: &mut Server,
    identity: &SigningIdentity,
    presentation: &crate::enrollment::command::EnrollmentPresentation,
) -> std::result::Result<(), Error> {
    let request = crate::enrollment::EnrollmentRequest::verify(&presentation.request, &server.record.anchor)?;
    // The code vouches for the applicant's key only, so that is the only server it can add.
    if &request.server != identity || !request.relay_access {
        return Err(Error::UntrustedEndpoint);
    }
    server
        .authority
        .redeem(&presentation.credential, &presentation.request, &presentation.possession)?;
    Ok(())
}
