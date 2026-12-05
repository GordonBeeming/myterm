use super::*;
use crate::direct::PendingRelay;
use crate::relay_ingress::{fixture, RelayCandidate};
use ed25519_dalek::SigningKey;
use myterm_server::enrollment::{
    relay_channel::{ServerIdentity, ALPN},
    AccountGenesis, Authority, CredentialMode, EnrollmentRequest, HolderProof, IssueCredential,
    Signed, SigningIdentity,
};
use rand::rngs::OsRng;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls13_signature, CryptoProvider};
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::server::ParsedCertificate;
use rustls::{
    CertificateError, ClientConfig, ClientConnection, DigitallySignedStruct, SignatureScheme,
    StreamOwned,
};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::Path;
use std::thread::JoinHandle;

#[test]
fn canonical_relay_tls_attaches_a_real_owner_and_revocation_preserves_the_shell() -> io::Result<()>
{
    let root = TestDirectory::new()?;
    let path = root.0.join("s");
    let server_key = SigningKey::generate(&mut OsRng);
    let identity = provision(&root.0, &server_key)?;
    let approved = client_key()?;
    let approved_pin: [u8; 32] = approved.public_key_raw().try_into().unwrap();
    let sender: [u8; 32] = Sha256::digest(approved_pin).into();
    assert!(identity.connection([0; 32], approved_pin).is_err());

    let owner = HandoffProcess::start("owner", &path, 0)?;
    let owner_pid = owner.id();
    let (ingress, offers) = fixture();
    let frontend = Frontend::start(path.clone(), owner_pid, ingress);

    let session = [73; 16];
    let (_first, original_shell) = launch_fixture_session(&path, session)?;
    let mut attach = [session.as_slice(), &sender[..16]].concat();
    let unrelated = client_key()?;
    let wrong_pin = client_connection(&server_key, unrelated)?;
    let (mut wrong, _) = offer(
        &offers,
        identity.connection(sender, approved_pin)?,
        wrong_pin,
        sender,
    )?;
    assert!(wrong
        .send(6, &attach)
        .and_then(|_| wrong.receive())
        .is_err());

    let spoof = client_connection(&server_key, client_key_from(&approved)?)?;
    let (mut spoof, _) = offer(
        &offers,
        identity.connection(sender, approved_pin)?,
        spoof,
        sender,
    )?;
    attach[16..].copy_from_slice(&[99; 16]);
    assert!(spoof
        .send(6, &attach)
        .and_then(|_| spoof.receive())
        .is_err());
    attach[16..].copy_from_slice(&sender[..16]);

    let approved_tls = client_connection(&server_key, approved)?;
    let (mut relay, permit) = offer(
        &offers,
        identity.connection(sender, approved_pin)?,
        approved_tls,
        sender,
    )?;
    relay.send(20, &[])?;
    assert_eq!(
        relay.receive()?,
        (0x8a, [&[0_u8][..], session.as_slice()].concat())
    );
    relay.send(12, &attach)?;
    let (kind, identity) = relay.receive()?;
    assert_eq!(kind, 0x81, "{}", String::from_utf8_lossy(&identity));
    assert_eq!(identity.len(), 9);
    assert_eq!(&identity[..4], &std::process::id().to_be_bytes());
    let shell_pid = u32::from_be_bytes(identity[4..8].try_into().unwrap());
    assert_eq!(shell_pid, original_shell);
    let initial_control = relay.receive_control()?;
    assert_eq!(&initial_control[..16], &[0; 16]);
    let sequence = relay.receive_checkpoint()?;
    relay.send(13, &sequence.to_be_bytes())?;
    relay.send(7, &initial_control[..24])?;
    let control = relay.receive_control()?;
    assert_eq!(&control[..16], &sender[..16]);
    relay.send(3, b"printf 'relay-owner=%s shell=%s\\n' \"$PPID\" \"$$\"\n")?;
    let marker = format!("relay-owner={owner_pid} shell={shell_pid}");
    let mut output = Vec::new();
    while !String::from_utf8_lossy(&output).contains(&marker) {
        let (kind, bytes) = relay.receive()?;
        if kind != 0x88 {
            assert_eq!(kind, 0x82);
            output.extend(bytes);
            assert!(output.len() <= 65_536);
        }
    }

    relay.send(8, &control[..24])?;
    assert_eq!(&relay.receive_control()?[..16], &[0; 16]);

    // This is the same guard the real ingress removes when the verified pin is revoked.
    permit.store(false, Ordering::Release);
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while relay.receive().is_ok() {
        assert!(
            std::time::Instant::now() < deadline,
            "revoked lane remained open"
        );
    }
    let mut local = UnixStream::connect(&path)?;
    local.set_read_timeout(Some(Duration::from_secs(5)))?;
    send(&mut local, 12, &[session, [94; 16]].concat())?;
    let (reattached, local_control, sequence, _) = receive_checkpoint_with_control(&mut local)?;
    assert_eq!(&reattached[..8], &identity[..8]);
    send(&mut local, 13, &sequence.to_be_bytes())?;
    send(&mut local, 7, &local_control[..24])?;
    loop {
        let (kind, bytes) = receive(&mut local)?;
        if kind == 0x84 && bytes[..16] == [94; 16] {
            break;
        }
    }
    send(&mut local, 3, b"printf 'local-owner-pid=%s\\n' \"$$\"\n")?;
    receive_output(&mut local, &format!("local-owner-pid={shell_pid}"))?;
    send(&mut local, 3, b"exit\n")?;
    drop(local);
    frontend.finish()
}

