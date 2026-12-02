use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::SigningKey;
use myterm_server::enrollment::{
    AccountGenesis, Authority, CredentialMode, EnrollmentRequest, Error, HolderProof, InitializeRelayLocation, IssueCredential,
    ManagementRequest, MembershipEvent, MembershipOperation, MoveDestinationPin, RelayLocation,
    RelayMoveTicket, RelayWriteLease, RelayWriteLeaseAdoption, RelayWriteLeaseAdoptionIntent,
    RelayWriteLeaseAdoptionRequest, RelayWriteLeaseOffer, RelayWriteLeaseRecoveryTicketRequest,
    RelayWriteLeaseRequest,
    RelayWriteLeaseResume, RelayWriteLeaseResumeRequest, RelayWriteLeaseStatusRequest,
    RelayWriteLeaseStop, RelayWriteLeaseStopRequest, RelayWriteLeaseWait, Signed, SigningIdentity,
};
use rand::rngs::OsRng;
use std::{
    path::PathBuf,
    time::{SystemTime, UNIX_EPOCH},
};

const ORIGIN: &str = "https://source.example.com";
const RELAY_ACCOUNT: &str = "e5c488c8-090c-4e9d-aedd-65c1ad59fba9";

struct Fixture {
    _temporary: tempfile::TempDir,
    directory: PathBuf,
    founder: SigningKey,
    authority: SigningKey,
    worker: SigningKey,
    genesis: Signed,
    account: String,
    location_digest: String,
}

impl Fixture {
    fn new() -> (Self, Authority) {
        let temporary = tempfile::tempdir().unwrap();
        let directory = temporary.path().join("authority");
        let founder = SigningKey::generate(&mut OsRng);
        let authority = SigningKey::generate(&mut OsRng);
        let worker = SigningKey::generate(&mut OsRng);
        let genesis = Signed::sign(
            &founder,
            &AccountGenesis::new(&founder, &authority, &mut OsRng),
        )
        .unwrap();
        let account = AccountGenesis::anchor(&genesis).unwrap();
        let mut opened =
            Authority::open(&directory, &genesis, account.clone(), &authority).unwrap();
        let location = opened
            .initialize_relay_location(
                &Signed::sign(
                    &founder,
                    &InitializeRelayLocation {
                        account: account.clone(),
                        relay_origin: ORIGIN.into(),
                        relay_account_id: RELAY_ACCOUNT.into(),
                    },
                )
                .unwrap(),
            )
            .unwrap();
        let location_digest = location.digest::<RelayLocation>().unwrap();
        (
            Self {
                _temporary: temporary,
                directory,
                founder,
                authority,
                worker,
                genesis,
                account,
                location_digest,
            },
            opened,
        )
    }

    fn reopen(&self) -> Authority {
        Authority::open(
            &self.directory,
            &self.genesis,
            self.account.clone(),
            &self.authority,
        )
        .unwrap()
    }

    fn adoption_intent(&self, worker: &SigningKey) -> Signed {
        Signed::sign(
            &self.founder,
            &RelayWriteLeaseAdoptionIntent {
                account: self.account.clone(),
                actor: SigningIdentity::from_key(&self.founder),
                lease_protocol: 1,
                location_digest: self.location_digest.clone(),
                location_sequence: 0,
                operation_id: "a".repeat(32),
                relay_account_id: RELAY_ACCOUNT.into(),
                relay_origin: ORIGIN.into(),
                worker_signing_key: SigningIdentity::from_key(worker),
            },
        )
        .unwrap()
    }

    fn status_request(&self, actor: &SigningKey) -> Signed {
        Signed::sign(
            actor,
            &RelayWriteLeaseStatusRequest {
                account: self.account.clone(),
                actor: SigningIdentity::from_key(actor),
                location_digest: self.location_digest.clone(),
                location_sequence: 0,
                relay_account_id: RELAY_ACCOUNT.into(),
                relay_origin: ORIGIN.into(),
            },
        )
        .unwrap()
    }

