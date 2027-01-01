use ed25519_dalek::SigningKey;
use base64::{engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD}, Engine};
use myterm_server::enrollment::{
    AbortRelayMoveRequest, AccountGenesis, Authority, CommitMoveInput, CredentialMode,
    EnrollmentRequest, Error, ExportNativeMoveInput, ExportNativeMoveRequest, HolderProof, InitializeRelayLocation, IssueCredential,
    ManagementRequest, MembershipOperation, MoveCommit, MoveDestinationPin, MoveExportGrant,
    MoveFinalApproval, MovePrepared, MoveSourceAbort, MoveSourceAuthorization, MoveSourceFence,
    DirectoryKeyChallenge, DirectoryKeyProof, RelayLocation, RelayMoveTicket, RelayRoutingRole, Signed, SigningIdentity,
};
use rand::rngs::OsRng;
use sha2::{Digest, Sha256};
use std::io::Write;
use std::process::{Command, Stdio};

#[path = "support/directory_possession.rs"]
mod directory_possession_fixture;

#[test]
fn provisioned_server_proves_its_directory_key_across_process_restarts() {
    use myterm_server::enrollment::command::EnrollmentPresentation;
    use serde_json::{json, Value};
    use std::os::unix::fs::PermissionsExt;

    let root = tempfile::tempdir().unwrap();
    let server = root.path().join("server");
    let authority_state = root.path().join("authority");
    let founder = SigningKey::generate(&mut OsRng);
    let ordering = SigningKey::generate(&mut OsRng);
    let holder = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &founder,
        &AccountGenesis::new(&founder, &ordering, &mut OsRng),
    )
    .unwrap();
    let account = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority =
        Authority::open(&authority_state, &genesis, account.clone(), &ordering).unwrap();
    let issuance = Signed::sign(
        &founder,
        &IssueCredential {
            account: account.clone(),
            operation: "1".repeat(32),
            creator: SigningIdentity::from_key(&founder),
            holder: SigningIdentity::from_key(&holder),
            mode: CredentialMode::Reusable,
            lifetime_seconds: None,
        },
    )
    .unwrap();
    let credential = authority.issue(&issuance).unwrap();
    let run = |operation: &str, value: Value| {
        let mut child = Command::new(env!("CARGO_BIN_EXE_myterm-server"))
            .args(["enrollment", operation])
            .arg(&server)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        serde_json::to_writer(child.stdin.take().unwrap(), &value).unwrap();
        child.wait_with_output().unwrap()
    };
    let success = |output: std::process::Output| -> Value {
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    };
    let prepared = success(run(
        "prepare-server",
        json!({
            "binding": { "anchor": account, "genesis": genesis },
            "pinnedAnchor": account,
            "credential": credential,
            "name": "Build server",
            "holderSeed": URL_SAFE_NO_PAD.encode(holder.to_bytes()),
        }),
    ));
    let presentation: EnrollmentPresentation =
        serde_json::from_value(prepared["presentation"].clone()).unwrap();
    let operation = "2".repeat(32);
    let registration_input = json!({ "operation": operation });
    let (first, second) = std::thread::scope(|scope| {
        let register = || success(run("directory-key-register", registration_input.clone()));
        let first = scope.spawn(register);
        let second = scope.spawn(register);
        (first.join().unwrap(), second.join().unwrap())
    });
    assert_eq!(first, second);
    let registration: Signed = serde_json::from_value(first).unwrap();
    let key_file = server.join("server-directory-agreement.key");
    let key_mode = key_file.metadata().unwrap().permissions().mode() & 0o777;
    assert_eq!(key_mode, 0o600);
    std::fs::set_permissions(&key_file, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!run("directory-key-register", registration_input.clone())
        .status
        .success());
    std::fs::set_permissions(&key_file, std::fs::Permissions::from_mode(key_mode)).unwrap();
    assert!(matches!(
        authority.begin_directory_key_possession(&registration),
        Err(Error::UntrustedEndpoint)
    ));
    authority
        .redeem(
            &presentation.credential,
            &presentation.request,
            &presentation.possession,
        )
        .unwrap();
    let advance_authority_clock = |floor| {
        rusqlite::Connection::open(authority_state.join("enrollment.sqlite3"))
            .unwrap()
            .execute(
                "UPDATE account SET last_clock = max(last_clock, ?1) WHERE singleton = 1",
                [floor],
            )
            .unwrap();
    };
    let wall_clock = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    // A restored authority can retain a clock floor ahead of the instance's wall clock.
    advance_authority_clock(wall_clock + 60);
    let challenge = authority
        .begin_directory_key_possession(&registration)
        .unwrap();
    assert_eq!(
        success(run("directory-key-register", registration_input)),
        json!(registration)
    );
    let decoded: DirectoryKeyChallenge = challenge.verify(&ordering.verifying_key()).unwrap();
    assert!(!run(
        "directory-key-prove",
        json!({ "operation": "3".repeat(32), "challenge": challenge })
    )
    .status
    .success());
    let wrong_signer = Signed::sign(&founder, &decoded).unwrap();
    assert!(!run(
        "directory-key-prove",
        json!({ "operation": operation, "challenge": wrong_signer })
    )
    .status
    .success());
    let proof_input = json!({ "operation": operation, "challenge": challenge });
    let proof: Signed =
        serde_json::from_value(success(run("directory-key-prove", proof_input.clone()))).unwrap();
    let receipt = authority.manage(&proof).unwrap();

    let unused_operation = "4".repeat(32);
    let unused_registration: Signed = serde_json::from_value(success(run(
        "directory-key-register",
        json!({ "operation": unused_operation }),
    )))
    .unwrap();
    let unused_challenge = authority
        .begin_directory_key_possession(&unused_registration)
        .unwrap();
    let unused_decoded: DirectoryKeyChallenge =
        unused_challenge.verify(&ordering.verifying_key()).unwrap();

    advance_authority_clock(decoded.expires_at.max(unused_decoded.expires_at));
    let retry: Signed =
        serde_json::from_value(success(run("directory-key-prove", proof_input))).unwrap();
    assert_eq!(retry, proof);
    assert_eq!(authority.manage(&retry).unwrap(), receipt);
    let unused_proof: Signed = serde_json::from_value(success(run(
        "directory-key-prove",
        json!({ "operation": unused_operation, "challenge": unused_challenge }),
    )))
    .unwrap();
    assert!(matches!(
        authority.manage(&unused_proof),
        Err(Error::InvalidArtifact)
    ));
}

