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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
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

pub(super) fn launch_fixture_session(path: &Path, session: [u8; 16]) -> io::Result<(UnixStream, u32)> {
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
            refused: false,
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
        Self::start_for_account(path, owner, ingress, None)
    }

    fn start_for_account(
        path: PathBuf,
        owner: u32,
        ingress: crate::relay_ingress::RelayIngress,
        account: Option<PathBuf>,
    ) -> Self {
        Self::start_with(path, None::<fn(u32) -> io::Result<()>>, Some(owner), ingress, account)
    }

    /// Any owner will do when none is named.
    fn start_with(
        path: PathBuf,
        start_owner: Option<impl FnMut(u32) -> io::Result<()> + Send + 'static>,
        owner: Option<u32>,
        ingress: crate::relay_ingress::RelayIngress,
        account: Option<PathBuf>,
    ) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = stop.clone();
        let worker = thread::spawn(move || {
            handoff::run_frontend_with_conversations(
                &path,
                start_owner,
                |stream| {
                    let pid = socket::peer_pid(stream)?;
                    if owner.is_none_or(|owner| owner == pid) {
                        Ok(())
                    } else {
                        Err(io::ErrorKind::PermissionDenied.into())
                    }
                },
                |_| Ok(()),
                None,
                Some(ingress),
                None,
                account,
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
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn one_device_launches_watches_and_stops_over_two_relay_lanes_at_once() -> io::Result<()> {
    let root = TestDirectory::new()?;
    let path = root.0.join("s");
    let server_key = SigningKey::generate(&mut OsRng);
    let identity = provision(&root.0, &server_key)?;
    let approved = client_key()?;
    let pin: [u8; 32] = approved.public_key_raw().try_into().unwrap();
    let sender: [u8; 32] = Sha256::digest(pin).into();
    let owner = HandoffProcess::start("owner", &path, 0)?;
    let (ingress, offers) = fixture();
    let frontend = Frontend::start(path.clone(), owner.id(), ingress);
    // The owner is up once a local client is answered through the frontend.
    let (_local, _) = launch_fixture_session(&path, [74; 16])?;
    let lane = || {
        offer(
            &offers,
            identity.connection(sender, pin)?,
            client_connection(&server_key, client_key_from(&approved)?)?,
            sender,
        )
        .map(|(lane, _)| lane)
    };

    let session = [75_u8; 16];
    let target = [session.as_slice(), &sender[..16]].concat();
    let mut request = target.clone();
    request.extend(serde_json::to_vec(&json!({
        "shell": "/bin/sh", "arguments": ["-i"], "columns": 80, "rows": 24,
        "cellWidth": 9, "cellHeight": 16,
    }))?);
    let mut watching = lane()?;
    watching.send(11, &request)?;
    let (kind, started) = watching.receive()?;
    assert_eq!(kind, 0x81, "{}", String::from_utf8_lossy(&started));
    let shell = u32::from_be_bytes(started[4..8].try_into().unwrap());

    // A second lane of the same device works while the first is still attached.
    let mut listing = lane()?;
    listing.send(50, &[])?;
    let (kind, details) = listing.receive()?;
    assert_eq!(kind, 0xa0, "{}", String::from_utf8_lossy(&details));
    let details: serde_json::Value = serde_json::from_slice(&details)?;
    let listed = details["sessions"]
        .as_array()
        .and_then(|sessions| {
            sessions
                .iter()
                .find(|entry| entry["id"] == "4b4b4b4b-4b4b-4b4b-4b4b-4b4b4b4b4b4b")
        })
        .unwrap_or_else(|| panic!("the launched session is not listed: {details}"));
    assert_eq!(listed["running"], true);
    watching.send(10, &[])?;

    // A request naming another device is refused.
    let mut imposter = lane()?;
    let mut other = request.clone();
    other[16..32].copy_from_slice(&[99; 16]);
    assert!(imposter
        .send(11, &other)
        .and_then(|_| imposter.receive())
        .map_or(true, |(kind, _)| kind == 0x83));

    // Asking who has control answers once and ends its lane, so the stop takes its own.
    let mut asking = lane()?;
    asking.send(15, &target)?;
    let control = asking.receive_control()?;
    let mut stopping = lane()?;
    stopping.send(14, &[target.as_slice(), &control[..24]].concat())?;
    let (kind, reason) = loop {
        let frame = stopping.receive()?;
        if frame.0 != 0x84 {
            break frame;
        }
    };
    assert_eq!(kind, 0x83);
    assert_eq!(String::from_utf8_lossy(&reason), "Terminal session stopped");
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while unsafe { libc::kill(shell as libc::pid_t, 0) } == 0 {
        assert!(std::time::Instant::now() < deadline, "the shell was left running");
        thread::sleep(Duration::from_millis(20));
    }
    frontend.finish()
}

/// A phone that is attached when its session moves, with control of it and without.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_relay_client_finds_its_session_again_after_a_move() -> io::Result<()> {
    handover_tests::in_a_process_of_its_own(
        "tests::relay_session_tests::a_relay_client_is_attached_during_a_move",
    )
}

#[test]
#[ignore = "run by a_relay_client_finds_its_session_again_after_a_move"]
fn a_relay_client_is_attached_during_a_move() -> io::Result<()> {
    let restore = PathBuf::from(
        std::env::var_os("MYTERM_RESTORE_DIRECTORY").ok_or(io::ErrorKind::NotFound)?,
    );
    let root = restore.parent().ok_or(io::ErrorKind::NotFound)?;
    let path = root.join("s");
    let server_key = SigningKey::generate(&mut OsRng);
    let identity = provision(root, &server_key)?;
    let approved = client_key()?;
    let pin: [u8; 32] = approved.public_key_raw().try_into().map_err(|_| io::ErrorKind::InvalidData)?;
    let sender: [u8; 32] = Sha256::digest(pin).into();
    let owner = handover_tests::spawn_owner(&path, &restore, true)?;
    let first = HandoffProcess::start("frontend", &path, owner.id())?;
    let sessions = [[81_u8; 16], [82; 16]];
    let mut shells = Vec::new();
    for session in sessions {
        let mut client = mover_tests::Client::launch(&path, session)?;
        client.run("echo before")?;
        shells.push(client.shell);
    }
    drop(first);

    let (ingress, offers) = fixture();
    let started = handover_tests::StartedOwners::new(root);
    let start = handover_tests::start_beside(&path);
    let frontend = Frontend::start_with(path.clone(), Some(start), None, ingress, None);
    handover_tests::eventually("the updated server answers", || {
        mover_tests::shell_now(&path, sessions[0]).is_some()
    });
    let attach = |session: [u8; 16]| -> io::Result<(RelayClient, u32, Vec<u8>)> {
        let (mut lane, _) = offer(
            &offers,
            identity.connection(sender, pin)?,
            client_connection(&server_key, client_key_from(&approved)?)?,
            sender,
        )?;
        lane.send(12, &[&session[..], &sender[..16]].concat())?;
        let (kind, ready) = lane.receive()?;
        if kind != 0x81 {
            return Err(io::Error::other(String::from_utf8_lossy(&ready).into_owned()));
        }
        let shell = u32::from_be_bytes(ready[4..8].try_into().map_err(io::Error::other)?);
        let control = lane.receive_control()?;
        let sequence = lane.receive_checkpoint()?;
        lane.send(13, &sequence.to_be_bytes())?;
        Ok((lane, shell, control))
    };
    let mut phones = Vec::new();
    for ((session, old), takes_control) in sessions.into_iter().zip(shells).zip([true, false]) {
        let (mut phone, shell, control) = attach(session)?;
        assert_eq!(shell, old, "it moved before the phone was there");
        if takes_control {
            phone.send(7, &control[..24])?;
            assert_eq!(&phone.receive_control()?[..16], &sender[..16]);
        }
        // Not later, because it fails on a socket that the other side has closed.
        phone.stream.sock.set_read_timeout(Some(Duration::from_secs(20)))?;
        phones.push((phone, session, old));
    }
    for (mut phone, session, old) in phones {
        let ended = loop {
            match phone.receive() {
                Ok((0x83, reason)) => break Some(String::from_utf8_lossy(&reason).into_owned()),
                Ok(_) => {}
                Err(error) => {
                    assert_ne!(error.kind(), io::ErrorKind::WouldBlock, "it never moved");
                    break None;
                }
            }
        };
        assert_eq!(ended, None, "the phone was told that its session ended");
        let mut again = None;
        handover_tests::eventually("the phone is back in its session", || {
            again = attach(session).ok();
            again.is_some()
        });
        let (mut phone, shell, control) = again.ok_or(io::ErrorKind::NotFound)?;
        assert_ne!(shell, old);
        assert_ne!(handover_tests::parent(shell)?, owner.id());
        phone.send(7, &control[..24])?;
        assert_eq!(&phone.receive_control()?[..16], &sender[..16]);
        phone.send(3, b"echo after=$((40 + 2))\r")?;
        let mut output = Vec::new();
        while !String::from_utf8_lossy(&output).contains("after=42") {
            if let (0x82, bytes) = phone.receive()? {
                output.extend(bytes);
            }
        }
    }
    let result = frontend.finish();
    drop(started);
    result
}

/// One client of either kind, so that each request is made the same way of both.
trait Frames {
    fn put(&mut self, kind: u8, bytes: &[u8]) -> io::Result<()>;
    fn answer(&mut self) -> io::Result<(u8, Vec<u8>)>;

    fn answer_json(&mut self, kind: u8) -> io::Result<serde_json::Value> {
        let (answered, payload) = self.answer()?;
        assert_eq!(answered, kind, "{}", String::from_utf8_lossy(&payload));
        Ok(serde_json::from_slice(&payload)?)
    }
}

impl Frames for RelayClient {
    fn put(&mut self, kind: u8, bytes: &[u8]) -> io::Result<()> {
        self.send(kind, bytes)
    }
    fn answer(&mut self) -> io::Result<(u8, Vec<u8>)> {
        self.receive()
    }
}

impl Frames for UnixStream {
    fn put(&mut self, kind: u8, bytes: &[u8]) -> io::Result<()> {
        send(self, kind, bytes)
    }
    fn answer(&mut self) -> io::Result<(u8, Vec<u8>)> {
        receive(self)
    }
}

fn reads_files_keys_and_tunnels(client: &mut dyn Frames, file: &Path) -> io::Result<()> {
    client.put(16, b"myterm-account-v1")?;
    assert_eq!(client.answer()?, (0x89, b"myterm-account-v1".to_vec()));
    client.put(50, &[])?;
    let (kind, details) = client.answer()?;
    assert_eq!(kind, 0xa0, "{}", String::from_utf8_lossy(&details));

    let request = json!({"path": file, "offset": 6, "length": 32768}).to_string();
    client.put(57, request.as_bytes())?;
    let (kind, chunk) = client.answer()?;
    assert_eq!(kind, 0xa6);
    let chunk: serde_json::Value = serde_json::from_slice(&chunk)?;
    assert_eq!(chunk["size"], 11, "{chunk}");
    assert_eq!(chunk["data"], "d29ybGQ", "{chunk}");
    let request = json!({"path": file.parent(), "offset": 0, "length": 16}).to_string();
    client.put(57, request.as_bytes())?;
    let (kind, refused) = client.answer()?;
    assert_eq!(kind, 0xa6);
    assert!(String::from_utf8_lossy(&refused).contains("error"));

    let image = [&b"\x89PNG\r\n\x1a\n"[..], &[5; 40]].concat();
    client.put(58, image_part(&image, 0, 20).as_bytes())?;
    assert_eq!(client.answer_json(0xa7)?["received"], 20);
    client.put(58, image_part(&image, 20, 48).as_bytes())?;
    let kept = client.answer_json(0xa7)?;
    let path = kept["path"].as_str().unwrap_or_else(|| panic!("{kept}"));
    assert_eq!(std::fs::read(path)?, image);

    // Many reads sent at once are answered in order.
    for offset in 0..5 {
        let request = json!({"path": file, "offset": offset, "length": 1}).to_string();
        client.put(57, request.as_bytes())?;
    }
    for offset in 0..5 {
        assert_eq!(client.answer_json(0xa6)?["offset"], offset);
    }

    // A refusal leaves the client connected, and one lane carries several connections both ways.
    let service = std::net::TcpListener::bind("127.0.0.1:0")?;
    let port = service.local_addr()?.port();
    let mut served = Vec::new();
    for stream in [7_u32, 8] {
        let target = json!({"stream": stream, "host": "127.0.0.1", "port": port}).to_string();
        client.put(54, target.as_bytes())?;
        assert_eq!(client.answer()?, (0xa3, stream.to_be_bytes().to_vec()));
        let (far, _) = service.accept()?;
        far.set_read_timeout(Some(Duration::from_secs(5)))?;
        served.push((stream, far));
    }
    for (stream, far) in served.iter_mut().rev() {
        client.put(55, &tunnel_frame(*stream, b"ping"))?;
        let mut heard = [0; 4];
        far.read_exact(&mut heard)?;
        assert_eq!(&heard, b"ping");
        far.write_all(b"pong")?;
        assert_eq!(client.answer()?, (0xa4, tunnel_frame(*stream, b"pong")));
    }

    // A connection the client takes nothing more from stops at its window, and no other waits.
    const WINDOW: usize = 256 * 1024;
    let mut loud = served[0].1.try_clone()?;
    let writer = std::thread::spawn(move || loud.write_all(&vec![1; WINDOW + 4]));
    let mut heard = 4;
    while heard < WINDOW {
        let (kind, bytes) = client.answer()?;
        assert_eq!((kind, &bytes[..4]), (0xa4, &7_u32.to_be_bytes()[..]));
        heard += bytes.len() - 4;
    }
    assert_eq!(heard, WINDOW);
    served[1].1.write_all(b"quiet")?;
    assert_eq!(client.answer()?, (0xa4, tunnel_frame(8, b"quiet")));
    client.put(59, &tunnel_frame(7, &1024_u32.to_be_bytes()))?;
    let mut rest = 0;
    while rest < 8 {
        let (kind, bytes) = client.answer()?;
        assert_eq!((kind, &bytes[..4]), (0xa4, &7_u32.to_be_bytes()[..]));
        rest += bytes.len() - 4;
    }
    writer.join().map_err(|_| io::Error::other("the writer failed"))??;

    client.put(56, &7_u32.to_be_bytes())?;
    assert_eq!(client.answer_json(0xa5)?["stream"], 7);
    drop(served);
    assert_eq!(client.answer_json(0xa5)?["stream"], 8);
    Ok(())
}

fn tunnel_frame(stream: u32, bytes: &[u8]) -> Vec<u8> {
    [&stream.to_be_bytes()[..], bytes].concat()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_lane_past_the_limit_is_told_why() -> io::Result<()> {
    let root = TestDirectory::new()?;
    let path = root.0.join("s");
    let server_key = SigningKey::generate(&mut OsRng);
    let identity = provision(&root.0, &server_key)?;
    let approved = client_key()?;
    let pin: [u8; 32] = approved.public_key_raw().try_into().unwrap();
    let sender: [u8; 32] = Sha256::digest(pin).into();
    let owner = HandoffProcess::start("owner", &path, 0)?;
    let (ingress, offers) = fixture();
    let frontend = Frontend::start(path.clone(), owner.id(), ingress);
    let (_local, _) = launch_fixture_session(&path, [79; 16])?;
    let (client_stream, server_stream) = UnixStream::pair()?;
    client_stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    client_stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    offers
        .send(RelayCandidate {
            tls: PendingRelay::new(server_stream, identity.connection(sender, pin)?)?,
            client_id: sender[..16].try_into().unwrap(),
            authorized: Arc::new(AtomicBool::new(true)),
            refused: true,
        })
        .map_err(io::Error::other)?;
    let mut lane = RelayClient {
        stream: StreamOwned::new(client_connection(&server_key, approved)?, client_stream),
        plaintext: Vec::new(),
    };
    lane.send(20, &[])?;
    let (kind, reason) = lane.receive()?;
    assert_eq!(kind, 0x83);
    assert_eq!(
        String::from_utf8_lossy(&reason),
        "This server has too many connections open. Close one and try again."
    );
    frontend.finish()
}

/// Bytes `from..to` of an image for the session these tests launch.
fn image_part(image: &[u8], from: usize, to: usize) -> String {
    use base64::Engine;
    json!({
        "session": "4c4c4c4c-4c4c-4c4c-4c4c-4c4c4c4c4c4c",
        "upload": "0b7b1f3e-0000-4000-8000-000000000002",
        "index": usize::from(from > 0), "total": image.len(), "offset": from,
        "data": base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(&image[from..to]),
        "last": to == image.len(),
    })
    .to_string()
}

fn unfinished_images(folder: &Path) -> io::Result<usize> {
    let mut count = 0;
    for entry in std::fs::read_dir(folder)? {
        count += usize::from(entry?.file_name().to_string_lossy().starts_with(".upload-"));
    }
    Ok(count)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn local_and_relay_clients_share_the_account_requests() -> io::Result<()> {
    let root = TestDirectory::new()?;
    let path = root.0.join("s");
    let file = root.0.join("greeting");
    std::fs::write(&file, "hello world")?;
    let account = root.0.join("server-account");
    std::fs::DirBuilder::new().mode(0o700).create(&account)?;
    myterm_server::layout_key::create_if_missing(&account)?;
    let server_key = SigningKey::generate(&mut OsRng);
    let identity = provision(&root.0, &server_key)?;
    let approved = client_key()?;
    let pin: [u8; 32] = approved.public_key_raw().try_into().unwrap();
    let sender: [u8; 32] = Sha256::digest(pin).into();
    let owner = HandoffProcess::start("owner", &path, 0)?;
    let (ingress, offers) = fixture();
    let frontend = Frontend::start_for_account(path.clone(), owner.id(), ingress, Some(account));
    let (mut terminal, _) = launch_fixture_session(&path, [76; 16])?;
    let lane = || {
        offer(
            &offers,
            identity.connection(sender, pin)?,
            client_connection(&server_key, client_key_from(&approved)?)?,
            sender,
        )
        .map(|(lane, _)| lane)
    };
    let local = || -> io::Result<UnixStream> {
        let local = UnixStream::connect(&path)?;
        local.set_read_timeout(Some(Duration::from_secs(5)))?;
        Ok(local)
    };

    reads_files_keys_and_tunnels(&mut lane()?, &file)?;
    reads_files_keys_and_tunnels(&mut local()?, &file)?;

    let mut remote = lane()?;
    let mut near = local()?;
    for client in [&mut remote as &mut dyn Frames, &mut near] {
        client.put(16, b"myterm-account-v1")?;
        assert_eq!(client.answer()?.0, 0x89);
    }
    remote.put(51, &[])?;
    let first = remote.answer_json(0xa1)?;
    assert_eq!(first["generation"], 1);
    let offered = json!({"generation": 2, "key": "BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU"});
    // No client can replace the account's key, so this is neither obeyed nor answered.
    near.put(52, offered.to_string().as_bytes())?;
    near.put(51, &[])?;
    assert_eq!(near.answer_json(0xa1)?, first);

    remote.put(53, &7_u64.to_be_bytes())?;
    assert_eq!(near.answer()?, (0xa2, 7_u64.to_be_bytes().to_vec()));
    near.put(53, &8_u64.to_be_bytes())?;
    assert_eq!(remote.answer()?, (0xa2, 8_u64.to_be_bytes().to_vec()));

    // A lane its client closes is let go at once, which frees its place among the lanes.
    let mut closing = lane()?;
    closing.put(16, b"myterm-account-v1")?;
    assert_eq!(closing.answer()?.0, 0x89);
    let closed = std::time::Instant::now();
    closing.stream.conn.send_close_notify();
    while closing.stream.conn.wants_write() {
        closing.stream.conn.write_tls(&mut closing.stream.sock)?;
    }
    while closing.answer().is_ok() {}
    assert!(closed.elapsed() < Duration::from_secs(2), "{:?}", closed.elapsed());

    // A connection that goes away part way through an image leaves nothing of it.
    let images = root.0.join("server-images");
    let mut leaving = local()?;
    let image = [&b"\x89PNG\r\n\x1a\n"[..], &[5; 40]].concat();
    // Under the id of one that was kept it would only be told where that one is.
    let part = image_part(&image, 0, 20).replace("000000000002", "000000000003");
    leaving.put(58, part.as_bytes())?;
    let begun = leaving.answer_json(0xa7)?;
    assert_eq!(begun["received"], 20, "{begun}");
    assert_eq!(unfinished_images(&images)?, 1);
    drop(leaving);
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while unfinished_images(&images)? != 0 {
        assert!(std::time::Instant::now() < deadline, "a part of an image was left");
        thread::sleep(Duration::from_millis(20));
    }

    send(&mut terminal, 10, &[])?;
    frontend.finish()
}

/// Run against the owner of a shipped release, built from its tag, which keeps running in front
/// of this frontend until the user restarts it. Set MYTERM_TEST_OLD_OWNER to that release's test
/// binary and MYTERM_RESTORE_DIRECTORY to an empty private folder.
#[test]
#[ignore = "needs a session owner built from an earlier release"]
fn this_frontend_serves_an_owner_of_an_earlier_release() -> io::Result<()> {
    let old = std::env::var_os("MYTERM_TEST_OLD_OWNER").ok_or_else(|| {
        io::Error::other("MYTERM_TEST_OLD_OWNER names the earlier release's test binary")
    })?;
    let root = TestDirectory::new()?;
    let path = root.0.join("s");
    let mut command = std::process::Command::new(old);
    command
        .args(["--ignored", "--exact", "tests::handoff_process_fixture", "--nocapture"])
        .env("MYTERM_TEST_HANDOFF_ROLE", "owner")
        .env("MYTERM_TEST_HANDOFF_PATH", &path)
        .env("MYTERM_TEST_HANDOFF_PEER", "0")
        .stdout(std::process::Stdio::null());
    let owner = HandoffProcess {
        child: command.spawn()?,
    };
    let server_key = SigningKey::generate(&mut OsRng);
    let identity = provision(&root.0, &server_key)?;
    let approved = client_key()?;
    let pin: [u8; 32] = approved.public_key_raw().try_into().unwrap();
    let sender: [u8; 32] = Sha256::digest(pin).into();
    let (ingress, offers) = fixture();
    let account = root.0.join("server-account");
    let frontend = Frontend::start_for_account(path.clone(), owner.id(), ingress, Some(account));
    let (mut terminal, _) = launch_fixture_session(&path, [77; 16])?;
    let lane = || {
        offer(
            &offers,
            identity.connection(sender, pin)?,
            client_connection(&server_key, client_key_from(&approved)?)?,
            sender,
        )
        .map(|(lane, _)| lane)
    };

    // Launched from the phone, watched on one lane while others work.
    let session = [78_u8; 16];
    let target = [session.as_slice(), &sender[..16]].concat();
    let folder = std::fs::canonicalize(&root.0)?;
    let mut request = target.clone();
    request.extend(serde_json::to_vec(&json!({
        "shell": "/bin/sh", "arguments": ["-i"], "columns": 80, "rows": 24,
        "cellWidth": 9, "cellHeight": 16, "cwd": folder,
        "environment": {"MYTERM_PANE_ID": "old-owner-pane"},
    }))?);
    let mut watching = lane()?;
    watching.send(11, &request)?;
    let (kind, started) = watching.receive()?;
    assert_eq!(kind, 0x81, "launch: {}", String::from_utf8_lossy(&started));
    let shell = u32::from_be_bytes(started[4..8].try_into().unwrap());

    let listed = |client: &mut dyn Frames| -> io::Result<Vec<serde_json::Value>> {
        client.put(16, b"myterm-account-v1")?;
        assert_eq!(client.answer()?.0, 0x89);
        client.put(50, &[])?;
        let details = client.answer_json(0xa0)?;
        assert_eq!(details["more"], false, "{details}");
        // Asked again on the same connection, which must still be there.
        client.put(50, &[])?;
        client.answer_json(0xa0)?;
        Ok(details["sessions"].as_array().cloned().unwrap_or_default())
    };
    let mut local = UnixStream::connect(&path)?;
    local.set_read_timeout(Some(Duration::from_secs(5)))?;
    let mut listing = lane()?;
    for sessions in [listed(&mut listing)?, listed(&mut local)?] {
        let launched = sessions
            .iter()
            .find(|entry| entry["id"] == "4e4e4e4e-4e4e-4e4e-4e4e-4e4e4e4e4e4e")
            .unwrap_or_else(|| panic!("the launched session is not listed: {sessions:?}"));
        assert_eq!(launched["running"], true, "{launched}");
        assert_eq!(launched["directory"], json!(folder), "{launched}");
        assert!(launched["title"].is_null(), "{launched}");
        assert_eq!(sessions.len(), 2, "{sessions:?}");
    }
    // The folder and the agent are the shell's as it is now, not as it was started.
    let agent = root.0.join("codex");
    std::os::unix::fs::symlink("/bin/sleep", &agent)?;
    watching.receive_control()?;
    let sequence = watching.receive_checkpoint()?;
    watching.send(13, &sequence.to_be_bytes())?;
    watching.send(3, format!("cd /usr\n{} 30 &\n", agent.display()).as_bytes())?;
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        let sessions = listed(&mut local)?;
        let moved = sessions.iter().any(|entry| {
            entry["id"] == "4e4e4e4e-4e4e-4e4e-4e4e-4e4e4e4e4e4e"
                && entry["directory"] == "/usr"
                && entry["agent"] == "codex"
        });
        if moved {
            break;
        }
        assert!(std::time::Instant::now() < deadline, "{sessions:?}");
        thread::sleep(Duration::from_millis(100));
    }

    // An image for a session the phone controls, checked with the owner it has.
    let image = [&b"\x89PNG\r\n\x1a\n"[..], &[5; 40]].concat();
    let mut sending = lane()?;
    sending.send(
        58,
        image_part(&image, 0, image.len())
            .replace("4c4c4c4c-4c4c-4c4c-4c4c-4c4c4c4c4c4c", "4e4e4e4e-4e4e-4e4e-4e4e-4e4e4e4e4e4e")
            .as_bytes(),
    )?;
    let kept = Frames::answer_json(&mut sending, 0xa7)?;
    assert!(kept["path"].is_string(), "{kept}");

    // The first lane stays attached through what follows.
    let mut asking = lane()?;
    asking.send(15, &target)?;
    let control = asking.receive_control()?;
    let mut stopping = lane()?;
    stopping.send(14, &[target.as_slice(), &control[..24]].concat())?;
    let reason = loop {
        let (kind, reason) = stopping.receive()?;
        if kind != 0x84 {
            assert_eq!(kind, 0x83);
            break reason;
        }
    };
    assert_eq!(String::from_utf8_lossy(&reason), "Terminal session stopped");
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while unsafe { libc::kill(shell as libc::pid_t, 0) } == 0 {
        assert!(std::time::Instant::now() < deadline, "the shell was left running");
        thread::sleep(Duration::from_millis(20));
    }
    send(&mut terminal, 10, &[])?;
    frontend.finish()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_phone_reaches_the_sessions_of_both_owners() -> io::Result<()> {
    handover_tests::in_a_process_of_its_own(
        "tests::relay_session_tests::a_phone_reaches_both_owners_fixture",
    )
}

#[test]
#[ignore = "run by a_phone_reaches_the_sessions_of_both_owners, which gives it a restore folder"]
fn a_phone_reaches_both_owners_fixture() -> io::Result<()> {
    let Some(restore) = std::env::var_os("MYTERM_RESTORE_DIRECTORY").map(PathBuf::from) else {
        return Ok(());
    };
    let root = TestDirectory::new()?;
    let path = root.0.join("s");
    let server_key = SigningKey::generate(&mut OsRng);
    let identity = provision(&root.0, &server_key)?;
    let approved = client_key()?;
    let pin: [u8; 32] = approved.public_key_raw().try_into().unwrap();
    let sender: [u8; 32] = Sha256::digest(pin).into();
    let old = handover_tests::old_owner(&path, &restore)?;
    let first = HandoffProcess::start("frontend", &path, old.id())?;
    let (watching, old_shell) = launch_fixture_session(&path, [71; 16])?;
    drop((watching, first));

    let started = handover_tests::StartedOwners::new(&root.0);
    let (ingress, offers) = fixture();
    let account = root.0.join("server-account");
    let start = handover_tests::start_beside(&path);
    let frontend = Frontend::start_with(path.clone(), Some(start), None, ingress, Some(account));
    let lane = || {
        offer(
            &offers,
            identity.connection(sender, pin)?,
            client_connection(&server_key, client_key_from(&approved)?)?,
            sender,
        )
        .map(|(lane, _)| lane)
    };

    // One lane asks the account first and then watches the old session.
    let mut old_lane = lane()?;
    old_lane.send(50, &[])?;
    assert_eq!(old_lane.receive()?.0, 0xa0);
    old_lane.send(12, &[&[71; 16][..], &sender[..16]].concat())?;
    let (kind, ready) = old_lane.receive()?;
    assert_eq!(kind, 0x81, "{}", String::from_utf8_lossy(&ready));
    assert_eq!(ready[4..8], old_shell.to_be_bytes());
    let control = old_lane.receive_control()?;
    let sequence = old_lane.receive_checkpoint()?;
    old_lane.send(13, &sequence.to_be_bytes())?;
    old_lane.send(7, &control[..24])?;
    while old_lane.receive_control()?[..16] != sender[..16] {}

    // Another starts a session, which the new owner has.
    let new_target = [&[72; 16][..], &sender[..16]].concat();
    let mut launch = new_target.clone();
    launch.extend(serde_json::to_vec(&json!({
        "shell": "/bin/sh", "arguments": ["-i"], "columns": 80, "rows": 24,
        "cellWidth": 9, "cellHeight": 16,
    }))?);
    let mut new_lane = lane()?;
    new_lane.send(11, &launch)?;
    let (kind, ready) = new_lane.receive()?;
    assert_eq!(kind, 0x81, "{}", String::from_utf8_lossy(&ready));
    let new_shell = u32::from_be_bytes(ready[4..8].try_into().unwrap());
    assert_eq!(handover_tests::parent(new_shell)?, started.pid(1)?);
    assert_eq!(handover_tests::parent(old_shell)?, old.id());

    let mut listing = lane()?;
    listing.send(50, &[])?;
    let (kind, details) = listing.receive()?;
    assert_eq!(kind, 0xa0);
    let details: serde_json::Value = serde_json::from_slice(&details)?;
    assert_eq!(details["sessions"].as_array().map(Vec::len), Some(2), "{details}");

    // The phone stops the old one, which only the old owner can do.
    let mut asking = lane()?;
    let old_target = [&[71; 16][..], &sender[..16]].concat();
    asking.send(15, &old_target)?;
    let control = asking.receive_control()?;
    let mut stopping = lane()?;
    stopping.send(14, &[&old_target[..], &control[..24]].concat())?;
    let reason = loop {
        let (kind, reason) = stopping.receive()?;
        if kind != 0x84 {
            break reason;
        }
    };
    assert_eq!(String::from_utf8_lossy(&reason), "Terminal session stopped");
    handover_tests::eventually("the old shell has gone", || !process_is_running(old_shell));
    assert!(process_is_running(new_shell));
    drop((old_lane, new_lane, listing, asking, stopping));
    frontend.finish()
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
                        refused: false,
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

/// A real server for the Mac app's tests of tunnels and files, at the socket they name, until they
/// close this program's input.
#[test]
#[ignore = "started by the Mac app's remote browser tests"]
fn serves_account_requests_for_swift_tests() -> io::Result<()> {
    let Some(path) = std::env::var_os("MYTERM_SWIFT_ACCOUNT_SOCKET").map(PathBuf::from) else {
        return Ok(());
    };
    let owner = HandoffProcess::start("owner", &path, 0)?;
    let (ingress, _offers) = fixture();
    let frontend = Frontend::start(path, owner.id(), ingress);
    io::copy(&mut io::stdin(), &mut io::sink())?;
    frontend.finish()
}
