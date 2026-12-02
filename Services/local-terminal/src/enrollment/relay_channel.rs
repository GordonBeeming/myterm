use super::command::saved_server;
use super::storage::{signing_key, validate_state_directory};
use super::{Error, Result, SigningIdentity};
use ed25519_dalek::{Signer as _, SigningKey, VerifyingKey};
use rustls::crypto::{verify_tls13_signature, CryptoProvider};
use rustls::pki_types::{CertificateDer, SubjectPublicKeyInfoDer, UnixTime};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::server::ParsedCertificate;
use rustls::sign::{CertifiedKey, SingleCertAndKey};
use rustls::{
    CertificateError, DigitallySignedStruct, DistinguishedName, ServerConfig, ServerConnection,
    SignatureAlgorithm, SignatureScheme,
};
use sha2::{Digest, Sha256};
use std::fmt;
use std::io;
use std::path::Path;
use std::sync::Arc;

pub const ALPN: &[u8] = b"myterm-relay-terminal/1";
const MAX_CERTIFICATE: usize = 4096;

/// This identity is scoped to the provisioned server account. A relay route
/// authentication never substitutes for the inner TLS client's approved key.
pub struct ServerIdentity {
    provider: Arc<CryptoProvider>,
    certificate: Arc<CertifiedKey>,
    public_key: [u8; 32],
}

impl ServerIdentity {
    pub fn load(directory: &Path) -> Result<Self> {
        validate_state_directory(directory)?;
        let (_, enrollment, _) = saved_server(directory)?;
        let signer = signing_key(&directory.join("server-signing.key"), false)?;
        if SigningIdentity::from_key(&signer) != enrollment.server {
            return Err(Error::IdentityConflict);
        }
        Self::from_signing_key(signer).map_err(Error::Io)
    }

    fn from_signing_key(signer: SigningKey) -> io::Result<Self> {
        let public_key = signer.verifying_key().to_bytes();
        let key = EndpointKey(Arc::new(signer), public_key);
        let params = rcgen::CertificateParams::new(vec!["myterm-relay-terminal.invalid".into()])
            .map_err(io::Error::other)?;
        let certificate = params.self_signed(&key).map_err(io::Error::other)?;
        let certificate = CertifiedKey::new(vec![certificate.der().clone()], Arc::new(key));
        certificate.keys_match().map_err(io::Error::other)?;
        Ok(Self {
            provider: Arc::new(rustls::crypto::ring::default_provider()),
            certificate: Arc::new(certificate),
            public_key,
        })
    }

    pub fn connection(
        &self,
        sender: [u8; 32],
        approved_client_public_key: [u8; 32],
    ) -> io::Result<ServerConnection> {
        let peer =
            VerifyingKey::from_bytes(&approved_client_public_key).map_err(io::Error::other)?;
        let expected_sender: [u8; 32] = Sha256::digest(approved_client_public_key).into();
        if sender != expected_sender
            || self.public_key == approved_client_public_key
            || peer.is_weak()
            || !peer.to_edwards().is_torsion_free()
            || peer.to_edwards().compress().to_bytes() != approved_client_public_key
        {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let verifier = ApprovedClient {
            expected: ed25519_spki(approved_client_public_key),
            provider: self.provider.clone(),
        };
        let mut config = ServerConfig::builder_with_provider(self.provider.clone())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(io::Error::other)?
            .with_client_cert_verifier(Arc::new(verifier))
            .with_cert_resolver(Arc::new(SingleCertAndKey::from(self.certificate.clone())));
        config.alpn_protocols = vec![ALPN.to_vec()];
        config.send_tls13_tickets = 0;
        config.session_storage = Arc::new(rustls::server::NoServerSessionStorage {});
        let mut connection = ServerConnection::new(Arc::new(config)).map_err(io::Error::other)?;
        connection.set_buffer_limit(Some(32 * 1024));
        Ok(connection)
    }
}

#[derive(Clone)]
struct EndpointKey(Arc<SigningKey>, [u8; 32]);

impl fmt::Debug for EndpointKey {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("Ed25519 relay endpoint")
    }
}

impl rcgen::PublicKeyData for EndpointKey {
    fn der_bytes(&self) -> &[u8] {
        &self.1
    }
    fn algorithm(&self) -> &'static rcgen::SignatureAlgorithm {
        &rcgen::PKCS_ED25519
    }
}

impl rcgen::SigningKey for EndpointKey {
    fn sign(&self, message: &[u8]) -> std::result::Result<Vec<u8>, rcgen::Error> {
        Ok(self.0.sign(message).to_bytes().to_vec())
    }
}

impl rustls::sign::SigningKey for EndpointKey {
    fn choose_scheme(&self, offered: &[SignatureScheme]) -> Option<Box<dyn rustls::sign::Signer>> {
        offered
            .contains(&SignatureScheme::ED25519)
            .then(|| Box::new(self.clone()) as Box<_>)
    }

    fn public_key(&self) -> Option<SubjectPublicKeyInfoDer<'_>> {
        Some(SubjectPublicKeyInfoDer::from(ed25519_spki(self.1)))
    }

    fn algorithm(&self) -> SignatureAlgorithm {
        SignatureAlgorithm::ED25519
    }
}

impl rustls::sign::Signer for EndpointKey {
    fn sign(&self, message: &[u8]) -> std::result::Result<Vec<u8>, rustls::Error> {
        Ok(self.0.sign(message).to_bytes().to_vec())
    }

    fn scheme(&self) -> SignatureScheme {
        SignatureScheme::ED25519
    }
}

#[derive(Debug)]
struct ApprovedClient {
    expected: Vec<u8>,
    provider: Arc<CryptoProvider>,
}

impl ClientCertVerifier for ApprovedClient {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }

    fn verify_client_cert(
        &self,
        certificate: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _: UnixTime,
    ) -> std::result::Result<ClientCertVerified, rustls::Error> {
        if !intermediates.is_empty() || certificate.len() > MAX_CERTIFICATE {
            return Err(CertificateError::BadEncoding.into());
        }
        let certificate = ParsedCertificate::try_from(certificate)?;
        if certificate.subject_public_key_info().as_ref() != self.expected {
            return Err(CertificateError::UnknownIssuer.into());
        }
        Ok(ClientCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> std::result::Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General(
            "Relay terminal requires TLS 1.3".into(),
        ))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        certificate: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> std::result::Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        if signature.scheme != SignatureScheme::ED25519 {
            return Err(CertificateError::BadSignature.into());
        }
        verify_tls13_signature(
            message,
            certificate,
            signature,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ED25519]
    }
}

fn ed25519_spki(key: [u8; 32]) -> Vec<u8> {
    // RFC 8410 Ed25519 SubjectPublicKeyInfo with no algorithm parameters.
    let mut der = vec![
        0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00,
    ];
    der.extend_from_slice(&key);
    der
}
