use super::statements::{decode, Statement};
use super::{DirectoryAgreementRegistration, Error, RelayRoutingRole, Result, SigningIdentity};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use serde::{Deserialize, Serialize};
use std::ffi::{c_int, c_void};
use std::ptr::NonNull;

const INFO: &[u8] = b"myterm-directory-key-possession-v1";

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct DirectoryKeyProof {
    pub registration: DirectoryAgreementRegistration,
    pub challenge_id: String,
    pub response: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct DirectoryKeyChallenge {
    pub account: String,
    pub endpoint: SigningIdentity,
    pub role: RelayRoutingRole,
    pub operation: String,
    pub agreement_key: String,
    pub challenge_id: String,
    pub expires_at: i64,
    pub encapsulated_key: String,
    pub ciphertext: String,
}

impl Statement for DirectoryKeyChallenge {
    const PURPOSE: &'static str = "directory-key-possession-challenge";
}

impl DirectoryKeyChallenge {
    pub(super) fn seal(&mut self, nonce: &[u8; 32]) -> Result<()> {
        let key = decode::<65>(&self.agreement_key)?;
        let aad = self.aad()?;
        let (encapsulation, ciphertext) = seal_nonce(&key, aad.as_bytes(), nonce)?;
        self.encapsulated_key = URL_SAFE_NO_PAD.encode(encapsulation);
        self.ciphertext = URL_SAFE_NO_PAD.encode(ciphertext);
        Ok(())
    }

    fn aad(&self) -> Result<String> {
        let endpoint_id = self.endpoint.id()?;
        let role = match self.role {
            RelayRoutingRole::Client => "client",
            RelayRoutingRole::Server => "server",
        };
        Ok(format!(
            "{}\n{}\n{}\n{}\n{}\n{}\n{}",
            self.account,
            endpoint_id,
            role,
            self.operation,
            self.agreement_key,
            self.challenge_id,
            self.expires_at
        ))
    }
}

#[cfg(test)]
#[path = "../../tests/support/directory_possession.rs"]
mod fixture;

#[cfg(test)]
pub(super) fn open_for_test(challenge: &DirectoryKeyChallenge, scalar: u8) -> Result<[u8; 32]> {
    fixture::open_for_test(challenge, scalar).ok_or(Error::InvalidArtifact)
}

// These symbols come from the checksum-pinned, prefixed BoringSSL archive already linked
// by the native approval package. The authority issues one RFC 9180 base-mode record.
extern "C" {
    #[link_name = "MyTermApprovalBSSL_EVP_HPKE_CTX_new"]
    fn hpke_new() -> *mut c_void;
    #[link_name = "MyTermApprovalBSSL_EVP_HPKE_CTX_free"]
    fn hpke_free(context: *mut c_void);
    #[link_name = "MyTermApprovalBSSL_EVP_hpke_p256_hkdf_sha256"]
    fn hpke_p256() -> *const c_void;
    #[link_name = "MyTermApprovalBSSL_EVP_hpke_hkdf_sha256"]
    fn hpke_sha256() -> *const c_void;
    #[link_name = "MyTermApprovalBSSL_EVP_hpke_aes_256_gcm"]
    fn hpke_aes_256_gcm() -> *const c_void;
    #[link_name = "MyTermApprovalBSSL_EVP_HPKE_CTX_setup_sender"]
    fn hpke_setup(
        context: *mut c_void,
        enc: *mut u8,
        enc_size: *mut usize,
        enc_cap: usize,
        kem: *const c_void,
        kdf: *const c_void,
        aead: *const c_void,
        peer: *const u8,
        peer_len: usize,
        info: *const u8,
        info_len: usize,
    ) -> c_int;
    #[link_name = "MyTermApprovalBSSL_EVP_HPKE_CTX_seal"]
    fn hpke_seal(
        context: *mut c_void,
        out: *mut u8,
        out_size: *mut usize,
        out_cap: usize,
        input: *const u8,
        input_len: usize,
        aad: *const u8,
        aad_len: usize,
    ) -> c_int;
}

struct HpkeContext(NonNull<c_void>);

impl Drop for HpkeContext {
    fn drop(&mut self) {
        // This handle was created by BoringSSL and is uniquely owned by this guard.
        unsafe { hpke_free(self.0.as_ptr()) }
    }
}

fn seal_nonce(key: &[u8; 65], aad: &[u8], nonce: &[u8; 32]) -> Result<([u8; 65], [u8; 48])> {
    // The buffers are disjoint, fixed-width and remain live for the synchronous FFI calls.
    let context = HpkeContext(NonNull::new(unsafe { hpke_new() }).ok_or(Error::InvalidArtifact)?);
    let mut enc = [0; 65];
    let mut ciphertext = [0; 48];
    let (mut enc_size, mut ciphertext_size) = (0, 0);
    let sealed = unsafe {
        hpke_setup(
            context.0.as_ptr(),
            enc.as_mut_ptr(),
            &mut enc_size,
            enc.len(),
            hpke_p256(),
            hpke_sha256(),
            hpke_aes_256_gcm(),
            key.as_ptr(),
            key.len(),
            INFO.as_ptr(),
            INFO.len(),
        ) == 1
            && hpke_seal(
                context.0.as_ptr(),
                ciphertext.as_mut_ptr(),
                &mut ciphertext_size,
                ciphertext.len(),
                nonce.as_ptr(),
                nonce.len(),
                aad.as_ptr(),
                aad.len(),
            ) == 1
    };
    if !sealed || enc_size != enc.len() || ciphertext_size != ciphertext.len() {
        return Err(Error::InvalidArtifact);
    }
    Ok((enc, ciphertext))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::enrollment::{
        AccountGenesis, Authority, ClientApprovalProof, ManagementRequest, MembershipOperation,
        Signed,
    };
    use ed25519_dalek::SigningKey;
    use rand::rngs::OsRng;
    use std::time::{SystemTime, UNIX_EPOCH};

    const FIRST: &str =
        "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU";
    const SECOND: &str =
        "BHzyexiNA09-ilI4AwS1GsPAiWnid_IbNaYLSPxHZpl4B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E";

    fn signed_change(
        account: &str,
        identity: &SigningKey,
        operation: char,
        change: MembershipOperation,
    ) -> Signed {
        Signed::sign(
            identity,
            &ManagementRequest {
                account: account.into(),
                operation: operation.to_string().repeat(32),
                actor: SigningIdentity::from_key(identity),
                change,
            },
        )
        .unwrap()
    }

    fn registration(identity: &SigningKey, key: &str) -> DirectoryAgreementRegistration {
        DirectoryAgreementRegistration {
            endpoint: SigningIdentity::from_key(identity),
            agreement_key: key.into(),
        }
    }

    fn response(challenge: &DirectoryKeyChallenge, identity: &SigningKey, scalar: u8) -> Signed {
        let nonce = open_for_test(challenge, scalar).unwrap();
        Signed::sign(
            identity,
            &ManagementRequest {
                account: challenge.account.clone(),
                operation: challenge.operation.clone(),
                actor: challenge.endpoint.clone(),
                change: MembershipOperation::ProveDirectoryKey(DirectoryKeyProof {
                    registration: registration(identity, &challenge.agreement_key),
                    challenge_id: challenge.challenge_id.clone(),
                    response: URL_SAFE_NO_PAD.encode(nonce),
                }),
            },
        )
        .unwrap()
    }

    #[test]
    fn directory_possession_prevents_squatting_consumes_once_and_retires_rotated_and_removed_keys()
    {
        let state = tempfile::tempdir().unwrap();
        let authority_key = SigningKey::generate(&mut OsRng);
        let founder = SigningKey::generate(&mut OsRng);
        let applicant = SigningKey::generate(&mut OsRng);
        let another = SigningKey::generate(&mut OsRng);
        let genesis = Signed::sign(
            &founder,
            &AccountGenesis::new(&founder, &authority_key, &mut OsRng),
        )
        .unwrap();
        let account = AccountGenesis::anchor(&genesis).unwrap();
        let mut authority = Authority::open(
            &state.path().join("authority"),
            &genesis,
            account.clone(),
            &authority_key,
        )
        .unwrap();
        let now = i64::try_from(
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs(),
        )
        .unwrap();
        for (candidate, operation) in [(&applicant, 'a'), (&another, 'b')] {
            let proof = Signed::sign(
                candidate,
                &ClientApprovalProof {
                    account: account.clone(),
                    applicant: SigningIdentity::from_key(candidate),
                    approver: SigningIdentity::from_key(&founder),
                    transcript_digest: "f".repeat(64),
                    expires_at: now + 120,
                },
            )
            .unwrap();
            let admit = signed_change(
                &account,
                &founder,
                operation,
                MembershipOperation::ApproveClient(proof),
            );
            authority.manage(&admit).unwrap();
        }
        let claim = signed_change(
            &account,
            &founder,
            '1',
            MembershipOperation::RegisterDirectoryKey(registration(&founder, FIRST)),
        );
        assert!(authority.manage(&claim).is_err());
        let sealed = authority.begin_directory_key_possession(&claim).unwrap();
        assert_eq!(
            authority.begin_directory_key_possession(&claim).unwrap(),
            sealed
        );
        let squatting: DirectoryKeyChallenge =
            sealed.verify(&authority_key.verifying_key()).unwrap();
        assert!(open_for_test(&squatting, 2).is_err());

        let owner = signed_change(
            &account,
            &applicant,
            '2',
            MembershipOperation::RegisterDirectoryKey(registration(&applicant, FIRST)),
        );
        let challenge = authority
            .begin_directory_key_possession(&owner)
            .unwrap()
            .verify(&authority_key.verifying_key())
            .unwrap();
        let accepted = response(&challenge, &applicant, 1);
        let receipt = authority.manage(&accepted).unwrap();
        assert_eq!(authority.manage(&accepted).unwrap(), receipt);
        let mut changed: ManagementRequest = accepted.verify(&applicant.verifying_key()).unwrap();
        changed.operation = "c".repeat(32);
        assert!(authority
            .manage(&Signed::sign(&applicant, &changed).unwrap())
            .is_err());

        let rotate = signed_change(
            &account,
            &applicant,
            '3',
            MembershipOperation::RegisterDirectoryKey(registration(&applicant, SECOND)),
        );
        let challenge = authority
            .begin_directory_key_possession(&rotate)
            .unwrap()
            .verify(&authority_key.verifying_key())
            .unwrap();
        authority
            .manage(&response(&challenge, &applicant, 2))
            .unwrap();
        assert!(matches!(
            authority.manage(&response(&squatting, &founder, 1)),
            Err(Error::IdentityConflict)
        ));
        authority
            .manage(&signed_change(
                &account,
                &founder,
                '4',
                MembershipOperation::RemoveIdentity(SigningIdentity::from_key(&applicant)),
            ))
            .unwrap();
        let reuse = signed_change(
            &account,
            &another,
            '5',
            MembershipOperation::RegisterDirectoryKey(registration(&another, SECOND)),
        );
        let challenge = authority
            .begin_directory_key_possession(&reuse)
            .unwrap()
            .verify(&authority_key.verifying_key())
            .unwrap();
        assert!(matches!(
            authority.manage(&response(&challenge, &another, 2)),
            Err(Error::IdentityConflict)
        ));
    }
}