    fn offer(&self, now: i64, nonce: u8) -> RelayWriteLeaseOffer {
        RelayWriteLeaseOffer {
            account: self.account.clone(),
            challenge: URL_SAFE_NO_PAD.encode([nonce; 32]),
            expires_at: now + 60_000,
            issued_at: now,
            lease_expires_at: now + 600_000,
            location_digest: self.location_digest.clone(),
            location_sequence: 0,
            relay_account_id: RELAY_ACCOUNT.into(),
            relay_origin: ORIGIN.into(),
        }
    }

    fn lease_request(&self, offer: &Signed, actor: &SigningKey, renewal: i64) -> Signed {
        Signed::sign(
            actor,
            &RelayWriteLeaseRequest {
                account: self.account.clone(),
                actor: SigningIdentity::from_key(actor),
                offer_digest: offer.digest::<RelayWriteLeaseOffer>().unwrap(),
                operation_id: format!("{renewal:032x}"),
                renewal,
            },
        )
        .unwrap()
    }
}

fn now_ms() -> i64 {
    i64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis(),
    )
    .unwrap()
}

#[test]
fn adoption_and_renewal_replay_exact_receipts_after_restart_and_hold_high_water() {
    let (fixture, mut authority) = Fixture::new();
    let live_status = fixture.status_request(&fixture.founder);
    let status = authority.relay_write_lease_status(&live_status).unwrap();
    assert_eq!(status.highest_expires_at, 0);
    assert!(status.adoption_request.is_none());

    let database = fixture.directory.join("enrollment.sqlite3");
    let witness = fixture.directory.join("relay-write-lease-witness.json");
    let before_adoption = std::fs::read(&database).unwrap();

    let intent = fixture.adoption_intent(&fixture.worker);
    let worker_key = SigningIdentity::from_key(&fixture.worker);
    let outsider = SigningKey::generate(&mut OsRng);
    let outsider_key = SigningIdentity::from_key(&outsider);
    assert!(matches!(
        authority.begin_relay_write_lease_adoption(&intent, &outsider_key),
        Err(Error::IdentityConflict)
    ));
    let adoption_request = authority
        .begin_relay_write_lease_adoption(&intent, &worker_key)
        .unwrap();
    let adoption: RelayWriteLeaseAdoptionRequest = adoption_request
        .verify(&fixture.authority.verifying_key())
        .unwrap();
    assert_eq!(adoption.location_digest, fixture.location_digest);
    assert_eq!(adoption.lease_protocol, 1);
    assert_eq!(
        authority
            .begin_relay_write_lease_adoption(&intent, &worker_key)
            .unwrap(),
        adoption_request
    );
    assert!(matches!(
        authority
            .begin_relay_write_lease_adoption(&fixture.adoption_intent(&outsider), &outsider_key),
        Err(Error::IdentityConflict)
    ));
    let rotation = Signed::sign(
        &fixture.founder,
        &RelayWriteLeaseAdoptionIntent {
            operation_id: "b".repeat(32),
            ..intent.read().unwrap()
        },
    )
    .unwrap();
    assert!(matches!(
        authority.begin_relay_write_lease_adoption(&rotation, &worker_key),
        Err(Error::IdentityConflict)
    ));
    let receipt = RelayWriteLeaseAdoption {
        account: fixture.account.clone(),
        adopted_at: adoption.expires_at - 60_000,
        challenge: adoption.challenge,
        lease_protocol: 1,
        location_digest: fixture.location_digest.clone(),
        location_sequence: 0,
        relay_account_id: RELAY_ACCOUNT.into(),
        relay_origin: ORIGIN.into(),
    };
    assert!(authority
        .record_relay_write_lease_adoption(&Signed::sign(&outsider, &receipt).unwrap())
        .is_err());
    let signed_receipt = Signed::sign(&fixture.worker, &receipt).unwrap();
    assert_eq!(
        authority
            .record_relay_write_lease_adoption(&signed_receipt)
            .unwrap(),
        signed_receipt
    );

    let before_renewal = std::fs::read(&database).unwrap();

    let base = now_ms() - 5_000;
    let offer = Signed::sign(&fixture.worker, &fixture.offer(base, 1)).unwrap();
    let request = fixture.lease_request(&offer, &fixture.founder, 1);
    let lease = authority.issue_relay_write_lease(&request, &offer).unwrap();
    assert_eq!(
        lease
            .verify::<RelayWriteLease>(&fixture.authority.verifying_key())
            .unwrap()
            .expires_at,
        base + 600_000
    );
    drop(authority);
    let mut authority = fixture.reopen();
    assert_eq!(
        authority
            .record_relay_write_lease_adoption(&signed_receipt)
            .unwrap(),
        signed_receipt
    );
    let status = authority.relay_write_lease_status(&live_status).unwrap();
    assert_eq!(status.adoption_request, Some(adoption_request));
    assert_eq!(status.adoption_receipt, Some(signed_receipt));
    assert_eq!(status.lease, Some(lease.clone()));
    assert_eq!(status.renewal, 1);
    assert_eq!(status.highest_expires_at, base + 600_000);
    assert_eq!(
        authority.issue_relay_write_lease(&request, &offer).unwrap(),
        lease
    );
    assert!(authority
        .relay_write_lease_status(&fixture.status_request(&outsider))
        .is_err());
    assert!(authority
        .issue_relay_write_lease(&fixture.lease_request(&offer, &outsider, 2), &offer)
        .is_err());
    assert!(authority
        .issue_relay_write_lease(&fixture.lease_request(&offer, &fixture.founder, 2), &offer)
        .is_err());

    let mut wrong = fixture.offer(base + 1, 2);
    wrong.relay_origin = "https://different.example.com".into();
    let wrong = Signed::sign(&fixture.worker, &wrong).unwrap();
    assert!(authority
        .issue_relay_write_lease(&fixture.lease_request(&wrong, &fixture.founder, 2), &wrong)
        .is_err());
    let next = Signed::sign(&fixture.worker, &fixture.offer(base + 1, 3)).unwrap();
    let next_request = fixture.lease_request(&next, &fixture.founder, 2);
    let renewed = authority
        .issue_relay_write_lease(&next_request, &next)
        .unwrap();
    assert_eq!(
        authority
            .relay_write_lease_status(&live_status)
            .unwrap()
            .highest_expires_at,
        base + 600_001
    );
    assert!(authority.issue_relay_write_lease(&request, &offer).is_err());
    assert_eq!(
        authority
            .issue_relay_write_lease(&next_request, &next)
            .unwrap(),
        renewed
    );
    drop(authority);

    let live_database = std::fs::read(&database).unwrap();
    let hidden_witness = fixture.directory.join("saved-witness");
    std::fs::rename(&witness, &hidden_witness).unwrap();
    let mut authority = fixture.reopen();
    assert!(matches!(
        authority.relay_write_lease_status(&live_status),
        Err(Error::RelayLeaseWitness)
    ));
    drop(authority);
    std::fs::rename(&hidden_witness, &witness).unwrap();

    // Includes the externally published state being ahead of an interrupted
    // SQLite transaction, which is indistinguishable from a database restore.
    for prior in [before_renewal, before_adoption] {
        std::fs::write(&database, prior).unwrap();
        let mut authority = fixture.reopen();
        assert!(matches!(
            authority.relay_write_lease_status(&live_status),
            Err(Error::RelayLeaseWitness)
        ));
        assert!(matches!(
            authority.issue_relay_write_lease(&request, &offer),
            Err(Error::RelayLeaseWitness)
        ));
    }
    std::fs::write(&database, live_database).unwrap();
    let mut authority = fixture.reopen();
    assert_eq!(
        authority
            .issue_relay_write_lease(&next_request, &next)
            .unwrap(),
        renewed
    );
}

