use super::*;
use crate::enrollment::relay_access::{self, Operation};
use crate::enrollment::{RelayLocation, Signed};
use ed25519_dalek::Signature;
use rand::rngs::OsRng;
use rustls::pki_types::{PrivateKeyDer, PrivatePkcs8KeyDer};
use rustls::{ServerConfig, ServerConnection, StreamOwned};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Write};
use std::net::TcpListener;
use std::sync::Arc;
use std::thread;
use std::time::Instant;

#[path = "relay_admission_tests.rs"]
mod admission;

const HOST: &str = "relay.example";
const ORIGIN: &str = "https://relay.example";
const ACCOUNT_ID: &str = "31d3c66f-3d7e-45ad-b09a-1e4b7bf018d1";

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn returning_server_follows_authenticated_recovery_and_replays_locally() {
    use crate::enrollment::relay_recovery_consent::{recovery_inbox_generation, RecoveryMoveActivation, RecoveryMoveCommit, RecoveryWriteFence};
    use crate::enrollment::relay_recovery_follow::{follow_with, FollowRequest};
    use crate::enrollment::relay_recovery_inbox::RecoveryActivationReceipt;
    use crate::enrollment::{MoveActivation, RelayMoveTicket, RelayWriteLeaseStop};

    let fixture = Provisioning::new();
    let server = HttpsRelay::new();
    let client = server.client().build().unwrap();
    let endpoint = fixture.enrollment.server.id().unwrap();
    let authority = &fixture.authority;
    let verifier = authority.verifying_key();
    let account = fixture.enrollment.account.clone();
    let source_receipt = fixture.receipt(0, &account, ORIGIN);
    let source = RelayLocation::verify(&source_receipt, &account, &verifier).unwrap();
    let previous = source_receipt.digest::<RelayLocation>().unwrap();
    let successor = fixture.receipt(1, &previous, "https://new.example");
    let destination = SigningKey::generate(&mut OsRng);
    let key = SigningIdentity::from_key(&destination);
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as i64;
    let request_id = "a".repeat(64);
    let digest = "b".repeat(64);
    let offer = RelayMoveTicket {
        account: account.clone(), destination_account_id: ACCOUNT_ID.into(), destination_origin: "https://new.example".into(),
        expires_at: now + 60_000, previous: previous.clone(), request_id: request_id.clone(),
        required_features: vec!["pending-operation-inbox-v1".into()], signing_key: key.clone(), source_origin: ORIGIN.into(),
        transfer_key: URL_SAFE_NO_PAD.encode(hex::decode(concat!(
            "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296",
            "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
        )).unwrap()), transfer_suite: "HPKE-P256-HKDF-SHA256-AES-256-GCM".into(),
    };
    let ticket = Signed::sign(&destination, &offer).unwrap();
    let ticket_digest = ticket.digest::<RelayMoveTicket>().unwrap();
    let cut = RelayWriteLeaseStop {
        account: account.clone(), deadline: now - 70_000, location_digest: previous.clone(), location_sequence: 0,
        relay_account_id: ACCOUNT_ID.into(), relay_origin: ORIGIN.into(), request_id: request_id.clone(),
        stopped_at: now - 80_000, ticket_digest: ticket_digest.clone(),
    };
    let stop = Signed::sign(authority, &cut).unwrap();
    let fence = Signed::sign(authority, &RecoveryWriteFence {
        account: account.clone(), deadline: cut.deadline, fenced_at: now - 1_000, location_digest: previous.clone(),
        location_sequence: 0, relay_account_id: ACCOUNT_ID.into(), relay_origin: ORIGIN.into(), request_id: request_id.clone(),
        stop_digest: stop.digest::<RelayWriteLeaseStop>().unwrap(), ticket_digest: ticket_digest.clone(),
    }).unwrap();
    let generation = recovery_inbox_generation(&ticket_digest);
    let commit = Signed::sign(authority, &RecoveryMoveCommit {
        account: account.clone(), consent_digest: digest.clone(), directory_receipt_digest: digest.clone(),
        fence_digest: fence.digest::<RecoveryWriteFence>().unwrap(), inbox_generation: generation.clone(), location: successor.clone(),
        manifest_digest: digest.clone(), membership_head: account.clone(), membership_sequence: 0, prepared_digest: digest.clone(),
        previous: previous.clone(), request_id, snapshot_digest: digest.clone(), ticket_digest,
    }).unwrap();
    let commit_digest = commit.digest::<RecoveryMoveCommit>().unwrap();
    let location_digest = successor.digest::<RelayLocation>().unwrap();
    let activation = Signed::sign(authority, &RecoveryMoveActivation {
        activation: MoveActivation {
            account: account.clone(), challenge: URL_SAFE_NO_PAD.encode([6; 32]), commit_digest: commit_digest.clone(),
            destination_account_id: ACCOUNT_ID.into(), destination_origin: offer.destination_origin.clone(),
            directory_receipt_digest: digest.clone(), expires_at: now + 60_000, inbox_generation: None,
            location_digest: location_digest.clone(), membership_head: account.clone(), membership_sequence: 0, snapshot_digest: digest.clone(),
        },
        inbox_generation: generation.clone(),
    }).unwrap();
    let receipt = Signed::sign(&destination, &RecoveryActivationReceipt {
        account: account.clone(), activated_at: now, activation_digest: activation.digest::<RecoveryMoveActivation>().unwrap(),
        commit_digest, destination_account_id: ACCOUNT_ID.into(), destination_origin: offer.destination_origin,
        directory_receipt_digest: digest.clone(), inbox_generation: generation.clone(), location_digest, location_sequence: 1,
        membership_head: account, membership_sequence: 0, snapshot_digest: digest,
    }).unwrap();
    let evidence = json!({ "expiresAt": now + 60_000, "ticket": ticket, "sourceLocation": source_receipt, "stop": stop, "fence": fence,
        "commit": commit, "activation": activation, "activationReceipt": receipt });
    let signing_key = fixture.signer.clone();
    let relay = thread::spawn(move || {
        let nonce = URL_SAFE_NO_PAD.encode([7; 32]);
        let mut challenge = server.request();
        assert_eq!(challenge.path, format!("/v1/accounts/{ACCOUNT_ID}/endpoint-challenge"));
        assert_eq!(challenge.json(), json!({"endpointId": endpoint, "purpose": "move-forwarding-read"}));
        challenge.respond(&challenge_reply(&nonce));
        let mut action = server.request();
        assert_eq!(action.path, format!("/v1/accounts/{ACCOUNT_ID}/actions/move-forwarding-read"));
        assert_eq!(action.json(), json!({"endpointId": endpoint}));
        assert_eq!(action.headers["myterm-nonce"], nonce);
        let expected = endpoint_proof(&signing_key, &source, &endpoint, "move-forwarding-read", &nonce, &action.body).unwrap();
        assert_eq!(action.headers["myterm-signature"], expected);
        action.respond(&evidence);
    });
    let followed = follow_with(fixture.directory.path(), &fixture.enrollment, &verifier, &fixture.signer,
        FollowRequest { previous: previous.clone() }, &client, |origin| {
            assert_eq!(origin, "https://new.example");
            assert_eq!(relay_access::selected_location_receipt(fixture.directory.path(), &fixture.enrollment, &verifier)
                .unwrap().unwrap().digest::<RelayLocation>().unwrap(), previous);
            Ok(key)
        }).unwrap();
    relay.join().unwrap();
    assert_eq!(followed.location.relay_origin, "https://new.example");
    assert_eq!(followed.inbox_generation, generation);
    assert!(!relay_access::apply(fixture.directory.path(), &fixture.enrollment, Operation::Status).unwrap().enabled);
    assert_eq!(follow_with(fixture.directory.path(), &fixture.enrollment, &verifier, &fixture.signer,
        FollowRequest { previous }, &client, |_| panic!("exact replay should use the durable receipt")).unwrap(), followed);
    assert!(matches!(follow_with(fixture.directory.path(), &fixture.enrollment, &verifier, &fixture.signer,
        FollowRequest { previous: "d".repeat(64) }, &client, |_| panic!("unrelated history should never do network I/O")),
        Err(Error::RelayLocationChanged)));
    verify_recovery_inbox_transport(&fixture, &followed);
}