#[test]
fn first_relay_location_requires_founder_consent_and_cannot_be_replaced() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("authority");
    let founder = SigningKey::generate(&mut OsRng);
    let signer = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &founder,
        &AccountGenesis::new(&founder, &signer, &mut OsRng),
    )
    .unwrap();
    let anchor = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority = Authority::open(&directory, &genesis, anchor.clone(), &signer).unwrap();
    assert!(authority.relay_location().unwrap().is_none());

    let mut selection = InitializeRelayLocation {
        account: anchor.clone(),
        relay_origin: "https://relay.example.com".into(),
        relay_account_id: "e5c488c8-090c-4e9d-aedd-65c1ad59fba9".into(),
    };
    let unauthenticated = Signed::sign(&signer, &selection).unwrap();
    assert!(authority
        .initialize_relay_location(&unauthenticated)
        .is_err());
    selection.relay_origin.push_str("/unexpected");
    let invalid = Signed::sign(&founder, &selection).unwrap();
    assert!(authority.initialize_relay_location(&invalid).is_err());
    selection.relay_origin = "https://relay.example.com".into();

    let request = Signed::sign(&founder, &selection).unwrap();
    let receipt = authority.initialize_relay_location(&request).unwrap();
    let location: RelayLocation = receipt.verify(&signer.verifying_key()).unwrap();
    assert_eq!(location.account, anchor);
    assert_eq!(location.sequence, 0);
    assert_eq!(location.previous, anchor);
    assert_eq!(location.relay_origin, selection.relay_origin);
    assert_eq!(location.relay_account_id, selection.relay_account_id);
    drop(authority);

    let mut restarted = Authority::open(&directory, &genesis, anchor, &signer).unwrap();
    assert_eq!(restarted.relay_location().unwrap(), Some(receipt.clone()));
    assert_eq!(
        restarted.initialize_relay_location(&request).unwrap(),
        receipt
    );
    selection.relay_origin = "https://other.example.com".into();
    let conflicting = Signed::sign(&founder, &selection).unwrap();
    assert!(restarted.initialize_relay_location(&conflicting).is_err());
    assert_eq!(restarted.relay_location().unwrap(), Some(receipt.clone()));

    let destination = SigningKey::generate(&mut OsRng);
    let pin = MoveDestinationPin {
        origin: "https://destination.example.com".into(),
        relay_account_id: "eca6efbb-a4af-40a5-af20-8c34896149be".into(),
        signing_key: SigningIdentity::from_key(&destination),
        request_id: "a".repeat(64),
        required_features: vec![
            "opaque-account-state-v1".into(),
            "pending-operation-inbox-v1".into(),
        ],
    };
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap();
    let mut ticket = RelayMoveTicket {
        account: location.account,
        destination_account_id: pin.relay_account_id.clone(),
        destination_origin: pin.origin.clone(),
        expires_at: i64::try_from(now.as_millis()).unwrap() + 60_000,
        previous: receipt.digest::<RelayLocation>().unwrap(),
        request_id: pin.request_id.clone(),
        required_features: pin.required_features.clone(),
        signing_key: pin.signing_key.clone(),
        source_origin: location.relay_origin,
        transfer_key: "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU".into(),
        transfer_suite: "HPKE-P256-HKDF-SHA256-AES-256-GCM".into(),
    };
    let signed_ticket = Signed::sign(&destination, &ticket).unwrap();
    assert_eq!(
        restarted
            .verify_relay_move_ticket(&signed_ticket, &pin)
            .unwrap(),
        ticket
    );
    let other_relay = Signed::sign(&signer, &ticket).unwrap();
    assert!(restarted
        .verify_relay_move_ticket(&other_relay, &pin)
        .is_err());
    ticket.required_features.pop();
    let downgraded = Signed::sign(&destination, &ticket).unwrap();
    assert!(restarted
        .verify_relay_move_ticket(&downgraded, &pin)
        .is_err());

    let issuer = SigningIdentity::from_key(&founder);
    let ticket_digest = signed_ticket.digest::<RelayMoveTicket>().unwrap();
    let grant = MoveExportGrant {
        account: ticket.account.clone(),
        challenge: "A".repeat(43),
        expires_at: ticket.expires_at,
        issuer_endpoint_id: issuer.id().unwrap(),
        previous: ticket.previous.clone(),
        request_id: ticket.request_id.clone(),
        source_account_id: selection.relay_account_id,
        source_origin: ticket.source_origin,
        ticket_digest: ticket_digest.clone(),
    };
    let wrong_signer = Signed::sign(&destination, &grant).unwrap();
    assert!(restarted
        .authorize_relay_move_source(&signed_ticket, &pin, &issuer, &wrong_signer)
        .is_err());
    let signed_grant = Signed::sign(&founder, &grant).unwrap();
    let authorization = restarted
        .authorize_relay_move_source(&signed_ticket, &pin, &issuer, &signed_grant)
        .unwrap();
    assert_eq!(
        restarted
            .authorize_relay_move_source(&signed_ticket, &pin, &issuer, &signed_grant)
            .unwrap(),
        authorization
    );
    let abort = Signed::sign(
        &founder,
        &AbortRelayMoveRequest {
            account: ticket.account.clone(),
            actor: issuer.clone(),
            request_id: ticket.request_id,
            ticket_digest,
        },
    )
    .unwrap();
    let aborted = restarted.abort_relay_move_source(&abort).unwrap();
    let verified: MoveSourceAbort = aborted.verify(&signer.verifying_key()).unwrap();
    assert_eq!(verified.source_account_id, grant.source_account_id);
    assert_eq!(verified.ticket_digest, grant.ticket_digest);
    drop(restarted);
    let mut reopened = Authority::open(&directory, &genesis, ticket.account, &signer).unwrap();
    assert_eq!(reopened.abort_relay_move_source(&abort).unwrap(), aborted);
    assert!(reopened
        .authorize_relay_move_source(&signed_ticket, &pin, &issuer, &signed_grant)
        .is_err());

    let mut pin = pin;
    pin.request_id = "b".repeat(64);
    let mut ticket: RelayMoveTicket = signed_ticket.verify(&destination.verifying_key()).unwrap();
    ticket.request_id = pin.request_id.clone();
    let agreement_key = ticket.transfer_key.clone();
    let directory_key = myterm_server::enrollment::DirectoryAgreementRegistration {
        endpoint: issuer.clone(), agreement_key: agreement_key.clone(),
    };
    let proposal = Signed::sign(&founder, &ManagementRequest {
        account: ticket.account.clone(), operation: "3".repeat(32), actor: issuer.clone(),
        change: MembershipOperation::RegisterDirectoryKey(directory_key.clone()),
    }).unwrap();
    let challenge: DirectoryKeyChallenge = reopened.begin_directory_key_possession(&proposal)
        .unwrap().verify(&signer.verifying_key()).unwrap();
    let nonce = directory_possession_fixture::open_for_test(&challenge, 1).unwrap();
    let proof = Signed::sign(&founder, &ManagementRequest {
        account: ticket.account.clone(), operation: challenge.operation, actor: issuer.clone(),
        change: MembershipOperation::ProveDirectoryKey(DirectoryKeyProof {
            registration: directory_key, challenge_id: challenge.challenge_id,
            response: URL_SAFE_NO_PAD.encode(nonce),
        }),
    }).unwrap();
    let registration = reopened.manage(&proof).unwrap();
    let mut recipients = b"myterm-account-v1:directory-recipients\0".to_vec();
    recipients.extend(serde_json::to_vec(&serde_json::json!([{"agreementKey":agreement_key,"endpointId":issuer.id().unwrap()}])).unwrap());
    let recipients_digest = hex::encode(Sha256::digest(recipients));
    let opaque_directory = b"encrypted fixture directory bytes";
    let directory_epoch = reopened.issue_directory_epoch(&Signed::sign(&founder, &myterm_server::enrollment::DirectoryEpochProposal {
        account: ticket.account.clone(), actor: issuer.clone(), expected_epoch: 0, membership_sequence: 1,
        membership_head: registration.digest::<myterm_server::enrollment::MembershipEvent>().unwrap(),
        recipients_digest: recipients_digest.clone(), snapshot_digest: hex::encode(Sha256::digest(opaque_directory)),
    }).unwrap()).unwrap();
    let signed_ticket = Signed::sign(&destination, &ticket).unwrap();
    let mut grant = grant;
    grant.request_id = pin.request_id.clone();
    grant.ticket_digest = signed_ticket.digest::<RelayMoveTicket>().unwrap();
    let signed_grant = Signed::sign(&founder, &grant).unwrap();
    let auth = reopened
        .authorize_relay_move_source(&signed_ticket, &pin, &issuer, &signed_grant)
        .unwrap();
    let auth_value: MoveSourceAuthorization = auth.verify(&signer.verifying_key()).unwrap();
    let source_key = SigningKey::generate(&mut OsRng);
    let fence = Signed::sign(
        &source_key,
        &MoveSourceFence {
            account: ticket.account.clone(),
            authorization_digest: auth.digest::<MoveSourceAuthorization>().unwrap(),
            pending_operations: 3,
            previous: ticket.previous.clone(),
            request_id: pin.request_id.clone(),
            source_account_id: grant.source_account_id,
            source_origin: ticket.source_origin.clone(),
            state_revision: 12,
            ticket_digest: grant.ticket_digest.clone(),
        },
    )
    .unwrap();
    let fence_digest = fence.digest::<MoveSourceFence>().unwrap();
    let export_request = Signed::sign(&founder, &ExportNativeMoveRequest {
        account: ticket.account.clone(), actor: issuer.clone(), fence_digest: fence_digest.clone(),
        request_id: pin.request_id.clone(), source_signing_key: SigningIdentity::from_key(&source_key),
        ticket_digest: grant.ticket_digest.clone(),
    }).unwrap();
    let exported = reopened.export_native_move_sections(ExportNativeMoveInput {
        ticket: signed_ticket.clone(), destination: pin.clone(), source_fence: fence.clone(), request: export_request.clone(),
    }).unwrap();
    assert_eq!(serde_json::from_str::<serde_json::Value>(&exported.membership).unwrap(), serde_json::json!({"records":[genesis,registration],"version":1}));
    assert_eq!(exported.enrollment_allocations, "{\"records\":[],\"version\":1}");
    assert_eq!(serde_json::from_str::<serde_json::Value>(&exported.relay_configuration).unwrap(),
        serde_json::json!({"records":[{"requiredFeatures":pin.required_features}],"version":1}));
    let publication = serde_json::to_vec(&serde_json::json!({"receipt":directory_epoch,"snapshot":STANDARD.encode(opaque_directory)})).unwrap();
    let directory_section = serde_json::to_string(&serde_json::json!({"records":[{"ciphertext":URL_SAFE_NO_PAD.encode(publication),"epoch":1}],"version":1})).unwrap();
    use myterm_server::enrollment::{MoveActivation, MoveActivationRequest, MoveInstallation, MoveInstallationInput, MoveInstallationRequest, MoveInstallationSection};
    let sections: Vec<_> = [
        ("currentState", "fixture current state"), ("directory", &directory_section), ("enrollmentAllocations", &exported.enrollment_allocations),
        ("inboxAcknowledgements", "fixture acknowledgments"), ("membership", &exported.membership),
        ("pendingOperations", "fixture pending"), ("relayConfiguration", &exported.relay_configuration), ("routingProjection", "fixture routing"),
    ].into_iter().map(|(kind, section)| MoveInstallationSection { kind: kind.into(), plaintext_digest: hex::encode(Sha256::digest(section.as_bytes())) }).collect();
    let mut stream = b"myterm-account-v1:relay-move-installation-sections\0".to_vec();
    stream.extend(serde_json::to_vec(&sections).unwrap());
    let directory_digest = directory_epoch.digest::<myterm_server::enrollment::DirectoryEpochReceipt>().unwrap();
    let snapshot_digest = hex::encode(Sha256::digest(stream));
    let manifest_digest = "4".repeat(64);
    let prepared = Signed::sign(
        &destination,
        &MovePrepared {
            account: ticket.account.clone(),
            authorization_digest: auth.digest::<MoveSourceAuthorization>().unwrap(),
            destination_account_id: pin.relay_account_id.clone(),
            destination_origin: pin.origin.clone(),
            directory_receipt_digest: directory_digest.clone(),
            expires_at: ticket.expires_at,
            fence_digest: fence_digest.clone(),
            manifest_digest: manifest_digest.clone(),
            membership_head: auth_value.membership_head,
            membership_sequence: auth_value.membership_sequence,
            previous: ticket.previous.clone(),
            request_id: pin.request_id.clone(),
            snapshot_digest: snapshot_digest.clone(),
            ticket_digest: grant.ticket_digest.clone(),
        },
    )
    .unwrap();
    let mut approval = MoveFinalApproval {
        account: ticket.account.clone(),
        actor: issuer.clone(),
        fence_digest,
        manifest_digest: "5".repeat(64),
        prepared_digest: prepared.digest::<MovePrepared>().unwrap(),
        previous: ticket.previous.clone(),
        request_id: pin.request_id.clone(),
        source_signing_key: SigningIdentity::from_key(&source_key),
        ticket_digest: grant.ticket_digest.clone(),
    };
    let input = |approval: Signed| CommitMoveInput {
        ticket: signed_ticket.clone(),
        destination: pin.clone(),
        source_fence: fence.clone(),
        prepared: prepared.clone(),
        approval,
    };
    assert!(reopened
        .commit_relay_move(input(Signed::sign(&founder, &approval).unwrap()))
        .is_err());
    assert_eq!(reopened.relay_location().unwrap(), Some(receipt.clone()));
    approval.manifest_digest = manifest_digest;
    let approved = Signed::sign(&founder, &approval).unwrap();
    let mut wrong_directory: MovePrepared = prepared.verify(&destination.verifying_key()).unwrap();
    wrong_directory.directory_receipt_digest = "d".repeat(64);
    let wrong_directory = Signed::sign(&destination, &wrong_directory).unwrap();
    let mut wrong_approval: MoveFinalApproval = approved.verify(&founder.verifying_key()).unwrap();
    wrong_approval.prepared_digest = wrong_directory.digest::<MovePrepared>().unwrap();
    let mut wrong_input = input(Signed::sign(&founder, &wrong_approval).unwrap());
    wrong_input.prepared = wrong_directory;
    assert!(reopened.commit_relay_move(wrong_input).is_err());
    assert_eq!(reopened.relay_location().unwrap(), Some(receipt));
    let committed = reopened.commit_relay_move(input(approved.clone())).unwrap();
    assert!(reopened.export_native_move_sections(ExportNativeMoveInput {
        ticket: signed_ticket.clone(), destination: pin.clone(), source_fence: fence.clone(), request: export_request,
    }).is_err());
    let move_record: MoveCommit = committed.verify(&signer.verifying_key()).unwrap();
    assert_eq!(move_record.directory_receipt_digest, directory_digest);
    assert_eq!(move_record.snapshot_digest, snapshot_digest);
    let selected: RelayLocation = move_record
        .location
        .verify(&signer.verifying_key())
        .unwrap();
    assert_eq!(selected.sequence, 1);
    assert_eq!(selected.relay_origin, pin.origin);
    assert_eq!(
        reopened.relay_location().unwrap(),
        Some(move_record.location.clone())
    );
    let later_holder = SigningKey::generate(&mut OsRng);
    let issued = reopened.issue(&Signed::sign(&founder, &IssueCredential {
        account: ticket.account.clone(), operation: "4".repeat(32), creator: issuer.clone(),
        holder: SigningIdentity::from_key(&later_holder), mode: CredentialMode::Reusable, lifetime_seconds: None,
    }).unwrap()).unwrap();
    let later_server = SigningKey::generate(&mut OsRng);
    let endpoint = SigningIdentity::from_key(&later_server);
    let enrollment = EnrollmentRequest::new(ticket.account.clone(), &issued, &signer.verifying_key(),
        &later_server, "Recovery fixture server".into(), false).unwrap();
    let enrollment = Signed::sign(&later_server, &enrollment).unwrap();
    let possession = Signed::sign(&later_holder, &HolderProof::new(&enrollment).unwrap()).unwrap();
    reopened.redeem(&issued, &enrollment, &possession).unwrap();
    let routing_request = |nonce| Signed::sign(&later_server, &myterm_server::enrollment::RelayRoutingRequest {
        account: ticket.account.clone(), relay_origin: pin.origin.clone(), relay_account_id: pin.relay_account_id.clone(),
        endpoint: endpoint.clone(), challenge: URL_SAFE_NO_PAD.encode([nonce; 32]),
    }).unwrap();
    let routing = reopened.authorize_relay_routing(&routing_request(1)).unwrap();
    let routing: myterm_server::enrollment::RelayRoutingAuthorization = routing.verify(&signer.verifying_key()).unwrap();
    assert!(routing.membership_sequence > move_record.membership_sequence);
    let removal = reopened.manage(&Signed::sign(&founder, &ManagementRequest {
        account: ticket.account.clone(), operation: "5".repeat(32), actor: issuer.clone(),
        change: MembershipOperation::RemoveIdentity(endpoint.clone()),
    }).unwrap()).unwrap();
    assert!(matches!(reopened.authorize_relay_routing(&routing_request(2)), Err(Error::UntrustedEndpoint)));
    let removed: myterm_server::enrollment::MembershipEvent = removal.verify(&signer.verifying_key()).unwrap();
    let latest_epoch = reopened.issue_directory_epoch(&Signed::sign(&founder, &myterm_server::enrollment::DirectoryEpochProposal {
        account: ticket.account.clone(), actor: issuer.clone(), expected_epoch: 1, membership_sequence: removed.sequence,
        membership_head: removal.digest::<myterm_server::enrollment::MembershipEvent>().unwrap(),
        recipients_digest,
        snapshot_digest: hex::encode(Sha256::digest(b"newer encrypted fixture directory")),
    }).unwrap()).unwrap();
    drop(reopened);
    let mut reopened = Authority::open(&directory, &genesis, ticket.account.clone(), &signer).unwrap();
    let expires_at = i64::try_from(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis()).unwrap() + 30_000;
    let proof = MoveInstallation { account: ticket.account.clone(), challenge: "A".repeat(43), commit_digest: committed.digest::<MoveCommit>().unwrap(),
        destination_account_id: pin.relay_account_id.clone(), destination_origin: pin.origin.clone(), expires_at,
        membership_head: move_record.membership_head.clone(), membership_sequence: move_record.membership_sequence, sections };
    let move_activation = MoveActivation { account: proof.account.clone(), challenge: "A".repeat(43), commit_digest: proof.commit_digest.clone(),
        inbox_generation: None,
        destination_account_id: pin.relay_account_id.clone(), destination_origin: pin.origin.clone(),
        directory_receipt_digest: directory_digest.clone(), expires_at,
        location_digest: move_record.location.digest::<RelayLocation>().unwrap(), membership_head: proof.membership_head.clone(),
        membership_sequence: proof.membership_sequence, snapshot_digest: snapshot_digest.clone() };
    let activation_request = Signed::sign(&founder, &MoveActivationRequest { actor: issuer.clone(), proof: move_activation.clone() }).unwrap();
    assert!(reopened.issue_move_activation(&activation_request, &committed).is_err());
    let install_request = Signed::sign(&founder, &MoveInstallationRequest { actor: issuer.clone(), proof: proof.clone() }).unwrap();
    let mut altered = proof.clone();
    altered.sections[0].plaintext_digest = "7".repeat(64);
    let altered_request = Signed::sign(&founder, &MoveInstallationRequest { actor: issuer.clone(), proof: altered }).unwrap();
    let install = |request| MoveInstallationInput { commit: committed.clone(), directory_section: directory_section.clone(),
        request, ticket: signed_ticket.clone() };
    assert!(reopened.issue_move_installation(install(altered_request)).is_err());
    let receipt = reopened.issue_move_installation(install(install_request)).unwrap();
    assert_eq!(receipt.verify::<MoveInstallation>(&signer.verifying_key()).unwrap(), proof);
    let mut wrong_activation = move_activation.clone();
    wrong_activation.snapshot_digest = "e".repeat(64);
    let request = Signed::sign(&founder, &MoveActivationRequest { actor: issuer.clone(), proof: wrong_activation }).unwrap();
    assert!(reopened.issue_move_activation(&request, &committed).is_err());
    let mut wrong_activation = move_activation.clone();
    wrong_activation.directory_receipt_digest = "e".repeat(64);
    let request = Signed::sign(&founder, &MoveActivationRequest { actor: issuer.clone(), proof: wrong_activation }).unwrap();
    assert!(reopened.issue_move_activation(&request, &committed).is_err());
    let activated = reopened.issue_move_activation(&activation_request, &committed).unwrap();
    assert_eq!(activated.verify::<MoveActivation>(&signer.verifying_key()).unwrap(), move_activation);
    assert_eq!(reopened.directory_epoch().unwrap(), Some(latest_epoch));
    assert!(matches!(reopened.authorize_relay_routing(&routing_request(3)), Err(Error::UntrustedEndpoint)));
    assert_eq!(
        reopened.commit_relay_move(input(approved)).unwrap(),
        committed
    );
    assert!(reopened
        .abort_relay_move_source(
            &Signed::sign(
                &founder,
                &AbortRelayMoveRequest {
                    account: ticket.account,
                    actor: issuer,
                    request_id: pin.request_id.clone(),
                    ticket_digest: grant.ticket_digest,
                }
            )
            .unwrap()
        )
        .is_err());
}

