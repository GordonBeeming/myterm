//! Every step from an account to a server that devices can reach through the relay. Each step
//! leaves something on disk or at the relay that the next run finds, so any of them can be
//! interrupted.

use super::relay::{http, Endpoint, Refusal};
use super::{lock, Failure, Record, Result};
use crate::enrollment::command::{
    prepare_server, saved_server, server_directory_key_request, AccountBinding,
    EnrollmentPresentation, ProvisioningInput,
};
use crate::enrollment::directory_possession::DirectoryAgreementKey;
use crate::enrollment::relay_access::{connection_settings, install_location, selected_location_receipt};
use crate::enrollment::relay_admission::ProvisionedAdmission;
use crate::enrollment::relay_delivery::deliver;
use crate::enrollment::relay_peers::{self, MembershipPage};
use crate::enrollment::storage::{prepare_state_directory, signing_key};
use crate::enrollment::{
    AccountGenesis, Authority, CredentialMode, EnrollmentRequest, Error, InitializeRelayLocation,
    IssueCredential, ManagementRequest, MembershipEvent, MembershipOperation, RelayLocation, RelayRoutingCheckpoint, RelayRoutingRemovalPage,
    RelayRoutingRequest, Signed, SigningIdentity,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::{SigningKey, VerifyingKey};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::Digest;
use std::io;
use std::path::Path;

/// The authority returns this many events at most in one page.
const EVENT_PAGE: usize = 128;

pub(super) fn random_bytes<const LENGTH: usize>() -> [u8; LENGTH] {
    let mut bytes = [0; LENGTH];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    bytes
}

/// The server's endpoint ID once devices can reach it.
pub(super) fn ready_endpoint(record: &Record) -> Result<Option<String>> {
    let directory = &record.server_directory;
    if !directory.join("prepared-server.json").try_exists()? {
        return Ok(None);
    }
    let (_, enrollment, _) = saved_server(directory)?;
    let authority = crate::enrollment::command::provisioned_authority(directory, &enrollment.account)?;
    let connected = connection_settings(directory, &enrollment, &authority)?.is_some()
        && relay_peers::installed_checkpoint(directory, &enrollment)?.sequence > 0;
    Ok(if connected {
        Some(enrollment.server.id()?)
    } else {
        None
    })
}

/// Reads a history page by page. With `through` at `i64::MAX` it runs to whatever the end is,
/// which an empty page shows when the one before it was full.
fn paged<T>(
    mut sequence: i64,
    through: i64,
    mut page_after: impl FnMut(i64) -> Result<Vec<(i64, T)>>,
) -> Result<Vec<T>> {
    let mut events = Vec::new();
    while sequence < through {
        let page = page_after(sequence)?;
        if page.is_empty() {
            if through == i64::MAX {
                break;
            }
            return Err(Error::InvalidArtifact.into());
        }
        let full = page.len() == EVENT_PAGE;
        for (next, event) in page {
            if next > through {
                break;
            }
            sequence = next;
            events.push(event);
        }
        if !full {
            break;
        }
    }
    Ok(events)
}

#[cfg(test)]
mod paging_tests {
    use super::{paged, EVENT_PAGE};

    fn history(length: i64) -> impl FnMut(i64) -> super::Result<Vec<(i64, i64)>> {
        move |after| Ok((after + 1..=length).take(EVENT_PAGE).map(|n| (n, n)).collect())
    }

    #[test]
    fn a_history_that_ends_on_a_full_page_is_read_to_its_end() {
        for length in [0, 1, 127, 128, 129, 256] {
            let read = paged(0, i64::MAX, history(length)).unwrap();
            assert_eq!(read, (1..=length).collect::<Vec<_>>());
        }
        assert_eq!(paged(0, 128, history(200)).unwrap().len(), 128);
        // One that stops short of what was asked for is still refused.
        assert!(paged(0, 129, history(128)).is_err());
    }
}

/// An enrolled server and the account it belongs to, opened for one command.
pub(super) struct Server {
    pub(super) record: Record,
    pub(super) authority: Authority,
    pub(super) binding: AccountBinding,
    pub(super) enrollment: EnrollmentRequest,
    pub(super) signer: SigningKey,
    pub(super) key: VerifyingKey,
    pub(super) founder: SigningKey,
    pub(super) location: RelayLocation,
    pub(super) location_receipt: Signed,
}

impl Server {
    /// Opens a server that `enroll-self` has finished.
    pub(super) fn open(account: &Path) -> Result<Self> {
        let record = Record::load(account)?;
        if ready_endpoint(&record)?.is_none() {
            return Err(Failure::new("This server has not finished joining the account."));
        }
        let (authority, binding) = record.authority()?;
        let directory = &record.server_directory;
        let (_, enrollment, _) = saved_server(directory)?;
        let genesis: AccountGenesis = binding.genesis.read()?;
        let key = genesis.authority.key()?;
        let location_receipt = selected_location_receipt(directory, &enrollment, &key)?
            .ok_or(Error::RelayLocationRequired)?;
        let location = RelayLocation::verify(&location_receipt, &enrollment.account, &key)?;
        Ok(Self {
            signer: signing_key(&directory.join("server-signing.key"), false)?,
            founder: record.founder()?,
            record,
            authority,
            binding,
            enrollment,
            key,
            location,
            location_receipt,
        })
    }

    /// Tells the relay about every membership change, so that it drops removed devices and accepts
    /// grants made at the current head.
    pub(super) fn publish_membership(&mut self) -> Result<RelayRoutingCheckpoint> {
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct Submission<'a> {
            endpoint_id: &'a str,
            genesis: &'a Signed,
            location: &'a Signed,
            #[serde(skip_serializing_if = "Option::is_none")]
            page: Option<&'a Signed>,
        }
        #[derive(Deserialize)]
        struct Acknowledgement {
            checkpoint: RelayRoutingCheckpoint,
        }
        let client = http()?;
        let endpoint = Endpoint { client: &client, location: &self.location, key: &self.founder };
        let id = endpoint.id()?;
        let submit = |page: Option<&Signed>| {
            endpoint.act::<Acknowledgement>(
                "canonical-route-removals",
                &Submission {
                    endpoint_id: &id,
                    genesis: &self.binding.genesis,
                    location: &self.location_receipt,
                    page,
                },
                None,
            )
        };
        let mut checkpoint = submit(None)??.checkpoint;
        for _ in 0..64 {
            let signed = self.authority.relay_routing_removals(checkpoint.clone())?;
            let page: RelayRoutingRemovalPage = signed.verify(&self.key)?;
            if page.through == checkpoint && page.removals.is_empty() {
                return Ok(checkpoint);
            }
            match submit(Some(&signed))? {
                Ok(acknowledged) if acknowledged.checkpoint == page.through => {
                    checkpoint = acknowledged.checkpoint
                }
                Ok(_) => return Err(Refusal::Unreadable.into()),
                // The Mac app published in between; carry on from where the relay now is.
                Err(Refusal::Status(409)) => {
                    let current = submit(None)??.checkpoint;
                    if current.sequence <= checkpoint.sequence {
                        return Err(Refusal::Status(409).into());
                    }
                    checkpoint = current;
                }
                Err(refusal) => return Err(refusal.into()),
            }
        }
        Err(Failure::new("The relay is still catching up with this account. Try again."))
    }

    /// Every membership event after `sequence`, up to and including `through`.
    pub(super) fn events(&self, sequence: i64, through: i64) -> Result<Vec<Signed>> {
        paged(sequence, through, |after| {
            self.authority
                .events_after(after)?
                .into_iter()
                .map(|signed| {
                    let event: MembershipEvent = signed.verify(&self.key)?;
                    Ok((event.sequence, signed))
                })
                .collect()
        })
    }

    /// Installs the account's current device pins in this server.
    pub(super) fn sync_local_membership(&mut self) -> Result<()> {
        let request = RelayRoutingRequest::sign_for_nonce(
            &self.enrollment,
            &self.signer,
            &self.key,
            &self.location_receipt,
            URL_SAFE_NO_PAD.encode(random_bytes::<32>()),
        )?;
        let authorization = self.authority.authorize_relay_routing(&request)?;
        let grant: crate::enrollment::RelayRoutingAuthorization = authorization.verify(&self.key)?;
        let directory = &self.record.server_directory;
        let installed = relay_peers::installed_checkpoint(directory, &self.enrollment)?;
        let events = self.events(installed.sequence, grant.membership_sequence)?;
        relay_peers::apply(
            directory,
            &self.enrollment,
            MembershipPage { authorization, events },
            true,
        )?;
        Ok(())
    }
}

