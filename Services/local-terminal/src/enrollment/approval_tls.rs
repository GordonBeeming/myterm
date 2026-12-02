use super::{ApprovalBinding, ApprovalRole};
use crate::enrollment::statements::valid_id;
use crate::enrollment::{
    Authority, ClientApprovalProof, DirectoryKeyChallenge, Error, ManagementRequest,
    MembershipOperation, RelayRoutingAuthorization, RelayRoutingRequest, RelayRoutingRole, Result,
    Signed, SigningIdentity,
};
use ed25519_dalek::SigningKey;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::ffi::{c_int, c_void};
use std::ptr::NonNull;

const MAX_PLAINTEXT: usize = 65_536;
const MAX_CIPHERTEXT: usize = 69_632;
const MAX_APPLICANT_PACKET: usize = 8 * 1024;

pub struct ApprovalTls {
    context: NonNull<c_void>,
    binding: ApprovalBinding,
    role: ApprovalRole,
    applicant_packet: Vec<u8>,
    applicant_verified: bool,
}

pub struct ApprovalApplicantStep {
    pub outgoing: Vec<u8>,
    pub applicant: Option<VerifiedApprovalApplicant>,
}

pub struct VerifiedApprovalApplicant {
    binding: ApprovalBinding,
    packet: ApplicantPacket,
}

pub struct RegisteredApprovalApplicant {
    binding: ApprovalBinding,
    pub receipts: [Signed; 2],
}

