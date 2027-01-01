use super::directory_possession::DirectoryAgreementKey;
use super::statements::valid_id;
use super::storage::{
    install_json, prepare_state_directory, publish_file, read_bounded, read_json, signing_key,
    stage_file, validate_state_directory,
};
use super::{relay_access, relay_delivery, relay_peers, relay_socket, relay_write_lease};
use super::{
    AccountGenesis, Authority, CommitMoveInput, ExportNativeMoveInput, Credential, CredentialMode, CredentialStatus,
    DirectoryKeyChallenge, EnrollmentRequest, Error, HolderProof, IssueCredential,
    ManagementRequest, MembershipOperation, MoveDestinationPin, RelayRoutingCheckpoint,
    RelayRoutingRequest, RelayRoutingRole, Result, Signed, SigningIdentity,
};
use ed25519_dalek::{SigningKey, VerifyingKey};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};
use zeroize::Zeroizing;

const MAX_INPUT: u64 = 96 * 1024;
const DEPLOYMENT_CREDENTIAL_VERSION: u8 = 1;
const SINGLE_USE_CREDENTIAL_VERSION: u8 = 1;

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct AccountBinding {
    pub(super) anchor: String,
    pub(super) genesis: Signed,
}

#[derive(Deserialize)]
#[serde(
    deny_unknown_fields,
    tag = "operation",
    rename_all = "kebab-case",
    rename_all_fields = "camelCase"
)]
enum AuthorityRequest {
    Issue {
        request: Signed,
    },
    Manage {
        request: Signed,
    },
    ExportDeployment {
        request: Signed,
        pinned_anchor: String,
        holder_seed: Secret,
        destination: PathBuf,
    },
    Redeem {
        presentation: EnrollmentPresentation,
    },
    RelayRoutingRemovals {
        after: RelayRoutingCheckpoint,
    },
    IssueDirectoryEpoch {
        request: Signed,
    },
    BeginDirectoryKeyPossession { request: Signed },
    DirectoryEpoch,
    Events {
        after: i64,
        scope: Option<MembershipEventScope>,
    },
    InitializeRelayLocation {
        request: Signed,
    },
    AuthorizeRelayRouting {
        request: Signed,
    },
    RelayLocation,
    BeginRelayWriteLeaseAdoption { request: Signed },
    RefreshRelayWriteLeaseAdoption { request: Signed },
    RecordRelayWriteLeaseAdoption { receipt: Signed },
    IssueRelayWriteLease { request: Signed, offer: Signed },
    RelayWriteLeaseStatus { request: Signed },
    StopRelayWriteLease { request: Signed, ticket: Signed, destination: MoveDestinationPin },
    ResumeRelayWriteLease { request: Signed },
    VerifyRelayWriteLeaseRecoveryTicket { request: Signed, ticket: Signed },
    VerifyRelayMoveTicket {
        ticket: Signed,
        destination: MoveDestinationPin,
    },
    AuthorizeRelayMoveSource {
        ticket: Signed,
        destination: MoveDestinationPin,
        issuer: SigningIdentity,
        grant: Signed,
    },
    AbortRelayMoveSource {
        request: Signed,
    },
    CommitRelayMove {
        input: CommitMoveInput,
    },
    ExportNativeMoveSections { input: ExportNativeMoveInput },
    ExportNativeRecoverySections { request: Signed, ticket: Signed },
    VerifyRecoveryConsent { input: super::RecoveryConsentInput },
    VerifyRecoveryPreparation { input: super::RecoveryPreparationInput },
    IssueRecoveryWriteFence { request: Signed, ticket: Signed },
    CommitRecoveryMove { input: super::CommitRecoveryMoveInput },
    IssueRecoveryMoveInstallation { input: super::RecoveryInstallationInput },
    IssueMoveActivation { request: Signed, commit: Signed },
    IssueRecoveryMoveActivation { request: Signed, commit: Signed },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct MembershipEventScope {
    account: String,
    digest: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RelayRoutingNonce {
    challenge: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DirectoryKeyOperation {
    operation: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DirectoryKeyProofInput {
    operation: String,
    challenge: Signed,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct EnrollmentPresentation {
    pub credential: Signed,
    pub request: Signed,
    pub possession: Signed,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct ProvisioningInput<Holder> {
    pub(super) binding: AccountBinding,
    pub(super) pinned_anchor: String,
    pub(super) credential: Signed,
    pub(super) name: String,
    #[serde(default)]
    pub(super) relay_access: bool,
    #[serde(rename = "holderSeed")]
    pub(super) holder: Holder,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct DeploymentCredentialFile {
    version: u8,
    binding: AccountBinding,
    credential: Signed,
    holder_seed: Secret,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct SingleUseCredentialFile {
    version: u8,
    attempt: String,
    binding: AccountBinding,
    credential: Signed,
}

#[derive(Serialize)]
#[serde(
    tag = "status",
    rename_all = "kebab-case",
    rename_all_fields = "camelCase"
)]
enum DeploymentExportResult {
    DestinationExists,
    DestinationUnavailable,
    Issued {
        certificate: Signed,
        file_confirmed: bool,
    },
}

#[derive(Serialize, Deserialize)]
#[serde(transparent)]
pub(super) struct Secret(String);

impl Secret {
    pub(super) fn text(&self) -> &str {
        &self.0
    }
}

impl Drop for Secret {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.0.zeroize();
    }
}

#[derive(Serialize)]
#[serde(rename_all = "kebab-case")]
enum ExpiryWarning {
    Active,
    ExpiresWithinSevenDays,
    ExpiresWithinOneDay,
    Expired,
}

impl From<CredentialStatus> for ExpiryWarning {
    fn from(status: CredentialStatus) -> Self {
        match status {
            CredentialStatus::Active => Self::Active,
            CredentialStatus::ExpiresWithinSevenDays => Self::ExpiresWithinSevenDays,
            CredentialStatus::ExpiresWithinOneDay => Self::ExpiresWithinOneDay,
            CredentialStatus::Expired => Self::Expired,
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ProvisioningStatus {
    server: SigningIdentity,
    expiry_warning: ExpiryWarning,
    presentation: EnrollmentPresentation,
}

/// Each invocation handles one bounded local request. Only trusted local launchers may pass
/// provisioning inputs or authority state paths to this command.
pub fn run(operation: &str, directory: &Path) -> Result<()> {
    match operation {
        "authority-identity" => {
            prepare_state_directory(directory)?;
            output(&SigningIdentity::from_key(&signing_key(
                &directory.join("authority-signing.key"),
                true,
            )?))
        }
        "account-binding" => {
            prepare_state_directory(directory)?;
            let committed = existing_binding(&directory.join("account.json"))?;
            let binding = match committed {
                Some(binding) => Some(binding),
                None => existing_binding(&directory.join("pending-account.json"))?,
            };
            output(&binding)
        }
        "configure-authority" => output(&configure_authority(input()?, directory)?),
        "issue-move-installation" => {
            let request = bounded_input(32 * 1024 * 1024)?;
            let (mut authority, _) = reopen_authority(directory)?;
            output(&authority.issue_move_installation(request)?)
        }
        "authority-request" => {
            let request = input()?;
            let (mut authority, binding) = reopen_authority(directory)?;
            match request {
                AuthorityRequest::Issue { request } => output(&authority.issue(&request)?),
                AuthorityRequest::Manage { request } => output(&authority.manage(&request)?),
                AuthorityRequest::InitializeRelayLocation { request } => {
                    output(&authority.initialize_relay_location(&request)?)
                }
                AuthorityRequest::RelayLocation => output(&authority.relay_location()?),
                AuthorityRequest::BeginRelayWriteLeaseAdoption { request } => {
                    let origin = authority.relay_write_lease_adoption_origin(&request)?;
                    let published_key = relay_write_lease::published_worker_key(&origin)?;
                    output(&authority.begin_relay_write_lease_adoption(&request, &published_key)?)
                }
                AuthorityRequest::RefreshRelayWriteLeaseAdoption { request } => {
                    output(&authority.refresh_relay_write_lease_adoption(&request)?)
                }
                AuthorityRequest::RecordRelayWriteLeaseAdoption { receipt } => {
                    output(&authority.record_relay_write_lease_adoption(&receipt)?)
                }
                AuthorityRequest::IssueRelayWriteLease { request, offer } => {
                    output(&authority.issue_relay_write_lease(&request, &offer)?)
                }
                AuthorityRequest::RelayWriteLeaseStatus { request } => {
                    output(&authority.relay_write_lease_status(&request)?)
                }
                AuthorityRequest::StopRelayWriteLease {
                    request,
                    ticket,
                    destination,
                } => {
                    let origin = authority.relay_write_lease_stop_destination(
                        &request,
                        &ticket,
                        &destination,
                    )?;
                    let published_key = origin
                        .as_deref()
                        .map(relay_write_lease::published_worker_key)
                        .transpose()?;
                    output(&authority.stop_relay_write_lease(
                        &request,
                        &ticket,
                        &destination,
                        published_key.as_ref(),
                    )?)
                }
                AuthorityRequest::ResumeRelayWriteLease { request } => {
                    output(&authority.resume_relay_write_lease(&request)?)
                }
                AuthorityRequest::VerifyRelayWriteLeaseRecoveryTicket { request, ticket } => {
                    output(&authority.verify_relay_write_lease_recovery_ticket(&request, &ticket)?)
                }
                AuthorityRequest::VerifyRelayMoveTicket {
                    ticket,
                    destination,
                } => output(&authority.verify_relay_move_ticket(&ticket, &destination)?),
                AuthorityRequest::AuthorizeRelayMoveSource {
                    ticket,
                    destination,
                    issuer,
                    grant,
                } => output(&authority.authorize_relay_move_source(
                    &ticket,
                    &destination,
                    &issuer,
                    &grant,
                )?),
                AuthorityRequest::AbortRelayMoveSource { request } => {
                    output(&authority.abort_relay_move_source(&request)?)
                }
                AuthorityRequest::CommitRelayMove { input } => {
                    output(&authority.commit_relay_move(input)?)
                }
                AuthorityRequest::ExportNativeMoveSections { input } => output(&authority.export_native_move_sections(input)?),
                AuthorityRequest::ExportNativeRecoverySections { request, ticket } => {
                    output(&authority.export_native_recovery_sections(&request, &ticket)?)
                }
                AuthorityRequest::VerifyRecoveryConsent { input } => {
                    output(&authority.verify_recovery_consent(input)?)
                }
                AuthorityRequest::VerifyRecoveryPreparation { input } => {
                    output(&authority.verify_recovery_preparation(input)?)
                }
                AuthorityRequest::IssueRecoveryWriteFence { request, ticket } => {
                    output(&authority.issue_recovery_write_fence(&request, &ticket)?)
                }
                AuthorityRequest::CommitRecoveryMove { input } => {
                    output(&authority.commit_recovery_move(input)?)
                }
                AuthorityRequest::IssueRecoveryMoveInstallation { input } => {
                    output(&authority.issue_recovery_move_installation(input)?)
                }
                AuthorityRequest::IssueMoveActivation { request, commit } => output(&authority.issue_move_activation(&request, &commit)?),
                AuthorityRequest::IssueRecoveryMoveActivation { request, commit } => {
                    output(&authority.issue_recovery_move_activation(&request, &commit)?)
                }
                AuthorityRequest::ExportDeployment {
                    request,
                    pinned_anchor,
                    holder_seed,
                    destination,
                } => output(&export_deployment_credential(
                    &mut authority,
                    binding,
                    &request,
                    &pinned_anchor,
                    holder_seed,
                    &destination,
                )?),
                AuthorityRequest::Redeem { presentation } => output(&authority.redeem(
                    &presentation.credential,
                    &presentation.request,
                    &presentation.possession,
                )?),
                AuthorityRequest::AuthorizeRelayRouting { request } => {
                    output(&authority.authorize_relay_routing(&request)?)
                }
                AuthorityRequest::RelayRoutingRemovals { after } => {
                    output(&authority.relay_routing_removals(after)?)
                }
                AuthorityRequest::IssueDirectoryEpoch { request } => {
                    output(&authority.issue_directory_epoch(&request)?)
                }
                AuthorityRequest::DirectoryEpoch => output(&authority.directory_epoch()?),
                AuthorityRequest::BeginDirectoryKeyPossession { request } => {
                    output(&authority.begin_directory_key_possession(&request)?)
                }
                AuthorityRequest::Events { after, scope } => {
                    let events = match scope {
                        Some(scope) => authority.events_after_checkpoint(
                            after,
                            &scope.account,
                            &scope.digest,
                        )?,
                        None => authority.events_after(after)?,
                    };
                    output(&events)
                }
            }
        }
        "prepare-server" => output(&prepare_server(input()?, directory, None, |seed| {
            holder_key(&seed)
        })?),
        "directory-key-register" => {
            let request: DirectoryKeyOperation = input()?;
            output(&server_directory_key_request(
                directory,
                request.operation,
                None,
            )?)
        }
        "directory-key-prove" => {
            let request: DirectoryKeyProofInput = input()?;
            output(&server_directory_key_request(
                directory,
                request.operation,
                Some(request.challenge),
            )?)
        }
        "relay-admission-begin" => {
            output(&super::relay_admission::ProvisionedAdmission::load(directory)?.begin()?)
        }
        "relay-admission-submit" => output(
            &super::relay_admission::ProvisionedAdmission::load(directory)?.submit(input()?)?,
        ),
        "relay-routing-request" => {
            let input: RelayRoutingNonce = input()?;
            validate_state_directory(directory)?;
            let (_, enrollment, _) = saved_server(directory)?;
            let authority = provisioned_authority(directory, &enrollment.account)?;
            let location =
                super::relay_access::selected_location_receipt(directory, &enrollment, &authority)?
                    .ok_or(Error::RelayLocationRequired)?;
            let signer = signing_key(&directory.join("server-signing.key"), false)?;
            output(&RelayRoutingRequest::sign_for_nonce(
                &enrollment,
                &signer,
                &authority,
                &location,
                input.challenge,
            )?)
        }
        "key-access" => {
            validate_state_directory(directory)?;
            for name in [
                "provisioned-account.json",
                "prepared-server.json",
                "server-signing.key",
            ] {
                if exists(&directory.join(name))? {
                    saved_server(directory)?;
                    break;
                }
            }
            let binding = match existing_binding(&directory.join("account.json"))? {
                Some(binding) => Some(binding),
                None => existing_binding(&directory.join("pending-account.json"))?,
            };
            let authority_key = directory.join("authority-signing.key");
            if let Some(binding) = binding {
                let signer = signing_key(&authority_key, false)?;
                let genesis: AccountGenesis = binding.genesis.read()?;
                if AccountGenesis::anchor(&binding.genesis)? != binding.anchor
                    || genesis.authority != SigningIdentity::from_key(&signer)
                {
                    return Err(Error::IdentityConflict);
                }
            } else if exists(&authority_key)? {
                signing_key(&authority_key, false)?;
            }
            Ok(())
        }
        "provisioning-status" => {
            prepare_state_directory(directory)?;
            let (credential, request, presentation) = saved_server(directory)?;
            output(&ProvisioningStatus {
                server: request.server,
                expiry_warning: credential.status(now()?).into(),
                presentation,
            })
        }
        "relay-access" => {
            let operation = input()?;
            let disabling = matches!(
                operation,
                relay_access::Operation::Set { enabled: false, .. }
            );
            validate_state_directory(directory)?;
            let (_, enrollment, _) = saved_server(directory)?;
            let intent = relay_access::apply(directory, &enrollment, operation)?;
            if disabling {
                relay_socket::wait_for_shutdown(directory)?;
            }
            output(&intent)
        }
        "relay-membership" | "relay-membership-sync" => {
            let require_complete = operation == "relay-membership-sync";
            let page = if require_complete { bounded_input(1024 * 1024)? } else { input()? };
            validate_state_directory(directory)?;
            let (_, enrollment, _) = saved_server(directory)?;
            output(&relay_peers::apply(directory, &enrollment, page, require_complete)?)
        }
        "relay-membership-checkpoint" => {
            validate_state_directory(directory)?;
            let (_, enrollment, _) = saved_server(directory)?;
            output(&relay_peers::installed_checkpoint(directory, &enrollment)?)
        }
        "relay-location" => {
            let receipt = input()?;
            validate_state_directory(directory)?;
            let (_, enrollment, _) = saved_server(directory)?;
            let authority = provisioned_authority(directory, &enrollment.account)?;
            output(&relay_access::install_location(
                directory,
                &enrollment,
                &authority,
                receipt,
            )?)
        }
        "relay-follow-recovery" => {
            let request = input()?;
            validate_state_directory(directory)?;
            let (_, enrollment, _) = saved_server(directory)?;
            let authority = provisioned_authority(directory, &enrollment.account)?;
            let signer = signing_key(&directory.join("server-signing.key"), false)?;
            output(&super::relay_recovery_follow::follow(directory, &enrollment, &authority, &signer, request)?)
        }
        "relay-recovery-inbox" => {
            let request = input()?;
            validate_state_directory(directory)?;
            let (_, enrollment, _) = saved_server(directory)?;
            let authority = provisioned_authority(directory, &enrollment.account)?;
            let signer = signing_key(&directory.join("server-signing.key"), false)?;
            output(&super::relay_recovery_read::read(directory, &enrollment, &authority, &signer, request)?)
        }
        "relay-deliver" => {
            validate_state_directory(directory)?;
            let (_, enrollment, _) = saved_server(directory)?;
            let authority = provisioned_authority(directory, &enrollment.account)?;
            let signer = signing_key(&directory.join("server-signing.key"), false)?;
            output(&relay_delivery::deliver(
                directory,
                &enrollment,
                &authority,
                &signer,
            )?)
        }
        _ => Err(Error::InvalidArtifact),
    }
}

pub(super) fn provisioned_authority(directory: &Path, account: &str) -> Result<VerifyingKey> {
    provisioned_genesis(directory, account)?.authority.key()
}

pub(super) fn server_directory_key_request(
    directory: &Path,
    operation: String,
    challenge: Option<Signed>,
) -> Result<Signed> {
    if !valid_id(&operation, 32) {
        return Err(Error::InvalidArtifact);
    }
    validate_state_directory(directory)?;
    let (_, enrollment, _) = saved_server(directory)?;
    let signer = signing_key(&directory.join("server-signing.key"), false)?;
    if SigningIdentity::from_key(&signer) != enrollment.server {
        return Err(Error::IdentityConflict);
    }
    let key = DirectoryAgreementKey::load(directory, challenge.is_none())?;
    let registration = key.registration(enrollment.server.clone())?;
    let change = match challenge {
        Some(signed) => {
            let authority = provisioned_authority(directory, &enrollment.account)?;
            let challenge: DirectoryKeyChallenge = signed.verify(&authority)?;
            if challenge.account != enrollment.account
                || challenge.endpoint != enrollment.server
                || challenge.role != RelayRoutingRole::Server
                || challenge.operation != operation
                || challenge.agreement_key != registration.agreement_key
            {
                return Err(Error::InvalidArtifact);
            }
            // The authority checks expiry on first use and can return a committed receipt later.
            MembershipOperation::ProveDirectoryKey(challenge.proof(registration, &key)?)
        }
        None => MembershipOperation::RegisterDirectoryKey(registration),
    };
    Signed::sign(
        &signer,
        &ManagementRequest {
            account: enrollment.account,
            operation,
            actor: enrollment.server,
            change,
        },
    )
}

pub(super) fn provisioned_genesis(directory: &Path, account: &str) -> Result<AccountGenesis> {
    provisioned_genesis_receipt(directory, account)?.read()
}

pub(super) fn provisioned_genesis_receipt(directory: &Path, account: &str) -> Result<Signed> {
    let binding: AccountBinding =
        read_json(&directory.join("provisioned-account.json"), MAX_INPUT)?;
    if binding.anchor != account || AccountGenesis::anchor(&binding.genesis)? != account {
        return Err(Error::WrongAccount);
    }
    Ok(binding.genesis)
}

pub fn provision(
    directory: &Path,
    pinned_anchor: String,
    name: String,
    relay_access: bool,
) -> Result<()> {
    let file: DeploymentCredentialFile = input()?;
    if file.version != DEPLOYMENT_CREDENTIAL_VERSION {
        return Err(Error::InvalidArtifact);
    }
    let provisioning = ProvisioningInput {
        binding: file.binding,
        pinned_anchor,
        credential: file.credential,
        name,
        relay_access,
        holder: file.holder_seed,
    };
    output(&prepare_server(
        provisioning,
        directory,
        Some(CredentialMode::Reusable),
        |seed| holder_key(&seed),
    )?)
}

pub fn provision_single_use(
    directory: &Path,
    pinned_anchor: String,
    name: String,
    relay_access: bool,
) -> Result<()> {
    let file: SingleUseCredentialFile = input()?;
    if file.version != SINGLE_USE_CREDENTIAL_VERSION {
        return Err(Error::InvalidArtifact);
    }
    let provisioning = ProvisioningInput {
        binding: file.binding,
        pinned_anchor,
        credential: file.credential,
        name,
        relay_access,
        holder: single_use_holder_path(directory, &file.attempt)?,
    };
    output(&prepare_server(
        provisioning,
        directory,
        Some(CredentialMode::SingleUse),
        |path| {
            match validate_state_directory(directory).and_then(|()| signing_key(&path, false)) {
                Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => {
                    Err(Error::SingleUseHolderUnavailable)
                }
                result => result,
            }
        },
    )?)
}

fn single_use_holder_path(directory: &Path, attempt: &str) -> Result<PathBuf> {
    if !valid_id(attempt, 32) {
        return Err(Error::InvalidArtifact);
    }
    Ok(directory.join(format!("single-use-holder-{attempt}.key")))
}

pub fn single_use_holder(directory: &Path, attempt_uuid: &str) -> Result<()> {
    let bytes = attempt_uuid.as_bytes();
    if bytes.len() != 36 || [8, 13, 18, 23].iter().any(|&index| bytes[index] != b'-') {
        return Err(Error::InvalidArtifact);
    }
    let attempt = attempt_uuid.replace('-', "").to_ascii_lowercase();
    let path = single_use_holder_path(directory, &attempt)?;
    prepare_state_directory(directory)?;
    let key = match signing_key(&path, false) {
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => {
            if exists(&directory.join("prepared-server.json"))? {
                return Err(Error::IdentityConflict);
            }
            signing_key(&path, true)?
        }
        result => result?,
    };
    output(&SigningIdentity::from_key(&key))
}

fn export_deployment_credential(
    authority: &mut Authority,
    binding: AccountBinding,
    signed: &Signed,
    pinned_anchor: &str,
    holder_seed: Secret,
    destination: &Path,
) -> Result<DeploymentExportResult> {
    if binding.anchor != pinned_anchor {
        return Err(Error::WrongAccount);
    }
    if !destination.is_absolute() || destination.file_name().is_none() {
        return Err(Error::InvalidArtifact);
    }
    let request: IssueCredential = signed.read()?;
    let holder = holder_key(&holder_seed)?;
    if request.mode != CredentialMode::Reusable
        || request.holder != SigningIdentity::from_key(&holder)
    {
        return Err(Error::InvalidCredential);
    }
    match exists(destination) {
        Ok(true) => return Ok(DeploymentExportResult::DestinationExists),
        Ok(false) => {}
        Err(_) => return Ok(DeploymentExportResult::DestinationUnavailable),
    }
    let temporary = match stage_file(destination, ".myterm-credential-") {
        Ok(temporary) => temporary,
        Err(_) => return Ok(DeploymentExportResult::DestinationUnavailable),
    };
    let credential = authority.issue(signed)?;
    let file = DeploymentCredentialFile {
        version: DEPLOYMENT_CREDENTIAL_VERSION,
        binding,
        credential: credential.clone(),
        holder_seed,
    };
    // Serialize the bearer seed into a buffer that is cleared after publication.
    let bytes = Zeroizing::new(serde_json::to_vec(&file).map_err(|_| Error::InvalidArtifact)?);
    let file_confirmed = match publish_file(temporary, destination, &bytes) {
        Ok(()) => true,
        Err(error) => {
            log_error!("Could not confirm deployment credential file: {error}");
            false
        }
    };
    Ok(DeploymentExportResult::Issued {
        certificate: credential,
        file_confirmed,
    })
}

fn holder_key(seed: &Secret) -> Result<SigningKey> {
    let seed = Zeroizing::new(super::statements::decode::<32>(&seed.0)?);
    Ok(SigningKey::from_bytes(&seed))
}

fn exists(path: &Path) -> Result<bool> {
    match std::fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

pub(super) fn saved_server(
    directory: &Path,
) -> Result<(Credential, EnrollmentRequest, EnrollmentPresentation)> {
    let binding: AccountBinding =
        read_json(&directory.join("provisioned-account.json"), MAX_INPUT)?;
    let presentation = read_json(&directory.join("prepared-server.json"), MAX_INPUT)?;
    let (credential, request) = validate_presentation(&binding, &presentation)?;
    let signer = signing_key(&directory.join("server-signing.key"), false)?;
    if SigningIdentity::from_key(&signer) != request.server {
        return Err(Error::IdentityConflict);
    }
    Ok((credential, request, presentation))
}

pub(super) fn configure_authority(binding: AccountBinding, directory: &Path) -> Result<String> {
    prepare_state_directory(directory)?;
    let signer = signing_key(&directory.join("authority-signing.key"), false)?;
    if AccountGenesis::anchor(&binding.genesis)? != binding.anchor {
        return Err(Error::WrongAccount);
    }
    let genesis: AccountGenesis = binding.genesis.read()?;
    if genesis.authority != SigningIdentity::from_key(&signer) {
        return Err(Error::UntrustedEndpoint);
    }
    let committed = directory.join("account.json");
    let database = directory.join("authority");
    if let Some(existing) = existing_binding(&committed)? {
        if existing.anchor != binding.anchor {
            return Err(Error::WrongAccount);
        }
        Authority::reopen(&database, &binding.genesis, binding.anchor.clone(), &signer)?;
    } else {
        // Keep the original genesis available if startup ends before the account commits.
        install_binding(&directory.join("pending-account.json"), &binding)?;
        Authority::open(&database, &binding.genesis, binding.anchor.clone(), &signer)?;
        install_binding(&committed, &binding)?;
    }
    Ok(binding.anchor)
}

pub(super) fn existing_binding(path: &Path) -> Result<Option<AccountBinding>> {
    match read_json(path, MAX_INPUT) {
        Ok(binding) => Ok(Some(binding)),
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn install_binding(path: &Path, binding: &AccountBinding) -> Result<()> {
    match install_json(path, binding) {
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::AlreadyExists => {
            let existing: AccountBinding = read_json(path, MAX_INPUT)?;
            if existing.anchor != binding.anchor {
                return Err(Error::WrongAccount);
            }
            Ok(())
        }
        result => result,
    }
}

pub(super) fn prepare_server<Holder>(
    input: ProvisioningInput<Holder>,
    directory: &Path,
    expected_mode: Option<CredentialMode>,
    load_holder: impl FnOnce(Holder) -> Result<SigningKey>,
) -> Result<ProvisioningStatus> {
    if input.binding.anchor != input.pinned_anchor
        || AccountGenesis::anchor(&input.binding.genesis)? != input.pinned_anchor
    {
        return Err(Error::WrongAccount);
    }
    let genesis: AccountGenesis = input.binding.genesis.read()?;
    let authority = genesis.authority.key()?;
    let credential = Credential::verify(&input.credential, &input.binding.anchor, &authority)?;
    if expected_mode.is_some_and(|mode| credential.mode != mode) {
        return Err(Error::InvalidCredential);
    }
    let holder = load_holder(input.holder)?;
    if SigningIdentity::from_key(&holder) != credential.holder {
        return Err(match expected_mode {
            Some(CredentialMode::SingleUse) => Error::SingleUseHolderUnavailable,
            _ => Error::InvalidCredential,
        });
    }
    EnrollmentRequest::validate_name(&input.name)?;
    let directory_exists = match validate_state_directory(directory) {
        Ok(()) => true,
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => false,
        Err(error) => return Err(error),
    };
    let server_path = directory.join("prepared-server.json");
    let binding_path = directory.join("provisioned-account.json");
    let signer_path = directory.join("server-signing.key");
    let now = now()?;
    match read_json::<EnrollmentPresentation>(&server_path, MAX_INPUT) {
        Ok(presentation) => {
            let binding: AccountBinding = read_json(&binding_path, MAX_INPUT)?;
            let (prior, request) = validate_presentation(&binding, &presentation)?;
            let server = signing_key(&signer_path, false)?;
            if prior != credential
                || request.server != SigningIdentity::from_key(&server)
                || request.name != input.name
                || request.relay_access != input.relay_access
            {
                return Err(Error::IdentityConflict);
            }
            return Ok(ProvisioningStatus {
                server: request.server,
                expiry_warning: prior.status(now).into(),
                presentation,
            });
        }
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let status = credential.status(now);
    if status == CredentialStatus::Expired {
        return Err(match expected_mode {
            Some(CredentialMode::SingleUse) => Error::SingleUseCredentialExpired,
            Some(CredentialMode::Reusable) => Error::DeploymentCredentialExpired,
            None => Error::FreshApprovalRequired,
        });
    }
    if now < credential.issued_at {
        return Err(Error::FreshApprovalRequired);
    }
    if !directory_exists {
        prepare_state_directory(directory)?;
    }

    install_binding(&binding_path, &input.binding)?;
    let server = signing_key(&signer_path, true)?;
    let request = EnrollmentRequest::new(
        input.binding.anchor,
        &input.credential,
        &authority,
        &server,
        input.name,
        input.relay_access,
    )?;
    let signed = Signed::sign(&server, &request)?;
    let proof = Signed::sign(&holder, &HolderProof::new(&signed)?)?;
    let presentation = EnrollmentPresentation {
        credential: input.credential,
        request: signed,
        possession: proof,
    };

    match install_json(&server_path, &presentation) {
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::AlreadyExists => {
            // An overlapping launcher may finish the same operation before this one.
            let existing: EnrollmentPresentation = read_json(&server_path, MAX_INPUT)?;
            if existing.request != presentation.request {
                return Err(Error::IdentityConflict);
            }
        }
        result => result?,
    }

    Ok(ProvisioningStatus {
        server: request.server,
        expiry_warning: status.into(),
        presentation,
    })
}

fn validate_presentation(
    binding: &AccountBinding,
    presentation: &EnrollmentPresentation,
) -> Result<(Credential, EnrollmentRequest)> {
    if AccountGenesis::anchor(&binding.genesis)? != binding.anchor {
        return Err(Error::WrongAccount);
    }
    let genesis: AccountGenesis = binding.genesis.read()?;
    let credential = Credential::verify(
        &presentation.credential,
        &binding.anchor,
        &genesis.authority.key()?,
    )?;
    let request = EnrollmentRequest::verify(&presentation.request, &binding.anchor)?;
    HolderProof::verify(&presentation.possession, &presentation.request, &credential)?;
    if request.credential != credential.id {
        return Err(Error::InvalidCredential);
    }
    Ok((credential, request))
}

fn now() -> Result<i64> {
    let elapsed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Clock)?;
    i64::try_from(elapsed.as_secs()).map_err(|_| Error::Clock)
}

fn input<T: DeserializeOwned>() -> Result<T> {
    bounded_input(MAX_INPUT)
}

fn bounded_input<T: DeserializeOwned>(limit: u64) -> Result<T> {
    let bytes = Zeroizing::new(read_bounded(io::stdin().lock(), limit)?);
    serde_json::from_slice(&bytes).map_err(|_| Error::InvalidArtifact)
}

pub(super) fn reopen_authority(directory: &Path) -> Result<(Authority, AccountBinding)> {
    prepare_state_directory(directory)?;
    let binding: AccountBinding = read_json(&directory.join("account.json"), MAX_INPUT)?;
    let signer = signing_key(&directory.join("authority-signing.key"), false)?;
    let authority = Authority::reopen(&directory.join("authority"), &binding.genesis, binding.anchor.clone(), &signer)?;
    Ok((authority, binding))
}

fn output<T: Serialize>(value: &T) -> Result<()> {
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, value).map_err(|_| Error::InvalidArtifact)?;
    output.write_all(b"\n")?;
    output.flush()?;
    Ok(())
}