pub(super) fn enroll(account: &Path) -> Result<serde_json::Value> {
    let _lock = lock(account)?;
    enroll_locked(account)
}

pub(super) fn enroll_locked(account: &Path) -> Result<serde_json::Value> {
    let record = Record::load(account)?;
    let (mut authority, binding) = record.authority()?;
    let founder = record.founder()?;
    let genesis: AccountGenesis = binding.genesis.read()?;
    let key = genesis.authority.key()?;
    let directory = record.server_directory.clone();
    prepare_state_directory(&directory)?;

    let presentation = provision(account, &record, &mut authority, &founder)?;
    match authority.redeem(&presentation.credential, &presentation.request, &presentation.possession) {
        // The credential ran out before the authority saw it. Nothing depends on a server that
        // was never admitted, so it asks again with a new one.
        Err(Error::FreshApprovalRequired) => {
            for name in ["prepared-server.json", "provisioned-account.json"] {
                std::fs::remove_file(directory.join(name))?;
            }
            forget_attempt(account)?;
            let presentation = provision(account, &record, &mut authority, &founder)?;
            authority.redeem(&presentation.credential, &presentation.request, &presentation.possession)?;
        }
        result => {
            result?;
        }
    }
    let (_, enrollment, _) = saved_server(&directory)?;
    register_directory_key(&directory, &record.anchor, &mut authority)?;

    let receipt = match authority.relay_location()? {
        Some(receipt) => receipt,
        None => authority.initialize_relay_location(&Signed::sign(
            &founder,
            &InitializeRelayLocation {
                account: record.anchor.clone(),
                relay_origin: record.relay_url.clone(),
                relay_account_id: record.account_id.clone(),
            },
        )?)?,
    };
    let location = RelayLocation::verify(&receipt, &record.anchor, &key)?;
    if location.relay_origin != record.relay_url || location.relay_account_id != record.account_id {
        return Err(Failure::new("This account already uses a different relay."));
    }
    install_location(&directory, &enrollment, &key, receipt.clone())?;

    let signer = signing_key(&directory.join("server-signing.key"), false)?;
    let mut server = Server {
        record: record.clone(),
        authority,
        binding,
        enrollment,
        signer,
        key,
        founder,
        location,
        location_receipt: receipt,
    };
    server.publish_membership()?;
    if connection_settings(&directory, &server.enrollment, &server.key)?.is_none() {
        admit(&mut server)?;
        deliver(&directory, &server.enrollment, &server.key, &server.signer)?;
    }
    server.sync_local_membership()?;
    crate::layout_key::create_if_missing(account)?;
    super::notify::tell_other_servers(account, &server);
    Ok(serde_json::json!({
        "state": "ready",
        "serverEndpointID": server.enrollment.server.id()?,
        "signingKey": server.enrollment.server,
    }))
}