#[test]
fn same_lease_restore_cannot_forget_allocations_or_revocations() {
    let (fixture, mut authority) = Fixture::new();
    let worker = SigningIdentity::from_key(&fixture.worker);
    let request: RelayWriteLeaseAdoptionRequest = authority
        .begin_relay_write_lease_adoption(&fixture.adoption_intent(&fixture.worker), &worker)
        .unwrap().verify(&fixture.authority.verifying_key()).unwrap();
    let adoption = Signed::sign(&fixture.worker, &RelayWriteLeaseAdoption {
        account: fixture.account.clone(), adopted_at: request.expires_at - 60_000, challenge: request.challenge,
        lease_protocol: 1, location_digest: fixture.location_digest.clone(), location_sequence: 0,
        relay_account_id: RELAY_ACCOUNT.into(), relay_origin: ORIGIN.into(),
    }).unwrap();
    authority.record_relay_write_lease_adoption(&adoption).unwrap();
    let offer = Signed::sign(&fixture.worker, &fixture.offer(now_ms() - 1_000, 1)).unwrap();
    let lease_request = fixture.lease_request(&offer, &fixture.founder, 1);
    let lease = authority.issue_relay_write_lease(&lease_request, &offer).unwrap();
    let holder = SigningKey::generate(&mut OsRng);
    let issue = Signed::sign(&fixture.founder, &IssueCredential {
        account: fixture.account.clone(), operation: "3".repeat(32), creator: SigningIdentity::from_key(&fixture.founder),
        holder: SigningIdentity::from_key(&holder), mode: CredentialMode::SingleUse, lifetime_seconds: None,
    }).unwrap();
    let credential = authority.issue(&issue).unwrap();
    let database = fixture.directory.join("enrollment.sqlite3");
    let before_allocation = std::fs::read(&database).unwrap();
    let server = SigningKey::generate(&mut OsRng);
    let enrollment = EnrollmentRequest::new(fixture.account.clone(), &credential, &fixture.authority.verifying_key(),
        &server, "Build server".into(), false).unwrap();
    let signed_enrollment = Signed::sign(&server, &enrollment).unwrap();
    let possession = Signed::sign(&holder, &HolderProof::new(&signed_enrollment).unwrap()).unwrap();
    authority.redeem(&credential, &signed_enrollment, &possession).unwrap();
    let before_revocation = std::fs::read(&database).unwrap();
    let revoke = Signed::sign(&fixture.founder, &ManagementRequest {
        account: fixture.account.clone(), operation: "4".repeat(32), actor: SigningIdentity::from_key(&fixture.founder),
        change: MembershipOperation::RevokeCredential(issue.digest::<IssueCredential>().unwrap()),
    }).unwrap();
    let revocation = authority.manage(&revoke).unwrap();
    let status = fixture.status_request(&fixture.founder);
    authority.relay_write_lease_status(&status).unwrap();
    drop(authority);
    let current = std::fs::read(&database).unwrap();

    // No lease row changed between these snapshots. The authority's external witness stays current.
    for snapshot in [before_allocation, before_revocation] {
        std::fs::write(&database, snapshot).unwrap();
        let mut restored = fixture.reopen();
        assert!(matches!(restored.relay_write_lease_status(&status), Err(Error::RelayLeaseWitness)));
        assert!(matches!(restored.manage(&revoke), Err(Error::RelayLeaseWitness)));
    }
    std::fs::write(&database, current).unwrap();
    let mut restored = fixture.reopen();
    assert_eq!(restored.manage(&revoke).unwrap(), revocation);
    restored.relay_write_lease_status(&status).unwrap();
    assert_eq!(restored.issue_relay_write_lease(&lease_request, &offer).unwrap(), lease);
}

