use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::SigningKey;
use myterm_server::enrollment::{
    approved_client_pin, command::EnrollmentPresentation, AccountGenesis, Authority,
    ClientApprovalProof, CredentialMode, Error, InitializeRelayLocation, IssueCredential,
    ManagementRequest, MembershipOperation, RelayRoutingAuthorization, RelayRoutingRequest, Signed,
    SigningIdentity,
};
use rand::rngs::OsRng;
use serde_json::{json, Value};
use std::io::Write;
use std::path::Path;
use std::process::{Command, Output, Stdio};

#[test]
fn provisioned_server_signs_the_route_request_with_its_own_key_and_selected_location() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("server");
    let founder = SigningKey::generate(&mut OsRng);
    let signer = SigningKey::generate(&mut OsRng);
    let delegate = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &founder,
        &AccountGenesis::new(&founder, &signer, &mut OsRng),
    )
    .unwrap();
    let anchor = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority = Authority::open(
        &root.path().join("authority"),
        &genesis,
        anchor.clone(),
        &signer,
    )
    .unwrap();
    let credential = authority
        .issue(
            &Signed::sign(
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
            .unwrap(),
        )
        .unwrap();
    let prepared = successful(run(
        &directory,
        "prepare-server",
        json!({
            "binding": { "anchor": anchor, "genesis": genesis },
            "pinnedAnchor": anchor,
            "credential": credential,
            "name": "Private display name",
            "holderSeed": URL_SAFE_NO_PAD.encode(delegate.to_bytes()),
        }),
    ));
    let endpoint: SigningIdentity = serde_json::from_value(prepared["server"].clone()).unwrap();
    let presentation: EnrollmentPresentation =
        serde_json::from_value(prepared["presentation"].clone()).unwrap();
    let challenge = URL_SAFE_NO_PAD.encode([9; 32]);
    let input = json!({ "challenge": challenge });
    assert!(!run(&directory, "relay-routing-request", input.clone())
        .status
        .success());

    let relay_account_id = "4462994a-0c55-46e9-a233-4f655faafd07";
    let relay_origin = "https://relay.example.com";
    let selected = Signed::sign(
        &founder,
        &InitializeRelayLocation {
            account: anchor.clone(),
            relay_origin: relay_origin.into(),
            relay_account_id: relay_account_id.into(),
        },
    )
    .unwrap();
    let location = authority.initialize_relay_location(&selected).unwrap();
    successful(run(&directory, "relay-location", json!(location)));

    let envelope: Signed =
        serde_json::from_value(successful(run(&directory, "relay-routing-request", input)))
            .unwrap();
    let request: RelayRoutingRequest = envelope.verify(&endpoint.key().unwrap()).unwrap();
    assert_eq!(request.account, anchor);
    assert_eq!(request.endpoint, endpoint);
    assert_eq!(request.challenge, challenge);
    assert_eq!(request.relay_origin, relay_origin);
    assert_eq!(request.relay_account_id, relay_account_id);
    assert!(matches!(
        authority.authorize_relay_routing(&envelope),
        Err(Error::UntrustedEndpoint)
    ));

    authority
        .redeem(
            &presentation.credential,
            &presentation.request,
            &presentation.possession,
        )
        .unwrap();
    let receipt = authority.authorize_relay_routing(&envelope).unwrap();
    let grant: RelayRoutingAuthorization = receipt.verify(&signer.verifying_key()).unwrap();
    assert_eq!(grant.request, request);

    let founder_identity = SigningIdentity::from_key(&founder);
    let founder_id: [u8; 32] = hex::decode(founder_identity.id().unwrap())
        .unwrap()
        .try_into()
        .unwrap();
    let first_page = authority.events_after(0).unwrap();
    assert!(first_page.len() >= 2);
    successful(run(
        &directory,
        "relay-membership",
        json!({"authorization": receipt, "events": &first_page[..1]}),
    ));
    assert_eq!(approved_client_pin(&directory, &founder_id).unwrap(), None);
    successful(run(
        &directory,
        "relay-membership",
        json!({"authorization": receipt, "events": &first_page[1..]}),
    ));
    assert_eq!(
        approved_client_pin(&directory, &founder_id).unwrap(),
        Some(founder.verifying_key().to_bytes())
    );

    let client = SigningKey::generate(&mut OsRng);
    let client_identity = SigningIdentity::from_key(&client);
    let client_id: [u8; 32] = hex::decode(client_identity.id().unwrap())
        .unwrap()
        .try_into()
        .unwrap();
    let expires_at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
        + 60;
    let approval = Signed::sign(
        &client,
        &ClientApprovalProof {
            account: anchor.clone(),
            applicant: client_identity.clone(),
            approver: founder_identity.clone(),
            transcript_digest: "b".repeat(64),
            expires_at,
        },
    )
    .unwrap();
    let approved = authority
        .manage(
            &Signed::sign(
                &founder,
                &ManagementRequest {
                    account: anchor.clone(),
                    operation: "2".repeat(32),
                    actor: founder_identity.clone(),
                    change: MembershipOperation::ApproveClient(approval),
                },
            )
            .unwrap(),
        )
        .unwrap();
    let new_grant = authority.authorize_relay_routing(&envelope).unwrap();
    successful(run(
        &directory,
        "relay-membership",
        json!({"authorization": new_grant, "events": [approved]}),
    ));
    assert_eq!(
        approved_client_pin(&directory, &client_id).unwrap(),
        Some(client.verifying_key().to_bytes())
    );

    let removed = authority
        .manage(
            &Signed::sign(
                &founder,
                &ManagementRequest {
                    account: anchor,
                    operation: "3".repeat(32),
                    actor: founder_identity,
                    change: MembershipOperation::RemoveIdentity(client_identity),
                },
            )
            .unwrap(),
        )
        .unwrap();
    let final_grant = authority.authorize_relay_routing(&envelope).unwrap();
    successful(run(
        &directory,
        "relay-membership",
        json!({"authorization": final_grant, "events": [removed]}),
    ));
    assert_eq!(approved_client_pin(&directory, &client_id).unwrap(), None);
    assert!(!run(
        &directory,
        "relay-membership",
        json!({"authorization": new_grant, "events": []})
    )
    .status
    .success());
}

fn run(directory: &Path, operation: &str, input: Value) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_myterm-server"))
        .arg("enrollment")
        .arg(operation)
        .arg(directory)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(&serde_json::to_vec(&input).unwrap())
        .unwrap();
    child.wait_with_output().unwrap()
}

fn successful(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}