#[test]
fn credential_repair_checks_the_saved_authority_without_replacing_its_missing_key() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("instance");
    let command = |operation: &str| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_myterm-server"));
        command.arg("enrollment").arg(operation).arg(&state);
        command
    };
    let identity = command("authority-identity").output().unwrap();
    assert!(identity.status.success());
    let signer = SigningKey::generate(&mut OsRng);
    let mut genesis = AccountGenesis::new(&signer, &SigningKey::generate(&mut OsRng), &mut OsRng);
    genesis.authority = serde_json::from_slice(&identity.stdout).unwrap();
    let genesis = Signed::sign(&signer, &genesis).unwrap();
    let anchor = AccountGenesis::anchor(&genesis).unwrap();
    let binding =
        serde_json::to_vec(&serde_json::json!({ "anchor": anchor, "genesis": genesis })).unwrap();
    let mut configure = command("configure-authority")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    configure.stdin.take().unwrap().write_all(&binding).unwrap();
    assert!(configure.wait_with_output().unwrap().status.success());

    let accessible = command("key-access").output().unwrap();
    assert!(accessible.status.success());
    assert!(accessible.stdout.is_empty());
    let key = state.join("authority-signing.key");
    std::fs::remove_file(&key).unwrap();
    let missing = command("key-access").output().unwrap();
    assert!(!missing.status.success());
    assert!(missing.stdout.is_empty());
    assert!(!key.exists());
    let still_bound = command("account-binding").output().unwrap();
    assert!(still_bound.status.success());
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&still_bound.stdout).unwrap(),
        serde_json::from_slice::<serde_json::Value>(&binding).unwrap()
    );
}