pub struct PendingApprovalApplicant {
    binding: ApprovalBinding,
    admission: Signed,
    pub challenge: Signed,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct ApplicantPacket {
    approval: Signed,
    directory_registration: Signed,
}

impl VerifiedApprovalApplicant {
    pub fn register(
        &self,
        authority: &mut Authority,
        identity: &SigningKey,
    ) -> Result<PendingApprovalApplicant> {
        if SigningIdentity::from_key(identity) != self.binding.approver_public_key {
            return Err(Error::UntrustedEndpoint);
        }
        let transcript = Sha256::digest(self.binding.canonical_bytes()?);
        let approval = Signed::sign(
            identity,
            &ManagementRequest {
                account: self.binding.account_anchor.clone(),
                operation: hex::encode(&transcript[..16]),
                actor: self.binding.approver_public_key.clone(),
                change: MembershipOperation::ApproveClient(self.packet.approval.clone()),
            },
        )?;
        let admission = authority.manage(&approval)?;
        let challenge =
            authority.begin_directory_key_possession(&self.packet.directory_registration)?;
        Ok(PendingApprovalApplicant {
            binding: self.binding.clone(),
            admission,
            challenge,
        })
    }
}

impl PendingApprovalApplicant {
    pub fn complete(
        &self,
        authority: &mut Authority,
        signed: &Signed,
    ) -> Result<RegisteredApprovalApplicant> {
        let challenge: DirectoryKeyChallenge = self.challenge.read()?;
        let response: ManagementRequest = signed.verify(&self.binding.new_public_key.key()?)?;
        let MembershipOperation::ProveDirectoryKey(proof) = &response.change else {
            return Err(Error::InvalidArtifact);
        };
        if response.account != self.binding.account_anchor
            || response.actor != self.binding.new_public_key
            || response.operation != challenge.operation
            || proof.challenge_id != challenge.challenge_id
            || proof.registration.endpoint != self.binding.new_public_key
            || proof.registration.agreement_key != self.binding.new_agreement_key
        {
            return Err(Error::InvalidArtifact);
        }
        let registration = authority.manage(signed)?;
        Ok(RegisteredApprovalApplicant {
            binding: self.binding.clone(),
            receipts: [self.admission.clone(), registration],
        })
    }
}

impl RegisteredApprovalApplicant {
    pub fn authorize_routing(&self, authority: &mut Authority, signed: &Signed) -> Result<Signed> {
        let request = RelayRoutingRequest::verify(signed)?;
        if request.endpoint != self.binding.new_public_key
            || request.account != self.binding.account_anchor
            || request.relay_account_id != self.binding.relay_account_id
            || request.relay_origin != self.binding.relay_origin
        {
            return Err(Error::InvalidArtifact);
        }
        let grant = authority.authorize_relay_routing(signed)?;
        let value: RelayRoutingAuthorization = grant.read()?;
        if value.role != RelayRoutingRole::Client || value.request != request {
            return Err(Error::UntrustedEndpoint);
        }
        Ok(grant)
    }
}

pub struct ApprovalTlsStep {
    pub outgoing: Vec<u8>,
    pub plaintext: Vec<u8>,
    pub authenticated: bool,
    pub peer_closed: bool,
}

extern "C" {
    fn mt_approval_tls_new(
        role: c_int,
        seed: *const u8,
        seed_len: usize,
        peer: *const u8,
        peer_len: usize,
    ) -> *mut c_void;
    fn mt_approval_tls_pump(
        context: *mut c_void,
        input: *const u8,
        input_len: usize,
        cipher: *mut u8,
        cipher_capacity: usize,
        cipher_len: *mut usize,
        plain: *mut u8,
        plain_capacity: usize,
        plain_len: *mut usize,
    ) -> c_int;
    fn mt_approval_tls_open(context: *const c_void) -> c_int;
    fn mt_approval_tls_send(context: *mut c_void, input: *const u8, input_len: usize) -> c_int;
    fn mt_approval_tls_close(context: *mut c_void) -> c_int;
    fn mt_approval_tls_peer_closed(context: *const c_void) -> c_int;
    fn mt_approval_tls_free(context: *mut c_void);
}

impl ApprovalTls {
    pub(super) fn new(
        binding: &ApprovalBinding,
        role: ApprovalRole,
        identity: &SigningKey,
    ) -> Result<Self> {
        let (own, peer) = match role {
            ApprovalRole::Applicant => (&binding.new_public_key, &binding.approver_public_key),
            ApprovalRole::Approver => (&binding.approver_public_key, &binding.new_public_key),
        };
        if SigningIdentity::from_key(identity) != *own {
            return Err(Error::UntrustedEndpoint);
        }
        let peer = peer.key()?;
        // Both keys are fixed-width values, and BoringSSL copies the seed into its owned identity.
        let opened = unsafe {
            mt_approval_tls_new(
                role as c_int,
                identity.as_bytes().as_ptr(),
                identity.as_bytes().len(),
                peer.as_bytes().as_ptr(),
                peer.as_bytes().len(),
            )
        };
        let context = NonNull::new(opened).ok_or(Error::InvalidArtifact)?;
        Ok(Self {
            context,
            binding: binding.clone(),
            role,
            applicant_packet: Vec::new(),
            applicant_verified: false,
        })
    }

    pub fn binding(&self) -> &ApprovalBinding {
        &self.binding
    }

    pub fn pump(&mut self, incoming: &[u8]) -> Result<ApprovalTlsStep> {
        let mut outgoing = vec![0; MAX_CIPHERTEXT];
        let mut plaintext = vec![0; MAX_PLAINTEXT];
        let mut cipher_len = 0;
        let mut plain_len = 0;
        let context = self.context.as_ptr();
        // The buffers are unique, fixed-width and alive for the synchronous call.
        let result = unsafe {
            mt_approval_tls_pump(
                context,
                incoming.as_ptr(),
                incoming.len(),
                outgoing.as_mut_ptr(),
                outgoing.len(),
                &mut cipher_len,
                plaintext.as_mut_ptr(),
                plaintext.len(),
                &mut plain_len,
            )
        };
        if result != 1 {
            return Err(Error::UntrustedEndpoint);
        }
        outgoing.truncate(cipher_len);
        plaintext.truncate(plain_len);
        // These calls only inspect the owned TLS context.
        let (authenticated, peer_closed) = unsafe {
            (
                mt_approval_tls_open(context) == 1,
                mt_approval_tls_peer_closed(context) == 1,
            )
        };
        Ok(ApprovalTlsStep {
            outgoing,
            plaintext,
            authenticated,
            peer_closed,
        })
    }