/// Other servers seal what they send this one to its directory key.
fn register_directory_key(
    directory: &Path,
    account: &str,
    authority: &mut Authority,
) -> Result<()> {
    let signer = signing_key(&directory.join("server-signing.key"), false)?;
    let proposal = directory_key_proposal(directory, account, &signer)?;
    if directory_key_registered(authority, &proposal)? {
        return Ok(());
    }
    let challenge = authority.begin_directory_key_possession(&proposal)?;
    let operation = proposal.read::<ManagementRequest>()?.operation;
    let proof = server_directory_key_request(directory, operation, Some(challenge))?;
    authority.manage(&proof)?;
    Ok(())
}

/// Whether the account already records this claim's key. The authority refuses to challenge the
/// same claim twice.
pub(super) fn directory_key_registered(authority: &Authority, proposal: &Signed) -> Result<bool> {
    let MembershipOperation::RegisterDirectoryKey(claimed) =
        proposal.read::<ManagementRequest>()?.change
    else {
        return Err(Error::InvalidArtifact.into());
    };
    let mut sequence = 0;
    let mut registered = false;
    loop {
        let page = authority.events_after(sequence)?;
        for signed in &page {
            let event: MembershipEvent = signed.read()?;
            sequence = event.sequence;
            match event.change {
                MembershipOperation::RegisterDirectoryKey(found)
                    if found.endpoint == claimed.endpoint =>
                {
                    registered = found.agreement_key == claimed.agreement_key;
                }
                _ => {}
            }
        }
        if page.len() < EVENT_PAGE {
            return Ok(registered);
        }
    }
}