#[test]
fn single_use_redemption_is_bound_to_one_identity_and_retries_after_restart() {
    let path = tempfile::tempdir().unwrap();
    let directory = path.path().join("authority");
    let first_client = SigningKey::generate(&mut OsRng);
    let authority_signer = SigningKey::generate(&mut OsRng);
    let holder = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &first_client,
        &AccountGenesis::new(&first_client, &authority_signer, &mut OsRng),
    )
    .unwrap();
    let account = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority =
        Authority::open(&directory, &genesis, account.clone(), &authority_signer).unwrap();
    let request = Signed::sign(
        &first_client,
        &IssueCredential {
            account: account.clone(),
            operation: "0123456789abcdef0123456789abcdef".into(),
            creator: SigningIdentity::from_key(&first_client),
            holder: SigningIdentity::from_key(&holder),
            mode: CredentialMode::SingleUse,
            lifetime_seconds: None,
        },
    )
    .unwrap();
    let credential = authority.issue(&request).unwrap();

    assert_eq!(authority.issue(&request).unwrap(), credential);
    drop(authority);

    let presentations: Vec<_> = (0..12)
        .map(|_| {
            let server = SigningKey::generate(&mut OsRng);
            let enrollment = EnrollmentRequest::new(
                account.clone(),
                &credential,
                &authority_signer.verifying_key(),
                &server,
                "Build server".into(),
                false,
            )
            .unwrap();
            let signed = Signed::sign(&server, &enrollment).unwrap();
            let possession = Signed::sign(&holder, &HolderProof::new(&signed).unwrap()).unwrap();
            (signed, possession)
        })
        .collect();
    let barrier = std::sync::Barrier::new(presentations.len());
    let results = std::thread::scope(|scope| {
        let contenders: Vec<_> = presentations
            .iter()
            .map(|(signed, possession)| {
                let credential = &credential;
                let directory = &directory;
                let genesis = &genesis;
                let signer = &authority_signer;
                let account = &account;
                let barrier = &barrier;
                scope.spawn(move || {
                    let authority = Authority::open(directory, genesis, account.clone(), signer);
                    barrier.wait();
                    authority?.redeem(credential, signed, possession)
                })
            })
            .collect();
        contenders
            .into_iter()
            .map(|thread| thread.join().unwrap())
            .collect::<Vec<_>>()
    });
    let mut restarted = Authority::open(&directory, &genesis, account, &authority_signer).unwrap();
    let mut winner_count = 0;
    for ((signed, possession), result) in presentations.iter().zip(results) {
        match result {
            Ok(receipt) => {
                winner_count += 1;
                assert_eq!(
                    restarted.redeem(&credential, signed, possession).unwrap(),
                    receipt
                );
            }
            Err(Error::CredentialConsumed) => {}
            Err(error) => panic!("Unexpected enrollment result: {error:?}"),
        }
    }
    assert_eq!(winner_count, 1);
    assert_eq!(restarted.events_after(0).unwrap().len(), 2);
}

