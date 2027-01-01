pub mod account;
mod approval;
mod authority;
pub mod command;
mod directory_possession;
mod relay_access;
mod relay_admission;
pub mod relay_channel;
mod relay_delivery;
mod relay_lease_clock;
mod relay_lease_witness;
mod relay_location;
mod relay_move;
mod relay_peers;
mod relay_recovery_consent;
mod relay_recovery_follow;
mod relay_recovery_inbox;
mod relay_recovery_read;
pub mod relay_socket;
mod relay_write_lease;
mod routing;
mod statements;
mod storage;

pub use approval::{JoinRequest, ApprovalApplicantStep, ApprovalAttempt, ApprovalBinding, ApprovalRole, ApprovalTls,
    ApprovalTlsStep, ApproverRole, ConfirmedApproval, PendingApprovalApplicant, RegisteredApprovalApplicant, VerifiedApprovalApplicant};
pub use authority::Authority;
pub use directory_possession::{DirectoryKeyChallenge, DirectoryKeyProof};
pub use relay_location::{InitializeRelayLocation, RelayLocation};
pub use relay_move::{
    AbortRelayMoveRequest, CommitMoveInput, ExportNativeMoveInput, ExportNativeMoveRequest,
    MoveCommit, MoveDestinationPin, MoveExportGrant,
    MoveFinalApproval, MovePrepared, MoveSourceAbort, MoveSourceAuthorization, MoveSourceFence,
    NativeMoveSections, NativeRecoverySections, RelayMoveTicket,
};
pub use relay_move::{MoveActivation, MoveActivationRequest, MoveInstallation, MoveInstallationInput,
    MoveInstallationRequest, MoveInstallationSection};
pub use relay_peers::approved_client_pin;
pub use relay_recovery_consent::{CommitRecoveryMoveInput, RecoveryClockAcceptance, RecoveryConsentInput, RecoveryFenceRequest,
    RecoveryInstallationInput, RecoveryPreparationInput};
pub use relay_recovery_inbox::{RecoveryContinuation, RecoveryInboxEntry, RecoveryInboxGeneration};
pub use relay_write_lease::{
    RelayWriteLease, RelayWriteLeaseAdoption, RelayWriteLeaseAdoptionIntent,
    RelayWriteLeaseAdoptionRefreshRequest, RelayWriteLeaseAdoptionRequest,
    RelayWriteLeaseOffer, RelayWriteLeaseRecoveryTicketRequest, RelayWriteLeaseRequest,
    RelayWriteLeaseResume, RelayWriteLeaseResumeRequest,
    RelayWriteLeaseStatus, RelayWriteLeaseStatusRequest,
    RelayWriteLeaseStop, RelayWriteLeaseStopRequest, RelayWriteLeaseWait,
};
pub use routing::{
    RelayRoutingAuthorization, RelayRoutingCheckpoint, RelayRoutingRemoval,
    RelayRoutingRemovalPage, RelayRoutingRequest, RelayRoutingRole,
};
pub use statements::{
    AccountGenesis, Admission, ClientAdmission, ClientApprovalProof, Credential, CredentialMode,
    CredentialStatus, DirectoryAgreementRegistration, DirectoryEpochProposal,
    DirectoryEpochReceipt, EnrollmentRequest, HolderProof, IssueCredential, ManagementRequest,
    MembershipEvent, MembershipOperation, Signed, SigningIdentity,
};

