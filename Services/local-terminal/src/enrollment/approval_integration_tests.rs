use super::{tests::binding, ApprovalPake, ApprovalRole, ApproverRole};
use crate::enrollment::directory_possession::open_for_test;
use crate::enrollment::{
    AccountGenesis, Authority, ClientApprovalProof, DirectoryAgreementRegistration,
    DirectoryKeyChallenge, DirectoryKeyProof, Error, InitializeRelayLocation, ManagementRequest,
    MembershipOperation, RelayRoutingAuthorization, RelayRoutingRequest, RelayRoutingRole, Signed,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::SigningKey;
use rand::rngs::OsRng;
use sha2::{Digest, Sha256};
use std::time::{SystemTime, UNIX_EPOCH};

#[test]
fn approval_tls_registers_the_applicant_and_issues_its_canonical_client_route_grant() {
    let mut binding = binding();
    let founder = SigningKey::from_bytes(&[5; 32]);
    let applicant = SigningKey::from_bytes(&[6; 32]);
    let authority_key = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &founder,
        &AccountGenesis::new(&founder, &authority_key, &mut OsRng),
    )
    .unwrap();
    binding.account_anchor = AccountGenesis::anchor(&genesis).unwrap();
    binding.approver_role = ApproverRole::Client;
    let state = tempfile::tempdir().unwrap();
    let mut authority = Authority::open(
        &state.path().join("authority"),
        &genesis,
        binding.account_anchor.clone(),
        &authority_key,
    )
    .unwrap();
    let initialize = Signed::sign(
        &founder,
        &InitializeRelayLocation {
            account: binding.account_anchor.clone(),
            relay_origin: binding.relay_origin.clone(),
            relay_account_id: binding.relay_account_id.clone(),
        },
    )
    .unwrap();
    authority.initialize_relay_location(&initialize).unwrap();

    let mut client_pake =
        ApprovalPake::new(ApprovalRole::Applicant, b"00123456", binding.clone()).unwrap();
    let mut server_pake =
        ApprovalPake::new(ApprovalRole::Approver, b"00123456", binding.clone()).unwrap();
    let applicant_confirmation = client_pake.confirmation(server_pake.message()).unwrap();
    let approver_confirmation = server_pake.confirmation(client_pake.message()).unwrap();
    let mut client = client_pake
        .verify_peer(&approver_confirmation)
        .unwrap()
        .open_tls(&applicant)
        .unwrap();
    let mut server = server_pake
        .verify_peer(&applicant_confirmation)
        .unwrap()
        .open_tls(&founder)
        .unwrap();
    let mut step = client.pump(&[]).unwrap();
    for _ in 0..8 {
        let ready = server.pump(&step.outgoing).unwrap();
        step = client.pump(&ready.outgoing).unwrap();
        if ready.authenticated && step.authenticated && step.outgoing.is_empty() {
            break;
        }
    }
    assert!(step.authenticated);
    let now = i64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs(),
    )
    .unwrap();
    let approval = Signed::sign(
        &applicant,
        &ClientApprovalProof {
            account: binding.account_anchor.clone(),
            applicant: binding.new_public_key.clone(),
            approver: binding.approver_public_key.clone(),
            transcript_digest: hex::encode(Sha256::digest(binding.canonical_bytes().unwrap())),
            expires_at: now + 60,
        },
    )
    .unwrap();
    let directory = Signed::sign(
        &applicant,
        &ManagementRequest {
            account: binding.account_anchor.clone(),
            actor: binding.new_public_key.clone(),
            operation: "5".repeat(32),
            change: MembershipOperation::RegisterDirectoryKey(DirectoryAgreementRegistration {
                endpoint: binding.new_public_key.clone(),
                agreement_key: binding.new_agreement_key.clone(),
            }),
        },
    )
    .unwrap();
    let body = serde_json::to_vec(
        &serde_json::json!({"approval": approval, "directoryRegistration": directory}),
    )
    .unwrap();
    let mut record = u32::try_from(body.len()).unwrap().to_be_bytes().to_vec();
    record.extend(body);
    client.send(&record[..3]).unwrap();
    assert!(server
        .receive_applicant(&client.pump(&[]).unwrap().outgoing)
        .unwrap()
        .applicant
        .is_none());
    client.send(&record[3..]).unwrap();
    let verified = server
        .receive_applicant(&client.pump(&[]).unwrap().outgoing)
        .unwrap()
        .applicant
        .unwrap();
    let pending = verified.register(&mut authority, &founder).unwrap();
    let route = RelayRoutingRequest {
        account: binding.account_anchor.clone(),
        endpoint: binding.new_public_key.clone(),
        relay_origin: binding.relay_origin.clone(),
        relay_account_id: binding.relay_account_id.clone(),
        challenge: URL_SAFE_NO_PAD.encode([19; 32]),
    };
    let claim = Signed::sign(&applicant, &route).unwrap();
    assert!(matches!(
        authority.authorize_relay_routing(&claim),
        Err(Error::UntrustedEndpoint)
    ));
    // A pre-possession directory row still must not allow a new canonical routing grant.
    let database =
        rusqlite::Connection::open(state.path().join("authority/enrollment.sqlite3")).unwrap();
    database
        .execute(
            "INSERT INTO directory_agreement_keys VALUES (?1, ?2)",
            rusqlite::params![
                binding.new_public_key.id().unwrap(),
                binding.new_agreement_key
            ],
        )
        .unwrap();
    drop(database);
    assert!(matches!(
        authority.authorize_relay_routing(&claim),
        Err(Error::UntrustedEndpoint)
    ));
    assert_eq!(
        verified
            .register(&mut authority, &founder)
            .unwrap()
            .challenge,
        pending.challenge
    );
    let challenge: DirectoryKeyChallenge = pending
        .challenge
        .verify(&authority_key.verifying_key())
        .unwrap();
    assert!(open_for_test(&challenge, 2).is_err());
    let nonce = open_for_test(&challenge, 1).unwrap();
    let response = Signed::sign(
        &applicant,
        &ManagementRequest {
            account: challenge.account,
            actor: challenge.endpoint.clone(),
            operation: challenge.operation,
            change: MembershipOperation::ProveDirectoryKey(DirectoryKeyProof {
                registration: DirectoryAgreementRegistration {
                    endpoint: challenge.endpoint,
                    agreement_key: challenge.agreement_key,
                },
                challenge_id: challenge.challenge_id,
                response: URL_SAFE_NO_PAD.encode(nonce),
            }),
        },
    )
    .unwrap();
    let registered = pending.complete(&mut authority, &response).unwrap();
    assert_eq!(
        pending
            .complete(&mut authority, &response)
            .unwrap()
            .receipts,
        registered.receipts
    );

    let signed = registered
        .authorize_routing(&mut authority, &claim)
        .unwrap();
    let grant: RelayRoutingAuthorization = signed.verify(&authority_key.verifying_key()).unwrap();
    assert_eq!(grant.request, route);
    assert_eq!(grant.role, RelayRoutingRole::Client);
}