#[test]
fn fresh_approval_consumes_a_single_use_credential_and_records_the_retry() {
    let path = tempfile::tempdir().unwrap();
    let directory = path.path().join("authority");
    let first_client = SigningKey::generate(&mut OsRng);
    let authority_signer = SigningKey::generate(&mut OsRng);
    let holder = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &first_client,
        &AccountGenesis::new(&first_client, &authority_signer, &mut OsRng),
    )
    .unwrap();
    let account = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority =
        Authority::open(&directory, &genesis, account.clone(), &authority_signer).unwrap();
    let client = SigningIdentity::from_key(&first_client);
    let issued = Signed::sign(
        &first_client,
        &IssueCredential {
            account: account.clone(),
            operation: "1".repeat(32),
            creator: client.clone(),
            holder: SigningIdentity::from_key(&holder),
            mode: CredentialMode::SingleUse,
            lifetime_seconds: None,
        },
    )
    .unwrap();
    let credential = authority.issue(&issued).unwrap();
    let create_enrollment = || {
        let server = SigningKey::generate(&mut OsRng);
        let request = EnrollmentRequest::new(
            account.clone(),
            &credential,
            &authority_signer.verifying_key(),
            &server,
            "Build server".into(),
            false,
        )
        .unwrap();
        Signed::sign(&server, &request).unwrap()
    };
    let approval = |operation: String, enrollment: Signed| {
        Signed::sign(
            &first_client,
            &ManagementRequest {
                account: account.clone(),
                operation,
                actor: client.clone(),
                change: MembershipOperation::FreshApprove(enrollment),
            },
        )
        .unwrap()
    };
    let enrolled = create_enrollment();
    let receipt = authority
        .manage(&approval("2".repeat(32), enrolled.clone()))
        .unwrap();
    assert_eq!(
        authority
            .manage(&approval("3".repeat(32), enrolled))
            .unwrap(),
        receipt
    );
    assert!(matches!(
        authority.manage(&approval("3".repeat(32), create_enrollment())),
        Err(Error::IdentityConflict)
    ));
    assert!(matches!(
        authority.manage(&approval("4".repeat(32), create_enrollment())),
        Err(Error::CredentialConsumed)
    ));
}