#[cfg(target_os = "macos")]
#[test]
fn stopped_location_rejects_new_renewals_and_recovers_exact_ticket_after_restart() {
    let (fixture, mut authority) = Fixture::new();
    let request = authority
        .begin_relay_write_lease_adoption(
            &fixture.adoption_intent(&fixture.worker),
            &SigningIdentity::from_key(&fixture.worker),
        )
        .unwrap();
    let request: RelayWriteLeaseAdoptionRequest =
        request.verify(&fixture.authority.verifying_key()).unwrap();
    authority
        .record_relay_write_lease_adoption(
            &Signed::sign(
                &fixture.worker,
                &RelayWriteLeaseAdoption {
                    account: fixture.account.clone(),
                    adopted_at: request.expires_at - 60_000,
                    challenge: request.challenge,
                    lease_protocol: 1,
                    location_digest: fixture.location_digest.clone(),
                    location_sequence: 0,
                    relay_account_id: RELAY_ACCOUNT.into(),
                    relay_origin: ORIGIN.into(),
                },
            )
            .unwrap(),
        )
        .unwrap();
    let base = now_ms() - 1_000;
    let old_offer = Signed::sign(&fixture.worker, &fixture.offer(base, 1)).unwrap();
    let old_request = fixture.lease_request(&old_offer, &fixture.founder, 1);
    let lease = authority
        .issue_relay_write_lease(&old_request, &old_offer)
        .unwrap();
    let destination = SigningKey::generate(&mut OsRng);
    let pin = MoveDestinationPin {
        origin: "https://destination.example.com".into(),
        relay_account_id: "eca6efbb-a4af-40a5-af20-8c34896149be".into(),
        signing_key: SigningIdentity::from_key(&destination),
        request_id: "c".repeat(64),
        required_features: vec!["opaque-account-state-v1".into()],
    };
    let transfer_key = URL_SAFE_NO_PAD.encode(
        hex::decode(concat!(
            "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296",
            "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
        ))
        .unwrap(),
    );
    let offer = RelayMoveTicket {
        account: fixture.account.clone(),
        destination_account_id: pin.relay_account_id.clone(),
        destination_origin: pin.origin.clone(),
        expires_at: now_ms() + 60_000,
        previous: fixture.location_digest.clone(),
        request_id: pin.request_id.clone(),
        required_features: pin.required_features.clone(),
        signing_key: pin.signing_key.clone(),
        source_origin: ORIGIN.into(),
        transfer_key,
        transfer_suite: "HPKE-P256-HKDF-SHA256-AES-256-GCM".into(),
    };
    let ticket = Signed::sign(&destination, &offer).unwrap();
    let stop_request = Signed::sign(
        &fixture.founder,
        &RelayWriteLeaseStopRequest {
            account: fixture.account.clone(),
            actor: SigningIdentity::from_key(&fixture.founder),
            location_digest: fixture.location_digest.clone(),
            location_sequence: 0,
            relay_account_id: RELAY_ACCOUNT.into(),
            relay_origin: ORIGIN.into(),
            request_id: pin.request_id.clone(),
            ticket_digest: ticket.digest::<RelayMoveTicket>().unwrap(),
        },
    )
    .unwrap();
    let substituted_key = SigningIdentity::from_key(&fixture.worker);
    assert!(matches!(
        authority.stop_relay_write_lease(&stop_request, &ticket, &pin, Some(&substituted_key)),
        Err(Error::IdentityConflict)
    ));
    assert!(matches!(
        authority.stop_relay_write_lease(&stop_request, &ticket, &pin, None),
        Err(Error::IdentityConflict)
    ));
    let stop = authority
        .stop_relay_write_lease(&stop_request, &ticket, &pin, Some(&pin.signing_key))
        .unwrap();
    let cut: RelayWriteLeaseStop = stop.verify(&fixture.authority.verifying_key()).unwrap();
    assert_eq!(cut.deadline, base + 600_000);
    assert!(cut.stopped_at < cut.deadline);
    assert_eq!(
        cut.ticket_digest,
        ticket.digest::<RelayMoveTicket>().unwrap()
    );
    drop(authority);
    let connection =
        rusqlite::Connection::open(fixture.directory.join("enrollment.sqlite3")).unwrap();
    let (saved_ticket, saved_pin, boot_id, elapsed): (Vec<u8>, Vec<u8>, String, i64) = connection
        .query_row("SELECT stop_ticket, stop_destination, stop_boot_id, stop_elapsed_ms FROM relay_write_leases",
            [], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))).unwrap();
    assert_eq!(
        serde_json::from_slice::<Signed>(&saved_ticket).unwrap(),
        ticket
    );
    assert_eq!(
        serde_json::from_slice::<MoveDestinationPin>(&saved_pin).unwrap(),
        pin
    );
    assert!(!boot_id.is_empty() && elapsed >= 0);
    drop(connection);
    let mut authority = fixture.reopen();
    assert_eq!(
        authority
            .stop_relay_write_lease(&stop_request, &ticket, &pin, None)
            .unwrap(),
        stop
    );
    let recovery_request = |candidate: &Signed| {
        Signed::sign(
            &fixture.founder,
            &RelayWriteLeaseRecoveryTicketRequest {
                account: fixture.account.clone(),
                actor: SigningIdentity::from_key(&fixture.founder),
                stop_digest: stop.digest::<RelayWriteLeaseStop>().unwrap(),
                ticket_digest: candidate.digest::<RelayMoveTicket>().unwrap(),
            },
        )
        .unwrap()
    };
    let refreshed_offer = RelayMoveTicket {
        request_id: "d".repeat(64),
        expires_at: now_ms() + 120_000,
        ..offer.clone()
    };
    let refreshed = Signed::sign(&destination, &refreshed_offer).unwrap();
    let refreshed_request = recovery_request(&refreshed);
    assert_eq!(
        authority
            .verify_relay_write_lease_recovery_ticket(&refreshed_request, &refreshed)
            .unwrap(),
        refreshed.digest::<RelayMoveTicket>().unwrap()
    );
    let initial = authority
        .export_native_recovery_sections(&refreshed_request, &refreshed)
        .unwrap();
    assert_eq!(initial.membership_checkpoint.sequence, 0);
    assert_eq!(initial.membership_checkpoint.digest, fixture.account);
    assert_eq!(initial.ticket_digest, refreshed.digest::<RelayMoveTicket>().unwrap());
    let issue = Signed::sign(&fixture.founder, &IssueCredential {
        account: fixture.account.clone(),
        operation: "9".repeat(32),
        creator: SigningIdentity::from_key(&fixture.founder),
        holder: SigningIdentity::from_key(&fixture.worker),
        mode: CredentialMode::Reusable,
        lifetime_seconds: None,
    })
    .unwrap();
    authority.issue(&issue).unwrap();
    let event = authority.events_after(0).unwrap().pop().unwrap();
    let snapshot = authority
        .export_native_recovery_sections(&refreshed_request, &refreshed)
        .unwrap();
    assert_eq!(snapshot.membership_checkpoint.sequence, 1);
    assert_eq!(snapshot.membership_checkpoint.digest, event.digest::<MembershipEvent>().unwrap());
    let membership: serde_json::Value = serde_json::from_str(&snapshot.sections.membership).unwrap();
    assert_eq!(membership["records"], serde_json::json!([fixture.genesis, event]));
    let allocations: serde_json::Value =
        serde_json::from_str(&snapshot.sections.enrollment_allocations).unwrap();
    assert_eq!(allocations["records"].as_array().unwrap().len(), 1);
    let configuration: serde_json::Value =
        serde_json::from_str(&snapshot.sections.relay_configuration).unwrap();
    assert_eq!(configuration["records"][0]["requiredFeatures"], serde_json::json!(pin.required_features));
    assert!(authority
        .verify_relay_write_lease_recovery_ticket(&refreshed_request, &ticket)
        .is_err());
    for invalid_offer in [
        RelayMoveTicket {
            destination_account_id: "5b0ad707-adcb-4f6c-b203-3242adc88d00".into(),
            ..refreshed_offer.clone()
        },
        RelayMoveTicket {
            required_features: vec!["pending-operation-inbox-v1".into()],
            ..refreshed_offer.clone()
        },
        RelayMoveTicket {
            expires_at: now_ms() - 1,
            ..refreshed_offer.clone()
        },
    ] {
        let invalid = Signed::sign(&destination, &invalid_offer).unwrap();
        assert!(authority
            .verify_relay_write_lease_recovery_ticket(&recovery_request(&invalid), &invalid)
            .is_err());
    }
    let substituted = Signed::sign(&fixture.worker, &refreshed_offer).unwrap();
    assert!(authority
        .verify_relay_write_lease_recovery_ticket(&recovery_request(&substituted), &substituted)
        .is_err());
    let different = Signed::sign(
        &destination,
        &RelayMoveTicket {
            expires_at: offer.expires_at + 1,
            ..offer.clone()
        },
    )
    .unwrap();
    assert!(authority
        .stop_relay_write_lease(&stop_request, &different, &pin, None)
        .is_err());
    let next = Signed::sign(&fixture.worker, &fixture.offer(base + 1, 2)).unwrap();
    assert!(authority
        .issue_relay_write_lease(&fixture.lease_request(&next, &fixture.founder, 2), &next)
        .is_err());
    assert_eq!(
        authority
            .issue_relay_write_lease(&old_request, &old_offer)
            .unwrap(),
        lease
    );
    let status = authority
        .relay_write_lease_status(&fixture.status_request(&fixture.founder))
        .unwrap();
    assert_eq!(status.stop, Some(stop.clone()));
    assert!(matches!(
        status.wait,
        Some(RelayWriteLeaseWait::Waiting { .. })
    ));
    assert_eq!(status.highest_expires_at, cut.deadline);
    assert_eq!(status.renewal, 1);

    let resume_request = RelayWriteLeaseResumeRequest {
        account: fixture.account.clone(),
        actor: SigningIdentity::from_key(&fixture.founder),
        location_digest: fixture.location_digest.clone(),
        operation_id: "a".repeat(32),
        stop_digest: stop.digest::<RelayWriteLeaseStop>().unwrap(),
    };
    let resume = Signed::sign(&fixture.founder, &resume_request).unwrap();
    let wrong_location = Signed::sign(
        &fixture.founder,
        &RelayWriteLeaseResumeRequest {
            location_digest: "0".repeat(64),
            ..resume.read().unwrap()
        },
    )
    .unwrap();
    assert!(authority.resume_relay_write_lease(&wrong_location).is_err());

    let resumed = authority.resume_relay_write_lease(&resume).unwrap();
    assert!(authority
        .export_native_recovery_sections(&refreshed_request, &refreshed)
        .is_err());
    assert!(authority
        .verify_relay_write_lease_recovery_ticket(&refreshed_request, &refreshed)
        .is_err());
    let receipt: RelayWriteLeaseResume =
        resumed.verify(&fixture.authority.verifying_key()).unwrap();
    assert_eq!(receipt.stop_digest, resume_request.stop_digest);
    assert_eq!(receipt.operation_id, resume_request.operation_id);
    assert!(receipt.resumed_at >= cut.stopped_at);
    let status = authority
        .relay_write_lease_status(&fixture.status_request(&fixture.founder))
        .unwrap();
    assert!(status.stop.is_none() && status.wait.is_none());
    assert_eq!(status.highest_expires_at, cut.deadline);
    assert_eq!(status.renewal, 1);
    assert!(matches!(
        authority.stop_relay_write_lease(&stop_request, &ticket, &pin, Some(&pin.signing_key)),
        Err(Error::IdentityConflict)
    ));

    let next_lease = authority
        .issue_relay_write_lease(&fixture.lease_request(&next, &fixture.founder, 2), &next)
        .unwrap();
    let next_pin = MoveDestinationPin {
        request_id: "e".repeat(64),
        ..pin
    };
    let next_ticket = Signed::sign(
        &destination,
        &RelayMoveTicket {
            request_id: next_pin.request_id.clone(),
            ..offer
        },
    )
    .unwrap();
    let mut next_stop_request: RelayWriteLeaseStopRequest = stop_request.read().unwrap();
    next_stop_request.request_id = next_pin.request_id.clone();
    next_stop_request.ticket_digest = next_ticket.digest::<RelayMoveTicket>().unwrap();
    let next_stop = authority
        .stop_relay_write_lease(
            &Signed::sign(&fixture.founder, &next_stop_request).unwrap(),
            &next_ticket,
            &next_pin,
            Some(&next_pin.signing_key),
        )
        .unwrap();
    drop(authority);

    let mut authority = fixture.reopen();
    assert_eq!(
        authority.resume_relay_write_lease(&resume).unwrap(),
        resumed
    );
    let status = authority
        .relay_write_lease_status(&fixture.status_request(&fixture.founder))
        .unwrap();
    assert_eq!(status.stop, Some(next_stop));
    assert_eq!(status.renewal, 2);
    assert_eq!(status.highest_expires_at, cut.deadline + 1);
    assert_eq!(status.lease, Some(next_lease));
}