fn client_key() -> io::Result<rcgen::KeyPair> {
    rcgen::KeyPair::generate_for(&rcgen::PKCS_ED25519).map_err(io::Error::other)
}

fn client_key_from(key: &rcgen::KeyPair) -> io::Result<rcgen::KeyPair> {
    rcgen::KeyPair::try_from(&PrivatePkcs8KeyDer::from(key.serialize_der()))
        .map_err(io::Error::other)
}

fn launch_fixture_session(path: &Path, session: [u8; 16]) -> io::Result<(UnixStream, u32)> {
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let mut local = loop {
        match UnixStream::connect(path) {
            Ok(stream) => break stream,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                ) && std::time::Instant::now() < deadline =>
            {
                thread::sleep(Duration::from_millis(5))
            }
            Err(error) => return Err(error),
        }
    };
    local.set_read_timeout(Some(Duration::from_secs(5)))?;
    let mut request = [session, [94_u8; 16]].concat();
    request.extend(serde_json::to_vec(&json!({
        "shell": "/bin/sh", "arguments": ["-i"], "columns": 80, "rows": 24,
        "cellWidth": 9, "cellHeight": 16,
    }))?);
    send(&mut local, 11, &request)?;
    let (identity, control, sequence, _) = receive_checkpoint_with_control(&mut local)?;
    send(&mut local, 13, &sequence.to_be_bytes())?;
    send(&mut local, 8, &control[..24])?;
    loop {
        let (kind, bytes) = receive(&mut local)?;
        if kind == 0x84 && bytes[..16].iter().all(|byte| *byte == 0) {
            break;
        }
    }
    Ok((
        local,
        u32::from_be_bytes(identity[4..8].try_into().unwrap()),
    ))
}

fn client_connection(server: &SigningKey, client: rcgen::KeyPair) -> io::Result<ClientConnection> {
    let certificate = rcgen::CertificateParams::new(Vec::<String>::new())
        .and_then(|params| params.self_signed(&client))
        .map_err(io::Error::other)?;
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut config = ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(io::Error::other)?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(PinnedServer {
            public: server.verifying_key().to_bytes(),
            provider,
        }))
        .with_client_auth_cert(
            vec![certificate.der().clone()],
            PrivatePkcs8KeyDer::from(client.serialize_der()).into(),
        )
        .map_err(io::Error::other)?;
    config.alpn_protocols = vec![ALPN.to_vec()];
    ClientConnection::new(
        Arc::new(config),
        ServerName::try_from("myterm-relay-terminal.invalid").unwrap(),
    )
    .map_err(io::Error::other)
}