#[test]
fn saturated_deployment_can_be_revoked_and_another_deployment_can_enroll() {
    use myterm_server::enrollment::MembershipEvent;
    let started = std::time::Instant::now(); // not-a-wait: only printed
    let path = tempfile::tempdir().unwrap();
    let directory = path.path().join("authority");
    let first_client = SigningKey::generate(&mut OsRng);
    let authority_signer = SigningKey::generate(&mut OsRng);
    let holder = SigningKey::generate(&mut OsRng);
    let replacement_holder = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &first_client,
        &AccountGenesis::new(&first_client, &authority_signer, &mut OsRng),
    )
    .unwrap();
    let account = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority =
        Authority::open(&directory, &genesis, account.clone(), &authority_signer).unwrap();
    let owner = SigningIdentity::from_key(&first_client);
    let issue = |holder: &SigningKey, operation: &str| {
        Signed::sign(
            &first_client,
            &IssueCredential {
                account: account.clone(),
                operation: operation.into(),
                creator: owner.clone(),
                holder: SigningIdentity::from_key(holder),
                mode: CredentialMode::Reusable,
                lifetime_seconds: None,
            },
        )
        .unwrap()
    };
    let credential = authority
        .issue(&issue(&holder, "10000000000000000000000000000000"))
        .unwrap();
    let make_presentation = |issuer, holder: &SigningKey| {
        let server = SigningKey::generate(&mut OsRng);
        let request = EnrollmentRequest::new(
            account.clone(),
            issuer,
            &authority_signer.verifying_key(),
            &server,
            "Build server".into(),
            false,
        )
        .unwrap();
        let signed = Signed::sign(&server, &request).unwrap();
        let possession = Signed::sign(holder, &HolderProof::new(&signed).unwrap()).unwrap();
        (request, signed, possession)
    };
    let first = make_presentation(&credential, &holder);
    let initial_receipt = authority.redeem(&credential, &first.1, &first.2).unwrap();
    for _ in 1..360 {
        let (_, signed, possession) = make_presentation(&credential, &holder);
        authority.redeem(&credential, &signed, &possession).unwrap();
    }
    let rejected = make_presentation(&credential, &holder);
    assert!(matches!(
        authority.redeem(&credential, &rejected.1, &rejected.2),
        Err(Error::AdmissionLimited)
    ));
    assert_eq!(
        authority.redeem(&credential, &first.1, &first.2).unwrap(),
        initial_receipt
    );
    let management = |operation: &str, change| {
        Signed::sign(
            &first_client,
            &ManagementRequest {
                account: account.clone(),
                operation: operation.into(),
                actor: owner.clone(),
                change,
            },
        )
        .unwrap()
    };
    authority
        .manage(&management(
            "10000000000000000000000000000001",
            MembershipOperation::RevokeCredential(first.0.credential),
        ))
        .unwrap();
    assert!(matches!(
        authority.redeem(&credential, &rejected.1, &rejected.2),
        Err(Error::FreshApprovalRequired)
    ));
    authority
        .manage(&management(
            "10000000000000000000000000000002",
            MembershipOperation::RemoveIdentity(first.0.server),
        ))
        .unwrap();
    assert!(matches!(
        authority.redeem(&credential, &first.1, &first.2),
        Err(Error::IdentityRemoved)
    ));
    let replacement = authority
        .issue(&issue(
            &replacement_holder,
            "10000000000000000000000000000003",
        ))
        .unwrap();
    let (_, signed, possession) = make_presentation(&replacement, &replacement_holder);
    let admitted = authority
        .redeem(&replacement, &signed, &possession)
        .unwrap();
    let event: MembershipEvent = admitted.verify(&authority_signer.verifying_key()).unwrap();
    assert_eq!(event.sequence, 365);
    assert_eq!(authority.events_after(0).unwrap().len(), 128);
    let bytes = std::fs::metadata(directory.join("enrollment.sqlite3"))
        .unwrap()
        .len();
    println!(
        "360 admissions, subsequent denial, revocation/removal and replacement admission: {:?}, SQLite bytes {bytes}",
        started.elapsed() // not-a-wait: only printed
    );
}
