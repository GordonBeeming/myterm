use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::SigningKey;
use myterm_server::enrollment::{
    AccountGenesis, Authority, Credential, CredentialMode, EnrollmentRequest, Error, HolderProof,
    InitializeRelayLocation, IssueCredential, ManagementRequest, MembershipEvent,
    MembershipOperation, RelayLocation, RelayRoutingAuthorization, RelayRoutingCheckpoint,
    RelayRoutingRemovalPage, RelayRoutingRequest, Signed, SigningIdentity,
};
use rand::rngs::OsRng;

const ORIGIN: &str = "https://relay.example.com";
const RELAY_ACCOUNT: &str = "d154eae0-86bc-473a-a384-09c3d27848a5";

#[test]
fn relay_routing_requires_the_selected_location_and_active_canonical_admission() {
    let state = tempfile::tempdir().unwrap();
    let founder = SigningKey::generate(&mut OsRng);
    let authority_key = SigningKey::generate(&mut OsRng);
    let server = SigningKey::generate(&mut OsRng);
    let delegate = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &founder,
        &AccountGenesis::new(&founder, &authority_key, &mut OsRng),
    )
    .unwrap();
    let anchor = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority = Authority::open(
        &state.path().join("authority"),
        &genesis,
        anchor.clone(),
        &authority_key,
    )
    .unwrap();
    let request = RelayRoutingRequest {
        account: anchor.clone(),
        relay_origin: ORIGIN.into(),
        relay_account_id: RELAY_ACCOUNT.into(),
        endpoint: SigningIdentity::from_key(&server),
        challenge: URL_SAFE_NO_PAD.encode([3; 32]),
    };
    let routing_request = Signed::sign(&server, &request).unwrap();
    assert!(authority.authorize_relay_routing(&routing_request).is_err());

    let location_request = Signed::sign(
        &founder,
        &InitializeRelayLocation {
            account: anchor.clone(),
            relay_origin: ORIGIN.into(),
            relay_account_id: RELAY_ACCOUNT.into(),
        },
    )
    .unwrap();
    let location = authority
        .initialize_relay_location(&location_request)
        .unwrap();
    assert!(matches!(
        authority.authorize_relay_routing(&routing_request),
        Err(Error::UntrustedEndpoint)
    ));

    let issue = Signed::sign(
        &founder,
        &IssueCredential {
            account: anchor.clone(),
            operation: "1".repeat(32),
            creator: SigningIdentity::from_key(&founder),
            holder: SigningIdentity::from_key(&delegate),
            mode: CredentialMode::Reusable,
            lifetime_seconds: None,
        },
    )
    .unwrap();
    let credential = authority.issue(&issue).unwrap();
    let enrollment = EnrollmentRequest::new(
        anchor.clone(),
        &credential,
        &authority_key.verifying_key(),
        &server,
        "Private server name".into(),
        false,
    )
    .unwrap();
    let constructed = RelayRoutingRequest::sign_for_nonce(
        &enrollment,
        &server,
        &authority_key.verifying_key(),
        &location,
        request.challenge.clone(),
    )
    .unwrap();
    assert_eq!(constructed, routing_request);
    assert!(matches!(
        RelayRoutingRequest::sign_for_nonce(
            &enrollment,
            &delegate,
            &authority_key.verifying_key(),
            &location,
            request.challenge.clone(),
        ),
        Err(Error::UntrustedEndpoint)
    ));
    assert!(RelayRoutingRequest::sign_for_nonce(
        &enrollment,
        &server,
        &delegate.verifying_key(),
        &location,
        request.challenge.clone(),
    )
    .is_err());
    assert!(RelayRoutingRequest::sign_for_nonce(
        &enrollment,
        &server,
        &authority_key.verifying_key(),
        &location,
        "invalid nonce".into(),
    )
    .is_err());
    let enrollment = Signed::sign(&server, &enrollment).unwrap();
    let possession = Signed::sign(&delegate, &HolderProof::new(&enrollment).unwrap()).unwrap();
    let admission = authority
        .redeem(&credential, &enrollment, &possession)
        .unwrap();

    let unauthorized = Signed::sign(&delegate, &request).unwrap();
    assert!(matches!(
        authority.authorize_relay_routing(&unauthorized),
        Err(Error::InvalidSignature)
    ));
    let delegate_claim = Signed::sign(
        &delegate,
        &RelayRoutingRequest {
            endpoint: SigningIdentity::from_key(&delegate),
            ..request.clone()
        },
    )
    .unwrap();
    assert!(matches!(
        authority.authorize_relay_routing(&delegate_claim),
        Err(Error::UntrustedEndpoint)
    ));
    for incorrect_location in [
        RelayRoutingRequest {
            relay_origin: "https://other.example.com".into(),
            ..request.clone()
        },
        RelayRoutingRequest {
            relay_account_id: "6e8bcb55-9261-4c77-8ce1-56fb3207e8ec".into(),
            ..request.clone()
        },
    ] {
        let different = Signed::sign(&server, &incorrect_location).unwrap();
        assert!(authority.authorize_relay_routing(&different).is_err());
    }

    let authorization = authority.authorize_relay_routing(&routing_request).unwrap();
    let proof: RelayRoutingAuthorization = authorization
        .verify(&authority_key.verifying_key())
        .unwrap();
    assert_eq!(proof.request, request);
    assert_eq!(proof.membership_sequence, 2);
    assert_eq!(
        proof.membership_head,
        admission.digest::<MembershipEvent>().unwrap()
    );
    assert_eq!(proof.location_sequence, 0);
    assert_eq!(
        proof.location_digest,
        location.digest::<RelayLocation>().unwrap()
    );
    assert!(!serde_json::to_string(&proof)
        .unwrap()
        .contains("Private server name"));

    let revoke_credential = Signed::sign(
        &founder,
        &ManagementRequest {
            account: anchor.clone(),
            operation: "2".repeat(32),
            actor: SigningIdentity::from_key(&founder),
            change: MembershipOperation::RevokeCredential(
                Credential::verify(&credential, &anchor, &authority_key.verifying_key())
                    .unwrap()
                    .id,
            ),
        },
    )
    .unwrap();
    authority.manage(&revoke_credential).unwrap();
    assert!(authority.authorize_relay_routing(&routing_request).is_ok());

    let remove = Signed::sign(
        &founder,
        &ManagementRequest {
            account: anchor,
            operation: "3".repeat(32),
            actor: SigningIdentity::from_key(&founder),
            change: MembershipOperation::RemoveIdentity(SigningIdentity::from_key(&server)),
        },
    )
    .unwrap();
    let removal = authority.manage(&remove).unwrap();
    assert!(matches!(
        authority.authorize_relay_routing(&routing_request),
        Err(Error::UntrustedEndpoint)
    ));

    let from = RelayRoutingCheckpoint {
        digest: admission.digest::<MembershipEvent>().unwrap(),
        sequence: 2,
    };
    let public_page = authority.relay_routing_removals(from.clone()).unwrap();
    assert_eq!(
        authority.relay_routing_removals(from.clone()).unwrap(),
        public_page
    );
    let page: RelayRoutingRemovalPage = public_page.verify(&authority_key.verifying_key()).unwrap();
    assert_eq!(page.after, from);
    assert_eq!(page.through.sequence, 4);
    assert_eq!(
        page.through.digest,
        removal.digest::<MembershipEvent>().unwrap()
    );
    assert_eq!(page.location_digest, proof.location_digest);
    assert_eq!(page.removals.len(), 1);
    assert_eq!(page.removals[0].sequence, 4);
    assert_eq!(page.removals[0].endpoint_id, request.endpoint.id().unwrap());
    assert!(!serde_json::to_string(&page)
        .unwrap()
        .contains("Private server name"));

    let latest = authority
        .relay_routing_removals(page.through.clone())
        .unwrap();
    let latest: RelayRoutingRemovalPage = latest.verify(&authority_key.verifying_key()).unwrap();
    assert_eq!(latest.after, latest.through);
    assert!(latest.removals.is_empty());
    assert!(matches!(
        authority.relay_routing_removals(RelayRoutingCheckpoint {
            digest: "0".repeat(64),
            sequence: 4,
        }),
        Err(Error::InvalidArtifact)
    ));
}
