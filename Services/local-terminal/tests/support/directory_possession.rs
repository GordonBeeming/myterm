use super::{DirectoryKeyChallenge, RelayRoutingRole};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use std::ffi::{c_int, c_void};
use std::ptr::NonNull;

const INFO: &[u8] = b"myterm-directory-key-possession-v1";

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
}

struct HpkeContext(NonNull<c_void>);

impl Drop for HpkeContext {
    fn drop(&mut self) {
        // This handle was created by BoringSSL and is uniquely owned by this guard.
        unsafe { hpke_free(self.0.as_ptr()) }
    }
}

pub(super) fn open_for_test(challenge: &DirectoryKeyChallenge, scalar: u8) -> Option<[u8; 32]> {
    extern "C" {
        #[link_name = "MyTermApprovalBSSL_EVP_HPKE_KEY_new"]
        fn key_new() -> *mut c_void;
        #[link_name = "MyTermApprovalBSSL_EVP_HPKE_KEY_free"]
        fn key_free(key: *mut c_void);
        #[link_name = "MyTermApprovalBSSL_EVP_HPKE_KEY_init"]
        fn key_init(
            key: *mut c_void,
            kem: *const c_void,
            private: *const u8,
            length: usize,
        ) -> c_int;
        #[link_name = "MyTermApprovalBSSL_EVP_HPKE_CTX_setup_recipient"]
        fn setup_recipient(
            context: *mut c_void,
            key: *const c_void,
            kdf: *const c_void,
            aead: *const c_void,
            enc: *const u8,
            enc_len: usize,
            info: *const u8,
            info_len: usize,
        ) -> c_int;
        #[link_name = "MyTermApprovalBSSL_EVP_HPKE_CTX_open"]
        fn open(
            context: *mut c_void,
            out: *mut u8,
            out_size: *mut usize,
            cap: usize,
            input: *const u8,
            length: usize,
            aad: *const u8,
            aad_len: usize,
        ) -> c_int;
    }
    struct Key(NonNull<c_void>);
    impl Drop for Key {
        fn drop(&mut self) {
            unsafe { key_free(self.0.as_ptr()) }
        }
    }
    let key = Key(NonNull::new(unsafe { key_new() })?);
    let context = HpkeContext(NonNull::new(unsafe { hpke_new() })?);
    let enc: [u8; 65] = URL_SAFE_NO_PAD
        .decode(&challenge.encapsulated_key)
        .ok()?
        .try_into()
        .ok()?;
    let ciphertext: [u8; 48] = URL_SAFE_NO_PAD
        .decode(&challenge.ciphertext)
        .ok()?
        .try_into()
        .ok()?;
    let role = match challenge.role {
        RelayRoutingRole::Client => "client",
        RelayRoutingRole::Server => "server",
    };
    let aad = format!(
        "{}\n{}\n{}\n{}\n{}\n{}\n{}",
        challenge.account,
        challenge.endpoint.id().ok()?,
        role,
        challenge.operation,
        challenge.agreement_key,
        challenge.challenge_id,
        challenge.expires_at
    );
    let mut private = [0; 32];
    private[31] = scalar;
    let mut nonce = [0; 32];
    let mut size = 0;
    // Test scalars are fixed fixtures. BoringSSL decapsulates and authentically opens the exact wire record.
    let success = unsafe {
        key_init(key.0.as_ptr(), hpke_p256(), private.as_ptr(), private.len()) == 1
            && setup_recipient(
                context.0.as_ptr(),
                key.0.as_ptr(),
                hpke_sha256(),
                hpke_aes_256_gcm(),
                enc.as_ptr(),
                enc.len(),
                INFO.as_ptr(),
                INFO.len(),
            ) == 1
            && open(
                context.0.as_ptr(),
                nonce.as_mut_ptr(),
                &mut size,
                nonce.len(),
                ciphertext.as_ptr(),
                ciphertext.len(),
                aad.as_ptr(),
                aad.len(),
            ) == 1
    };
    if !success || size != nonce.len() {
        return None;
    }
    Some(nonce)
}
