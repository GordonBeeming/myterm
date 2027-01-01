use super::*;
use crate::enrollment::relay_admission::ProvisionedAdmission;
use crate::enrollment::{AccountGenesis, RelayRoutingAuthorization, RelayRoutingRequest};

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn native_relay_admission_retries_the_exact_authority_packet_after_a_lost_response() {
    let fixture = AdmissionFixture::new();
    let endpoint_id = fixture.enrollment.server.id().unwrap();
    let relay = HttpsRelay::new();
    let client = relay.client();
    let retry_client = relay.client();
    let action_client = relay.client();
    let challenge = make_challenge();
    let nonce = challenge["nonce"].as_str().unwrap().to_owned();
    let expected_nonce = nonce.clone();
    let expected_endpoint = endpoint_id.clone();
    let account = fixture.enrollment.account.clone();
    let key = fixture.signer.verifying_key();
    let server = thread::spawn(move || {
        let mut request = relay.request();
        assert_eq!(
            request.path,
            format!("/v1/accounts/{ACCOUNT_ID}/endpoint-challenge")
        );
        assert_eq!(
            request.json(),
            json!({"endpointId": expected_endpoint, "purpose": "canonical-route-admit"})
        );
        request.respond(&challenge);

        let first = relay.request();
        assert_eq!(
            first.path,
            format!("/v1/accounts/{ACCOUNT_ID}/actions/canonical-route-admit")
        );
        assert_eq!(first.headers["myterm-nonce"], expected_nonce);
        let body = first.json();
        assert_eq!(body["endpointId"], expected_endpoint);
        assert_eq!(body["signingKey"], URL_SAFE_NO_PAD.encode(key.as_bytes()));
        assert_eq!(body.as_object().unwrap().len(), 5);
        let digest = hex::encode(Sha256::digest(&first.body));
        let proof = format!("myterm-relay-endpoint-v1\n{ORIGIN}\n{account}\n{expected_endpoint}\ncanonical-route-admit\n{expected_nonce}\n{digest}");
        let signature = URL_SAFE_NO_PAD
            .decode(&first.headers["myterm-signature"])
            .unwrap();
        key.verify_strict(
            proof.as_bytes(),
            &Signature::from_slice(&signature).unwrap(),
        )
        .unwrap();
        let first_body = first.body.clone();
        let first_signature = first.headers["myterm-signature"].clone();
        drop(first);
        let mut retry = relay.request();
        assert_eq!(retry.body, first_body);
        assert_eq!(retry.headers["myterm-signature"], first_signature);
        assert_eq!(retry.headers["myterm-nonce"], expected_nonce);
        retry.respond(&json!({"endpointId": expected_endpoint}));
    });

    let claim = fixture.admission().begin_with(client).unwrap();
    let claim = serde_json::to_value(claim).unwrap();
    let saved = serde_json::to_value(fixture.admission().begin().unwrap()).unwrap();
    assert_eq!(claim, saved);
    let signed_request = serde_json::from_value(claim["request"].clone()).unwrap();
    let request = RelayRoutingRequest::verify(&signed_request).unwrap();
    assert_eq!(request.challenge, nonce);
    let wrong_nonce = RelayRoutingRequest {
        challenge: URL_SAFE_NO_PAD.encode([8; 32]),
        ..request.clone()
    };
    assert!(matches!(
        fixture.admission().submit(fixture.grant(wrong_nonce, 2)),
        Err(Error::InvalidArtifact)
    ));
    let grant = fixture.grant(request.clone(), 2);
    assert!(matches!(
        fixture
            .admission()
            .submit_with(grant.clone(), action_client),
        Err(Error::RelayDeliveryUnavailable)
    ));
    assert!(matches!(
        fixture.admission().submit(fixture.grant(request, 3)),
        Err(Error::IdentityConflict)
    ));
    let receipt = fixture
        .admission()
        .submit_with(grant, retry_client)
        .unwrap();
    assert_eq!(
        serde_json::to_value(receipt).unwrap(),
        json!({"endpointId": endpoint_id})
    );
    server.join().unwrap();
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn explicit_relay_admission_delivers_pending_offline_opt_out() {
    let fixture = AdmissionFixture::new();
    let directory = fixture.directory.path();
    let endpoint = fixture.enrollment.server.id().unwrap();
    for (revision, enabled) in [(0, true), (1, false)] {
        relay_access::apply(
            directory,
            &fixture.enrollment,
            Operation::Set {
                account: fixture.enrollment.account.clone(),
                endpoint_id: endpoint.clone(),
                revision,
                enabled,
            },
        )
        .unwrap();
    }

    let relay = HttpsRelay::new();
    let begin_client = relay.client();
    let first_client = relay.client();
    let retry_client = relay.client();
    let expected = endpoint.clone();
    let responder = thread::spawn(move || {
        relay.request().respond(&make_challenge());
        for receipt_revision in [1, 2] {
            let mut admission = relay.request();
            assert_eq!(
                admission.path,
                format!("/v1/accounts/{ACCOUNT_ID}/actions/canonical-route-admit")
            );
            admission.respond(&json!({"endpointId": expected}));

            let nonce = URL_SAFE_NO_PAD.encode([7; 32]);
            let mut challenge = relay.request();
            assert_eq!(
                challenge.path,
                format!("/v1/accounts/{ACCOUNT_ID}/endpoint-challenge")
            );
            assert_eq!(
                challenge.json(),
                json!({"endpointId": expected, "purpose": "relay-setting"})
            );
            challenge.respond(&challenge_reply(&nonce));

            let mut notice = relay.request();
            assert_eq!(
                notice.path,
                format!("/v1/accounts/{ACCOUNT_ID}/actions/relay-setting")
            );
            assert_eq!(notice.headers["myterm-nonce"], nonce);
            assert_eq!(
                notice.json(),
                json!({"endpointId": expected, "revision": 2, "enabled": false})
            );
            notice.respond(&json!({"revision": receipt_revision, "enabled": false}));
        }
    });

    let admission = fixture.admission();
    let claim = serde_json::to_value(admission.begin_with(begin_client).unwrap()).unwrap();
    let signed_request = serde_json::from_value(claim["request"].clone()).unwrap();
    let grant = fixture.grant(RelayRoutingRequest::verify(&signed_request).unwrap(), 2);
    let receipt = admission.submit_with(grant.clone(), first_client).unwrap();
    assert_eq!(
        serde_json::to_value(receipt).unwrap(),
        json!({"endpointId": endpoint})
    );
    let authority = fixture.authority.verifying_key();
    let pending = pending_delivery(directory, &fixture.enrollment, &authority)
        .unwrap()
        .unwrap();
    assert_eq!(pending.intent.revision, 2);
    assert!(!pending.intent.enabled);

    admission.submit_with(grant, retry_client).unwrap();
    assert!(pending_delivery(directory, &fixture.enrollment, &authority)
        .unwrap()
        .is_none());
    assert!(
        relay_access::connection_settings(directory, &fixture.enrollment, &authority)
            .unwrap()
            .is_none()
    );
    responder.join().unwrap();
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn native_relay_admission_refuses_redirects_without_creating_a_claim() {
    let fixture = AdmissionFixture::new();
    let relay = HttpsRelay::new();
    let client = relay.client();
    let server = thread::spawn(move || {
        let mut request = relay.request();
        write!(&mut request.stream, "HTTP/1.1 307 Temporary Redirect\r\nLocation: https://untrusted.example/admission\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
        request.stream.flush().unwrap();
    });
    assert!(matches!(
        fixture.admission().begin_with(client),
        Err(Error::RelayDeliveryRejected)
    ));
    server.join().unwrap();
    let unused = fixture.grant(
        RelayRoutingRequest {
            account: fixture.enrollment.account.clone(),
            endpoint: fixture.enrollment.server.clone(),
            relay_origin: ORIGIN.into(),
            relay_account_id: ACCOUNT_ID.into(),
            challenge: URL_SAFE_NO_PAD.encode([4; 32]),
        },
        2,
    );
    assert!(matches!(
        fixture.admission().submit(unused),
        Err(Error::RelayAdmissionNotPending)
    ));
}

struct AdmissionFixture {
    directory: tempfile::TempDir,
    enrollment: EnrollmentRequest,
    signer: SigningKey,
    authority: SigningKey,
    genesis: Signed,
    location: Signed,
}

impl AdmissionFixture {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let founder = SigningKey::generate(&mut OsRng);
        let authority = SigningKey::generate(&mut OsRng);
        let signer = SigningKey::generate(&mut OsRng);
        let genesis = Signed::sign(
            &founder,
            &AccountGenesis::new(&founder, &authority, &mut OsRng),
        )
        .unwrap();
        let account = AccountGenesis::anchor(&genesis).unwrap();
        let enrollment = EnrollmentRequest {
            account: account.clone(),
            credential: "2".repeat(64),
            name: "Private server name".into(),
            relay_access: false,
            server: SigningIdentity::from_key(&signer),
        };
        let location = Signed::sign(
            &authority,
            &RelayLocation {
                account: account.clone(),
                sequence: 0,
                previous: account,
                relay_origin: ORIGIN.into(),
                relay_account_id: ACCOUNT_ID.into(),
            },
        )
        .unwrap();
        relay_access::install_location(
            directory.path(),
            &enrollment,
            &authority.verifying_key(),
            location.clone(),
        )
        .unwrap();
        Self {
            directory,
            enrollment,
            signer,
            authority,
            genesis,
            location,
        }
    }

    fn admission(&self) -> ProvisionedAdmission<'_> {
        ProvisionedAdmission::new(
            self.directory.path(),
            self.enrollment.clone(),
            self.signer.clone(),
            self.genesis.clone(),
        )
        .unwrap()
    }

    fn grant(&self, request: RelayRoutingRequest, sequence: i64) -> Signed {
        Signed::sign(
            &self.authority,
            &RelayRoutingAuthorization {
                request,
                membership_sequence: sequence,
                role: crate::enrollment::RelayRoutingRole::Server,
                membership_head: "6".repeat(64),
                location_sequence: 0,
                location_digest: self.location.digest::<RelayLocation>().unwrap(),
            },
        )
        .unwrap()
    }
}

fn make_challenge() -> Value {
    let expires = u64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis(),
    )
    .unwrap()
        + 45_000;
    let mut bytes = [5; 32];
    bytes[..8].copy_from_slice(&expires.to_be_bytes());
    json!({"nonce": URL_SAFE_NO_PAD.encode(bytes), "expiresAt": expires})
}