    pub fn send(&mut self, plaintext: &[u8]) -> Result<()> {
        // C copies the input into its TLS output BIO before returning.
        let result = unsafe {
            mt_approval_tls_send(self.context.as_ptr(), plaintext.as_ptr(), plaintext.len())
        };
        if result == 1 {
            Ok(())
        } else {
            Err(Error::InvalidArtifact)
        }
    }

    pub fn close(&mut self) -> Result<()> {
        // Closing the owned TLS context queues a close-notify for the next pump.
        let result = unsafe { mt_approval_tls_close(self.context.as_ptr()) };
        if result == 1 {
            Ok(())
        } else {
            Err(Error::InvalidArtifact)
        }
    }

    pub fn receive_applicant(&mut self, incoming: &[u8]) -> Result<ApprovalApplicantStep> {
        if !matches!(self.role, ApprovalRole::Approver) || self.applicant_verified {
            return Err(Error::InvalidArtifact);
        }
        let step = self.pump(incoming)?;
        if self.applicant_packet.len() + step.plaintext.len() > MAX_APPLICANT_PACKET + 4 {
            self.applicant_verified = true;
            return Err(Error::InvalidArtifact);
        }
        self.applicant_packet.extend_from_slice(&step.plaintext);
        let applicant = self.verify_applicant_packet(step.peer_closed)?;
        Ok(ApprovalApplicantStep {
            outgoing: step.outgoing,
            applicant,
        })
    }

    fn verify_applicant_packet(
        &mut self,
        at_eof: bool,
    ) -> Result<Option<VerifiedApprovalApplicant>> {
        if self.applicant_packet.len() < 4 {
            return if at_eof {
                Err(Error::InvalidArtifact)
            } else {
                Ok(None)
            };
        }
        let mut prefix = [0; 4];
        prefix.copy_from_slice(&self.applicant_packet[..4]);
        let length = u32::from_be_bytes(prefix) as usize;
        if length == 0 || length > MAX_APPLICANT_PACKET || self.applicant_packet.len() > length + 4
        {
            self.applicant_verified = true;
            return Err(Error::InvalidArtifact);
        }
        if self.applicant_packet.len() < length + 4 {
            return if at_eof {
                Err(Error::InvalidArtifact)
            } else {
                Ok(None)
            };
        }
        self.applicant_verified = true;
        let bytes = std::mem::take(&mut self.applicant_packet);
        let packet: ApplicantPacket =
            serde_json::from_slice(&bytes[4..]).map_err(|_| Error::InvalidArtifact)?;
        let signing_key = self.binding.new_public_key.key()?;
        let proof: ClientApprovalProof = packet.approval.verify(&signing_key)?;
        let registration: ManagementRequest = packet.directory_registration.verify(&signing_key)?;
        let MembershipOperation::RegisterDirectoryKey(directory) = registration.change else {
            return Err(Error::InvalidArtifact);
        };
        if proof.account != self.binding.account_anchor
            || proof.applicant != self.binding.new_public_key
            || proof.approver != self.binding.approver_public_key
            || proof.transcript_digest
                != hex::encode(Sha256::digest(self.binding.canonical_bytes()?))
            || registration.account != proof.account
            || registration.actor != proof.applicant
            || !valid_id(&registration.operation, 32)
            || directory.endpoint != proof.applicant
            || directory.agreement_key != self.binding.new_agreement_key
        {
            return Err(Error::InvalidArtifact);
        }
        Ok(Some(VerifiedApprovalApplicant {
            binding: self.binding.clone(),
            packet,
        }))
    }
}

impl Drop for ApprovalTls {
    fn drop(&mut self) {
        // No other owner has access to this native context.
        unsafe { mt_approval_tls_free(self.context.as_ptr()) }
    }
}