fn verify_recovery_inbox_transport(fixture: &Provisioning, followed: &relay_access::FollowedRecovery) {
    use crate::enrollment::relay_recovery_read::{read_with, ReadRequest};
    let directory = fixture.directory.path();
    let enrollment = &fixture.enrollment;
    let authority = fixture.authority.verifying_key();
    let endpoint = enrollment.server.id().unwrap();
    let local_client = client().build().unwrap();
    assert!(matches!(read_with(directory, enrollment, &authority, &fixture.signer, ReadRequest { after: None }, &local_client),
        Err(Error::FreshApprovalRequired)));
    let status = relay_access::apply(directory, enrollment, Operation::Status).unwrap();
    relay_access::apply(directory, enrollment, Operation::Set { account: enrollment.account.clone(), endpoint_id: endpoint.clone(),
        revision: status.revision, enabled: true }).unwrap();
    let intent = pending_delivery(directory, enrollment, &authority).unwrap().unwrap();
    relay_access::acknowledge_delivery(directory, enrollment, &authority, &intent).unwrap();
    assert!(matches!(read_with(directory, enrollment, &authority, &fixture.signer, ReadRequest { after: None }, &local_client),
        Err(Error::FreshApprovalRequired)));

    let selected = relay_access::selected_location_receipt(directory, enrollment, &authority).unwrap().unwrap();
    let location_digest = selected.digest::<RelayLocation>().unwrap();
    let issuer = SigningKey::generate(&mut OsRng);
    let issuer_key = SigningIdentity::from_key(&issuer);
    let issuer_id = issuer_key.id().unwrap();
    relay_access::transact(directory, enrollment, |tx, _| {
        // Seed the post-catch-up membership projection for the authenticated inbox transport.
        tx.execute_batch("CREATE TABLE relay_peer_checkpoint (singleton INTEGER PRIMARY KEY, sequence INTEGER NOT NULL,
            digest TEXT NOT NULL, target_sequence INTEGER NOT NULL, target_digest TEXT NOT NULL,
            location_digest TEXT NOT NULL, server_removed INTEGER NOT NULL) STRICT;
            CREATE TABLE relay_peer_pins (id TEXT PRIMARY KEY NOT NULL, key BLOB NOT NULL) STRICT;")?;
        tx.execute("INSERT INTO relay_peer_checkpoint VALUES (1, 0, ?1, 0, ?1, ?2, 0)",
            rusqlite::params![enrollment.account, location_digest])?;
        tx.execute("INSERT INTO relay_peer_pins VALUES (?1, ?2)",
            rusqlite::params![issuer_id, issuer.verifying_key().as_bytes().as_slice()])?;
        Ok(())
    }).unwrap();
    let operation_id = URL_SAFE_NO_PAD.encode([7; 16]);
    let position = format!("{issuer_id}/{operation_id}");
    let stale = serde_json::from_value(json!({ "after": { "locationDigest": location_digest,
        "inboxGeneration": "f".repeat(64), "position": position } })).unwrap();
    assert!(matches!(read_with(directory, enrollment, &authority, &fixture.signer, stale, &local_client),
        Err(Error::InvalidArtifact)));

    let ciphertext = [0, 42, 255];
    let expires_at = now_ms().unwrap() + 60_000;
    let mut transcript = b"myterm-account-v1:relay-recovery-inbox-entry\0".to_vec();
    transcript.extend(serde_json::to_vec(&json!({
        "account": enrollment.account, "expiresAt": expires_at, "generation": followed.inbox_generation,
        "issuerEndpointId": issuer_id, "operationId": operation_id,
        "payloadDigest": hex::encode(Sha256::digest(ciphertext)), "targetEndpointId": endpoint,
    })).unwrap());
    let mut frame = vec![1];
    frame.extend(issuer.sign(&transcript).to_bytes());
    frame.extend(ciphertext);
    let response = json!({ "operations": [{ "operationId": operation_id, "issuerEndpointId": issuer_id,
        "expiresAt": expires_at, "ciphertext": URL_SAFE_NO_PAD.encode(frame) }], "next": position });
    let new_relay = HttpsRelay::for_host("new.example");
    let new_client = new_relay.client().build().unwrap();
    let expected_generation = followed.inbox_generation.clone();
    let signing_key = fixture.signer.clone();
    let selected_location = followed.location.clone();
    let server = thread::spawn(move || {
        let nonce = URL_SAFE_NO_PAD.encode([8; 32]);
        let mut challenge = new_relay.request();
        assert_eq!(challenge.path, format!("/v1/accounts/{ACCOUNT_ID}/endpoint-challenge"));
        assert_eq!(challenge.json(), json!({"endpointId": endpoint, "purpose": "inbox-list"}));
        challenge.respond(&challenge_reply(&nonce));
        let mut action = new_relay.request();
        assert_eq!(action.path, format!("/v1/accounts/{ACCOUNT_ID}/actions/inbox-list"));
        assert_eq!(action.json(), json!({ "endpointId": endpoint, "inboxGeneration": expected_generation }));
        let signature = endpoint_proof(&signing_key, &selected_location, &endpoint, "inbox-list", &nonce, &action.body).unwrap();
        assert_eq!(action.headers["myterm-signature"], signature);
        action.respond(&response);
    });
    let read = read_with(directory, enrollment, &authority, &fixture.signer, ReadRequest { after: None }, &new_client).unwrap();
    server.join().unwrap();
    assert_eq!(read.location_digest, location_digest);
    assert_eq!(read.inbox_generation, followed.inbox_generation);
    assert_eq!(read.membership_checkpoint.digest, enrollment.account);
    assert_eq!(read.operations.len(), 1);
    assert_eq!(read.operations[0].ciphertext, URL_SAFE_NO_PAD.encode(ciphertext));
    assert_eq!(read.operations[0].operation_id, operation_id);
    assert_eq!(serde_json::to_value(read.next).unwrap(), json!({ "locationDigest": location_digest,
        "inboxGeneration": followed.inbox_generation, "position": position }));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn native_delivery_sends_the_signed_setting_and_clears_only_its_confirmed_revision() {
    let fixture = Provisioning::new();
    let server = HttpsRelay::new();
    let client = server.client();
    let endpoint = fixture.enrollment.server.id().unwrap();
    let canonical_key = fixture.signer.verifying_key();
    let account = fixture.enrollment.account.clone();
    let relay = thread::spawn(move || {
        let nonce = URL_SAFE_NO_PAD.encode([7; 32]);
        let mut challenge = server.request();
        assert_eq!(
            challenge.path,
            format!("/v1/accounts/{ACCOUNT_ID}/endpoint-challenge")
        );
        assert_eq!(
            challenge.json(),
            json!({"endpointId": endpoint, "purpose": "relay-setting"})
        );
        challenge.respond(&challenge_reply(&nonce));

        let mut action = server.request();
        assert_eq!(
            action.path,
            format!("/v1/accounts/{ACCOUNT_ID}/actions/relay-setting")
        );
        assert_eq!(
            action.json(),
            json!({"endpointId": endpoint, "revision": 1, "enabled": false})
        );
        assert_eq!(action.headers["myterm-nonce"], nonce);
        let body_hash = hex::encode(Sha256::digest(&action.body));
        let proof = format!("myterm-relay-endpoint-v1\n{ORIGIN}\n{account}\n{endpoint}\nrelay-setting\n{nonce}\n{body_hash}");
        let signature = URL_SAFE_NO_PAD
            .decode(&action.headers["myterm-signature"])
            .unwrap();
        canonical_key
            .verify_strict(
                proof.as_bytes(),
                &Signature::from_slice(&signature).unwrap(),
            )
            .unwrap();
        action.respond(&json!({"revision": 1, "enabled": false, "graceDeadline": null}));
    });

    assert!(matches!(
        fixture.deliver(client).unwrap(),
        Outcome::Delivered
    ));
    relay.join().unwrap();
    assert!(matches!(
        fixture.deliver(super::client()).unwrap(),
        Outcome::NotPending
    ));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_move_while_challenging_cancels_signing_and_keeps_the_setting_pending() {
    let fixture = Provisioning::new();
    let server = HttpsRelay::new();
    let client = server.client();
    thread::scope(|scope| {
        let fixture = &fixture;
        let relay = scope.spawn(move || {
            let mut challenge = server.request();
            fixture.move_account();
            challenge.respond(&challenge_reply(&URL_SAFE_NO_PAD.encode([8; 32])));
        });
        assert!(matches!(
            fixture.deliver(client),
            Err(Error::RelayLocationChanged)
        ));
        relay.join().unwrap();
    });
    assert_destination_has_pending_opt_out(&fixture);
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_move_after_the_action_ignores_the_old_relays_acknowledgment() {
    let fixture = Provisioning::new();
    let server = HttpsRelay::new();
    let client = server.client();
    thread::scope(|scope| {
        let fixture = &fixture;
        let relay = scope.spawn(move || {
            server
                .request()
                .respond(&challenge_reply(&URL_SAFE_NO_PAD.encode([9; 32])));
            let mut action = server.request();
            assert_eq!(action.json()["revision"], 1);
            fixture.move_account();
            action.respond(&json!({"revision": 1, "enabled": false}));
        });
        assert!(matches!(
            fixture.deliver(client),
            Err(Error::RelayLocationChanged)
        ));
        relay.join().unwrap();
    });
    assert_destination_has_pending_opt_out(&fixture);
}

fn assert_destination_has_pending_opt_out(fixture: &Provisioning) {
    let pending = pending_delivery(
        fixture.directory.path(),
        &fixture.enrollment,
        &fixture.authority.verifying_key(),
    )
    .unwrap()
    .unwrap();
    assert_eq!(
        pending.selection.location.relay_origin,
        "https://new.example"
    );
    assert_eq!(pending.intent.revision, 1);
    assert!(!pending.intent.enabled);
}

struct Provisioning {
    directory: tempfile::TempDir,
    enrollment: EnrollmentRequest,
    signer: SigningKey,
    authority: SigningKey,
}

impl Provisioning {
    fn new() -> Self {
        let signer = SigningKey::generate(&mut OsRng);
        let directory = tempfile::tempdir().unwrap();
        let enrollment = EnrollmentRequest {
            account: "1".repeat(64),
            credential: "2".repeat(64),
            name: "server".into(),
            relay_access: true,
            server: SigningIdentity::from_key(&signer),
        };
        let fixture = Self {
            directory,
            enrollment,
            signer,
            authority: SigningKey::generate(&mut OsRng),
        };
        relay_access::apply(
            fixture.directory.path(),
            &fixture.enrollment,
            Operation::Set {
                account: fixture.enrollment.account.clone(),
                endpoint_id: fixture.enrollment.server.id().unwrap(),
                revision: 0,
                enabled: false,
            },
        )
        .unwrap();
        fixture.install(fixture.receipt(0, &fixture.enrollment.account, ORIGIN));
        fixture
    }

    fn receipt(&self, sequence: i64, previous: &str, origin: &str) -> Signed {
        Signed::sign(
            &self.authority,
            &RelayLocation {
                account: self.enrollment.account.clone(),
                sequence,
                previous: previous.into(),
                relay_origin: origin.into(),
                relay_account_id: ACCOUNT_ID.into(),
            },
        )
        .unwrap()
    }

    fn install(&self, receipt: Signed) {
        relay_access::install_location(
            self.directory.path(),
            &self.enrollment,
            &self.authority.verifying_key(),
            receipt,
        )
        .unwrap();
    }

    fn move_account(&self) {
        let current = self.receipt(0, &self.enrollment.account, ORIGIN);
        let previous = current.digest::<RelayLocation>().unwrap();
        self.install(self.receipt(1, &previous, "https://new.example"));
    }

    fn deliver(&self, client: ClientBuilder) -> Result<Outcome> {
        deliver_with(
            self.directory.path(),
            &self.enrollment,
            &self.authority.verifying_key(),
            &self.signer,
            client,
        )
    }
}

fn challenge_reply(nonce: &str) -> Value {
    let expiry = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis()
        + 30_000;
    json!({"nonce": nonce, "expiresAt": u64::try_from(expiry).unwrap()})
}

struct HttpsRelay {
    host: String,
    listener: TcpListener,
    config: Arc<ServerConfig>,
    certificate: reqwest::Certificate,
}

impl HttpsRelay {
    fn new() -> Self {
        Self::for_host(HOST)
    }

    fn for_host(host: &str) -> Self {
        let rcgen::CertifiedKey { cert, signing_key } =
            rcgen::generate_simple_self_signed(vec![host.into()]).unwrap();
        let config =
            ServerConfig::builder_with_provider(rustls::crypto::ring::default_provider().into())
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(
                    vec![cert.der().clone()],
                    PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(signing_key.serialize_der())),
                )
                .unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        Self {
            host: host.into(),
            listener,
            config: Arc::new(config),
            certificate: reqwest::Certificate::from_der(cert.der()).unwrap(),
        }
    }

    fn client(&self) -> ClientBuilder {
        client()
            .resolve(&self.host, self.listener.local_addr().unwrap())
            .tls_built_in_root_certs(false)
            .add_root_certificate(self.certificate.clone())
    }

    fn request(&self) -> Request {
        let deadline = Instant::now() + Duration::from_secs(5);
        let socket = loop {
            match self.listener.accept() {
                Ok((socket, _)) => break socket,
                Err(error)
                    if error.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline =>
                {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(error) => panic!("relay did not receive an HTTPS request: {error}"),
            }
        };
        socket.set_nonblocking(false).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        socket
            .set_write_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut stream = StreamOwned::new(
            ServerConnection::new(Arc::clone(&self.config)).unwrap(),
            socket,
        );
        let mut reader = BufReader::new(&mut stream);
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        let method = line.split_ascii_whitespace().collect::<Vec<_>>();
        assert_eq!(method[0], "POST");
        let path = method[1].to_owned();
        let mut headers = BTreeMap::new();
        loop {
            line.clear();
            assert_ne!(reader.read_line(&mut line).unwrap(), 0);
            if line == "\r\n" {
                break;
            }
            let (key, value) = line.split_once(':').unwrap();
            headers.insert(key.to_ascii_lowercase(), value.trim().to_owned());
        }
        let mut body = vec![0; headers["content-length"].parse().unwrap()];
        reader.read_exact(&mut body).unwrap();
        Request {
            path,
            headers,
            body,
            stream,
        }
    }
}

struct Request {
    path: String,
    headers: BTreeMap<String, String>,
    body: Vec<u8>,
    stream: StreamOwned<ServerConnection, std::net::TcpStream>,
}

impl Request {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap()
    }

    fn respond(&mut self, body: &Value) {
        let bytes = serde_json::to_vec(body).unwrap();
        write!(self.stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n", bytes.len()).unwrap();
        self.stream.write_all(&bytes).unwrap();
        self.stream.flush().unwrap();
    }
}