#[derive(Debug)]
pub enum Error {
    InvalidArtifact,
    WrongAccount,
    InvalidSignature,
    UntrustedEndpoint,
    InvalidCredential,
    SingleUseHolderUnavailable,
    SingleUseCredentialExpired,
    CredentialConsumed,
    FreshApprovalRequired,
    DeploymentCredentialExpired,
    IdentityConflict,
    IdentityRemoved,
    AdmissionLimited,
    StaleRelaySetting,
    RelayRevisionExhausted,
    RelayLocationRequired,
    InvalidRelayLocation,
    RelayLocationChanged,
    RelayLeaseWitness,
    RelaySecurityWitnessRequired,
    RelayRecoveryClockAcceptanceRequired,
    RelayRecoveryWaitIncomplete,
    RelayDeliveryUnavailable,
    RelayDeliveryRejected,
    RelayAdmissionNotPending,
    RelayAdmissionExpired,
    InvalidRelayResponse,
    UnsafeStatePermissions,
    UnpublishableStateFile,
    Store(rusqlite::Error),
    Io(std::io::Error),
    Clock,
}

impl std::fmt::Display for Error {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let description = match self {
            Self::InvalidArtifact => "Invalid enrollment artifact",
            Self::WrongAccount => "Enrollment account binding could not be verified",
            Self::InvalidSignature => "Enrollment signature could not be verified",
            Self::UntrustedEndpoint => "Enrollment operation requires a trusted endpoint",
            Self::InvalidCredential => "Invalid enrollment credential",
            Self::SingleUseHolderUnavailable => {
                "Use the instance state directory that created the holder key for this single-use enrollment attempt"
            }
            Self::SingleUseCredentialExpired => {
                "Single-use enrollment credential expired. Start a new attempt for an unprepared server."
            }
            Self::CredentialConsumed => "Single-use credential has already enrolled a server",
            Self::FreshApprovalRequired => "Server needs fresh approval from a trusted endpoint",
            Self::DeploymentCredentialExpired => {
                "Deployment credential expired. Export a current credential from a trusted endpoint."
            }
            Self::IdentityConflict => "An existing identity is bound to a different enrollment",
            Self::IdentityRemoved => "This server identity was removed from the account",
            Self::AdmissionLimited => "Deployment admission limit reached for this hour",
            Self::StaleRelaySetting => "Relay access has changed since the supplied revision",
            Self::RelayRevisionExhausted => "Relay access revision limit reached",
            Self::RelayLocationRequired => "Relay delivery requires a trusted relay location",
            Self::InvalidRelayLocation => "Relay location could not be verified",
            Self::RelayLocationChanged => "Relay delivery was superseded by a newer location or setting",
            Self::RelayLeaseWitness => "Relay lease control does not match its durable witness",
            Self::RelaySecurityWitnessRequired => "Unavailable-source recovery requires a membership and credential witness",
            Self::RelayRecoveryClockAcceptanceRequired => "Relay recovery requires reviewed clock and restore evidence for the adopted source",
            Self::RelayRecoveryWaitIncomplete => "The source write lease recovery wait has not elapsed",
            Self::RelayDeliveryUnavailable => "Relay delivery is unavailable; the setting remains pending",
            Self::RelayDeliveryRejected => "The relay rejected this setting; the setting remains pending",
            Self::RelayAdmissionNotPending => "Begin native relay admission before submitting a grant",
            Self::RelayAdmissionExpired => "The native relay admission challenge expired",
            Self::InvalidRelayResponse => "The relay did not confirm the current setting",
            Self::UnsafeStatePermissions => {
                "Enrollment requires private storage owned by this user, with ownership enforced and no additional access grants"
            }
            Self::UnpublishableStateFile => {
                "Enrollment storage must allow temporary files to be renamed and removed"
            }
            Self::Store(_) => "Enrollment state could not be read or committed",
            Self::Io(_) => "Enrollment storage could not be accessed",
            Self::Clock => "Enrollment clock could not be read",
        };
        formatter.write_str(description)
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Store(error) => Some(error),
            Self::Io(error) => Some(error),
            _ => None,
        }
    }
}

impl From<rusqlite::Error> for Error {
    fn from(error: rusqlite::Error) -> Self {
        Self::Store(error)
    }
}

impl From<std::io::Error> for Error {
    fn from(error: std::io::Error) -> Self {
        Self::Io(error)
    }
}

pub type Result<T> = std::result::Result<T, Error>;
