use super::statements::{decode, valid_id};
use super::{Error, Result, SigningIdentity};
use reqwest::Url;
use serde::{Deserialize, Serialize};
use std::ffi::{c_int, c_void};
use std::ptr::NonNull;
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

#[path = "approval_tls.rs"]
mod tls;
pub use tls::{
    JoinRequest, ApprovalApplicantStep, ApprovalTls, ApprovalTlsStep, PendingApprovalApplicant, RegisteredApprovalApplicant,
    VerifiedApprovalApplicant,
};

#[cfg(test)]
#[path = "approval_integration_tests.rs"]
mod integration_tests;

const MESSAGE_BYTES: usize = 32;
const CONFIRMATION_BYTES: usize = 32;

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ApproverRole {
    Client,
    Server,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ApprovalBinding {
    pub account_anchor: String,
    pub approver_agreement_key: String,
    pub approver_public_key: SigningIdentity,
    pub approver_role: ApproverRole,
    pub new_agreement_key: String,
    pub new_public_key: SigningIdentity,
    pub relay_account_id: String,
    pub relay_origin: String,
    pub request: String,
    pub role: String,
}

impl ApprovalBinding {
    pub fn canonical_bytes(&self) -> Result<Vec<u8>> {
        let origin = Url::parse(&self.relay_origin).map_err(|_| Error::InvalidArtifact)?;
        let id = self.relay_account_id.as_bytes();
        if self.role != "client"
            || !valid_id(&self.account_anchor, 64)
            || origin.scheme() != "https"
            || origin.origin().ascii_serialization() != self.relay_origin
            || id.len() != 36
            || id[14] != b'4'
            || !matches!(id[19], b'8' | b'9' | b'a' | b'b')
            || id.iter().enumerate().any(|(i, value)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    *value != b'-'
                } else {
                    !(value.is_ascii_digit() || (b'a'..=b'f').contains(value))
                }
            })
            || self.new_public_key == self.approver_public_key
            || self.new_agreement_key == self.approver_agreement_key
        {
            return Err(Error::InvalidArtifact);
        }
        self.new_public_key.key()?;
        self.approver_public_key.key()?;
        decode::<32>(&self.request)?;
        for key in [&self.new_agreement_key, &self.approver_agreement_key] {
            let bytes = decode::<65>(key)?;
            // The fixed-width public point is only borrowed during BoringSSL validation.
            if unsafe { mt_approval_validate_agreement_key(bytes.as_ptr(), bytes.len()) } != 1 {
                return Err(Error::InvalidArtifact);
            }
        }
        let mut value = serde_json::to_value(self).map_err(|_| Error::InvalidArtifact)?;
        value.sort_all_objects();
        serde_json::to_vec(&value).map_err(|_| Error::InvalidArtifact)
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub enum ApprovalRole {
    Applicant = 0,
    Approver = 1,
}

pub struct ApprovalAttempt {
    role: ApprovalRole,
    code: Zeroizing<[u8; 8]>,
    request: String,
    started: Instant,
    attempts: u8,
    completed: bool,
    exchange: Option<ApprovalPake>,
}

impl ApprovalAttempt {
    pub fn new(role: ApprovalRole, code: [u8; 8], request: String) -> Result<Self> {
        let code = Zeroizing::new(code);
        if !code.iter().all(u8::is_ascii_digit) {
            return Err(Error::InvalidArtifact);
        }
        decode::<32>(&request)?;
        Ok(Self {
            role,
            code,
            request,
            started: Instant::now(),
            attempts: 0,
            completed: false,
            exchange: None,
        })
    }

    pub fn begin_exchange(&mut self, binding: ApprovalBinding) -> Result<[u8; MESSAGE_BYTES]> {
        self.require_live()?;
        if self.attempts >= 5 || binding.request != self.request {
            return Err(Error::InvalidArtifact);
        }
        self.attempts += 1;
        self.exchange = None;
        let exchange = ApprovalPake::new(self.role, &self.code, binding)?;
        let message = *exchange.message();
        self.exchange = Some(exchange);
        Ok(message)
    }

    pub fn confirmation(&mut self, peer_message: &[u8]) -> Result<[u8; CONFIRMATION_BYTES]> {
        self.require_live()?;
        self.exchange
            .as_mut()
            .ok_or(Error::InvalidArtifact)?
            .confirmation(peer_message)
    }

    pub fn verify_peer(&mut self, confirmation: &[u8]) -> Result<ConfirmedApproval<'_>> {
        self.require_live()?;
        let confirmed = self
            .exchange
            .as_mut()
            .ok_or(Error::InvalidArtifact)?
            .verify_peer(confirmation)?;
        self.completed = true;
        Ok(confirmed)
    }

    fn require_live(&mut self) -> Result<()> {
        if self.completed {
            return Err(Error::UntrustedEndpoint);
        }
        if self.started.elapsed() >= Duration::from_secs(300) {
            self.exchange = None;
            return Err(Error::InvalidArtifact);
        }
        Ok(())
    }
}

