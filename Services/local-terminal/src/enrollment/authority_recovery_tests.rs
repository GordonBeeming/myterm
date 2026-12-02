use super::*;
use crate::enrollment::relay_recovery_consent::{
    RecoveryConsent, RecoveryManifest, RecoveryMoveActivation, RecoveryWriteFence,
};
use crate::enrollment::{
    MoveActivation, MoveInstallation, RelayWriteLeaseAdoption, RelayWriteLeaseAdoptionRequest,
};
use serde_json::json;

#[test]
fn recovery_commit_orders_one_successor_and_replays_after_restart() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("authority");
    let founder = SigningKey::from_bytes(&[21; 32]);
    let signer = SigningKey::from_bytes(&[22; 32]);
    let worker = SigningKey::from_bytes(&[23; 32]);
    let target = SigningKey::from_bytes(&[24; 32]);
    let actor = SigningIdentity::from_key(&founder);
    let genesis = Signed::sign(
        &founder,
        &AccountGenesis::new(&founder, &signer, &mut OsRng),
    )
    .unwrap();
    let account = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority = Authority::open(&path, &genesis, account.clone(), &signer).unwrap();
    let relay_account_id = "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49";
    let relay_origin = "https://source.example";
    let predecessor = authority
        .initialize_relay_location(
            &Signed::sign(
                &founder,
                &InitializeRelayLocation {
                    account: account.clone(),
                    relay_origin: relay_origin.into(),
                    relay_account_id: relay_account_id.into(),
                },
            )
            .unwrap(),
        )
        .unwrap();
    let previous = predecessor.digest::<RelayLocation>().unwrap();
    let worker_key = SigningIdentity::from_key(&worker);
    let adoption: RelayWriteLeaseAdoptionRequest = authority
        .begin_relay_write_lease_adoption(
            &Signed::sign(
                &founder,
                &RelayWriteLeaseAdoptionIntent {
                    account: account.clone(),
                    actor: actor.clone(),
                    lease_protocol: 1,
                    location_digest: previous.clone(),
                    location_sequence: 0,
                    operation_id: "a".repeat(32),
                    relay_account_id: relay_account_id.into(),
                    relay_origin: relay_origin.into(),
                    worker_signing_key: worker_key.clone(),
                },
            )
            .unwrap(),
            &worker_key,
        )
        .unwrap()
        .verify(&signer.verifying_key())
        .unwrap();
    let adopted = Signed::sign(
        &worker,
        &RelayWriteLeaseAdoption {
            account: account.clone(),
            adopted_at: adoption.expires_at - 60_000,
            challenge: adoption.challenge,
            lease_protocol: 1,
            location_digest: previous.clone(),
            location_sequence: 0,
            relay_account_id: relay_account_id.into(),
            relay_origin: relay_origin.into(),
        },
    )
    .unwrap();
    authority
        .record_relay_write_lease_adoption(&adopted)
        .unwrap();

    let now = wall_clock_millis().unwrap();
    let pin = MoveDestinationPin {
        origin: "https://destination.example".into(),
        relay_account_id: "eca6efbb-a4af-40a5-af20-8c34896149be".into(),
        signing_key: SigningIdentity::from_key(&target),
        request_id: "b".repeat(64),
        required_features: vec!["opaque-account-state-v1".into()],
    };
    let ticket = RelayMoveTicket {
        account: account.clone(),
        destination_account_id: pin.relay_account_id.clone(),
        destination_origin: pin.origin.clone(),
        expires_at: now + 60_000,
        previous: previous.clone(),
        request_id: pin.request_id.clone(),
        required_features: pin.required_features.clone(),
        signing_key: pin.signing_key.clone(),
        source_origin: relay_origin.into(),
        transfer_key: URL_SAFE_NO_PAD.encode(
            hex::decode(concat!(
                "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296",
                "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
            ))
            .unwrap(),
        ),
        transfer_suite: "HPKE-P256-HKDF-SHA256-AES-256-GCM".into(),
    };
    let signed_ticket = Signed::sign(&target, &ticket).unwrap();
    let ticket_digest = signed_ticket.digest::<RelayMoveTicket>().unwrap();
    // Seed a stop in the past and exercise the real issuance path with controlled boot samples.
    let stop = RelayWriteLeaseStop {
        account: account.clone(),
        deadline: now - 670_000,
        location_digest: previous.clone(),
        location_sequence: 0,
        relay_account_id: relay_account_id.into(),
        relay_origin: relay_origin.into(),
        request_id: "c".repeat(64),
        stopped_at: now - 680_000,
        ticket_digest: "d".repeat(64),
    };
    let signed_stop = Signed::sign(&signer, &stop).unwrap();
    let directory_proposal = DirectoryEpochProposal {
        account: account.clone(),
        actor: actor.clone(),
        expected_epoch: 0,
        membership_sequence: 0,
        membership_head: account.clone(),
        recipients_digest: "e".repeat(64),
        snapshot_digest: "f".repeat(64),
    };
    let directory_receipt = Signed::sign(
        &signer,
        &DirectoryEpochReceipt {
            epoch: 1,
            proposal: directory_proposal,
        },
    )
    .unwrap();
    let directory_digest = directory_receipt.digest::<DirectoryEpochReceipt>().unwrap();
    let tx = authority
        .connection
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let prior = authority
        .lease_witness
        .check(&tx, &account, &signer)
        .unwrap();
    tx.execute(
        "UPDATE relay_write_leases SET stop = ?1, stop_destination = ?2, highest_expires_at = ?3,
        stop_boot_id = 'fixture-boot', stop_elapsed_ms = 10 WHERE location_sequence = 0",
        params![
            pack(&signed_stop).unwrap(),
            serde_json::to_vec(&pin).unwrap(),
            stop.deadline
        ],
    )
    .unwrap();
    tx.execute(
        "INSERT INTO directory_epoch VALUES(1, 1, ?1, ?2)",
        params!["a".repeat(64), pack(&directory_receipt).unwrap()],
    )
    .unwrap();
    authority
        .lease_witness
        .publish(&tx, &account, &signer, prior)
        .unwrap();
    let native = native_sections(&tx, &genesis, &pin.required_features).unwrap();
    tx.commit().unwrap();
    let request = Signed::sign(
        &founder,
        &RecoveryFenceRequest {
            account: account.clone(),
            actor: actor.clone(),
            stop_digest: signed_stop.digest::<RelayWriteLeaseStop>().unwrap(),
            ticket_digest: ticket_digest.clone(),
        },
    )
    .unwrap();
    let clock = |elapsed_ms| {
        move || {
            Ok(LeaseClock {
                boot_id: "fixture-boot".into(),
                elapsed_ms,
            })
        }
    };
    let acceptance_path = authority.recovery_clock_acceptance.clone();
    assert!(matches!(
        authority.issue_recovery_write_fence_with_clock(&request, &signed_ticket, clock(660_010)),
        Err(Error::RelayRecoveryClockAcceptanceRequired)
    ));
    let mut acceptance = RecoveryClockAcceptance {
        account: account.clone(),
        adoption_digest: adopted.digest::<RelayWriteLeaseAdoption>().unwrap(),
        authority_clock: "macos-boot-continuous-v1".into(),
        clock_evidence_digest: "e".repeat(64),
        expires_at: now + 300_000,
        lease_protocol: 1,
        location_digest: previous.clone(),
        maximum_authority_lead_ms: 60_001,
        reviewed_at: now - 10_000,
        restore_evidence_digest: "a".repeat(64),
    };
    super::super::storage::install_json(
        &acceptance_path,
        &Signed::sign(&signer, &acceptance).unwrap(),
    )
    .unwrap();
    assert!(matches!(
        authority.issue_recovery_write_fence_with_clock(&request, &signed_ticket, clock(660_010)),
        Err(Error::RelayRecoveryClockAcceptanceRequired)
    ));
    acceptance.maximum_authority_lead_ms = 60_000;
    super::super::storage::replace_json(
        &acceptance_path,
        &Signed::sign(&worker, &acceptance).unwrap(),
    )
    .unwrap();
    assert!(matches!(
        authority.issue_recovery_write_fence_with_clock(&request, &signed_ticket, clock(660_010)),
        Err(Error::RelayRecoveryClockAcceptanceRequired)
    ));
    super::super::storage::replace_json(
        &acceptance_path,
        &Signed::sign(&signer, &acceptance).unwrap(),
    )
    .unwrap();
    assert!(matches!(
        authority.issue_recovery_write_fence_with_clock(&request, &signed_ticket, clock(660_009)),
        Err(Error::RelayRecoveryWaitIncomplete)
    ));
    let fence = authority
        .issue_recovery_write_fence_with_clock(&request, &signed_ticket, clock(660_010))
        .unwrap();
    let issued: RecoveryWriteFence = fence.verify(&signer.verifying_key()).unwrap();
    assert_eq!(issued.deadline, stop.deadline);
    assert_eq!(issued.ticket_digest, ticket_digest);
    drop(authority);
    let mut authority = Authority::open(&path, &genesis, account.clone(), &signer).unwrap();
    assert_eq!(
        authority
            .issue_recovery_write_fence_with_clock(&request, &signed_ticket, clock(660_011))
            .unwrap(),
        fence
    );
    let artifacts: Vec<_> = [
        (
            "directory",
            "test directory archive",
            directory_digest.as_str(),
        ),
        (
            "enrollmentAllocations",
            native.enrollment_allocations.as_str(),
            account.as_str(),
        ),
        ("membership", native.membership.as_str(), account.as_str()),
        (
            "relayConfiguration",
            native.relay_configuration.as_str(),
            account.as_str(),
        ),
    ]
    .into_iter()
    .map(|(kind, bytes, provenance)| {
        json!({
            "byteCount": bytes.len(), "digest": move_section_digest(bytes), "formatVersion": 1,
            "kind": kind, "provenanceDigest": provenance,
        })
    })
    .collect();
    let manifest: RecoveryManifest = serde_json::from_value(json!({
        "account": account, "artifacts": artifacts, "membershipCheckpoint": { "digest": account, "sequence": 0 },
        "omittedSections": ["currentState", "inboxAcknowledgements", "pendingOperations", "routingProjection"],
        "ticketDigest": ticket_digest,
    })).unwrap();
    let manifest_digest = manifest.validated_digest().unwrap();
    let fence_digest = fence.digest::<RecoveryWriteFence>().unwrap();
    let consent = Signed::sign(
        &founder,
        &RecoveryConsent {
            accepts_possible_loss_of_newer_updates: true,
            account: account.clone(),
            actor: actor.clone(),
            fence_digest: fence_digest.clone(),
            manifest_digest: manifest_digest.clone(),
            membership_head: account.clone(),
            membership_sequence: 0,
            ticket_digest: ticket_digest.clone(),
        },
    )
    .unwrap();
    let consent_digest = consent.digest::<RecoveryConsent>().unwrap();
    let inbox_generation = move_section_digest(&format!(
        "myterm-account-v1:relay-move-recovery-inbox-generation\0{ticket_digest}"
    ));
    let prepared: RecoveryPrepared = serde_json::from_value(json!({
        "account": account, "consentDigest": consent_digest, "destinationAccountId": pin.relay_account_id,
        "destinationOrigin": pin.origin, "directoryReceiptDigest": directory_digest, "expiresAt": ticket.expires_at,
        "fenceDigest": fence_digest, "inboxGeneration": inbox_generation, "manifestDigest": manifest_digest,
        "membershipHead": account, "membershipSequence": 0, "previous": previous, "requestId": ticket.request_id,
        "snapshotDigest": manifest.snapshot_digest().unwrap(), "ticketDigest": ticket_digest,
    })).unwrap();
    let prepared = Signed::sign(&target, &prepared).unwrap();
    let make_input = |approved_digest| CommitRecoveryMoveInput {
        preparation: RecoveryPreparationInput {
            evidence: RecoveryConsentInput {
                consent: consent.clone(),
                fence: fence.clone(),
                manifest: serde_json::from_value(serde_json::to_value(&manifest).unwrap()).unwrap(),
                ticket: signed_ticket.clone(),
            },
            prepared: prepared.clone(),
        },
        approval: Signed::sign(
            &founder,
            &RecoveryFinalApproval {
                account: account.clone(),
                actor: actor.clone(),
                consent_digest: consent_digest.clone(),
                prepared_digest: approved_digest,
            },
        )
        .unwrap(),
    };
    assert!(matches!(
        authority.commit_recovery_move(make_input("0".repeat(64))),
        Err(Error::InvalidArtifact)
    ));
    assert_eq!(
        authority.relay_location().unwrap(),
        Some(predecessor.clone())
    );
    let prepared_digest = prepared.digest::<RecoveryPrepared>().unwrap();
    let committed = authority
        .commit_recovery_move(make_input(prepared_digest.clone()))
        .unwrap();
    let verified: RecoveryMoveCommit = committed.verify(&signer.verifying_key()).unwrap();
    assert!(crate::enrollment::RecoveryInboxGeneration::verify_commit(
        &committed,
        &verified.location,
        &account,
        &signer.verifying_key()
    )
    .is_ok());
    assert!(crate::enrollment::RecoveryInboxGeneration::verify_commit(
        &committed,
        &predecessor,
        &account,
        &signer.verifying_key()
    )
    .is_err());
    assert_eq!(verified.inbox_generation, inbox_generation);
    assert_eq!(verified.prepared_digest, prepared_digest);
    let successor =
        RelayLocation::verify(&verified.location, &account, &signer.verifying_key()).unwrap();
    assert_eq!(successor.sequence, 1);
    assert_eq!(successor.relay_account_id, pin.relay_account_id);
    let late_cancel = Signed::sign(
        &founder,
        &RelayWriteLeaseResumeRequest {
            account: account.clone(),
            actor: actor.clone(),
            location_digest: previous.clone(),
            operation_id: "7".repeat(32),
            stop_digest: signed_stop.digest::<RelayWriteLeaseStop>().unwrap(),
        },
    )
    .unwrap();
    assert!(matches!(
        authority.resume_relay_write_lease(&late_cancel),
        Err(Error::InvalidArtifact)
    ));
    drop(authority);
    let mut reopened = Authority::open(&path, &genesis, account.clone(), &signer).unwrap();
    assert_eq!(
        reopened
            .commit_recovery_move(make_input(prepared_digest))
            .unwrap(),
        committed
    );
    assert_eq!(
        reopened.relay_location().unwrap(),
        Some(verified.location.clone())
    );

    let source =
        RelayLocation::verify(&verified.location, &account, &signer.verifying_key()).unwrap();
    let outgoing_predecessor = verified.location.digest::<RelayLocation>().unwrap();
    let outgoing_pin = MoveDestinationPin {
        origin: "https://another.example".into(),
        relay_account_id: "fd276a44-294f-4ef4-89cb-05b0c1de65f0".into(),
        signing_key: SigningIdentity::from_key(&target),
        request_id: "5".repeat(64),
        required_features: pin.required_features.clone(),
    };
    let outgoing_ticket = RelayMoveTicket {
        account: account.clone(),
        destination_account_id: outgoing_pin.relay_account_id.clone(),
        destination_origin: outgoing_pin.origin.clone(),
        expires_at: wall_clock_millis().unwrap() + 60_000,
        previous: outgoing_predecessor.clone(),
        request_id: outgoing_pin.request_id.clone(),
        required_features: outgoing_pin.required_features.clone(),
        signing_key: outgoing_pin.signing_key.clone(),
        source_origin: source.relay_origin.clone(),
        transfer_key: ticket.transfer_key.clone(),
        transfer_suite: ticket.transfer_suite.clone(),
    };
    let outgoing = Signed::sign(&target, &outgoing_ticket).unwrap();
    let grant = Signed::sign(
        &founder,
        &MoveExportGrant {
            account: account.clone(),
            challenge: URL_SAFE_NO_PAD.encode([11; 32]),
            expires_at: outgoing_ticket.expires_at,
            issuer_endpoint_id: actor.id().unwrap(),
            previous: outgoing_predecessor,
            request_id: outgoing_pin.request_id.clone(),
            source_account_id: source.relay_account_id,
            source_origin: source.relay_origin,
            ticket_digest: outgoing.digest::<RelayMoveTicket>().unwrap(),
        },
    )
    .unwrap();
    let authorization = reopened
        .authorize_relay_move_source(&outgoing, &outgoing_pin, &actor, &grant)
        .unwrap();
    let authorization: MoveSourceAuthorization =
        authorization.verify(&signer.verifying_key()).unwrap();
    assert_eq!(
        authorization.inbox_generation,
        Some(inbox_generation.clone())
    );
    let abort = Signed::sign(
        &founder,
        &AbortRelayMoveRequest {
            account: account.clone(),
            actor: actor.clone(),
            request_id: outgoing_pin.request_id.clone(),
            ticket_digest: outgoing.digest::<RelayMoveTicket>().unwrap(),
        },
    )
    .unwrap();
    reopened.abort_relay_move_source(&abort).unwrap();
    let tx = reopened
        .connection
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    tx.execute(
        "UPDATE relay_move_intents SET abort = NULL WHERE request_id = ?1",
        [&outgoing_pin.request_id],
    )
    .unwrap();
    assert!(matches!(
        reopened.lease_witness.check(&tx, &account, &signer),
        Err(Error::RelayLeaseWitness)
    ));
    tx.rollback().unwrap();

    let proof = MoveInstallation {
        account: account.clone(),
        challenge: URL_SAFE_NO_PAD.encode([9; 32]),
        commit_digest: committed.digest::<RecoveryMoveCommit>().unwrap(),
        destination_account_id: successor.relay_account_id,
        destination_origin: successor.relay_origin,
        expires_at: wall_clock_millis().unwrap() + 30_000,
        membership_head: verified.membership_head,
        membership_sequence: verified.membership_sequence,
        sections: manifest.installation_sections(),
    };
    let install = |proof: MoveInstallation| RecoveryInstallationInput {
        commit: committed.clone(),
        manifest: serde_json::from_value(serde_json::to_value(&manifest).unwrap()).unwrap(),
        request: Signed::sign(
            &founder,
            &MoveInstallationRequest {
                actor: actor.clone(),
                proof,
            },
        )
        .unwrap(),
    };
    let activate = |generation: String| {
        Signed::sign(
            &founder,
            &RecoveryMoveActivationRequest {
                actor: actor.clone(),
                proof: RecoveryMoveActivation {
                    activation: MoveActivation {
                        inbox_generation: None,
                        account: account.clone(),
                        challenge: URL_SAFE_NO_PAD.encode([8; 32]),
                        commit_digest: proof.commit_digest.clone(),
                        destination_account_id: proof.destination_account_id.clone(),
                        destination_origin: proof.destination_origin.clone(),
                        directory_receipt_digest: verified.directory_receipt_digest.clone(),
                        expires_at: wall_clock_millis().unwrap() + 30_000,
                        location_digest: verified.location.digest::<RelayLocation>().unwrap(),
                        membership_head: proof.membership_head.clone(),
                        membership_sequence: proof.membership_sequence,
                        snapshot_digest: verified.snapshot_digest.clone(),
                    },
                    inbox_generation: generation,
                },
            },
        )
        .unwrap()
    };
    let activation = activate(inbox_generation.clone());
    assert!(matches!(
        reopened.issue_recovery_move_activation(&activation, &committed),
        Err(Error::InvalidArtifact)
    ));
    let mut wrong_inbox = proof.clone();
    wrong_inbox
        .sections
        .iter_mut()
        .find(|entry| entry.kind == "pendingOperations")
        .unwrap()
        .plaintext_digest = "1".repeat(64);
    assert!(matches!(
        reopened.issue_recovery_move_installation(install(wrong_inbox)),
        Err(Error::InvalidArtifact)
    ));
    let authorized = reopened
        .issue_recovery_move_installation(install(proof.clone()))
        .unwrap();
    assert_eq!(
        authorized
            .verify::<MoveInstallation>(&signer.verifying_key())
            .unwrap(),
        proof
    );
    assert_eq!(
        reopened
            .issue_recovery_move_installation(install(proof.clone()))
            .unwrap(),
        authorized
    );
    assert!(matches!(
        reopened.issue_recovery_move_activation(&activate("0".repeat(64)), &committed),
        Err(Error::InvalidArtifact)
    ));
    let receipt = reopened
        .issue_recovery_move_activation(&activation, &committed)
        .unwrap();
    let proof: RecoveryMoveActivation = receipt.verify(&signer.verifying_key()).unwrap();
    assert_eq!(proof.inbox_generation, inbox_generation);
    use crate::enrollment::relay_recovery_inbox::RecoveryActivationReceipt;
    let mounted = Signed::sign(
        &target,
        &RecoveryActivationReceipt {
            account: account.clone(),
            activated_at: proof.activation.expires_at - 1,
            activation_digest: receipt.digest::<RecoveryMoveActivation>().unwrap(),
            commit_digest: proof.activation.commit_digest,
            destination_account_id: proof.activation.destination_account_id,
            destination_origin: proof.activation.destination_origin,
            directory_receipt_digest: proof.activation.directory_receipt_digest,
            inbox_generation,
            location_digest: proof.activation.location_digest,
            location_sequence: 1,
            membership_head: proof.activation.membership_head,
            membership_sequence: proof.activation.membership_sequence,
            snapshot_digest: proof.activation.snapshot_digest,
        },
    )
    .unwrap();
    let continuation = crate::enrollment::RecoveryContinuation {
        commit: committed,
        activation: receipt,
        activation_receipt: mounted,
    };
    let cached = RelayRoutingCheckpoint {
        digest: account.clone(),
        sequence: 0,
    };
    assert_eq!(
        continuation
            .verify(
                &predecessor,
                &account,
                &signer.verifying_key(),
                &pin.origin,
                &pin.signing_key,
                &cached
            )
            .unwrap()
            .0
            .relay_account_id,
        pin.relay_account_id
    );
    assert!(continuation
        .verify(
            &verified.location,
            &account,
            &signer.verifying_key(),
            &pin.origin,
            &pin.signing_key,
            &cached
        )
        .is_err());
    assert!(continuation
        .verify(
            &predecessor,
            &account,
            &signer.verifying_key(),
            &pin.origin,
            &worker_key,
            &cached
        )
        .is_err());
    reopened
        .connection
        .execute("DELETE FROM relay_recovery_write_fences", [])
        .unwrap();
    assert!(matches!(
        reopened.issue_recovery_write_fence(&request, &signed_ticket),
        Err(Error::RelayLeaseWitness)
    ));
}