#[derive(Debug)]
struct PinnedServer {
    public: [u8; 32],
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for PinnedServer {
    fn verify_server_cert(
        &self,
        certificate: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let certificate = ParsedCertificate::try_from(certificate)?;
        let mut expected = hex::decode("302a300506032b6570032100").unwrap();
        expected.extend_from_slice(&self.public);
        if !intermediates.is_empty() || certificate.subject_public_key_info().as_ref() != expected {
            return Err(CertificateError::UnknownIssuer.into());
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General(
            "TLS 1.2 disallowed in relay terminal fixture".into(),
        ))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(
            message,
            cert,
            signature,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ED25519]
    }
}

struct RelayClient {
    stream: StreamOwned<ClientConnection, UnixStream>,
    plaintext: Vec<u8>,
}

impl RelayClient {
    fn receive_checkpoint(&mut self) -> io::Result<u64> {
        let (kind, header) = self.receive()?;
        assert_eq!(kind, 0x86);
        assert_eq!(header.len(), 12);
        let sequence = u64::from_be_bytes(header[..8].try_into().unwrap());
        let expected = u32::from_be_bytes(header[8..].try_into().unwrap()) as usize;
        let mut received = 0;
        while received < expected {
            let (kind, bytes) = self.receive()?;
            assert_eq!(kind, 0x87);
            received += bytes.len();
            assert!(received <= expected);
        }
        Ok(sequence)
    }

    fn send(&mut self, kind: u8, bytes: &[u8]) -> io::Result<()> {
        let length = u16::try_from(bytes.len() + 5).unwrap();
        self.stream.write_all(&length.to_be_bytes())?;
        self.stream.write_all(&[kind])?;
        self.stream.write_all(&(bytes.len() as u32).to_be_bytes())?;
        self.stream.write_all(bytes)?;
        self.stream.flush()
    }

    fn fill(&mut self, minimum: usize) -> io::Result<()> {
        while self.plaintext.len() < minimum {
            let mut size = [0; 2];
            self.stream.read_exact(&mut size)?;
            let size = u16::from_be_bytes(size) as usize;
            assert!(size <= 16 * 1024);
            let start = self.plaintext.len();
            self.plaintext.resize(start + size, 0);
            self.stream.read_exact(&mut self.plaintext[start..])?;
        }
        Ok(())
    }

    fn receive_control(&mut self) -> io::Result<Vec<u8>> {
        loop {
            let (kind, payload) = self.receive()?;
            match kind {
                0x84 => return Ok(payload),
                0x83 | 0x85 => {
                    return Err(io::Error::other(
                        String::from_utf8_lossy(&payload).into_owned(),
                    ))
                }
                _ => {}
            }
        }
    }

    fn receive(&mut self) -> io::Result<(u8, Vec<u8>)> {
        self.fill(5)?;
        let kind = self.plaintext[0];
        let count = u32::from_be_bytes(self.plaintext[1..5].try_into().unwrap()) as usize;
        assert!(count <= 65_536);
        self.fill(5 + count)?;
        let mut packet: Vec<u8> = self.plaintext.drain(..5 + count).collect();
        Ok((kind, packet.split_off(5)))
    }
}

fn offer(
    offers: &std::sync::mpsc::SyncSender<RelayCandidate>,
    server: rustls::ServerConnection,
    client: ClientConnection,
    sender: [u8; 32],
) -> io::Result<(RelayClient, Arc<AtomicBool>)> {
    let (client_stream, server_stream) = UnixStream::pair()?;
    client_stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    client_stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    let authorized = Arc::new(AtomicBool::new(true));
    offers
        .send(RelayCandidate {
            tls: PendingRelay::new(server_stream, server)?,
            client_id: sender[..16].try_into().unwrap(),
            authorized: authorized.clone(),
        })
        .map_err(io::Error::other)?;
    Ok((
        RelayClient {
            stream: StreamOwned::new(client, client_stream),
            plaintext: Vec::new(),
        },
        authorized,
    ))
}

fn provision(root: &Path, server: &SigningKey) -> io::Result<ServerIdentity> {
    let first = SigningKey::generate(&mut OsRng);
    let authority = SigningKey::generate(&mut OsRng);
    let holder = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(&first, &AccountGenesis::new(&first, &authority, &mut OsRng))
        .map_err(io::Error::other)?;
    let account = AccountGenesis::anchor(&genesis).map_err(io::Error::other)?;
    let mut issuer = Authority::open(&root.join("issuer"), &genesis, account.clone(), &authority)
        .map_err(io::Error::other)?;
    let issuance = Signed::sign(
        &first,
        &IssueCredential {
            account: account.clone(),
            operation: "2".repeat(32),
            creator: SigningIdentity::from_key(&first),
            holder: SigningIdentity::from_key(&holder),
            mode: CredentialMode::Reusable,
            lifetime_seconds: None,
        },
    )
    .map_err(io::Error::other)?;
    let credential = issuer.issue(&issuance).map_err(io::Error::other)?;
    let setup = EnrollmentRequest::new(
        account.clone(),
        &credential,
        &authority.verifying_key(),
        server,
        "native relay fixture".into(),
        true,
    )
    .map_err(io::Error::other)?;
    let request = Signed::sign(server, &setup).map_err(io::Error::other)?;
    let possession = Signed::sign(
        &holder,
        &HolderProof::new(&request).map_err(io::Error::other)?,
    )
    .map_err(io::Error::other)?;
    let state = root.join("state");
    std::fs::DirBuilder::new().mode(0o700).create(&state)?;
    write_private(
        &state.join("provisioned-account.json"),
        &serde_json::to_vec(&json!({"anchor":account,"genesis":genesis}))?,
    )?;
    write_private(
        &state.join("prepared-server.json"),
        &serde_json::to_vec(
            &json!({"credential":credential,"request":request,"possession":possession}),
        )?,
    )?;
    write_private(&state.join("server-signing.key"), &server.to_bytes())?;
    ServerIdentity::load(&state).map_err(io::Error::other)
}

fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?
        .write_all(bytes)
}