pub struct ApprovalPake {
    context: NonNull<c_void>,
    binding: ApprovalBinding,
    role: ApprovalRole,
    message: [u8; MESSAGE_BYTES],
}

pub struct ConfirmedApproval<'a> {
    binding: &'a ApprovalBinding,
    role: ApprovalRole,
}

impl ConfirmedApproval<'_> {
    pub fn binding(&self) -> &ApprovalBinding {
        self.binding
    }

    pub fn open_tls(self, identity: &ed25519_dalek::SigningKey) -> Result<ApprovalTls> {
        ApprovalTls::new(self.binding, self.role, identity)
    }
}

extern "C" {
    fn mt_approval_start(
        role: c_int,
        code: *const u8,
        code_len: usize,
        binding: *const u8,
        binding_len: usize,
        message: *mut u8,
    ) -> *mut c_void;
    fn mt_approval_finish(
        context: *mut c_void,
        peer_message: *const u8,
        peer_message_len: usize,
        confirmation: *mut u8,
    ) -> c_int;
    fn mt_approval_verify(
        context: *mut c_void,
        peer_confirmation: *const u8,
        peer_confirmation_len: usize,
    ) -> c_int;
    fn mt_approval_free(context: *mut c_void);
    fn mt_approval_validate_agreement_key(key: *const u8, key_len: usize) -> c_int;
}

impl ApprovalPake {
    pub fn new(role: ApprovalRole, code: &[u8; 8], binding: ApprovalBinding) -> Result<Self> {
        let canonical = binding.canonical_bytes()?;
        let mut message = [0; MESSAGE_BYTES];
        // The C API uses length-delimited inputs and copies everything it retains.
        let context = unsafe {
            mt_approval_start(
                role as c_int,
                code.as_ptr(),
                code.len(),
                canonical.as_ptr(),
                canonical.len(),
                message.as_mut_ptr(),
            )
        };
        let context = NonNull::new(context).ok_or(Error::InvalidArtifact)?;
        Ok(Self {
            context,
            binding,
            role,
            message,
        })
    }

    pub fn message(&self) -> &[u8; MESSAGE_BYTES] {
        &self.message
    }

    pub fn confirmation(&mut self, peer_message: &[u8]) -> Result<[u8; CONFIRMATION_BYTES]> {
        let mut proof = [0; CONFIRMATION_BYTES];
        // Only this owned context can consume the exchange, and the output is the ABI's fixed width.
        let result = unsafe {
            mt_approval_finish(
                self.context.as_ptr(),
                peer_message.as_ptr(),
                peer_message.len(),
                proof.as_mut_ptr(),
            )
        };
        if result == 1 {
            Ok(proof)
        } else {
            Err(Error::InvalidArtifact)
        }
    }

    pub fn verify_peer(&mut self, peer_confirmation: &[u8]) -> Result<ConfirmedApproval<'_>> {
        // The native library checks the direction and consumes the confirmation in either outcome.
        let result = unsafe {
            mt_approval_verify(
                self.context.as_ptr(),
                peer_confirmation.as_ptr(),
                peer_confirmation.len(),
            )
        };
        if result == 1 {
            Ok(ConfirmedApproval {
                binding: &self.binding,
                role: self.role,
            })
        } else {
            Err(Error::UntrustedEndpoint)
        }
    }
}

