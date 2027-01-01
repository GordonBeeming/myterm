//! Adding this server to an account that another server holds the authority for. It asks as a
//! phone does, with a request identifier and a code, and gets what it needs inside that channel.

use super::channel::{Channel, Hello, State};
use super::enroll::{attempt, random_bytes, ready_endpoint};
use super::relay::{http, send, Refusal};
use super::{
    lock, origin, print, Failure, Record, Result, RECORD, SERVER_DIRECTORY,
};
use crate::enrollment::command::{
    prepare_server, saved_server, server_directory_key_request, AccountBinding,
    ProvisioningInput,
};
use crate::enrollment::directory_possession::DirectoryAgreementKey;
use crate::enrollment::relay_access::install_location;
use crate::enrollment::relay_admission::ProvisionedAdmission;
use crate::enrollment::relay_delivery::deliver;
use crate::enrollment::relay_location::valid_relay_account_id;
use crate::enrollment::relay_peers::{self, MembershipPage};
use crate::enrollment::storage::{install_json, prepare_state_directory, replace_json, signing_key};
use crate::enrollment::{
    AccountGenesis, ApprovalAttempt, ApprovalBinding, ApprovalRole, ApproverRole, CredentialMode,
    EnrollmentRequest, Error, JoinRequest, ManagementRequest, RelayLocation, RelayRoutingRequest,
    Signed, SigningIdentity,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::SigningKey;
use rand::Rng;
use serde::{Deserialize, Serialize};
use std::io::{self, BufRead};
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use zeroize::Zeroizing;

/// The approver's answer to a joining server: who the account is and, unless the server was
/// already admitted, the credential to prepare with.
#[derive(Serialize, Deserialize)]
pub(super) struct Credential {
    pub(super) account: AccountBinding,
    pub(super) location: Signed,
    pub(super) credential: Option<Signed>,
}

/// Absent when the account already records this server's directory key.
#[derive(Serialize, Deserialize)]
pub(super) struct Possession {
    pub(super) challenge: Option<Signed>,
}

#[derive(Serialize, Deserialize)]
pub(super) struct Read {
    pub(super) read: bool,
}

#[derive(Serialize, Deserialize)]
pub(super) struct Admission {
    pub(super) published: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", untagged)]
pub(super) enum Question {
    Claim { claim: Signed },
    Membership { request: Signed },
    Done { done: bool },
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", untagged)]
pub(super) enum History {
    Page {
        events: Vec<Signed>,
    },
    Complete {
        authorization: Signed,
        #[serde(rename = "layoutKey")]
        layout_key: Option<crate::layout_key::LayoutKey>,
        /// Keys replaced before this server joined, for layouts not yet sealed again.
        #[serde(default, rename = "previousLayoutKeys")]
        previous: Vec<crate::layout_key::LayoutKey>,
    },
}

#[derive(Deserialize)]
struct Challenge {
    anchor: String,
}

/// The sign-in a caller passes on, as one line: `{"accountId": .., "session": ..}`.
fn given_session(input: impl BufRead) -> Result<super::create::Session> {
    let invalid = || Failure::new("The sign-in on stdin is not valid.");
    let mut line = Zeroizing::new(String::new());
    input.take(16 * 1024).read_line(&mut line)?;
    // The reader's own error could repeat what it read.
    let session: super::create::Session = serde_json::from_str(line.trim()).map_err(|_| invalid())?;
    if !valid_relay_account_id(&session.account_id) || session.session.text().is_empty() {
        return Err(invalid());
    }
    Ok(session)
}

#[cfg(test)]
mod session_tests {
    use super::given_session;

    #[test]
    fn only_a_whole_sign_in_for_a_real_account_is_taken() {
        let line = br#"{"accountId":"9b2f7c14-3a58-4e0d-b1c6-2f4a8d9e0a11","session":"t"}
"#;
        assert_eq!(given_session(&line[..]).unwrap().session.text(), "t");
        for bad in [
            &b""[..],
            b"t",
            br#"{"accountId":"../x","session":"t"}"#,
            br#"{"accountId":"9b2f7c14-3a58-4e0d-b1c6-2f4a8d9e0a11","session":""}"#,
        ] {
            assert!(given_session(bad).is_err());
        }
    }
}

pub(super) fn join(account: &Path, relay: &str, name: &str, given: bool) -> Result<serde_json::Value> {
    let relay_url = origin(relay)?;
    EnrollmentRequest::validate_name(name)?;
    let _lock = lock(account)?;
    let account = account.canonicalize()?;
    let existing = Record::find(&account)?;
    if let Some(record) = &existing {
        if record.authority_directory.is_some() || record.relay_url != relay_url {
            return Err(Failure::new("Another account is already set up in this folder."));
        }
        if ready_endpoint(record)?.is_some() {
            return ready(record);
        }
    }
    let session = if given {
        given_session(io::stdin().lock())?
    } else {
        super::create::sign_in(&relay_url, "login")?
    };
    if existing.as_ref().is_some_and(|record| record.account_id != session.account_id) {
        return Err(Failure::new("Sign in with the same account as before."));
    }

    let directory = account.join(SERVER_DIRECTORY);
    prepare_state_directory(&directory)?;
    // The server's own key is the one the code vouches for.
    let signer = signing_key(&directory.join("server-signing.key"), true)?;
    let identity = SigningIdentity::from_key(&signer);
    let agreement_key = DirectoryAgreementKey::load(&directory, true)?
        .registration(identity.clone())?
        .agreement_key;

    let client = http()?;
    let anchor = account_anchor(&client, &relay_url, &session, &identity)?;
    if existing.as_ref().is_some_and(|record| record.anchor != anchor) {
        return Err(Failure::new("Sign in with the same account as before."));
    }
    let location = RelayLocation {
        account: anchor.clone(),
        sequence: 0,
        previous: anchor.clone(),
        relay_origin: relay_url.clone(),
        relay_account_id: session.account_id.clone(),
    };
    let request = URL_SAFE_NO_PAD.encode(random_bytes::<32>());
    let code = Zeroizing::new(format!("{:08}", rand::rngs::OsRng.gen_range(0..100_000_000_u32)));
    let code_bytes: [u8; 8] = code
        .as_bytes()
        .try_into()
        .map_err(|_| Failure::new("The approval code could not be made."))?;
    let pake = ApprovalAttempt::new(ApprovalRole::Applicant, code_bytes, request.clone())?;
    let hello = Hello { identity: identity.clone(), agreement_key: agreement_key.clone() }.encode()?;
    let mut channel = Channel::new(client, location, signer.clone(), Some(session.session), request.clone());
    let opened: State = channel.call("open", serde_json::json!({ "hello": hello }))?;
    if opened.applicant != identity.id()? || opened.applicant_hello != hello || opened.closed {
        return Err(Error::UntrustedEndpoint.into());
    }
    let expires = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Failure::new("The clock could not be read."))?
        + super::channel::LIFETIME;
    print(&serde_json::json!({
        "requestID": request, "code": *code, "expiresAt": expires.as_millis(),
    }))?;

    let state = loop {
        let state: State = channel.call("inspect", serde_json::json!({}))?;
        if state.closed {
            return Err(Failure::new("The approval request was closed."));
        }
        if state.approver.is_some() {
            break state;
        }
        std::thread::sleep(Duration::from_millis(300));
    };
    let (Some(approver), Some(approver_hello), Some(number)) =
        (&state.approver, &state.approver_hello, state.attempt)
    else {
        return Err(Error::InvalidArtifact.into());
    };
    let approver = Hello::decode(approver_hello, approver)?;
    channel.attempt = number;
    channel.authenticate(
        pake,
        ApprovalBinding {
            account_anchor: anchor.clone(),
            approver_agreement_key: approver.agreement_key,
            approver_public_key: approver.identity,
            approver_role: ApproverRole::Server,
            new_agreement_key: agreement_key,
            new_public_key: identity.clone(),
            relay_account_id: session.account_id.clone(),
            relay_origin: relay_url.clone(),
            request,
            role: "client".to_owned(),
        },
    )?;

    let record = Record {
        version: 1,
        relay_url,
        account_id: session.account_id,
        anchor,
        authority_directory: None,
        founder_key_file: None,
        server_directory: directory,
        name: name.to_owned(),
    };
    match install_json(&account.join(RECORD), &record) {
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::AlreadyExists => {
            replace_json(&account.join(RECORD), &record)?
        }
        result => result?,
    }
    enroll(&account, &record, &signer, &mut channel)?;
    ready(&record)
}

/// The account's anchor, which the relay gives only to its signed-in owner.
fn account_anchor(
    client: &reqwest::blocking::Client,
    relay_url: &str,
    session: &super::create::Session,
    identity: &SigningIdentity,
) -> Result<String> {
    let body = serde_json::to_vec(&serde_json::json!({
        "endpointId": identity.id()?, "purpose": "approval-applicant",
    }))
    .map_err(|_| Failure::new("The relay request could not be encoded."))?;
    let request = client
        .post(format!("{relay_url}/v1/accounts/{}/endpoint-challenge", session.account_id))
        .bearer_auth(session.session.text());
    let challenge: Challenge = send(request, body).map_err(|refusal| match refusal {
        Refusal::Status(401 | 403) => Failure::new("The sign-in was not accepted. Sign in again."),
        Refusal::Unavailable => Failure::from(refusal),
        _ => Failure::new("This sign-in has no account yet. Create one with create-account."),
    })?;
    if !crate::enrollment::statements::valid_id(&challenge.anchor, 64) {
        return Err(Error::InvalidArtifact.into());
    }
    Ok(challenge.anchor)
}

/// The same steps as `enroll-self`, with the authority's part answered through the channel.
fn enroll(account: &Path, record: &Record, signer: &SigningKey, channel: &mut Channel) -> Result<()> {
    let directory = &record.server_directory;
    let presentation = if directory.join("prepared-server.json").try_exists()? {
        Some(saved_server(directory)?.2)
    } else {
        None
    };
    let attempt = attempt(account)?;
    let holder = signing_key(&directory.join(format!("single-use-holder-{attempt}.key")), true)?;
    let proposal = super::enroll::directory_key_proposal(directory, &record.anchor, signer)?;
    #[derive(Serialize)]
    struct Packet {
        server: JoinRequest,
    }
    channel.send_record(&Packet {
        server: JoinRequest {
            name: record.name.clone(),
            holder: SigningIdentity::from_key(&holder),
            directory_registration: proposal.clone(),
            presentation,
        },
    })?;

    let answer: Credential = channel.receive_record()?;
    if answer.account.anchor != record.anchor
        || AccountGenesis::anchor(&answer.account.genesis)? != record.anchor
    {
        return Err(Error::WrongAccount.into());
    }
    let genesis: AccountGenesis = answer.account.genesis.read()?;
    let authority = genesis.authority.key()?;
    let location = RelayLocation::verify(&answer.location, &record.anchor, &authority)?;
    if location.relay_origin != record.relay_url || location.relay_account_id != record.account_id {
        return Err(Error::InvalidRelayLocation.into());
    }
    if let Some(credential) = answer.credential {
        // A credential means the authority never admitted what an earlier attempt prepared.
        for name in ["prepared-server.json", "provisioned-account.json"] {
            match std::fs::remove_file(directory.join(name)) {
                Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error.into()),
                _ => {}
            }
        }
        let status = prepare_server(
            ProvisioningInput {
                binding: answer.account.clone(),
                pinned_anchor: record.anchor.clone(),
                credential,
                name: record.name.clone(),
                relay_access: true,
                holder,
            },
            directory,
            Some(CredentialMode::SingleUse),
            Ok,
        )?;
        drop(status);
        channel.send_record(&saved_server(directory)?.2)?;
    }
    let (_, enrollment, _) = saved_server(directory)?;

    let possession: Possession = channel.receive_record()?;
    if let Some(challenge) = possession.challenge {
        let operation = proposal.read::<ManagementRequest>()?.operation;
        channel.send_record(&server_directory_key_request(directory, operation, Some(challenge))?)?;
    }
    let admission: Admission = channel.receive_record()?;
    if !admission.published {
        return Err(Error::InvalidArtifact.into());
    }
    install_location(directory, &enrollment, &authority, answer.location.clone())?;

    let provisioned = ProvisionedAdmission::load(directory)?;
    let claim = provisioned.begin()?;
    channel.send_record(&Question::Claim { claim: claim.request })?;
    provisioned.submit(channel.receive_record()?)?;
    deliver(directory, &enrollment, &authority, signer)?;

    let request = RelayRoutingRequest::sign_for_nonce(
        &enrollment,
        signer,
        &authority,
        &answer.location,
        URL_SAFE_NO_PAD.encode(random_bytes::<32>()),
    )?;
    channel.send_record(&Question::Membership { request })?;
    let mut events = Vec::new();
    let (authorization, layout_key, previous) = loop {
        match channel.receive_record()? {
            History::Page { events: page } if events.len() + page.len() <= 4096 => events.extend(page),
            History::Page { .. } => return Err(Error::InvalidArtifact.into()),
            History::Complete { authorization, layout_key, previous } => {
                break (authorization, layout_key, previous)
            }
        }
    };
    // The keys first: the installed membership is what says this server has joined, and a run
    // that stopped between the two must not be taken for one that finished.
    if let Some(key) = layout_key {
        crate::layout_key::offer(account, &key)?;
    }
    crate::layout_key::remember(account, &previous)?;
    relay_peers::apply(directory, &enrollment, MembershipPage { authorization, events }, true)?;
    channel.send_record(&Question::Done { done: true })?;
    // Everything is saved; an unclosed rendezvous simply expires at the relay.
    let closed = channel.receive_record::<Read>().and_then(|_| {
        channel.call::<serde_json::Value>("finish", serde_json::json!({ "attempt": channel.attempt }))
    });
    if let Err(failure) = closed {
        log_error!("Could not close the approval request: {failure}");
    }
    Ok(())
}

fn ready(record: &Record) -> Result<serde_json::Value> {
    let (_, enrollment, _) = saved_server(&record.server_directory)?;
    Ok(serde_json::json!({
        "state": "ready",
        "serverEndpointID": enrollment.server.id()?,
        "signingKey": enrollment.server,
    }))
}