struct Frontend {
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<io::Result<()>>>,
}

impl Frontend {
    fn start(path: PathBuf, owner: u32, ingress: crate::relay_ingress::RelayIngress) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = stop.clone();
        let worker = thread::spawn(move || {
            handoff::run_frontend_with_relay(
                &path,
                None::<fn() -> io::Result<()>>,
                |stream| {
                    if socket::peer_pid(stream)? == owner {
                        Ok(())
                    } else {
                        Err(io::ErrorKind::PermissionDenied.into())
                    }
                },
                |_| Ok(()),
                None,
                Some(ingress),
                crate::restart::FrontendRestart::standalone(),
                || stopping.load(Ordering::Acquire),
            )
            .map(|_| ())
        });
        Self {
            stop,
            worker: Some(worker),
        }
    }

    fn finish(mut self) -> io::Result<()> {
        self.stop.store(true, Ordering::Release);
        self.worker.take().unwrap().join().unwrap()
    }
}

impl Drop for Frontend {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

#[test]
#[ignore = "loopback fixture driven by MyTermRemote's Swift/Rust interoperability test"]
fn serves_swift_relay_tls_fixture() -> io::Result<()> {
    let Some(exchange) = std::env::var_os("MYTERM_SWIFT_RELAY_FIXTURE") else {
        return Ok(());
    };
    let exchange = PathBuf::from(exchange);
    let pin: [u8; 32] = hex::decode(
        std::env::var("MYTERM_SWIFT_RELAY_CLIENT_PUBLIC_KEY").map_err(io::Error::other)?,
    )
    .map_err(io::Error::other)?
    .try_into()
    .map_err(|_| io::ErrorKind::InvalidData)?;
    let sender: [u8; 32] = Sha256::digest(pin).into();
    let root = TestDirectory::new()?;
    let owner_path = root.0.join("s");
    let wire_path = root.0.join("w");
    let server_key = SigningKey::generate(&mut OsRng);
    let identity = provision(&root.0, &server_key)?;
    let owner = HandoffProcess::start("owner", &owner_path, 0)?;
    let (ingress, offers) = fixture();
    let frontend = Frontend::start(owner_path.clone(), owner.id(), ingress);
    let (_local, _) = launch_fixture_session(&owner_path, [22; 16])?;
    let listener = std::os::unix::net::UnixListener::bind(&wire_path)?;
    listener.set_nonblocking(true)?;
    write_private(
        &exchange.join("ready"),
        &serde_json::to_vec(&json!({
            "socket": wire_path,
            "serverPublicKey": hex::encode(server_key.verifying_key().to_bytes()),
            "ownerPID": owner.id(),
        }))?,
    )?;

    let deadline = std::time::Instant::now() + Duration::from_secs(40);
    while !exchange.join("stop").exists() {
        if std::time::Instant::now() >= deadline {
            return Err(io::ErrorKind::TimedOut.into());
        }
        match listener.accept() {
            Ok((socket, _)) => {
                offers
                    .send(RelayCandidate {
                        tls: PendingRelay::new(socket, identity.connection(sender, pin)?)?,
                        client_id: sender[..16].try_into().unwrap(),
                        authorized: Arc::new(AtomicBool::new(true)),
                    })
                    .map_err(io::Error::other)?;
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(10));
            }
            Err(error) => return Err(error),
        }
    }
    frontend.finish()
}