impl Drop for ApprovalPake {
    fn drop(&mut self) {
        // The allocation is unique and the C destructor erases the retained key material.
        unsafe { mt_approval_free(self.context.as_ptr()) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
    use ed25519_dalek::SigningKey;
    use sha2::{Digest, Sha256};

    pub(super) fn binding() -> ApprovalBinding {
        fn agreement_key(hex: &str) -> String {
            URL_SAFE_NO_PAD.encode(hex::decode(hex).unwrap())
        }
        ApprovalBinding {
            account_anchor: "af".repeat(32),
            approver_agreement_key: agreement_key(concat!(
                "047cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc47669978",
                "07775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1",
            )),
            approver_public_key: SigningIdentity::from_key(&SigningKey::from_bytes(&[5; 32])),
            approver_role: ApproverRole::Server,
            new_agreement_key: agreement_key(concat!(
                "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296",
                "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5",
            )),
            new_public_key: SigningIdentity::from_key(&SigningKey::from_bytes(&[6; 32])),
            relay_account_id: "d154eae0-86bc-473a-a384-09c3d27848a5".into(),
            relay_origin: "https://relay.example.com".into(),
            request: URL_SAFE_NO_PAD.encode([17; 32]),
            role: "client".into(),
        }
    }

    #[test]
    fn approval_binding_matches_the_independent_canonical_transcript() {
        assert_eq!(
            hex::encode(Sha256::digest(binding().canonical_bytes().unwrap())),
            "92eb545f67486f59300141ce78e8a5d7564ca7a32455ecb8d209fc779af6eb20"
        );
    }

    #[test]
    fn approval_attempt_counts_abandoned_exchanges_and_expires() {
        let binding = binding();
        let mut attempt = ApprovalAttempt::new(
            ApprovalRole::Approver,
            *b"00123456",
            binding.request.clone(),
        )
        .unwrap();
        for _ in 0..5 {
            assert_eq!(attempt.begin_exchange(binding.clone()).unwrap().len(), 32);
        }
        assert!(attempt.begin_exchange(binding.clone()).is_err());
        let mut expired = ApprovalAttempt::new(
            ApprovalRole::Approver,
            *b"00123456",
            binding.request.clone(),
        )
        .unwrap();
        expired.started = Instant::now() // not-a-wait: sets the start time back by hand
            .checked_sub(Duration::from_secs(300))
            .unwrap();
        assert!(expired.begin_exchange(binding).is_err());
    }

    #[test]
    fn approval_pake_requires_directional_confirmation_and_consumes_a_rejected_exchange() {
        let code = b"00123456";
        let binding = binding();
        let mut applicant =
            ApprovalPake::new(ApprovalRole::Applicant, code, binding.clone()).unwrap();
        let mut approver =
            ApprovalPake::new(ApprovalRole::Approver, code, binding.clone()).unwrap();
        let applicant_proof = applicant.confirmation(approver.message()).unwrap();
        let approver_proof = approver.confirmation(applicant.message()).unwrap();
        assert!(applicant.verify_peer(&applicant_proof).is_err());
        assert!(applicant.verify_peer(&approver_proof).is_err());
        assert_eq!(
            approver.verify_peer(&applicant_proof).unwrap().binding(),
            &binding
        );
        assert!(approver.verify_peer(&applicant_proof).is_err());
    }

    #[test]
    fn approval_pake_interlocks_the_account_and_accepts_the_exact_binding() {
        let binding = binding();
        for account in [binding.account_anchor.clone(), "db".repeat(32)] {
            let mut applicant =
                ApprovalPake::new(ApprovalRole::Applicant, b"00123456", binding.clone()).unwrap();
            let mut approver = ApprovalPake::new(
                ApprovalRole::Approver,
                b"00123456",
                ApprovalBinding {
                    account_anchor: account.clone(),
                    ..binding.clone()
                },
            )
            .unwrap();
            let applicant_proof = applicant.confirmation(approver.message()).unwrap();
            let approver_proof = approver.confirmation(applicant.message()).unwrap();
            assert_eq!(
                applicant.verify_peer(&approver_proof).is_ok(),
                account == binding.account_anchor
            );
            assert_eq!(
                approver.verify_peer(&applicant_proof).is_ok(),
                account == binding.account_anchor
            );
        }
    }

    #[test]
    fn approval_tls_transfers_private_plaintext_only_after_the_confirmed_pinning() {
        let binding = binding();
        let mut applicant =
            ApprovalPake::new(ApprovalRole::Applicant, b"00123456", binding.clone()).unwrap();
        let mut approver = ApprovalPake::new(ApprovalRole::Approver, b"00123456", binding).unwrap();
        let applicant_proof = applicant.confirmation(approver.message()).unwrap();
        let approver_proof = approver.confirmation(applicant.message()).unwrap();
        let mut client = applicant
            .verify_peer(&approver_proof)
            .unwrap()
            .open_tls(&SigningKey::from_bytes(&[6; 32]))
            .unwrap();
        let mut server = approver
            .verify_peer(&applicant_proof)
            .unwrap()
            .open_tls(&SigningKey::from_bytes(&[5; 32]))
            .unwrap();
        assert!(client.send(b"private").is_err());
        let mut step = client.pump(&[]).unwrap();
        let mut server_authenticated = false;
        for _ in 0..8 {
            let reply = server.pump(&step.outgoing).unwrap();
            step = client.pump(&reply.outgoing).unwrap();
            server_authenticated = reply.authenticated;
            if server_authenticated && step.authenticated && step.outgoing.is_empty() {
                break;
            }
        }
        assert!(server_authenticated && step.authenticated);
        server.send(b"private").unwrap();
        let output = server.pump(&[]).unwrap().outgoing;
        assert_ne!(output, b"private");
        assert_eq!(client.pump(&output).unwrap().plaintext, b"private");
        client.close().unwrap();
        assert!(
            server
                .pump(&client.pump(&[]).unwrap().outgoing)
                .unwrap()
                .peer_closed
        );
    }
}