/// The server's signed claim to its directory key, the same one each time for one key.
pub(super) fn directory_key_proposal(
    directory: &Path,
    account: &str,
    signer: &SigningKey,
) -> Result<Signed> {
    let identity = SigningIdentity::from_key(signer);
    let registration = DirectoryAgreementKey::load(directory, true)?.registration(identity.clone())?;
    let operation =
        hex::encode(&sha2::Sha256::digest(registration.agreement_key.as_bytes())[..16]);
    Ok(Signed::sign(
        signer,
        &ManagementRequest {
            account: account.to_owned(),
            operation,
            actor: identity,
            change: MembershipOperation::RegisterDirectoryKey(registration),
        },
    )?)
}

/// Gets the server's signed request on disk, asking the authority for a credential if it has none.
fn provision(
    account: &Path,
    record: &Record,
    authority: &mut Authority,
    founder: &SigningKey,
) -> Result<EnrollmentPresentation> {
    let directory = &record.server_directory;
    if directory.join("prepared-server.json").try_exists()? {
        let (_, enrollment, presentation) = saved_server(directory)?;
        if enrollment.account != record.anchor {
            return Err(Error::WrongAccount.into());
        }
        return Ok(presentation);
    }
    let binding: AccountBinding =
        crate::enrollment::command::existing_binding(&record.authority_directory()?.join("account.json"))?
            .ok_or_else(|| Failure::new("The account authority folder is missing."))?;
    for retry in [false, true] {
        let attempt = attempt(account)?;
        let holder = signing_key(&directory.join(format!("single-use-holder-{attempt}.key")), true)?;
        let request = Signed::sign(
            founder,
            &IssueCredential {
                account: record.anchor.clone(),
                operation: attempt,
                creator: SigningIdentity::from_key(founder),
                holder: SigningIdentity::from_key(&holder),
                mode: CredentialMode::SingleUse,
                lifetime_seconds: None,
            },
        )?;
        let credential = authority.issue(&request)?;
        let input = ProvisioningInput {
            binding: AccountBinding {
                anchor: binding.anchor.clone(),
                genesis: binding.genesis.clone(),
            },
            pinned_anchor: record.anchor.clone(),
            credential,
            name: record.name.clone(),
            relay_access: true,
            holder,
        };
        match prepare_server(input, directory, Some(CredentialMode::SingleUse), Ok) {
            Err(Error::SingleUseCredentialExpired) if !retry => forget_attempt(account)?,
            prepared => {
                prepared?;
                break;
            }
        }
    }
    Ok(saved_server(directory)?.2)
}

const ATTEMPT: &str = "enrollment-attempt";

/// The identifier that makes asking for a credential again return the same one.
pub(super) fn attempt(account: &Path) -> Result<String> {
    let path = account.join(ATTEMPT);
    let fresh = hex::encode(random_bytes::<16>());
    match crate::enrollment::storage::install_once(&path, fresh.as_bytes()) {
        Ok(()) => Ok(fresh),
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::AlreadyExists => {
            String::from_utf8(crate::enrollment::storage::read(&path, 32)?)
                .ok()
                .filter(|saved| crate::enrollment::statements::valid_id(saved, 32))
                .ok_or_else(|| Error::InvalidArtifact.into())
        }
        Err(error) => Err(error.into()),
    }
}

pub(super) fn forget_attempt(account: &Path) -> Result<()> {
    match std::fs::remove_file(account.join(ATTEMPT)) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error.into()),
        _ => Ok(()),
    }
}

/// Puts the server on the relay's routing table. The relay accepts a grant only at the head it was
/// last told about, so a change made meanwhile means publishing and asking again.
fn admit(server: &mut Server) -> Result<()> {
    let directory = server.record.server_directory.clone();
    let mut rejected = 0;
    loop {
        let admission = ProvisionedAdmission::load(&directory)?;
        let claim = admission.begin()?;
        let grant = server.authority.authorize_relay_routing(&claim.request)?;
        match admission.submit(grant) {
            Ok(_) => return Ok(()),
            Err(Error::RelayDeliveryRejected | Error::IdentityConflict) if rejected < 2 => {
                rejected += 1;
                admission.discard_pending()?;
                server.publish_membership()?;
            }
            Err(error) => return Err(error.into()),
        }
    }
}
