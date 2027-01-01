use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::{Signer, SigningKey};
use myterm_server::enrollment::{
    AccountGenesis, Authority, CredentialMode, IssueCredential, Signed, SigningIdentity,
};
use rand::rngs::OsRng;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::io::Write;
use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::sync::Barrier;

#[test]
fn server_relay_opt_out_survives_restart_and_requires_explicit_reenable() {
    let root = tempfile::tempdir().unwrap();
    let instance = root.path().join("server");
    let (account, endpoint, _) = provision(root.path(), &instance, true);

    let initial = status(&instance);
    assert_eq!(
        initial,
        json!({
            "account": account, "endpointId": endpoint,
            "revision": 0, "enabled": true, "pendingDelivery": false,
        })
    );
    let disabled = set(&instance, &initial, false);
    assert_eq!(
        disabled,
        json!({
            "account": account, "endpointId": endpoint,
            "revision": 1, "enabled": false, "pendingDelivery": true,
        })
    );
    assert_eq!(status(&instance), disabled);
    assert_eq!(set(&instance, &initial, false), disabled);

    let enabled = set(&instance, &disabled, true);
    assert_eq!(enabled["revision"], 2);
    assert_eq!(enabled["enabled"], true);
    assert_eq!(enabled["pendingDelivery"], true);
    assert_eq!(acknowledge(&instance, &disabled), enabled);

    let mut wrong_endpoint = enabled.clone();
    wrong_endpoint["endpointId"] = json!("f".repeat(64));
    let result = request(&instance, "relay-access", acknowledgement(&wrong_endpoint));
    assert!(!result.status.success());
    assert_eq!(status(&instance), enabled);
    assert_eq!(acknowledge(&instance, &enabled)["pendingDelivery"], false);
    assert_eq!(status(&instance)["pendingDelivery"], false);

    let result = request(&instance, "relay-access", setting(&initial, false));
    assert!(!result.status.success());
    assert_eq!(status(&instance)["enabled"], true);
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn restart_leaves_an_offline_opt_out_pending_without_starting_the_relay() {
    use myterm_server::enrollment::relay_socket;
    use std::time::Duration;
    use tokio::sync::{mpsc, watch};

    let root = tempfile::tempdir().unwrap();
    let instance = root.path().join("server");
    let (account, _, authority) = provision(root.path(), &instance, true);
    let disabled = set(&instance, &status(&instance), false);
    let (selected, _) = location(&authority, &account, 0, &account, "https://relay.example");
    success(request(&instance, "relay-location", selected));

    let (_permission, enabled) = watch::channel(true);
    let (events, mut received) = mpsc::channel(8);
    tokio::time::timeout(
        Duration::from_secs(2),
        relay_socket::run(instance.clone(), enabled, events),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(received.recv().await.is_none());
    assert_eq!(status(&instance), disabled);
}

#[test]
fn concurrent_server_relay_opt_outs_commit_one_revision() {
    let root = tempfile::tempdir().unwrap();
    let instance = root.path().join("server");
    provision(root.path(), &instance, true);
    let initial = status(&instance);
    let barrier = Barrier::new(6);

    let outcomes = std::thread::scope(|scope| {
        let contenders: Vec<_> = (0..6)
            .map(|_| {
                scope.spawn(|| {
                    barrier.wait();
                    set(&instance, &initial, false)
                })
            })
            .collect();
        contenders
            .into_iter()
            .map(|thread| thread.join().unwrap())
            .collect::<Vec<_>>()
    });
    let disabled = status(&instance);
    assert_eq!(disabled["revision"], 1);
    assert_eq!(disabled["enabled"], false);
    assert_eq!(disabled["pendingDelivery"], true);
    assert!(outcomes.iter().all(|outcome| outcome == &disabled));
    assert_eq!(acknowledge(&instance, &disabled)["pendingDelivery"], false);
    assert_eq!(status(&instance)["enabled"], false);
}

#[test]
fn native_relay_delivery_requires_a_current_authority_signed_location() {
    let root = tempfile::tempdir().unwrap();
    let instance = root.path().join("server");
    let (account, _, authority) = provision(root.path(), &instance, true);
    let disabled = set(&instance, &status(&instance), false);

    let no_location = run(&instance, "relay-deliver", None);
    assert!(!no_location.status.success());
    assert!(String::from_utf8_lossy(&no_location.stderr).contains("trusted relay location"));
    assert_eq!(status(&instance), disabled);

    let (first, first_digest) =
        location(&authority, &account, 0, &account, "https://relay.example");
    let impostor = SigningKey::generate(&mut OsRng);
    let (foreign, _) = location(&impostor, &account, 0, &account, "https://relay.example");
    assert!(!request(&instance, "relay-location", foreign)
        .status
        .success());
    assert_eq!(
        success(request(&instance, "relay-location", first.clone()))["sequence"],
        0
    );
    assert!(
        !request(&instance, "relay-access", acknowledgement(&disabled))
            .status
            .success()
    );

    let (gap, _) = location(
        &authority,
        &account,
        2,
        &first_digest,
        "https://gap.example",
    );
    assert!(!request(&instance, "relay-location", gap).status.success());
    let (wrong_parent, _) = location(&authority, &account, 1, &account, "https://fork.example");
    assert!(!request(&instance, "relay-location", wrong_parent)
        .status
        .success());
    let (unsafe_origin, _) = location(
        &authority,
        &account,
        1,
        &first_digest,
        "https://relay.example/redirect",
    );
    assert!(!request(&instance, "relay-location", unsafe_origin)
        .status
        .success());

    let (new_location, _) = location(
        &authority,
        &account,
        1,
        &first_digest,
        "https://new.example",
    );
    let selection = success(request(&instance, "relay-location", new_location.clone()));
    assert_eq!(selection["relayOrigin"], "https://new.example");
    assert_eq!(selection["sequence"], 1);
    assert_eq!(
        success(request(&instance, "relay-location", new_location)),
        selection
    );
    assert!(!request(&instance, "relay-location", first).status.success());
    assert_eq!(status(&instance), disabled);
}

#[test]
fn explicit_provisioned_opt_in_is_pending_when_the_first_location_is_installed() {
    for provisioned_opt_in in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let instance = root.path().join("server");
        let (account, _, authority) = provision(root.path(), &instance, provisioned_opt_in);
        let (receipt, _) = location(&authority, &account, 0, &account, "https://relay.example");
        success(request(&instance, "relay-location", receipt));
        let current = status(&instance);
        assert_eq!(current["revision"], i64::from(provisioned_opt_in));
        assert_eq!(current["enabled"], provisioned_opt_in);
        assert_eq!(current["pendingDelivery"], provisioned_opt_in);
    }
}

fn location(
    authority: &SigningKey,
    account: &str,
    sequence: i64,
    previous: &str,
    origin: &str,
) -> (Value, String) {
    let statement = serde_json::to_vec(&json!({
        "account": account, "sequence": sequence, "previous": previous, "relayOrigin": origin,
        "relayAccountId": "31d3c66f-3d7e-45ad-b09a-1e4b7bf018d1",
    }))
    .unwrap();
    let mut transcript = b"myterm-account-v1:relay-location\0".to_vec();
    transcript.extend_from_slice(&statement);
    let signature = authority.sign(&transcript);
    (
        json!({"statement": URL_SAFE_NO_PAD.encode(&statement),
            "signature": URL_SAFE_NO_PAD.encode(signature.to_bytes()),
        }),
        hex::encode(Sha256::digest(&transcript)),
    )
}

fn status(instance: &Path) -> Value {
    success(request(
        instance,
        "relay-access",
        json!({"operation": "status"}),
    ))
}

fn setting(current: &Value, enabled: bool) -> Value {
    json!({
        "operation": "set", "account": current["account"], "endpointId": current["endpointId"],
        "revision": current["revision"], "enabled": enabled,
    })
}

fn set(instance: &Path, current: &Value, enabled: bool) -> Value {
    success(request(instance, "relay-access", setting(current, enabled)))
}

fn acknowledgement(intent: &Value) -> Value {
    json!({
        "operation": "acknowledge", "account": intent["account"], "endpointId": intent["endpointId"],
        "revision": intent["revision"], "enabled": intent["enabled"],
    })
}

fn acknowledge(instance: &Path, intent: &Value) -> Value {
    success(request(instance, "relay-access", acknowledgement(intent)))
}

fn provision(root: &Path, instance: &Path, relay_access: bool) -> (String, String, SigningKey) {
    let first_client = SigningKey::generate(&mut OsRng);
    let issuer = SigningKey::generate(&mut OsRng);
    let holder = SigningKey::generate(&mut OsRng);
    let genesis = Signed::sign(
        &first_client,
        &AccountGenesis::new(&first_client, &issuer, &mut OsRng),
    )
    .unwrap();
    let account = AccountGenesis::anchor(&genesis).unwrap();
    let mut authority =
        Authority::open(&root.join("issuer"), &genesis, account.clone(), &issuer).unwrap();
    let issuance = Signed::sign(
        &first_client,
        &IssueCredential {
            account: account.clone(),
            operation: "1".repeat(32),
            creator: SigningIdentity::from_key(&first_client),
            holder: SigningIdentity::from_key(&holder),
            mode: CredentialMode::Reusable,
            lifetime_seconds: None,
        },
    )
    .unwrap();
    let credential = authority.issue(&issuance).unwrap();
    let response = success(request(
        instance,
        "prepare-server",
        json!({
            "binding": { "anchor": account, "genesis": genesis }, "pinnedAnchor": account,
            "credential": credential, "holderSeed": URL_SAFE_NO_PAD.encode(holder.to_bytes()),
            "name": "Build server", "relayAccess": relay_access,
        }),
    ));
    let server: SigningIdentity = serde_json::from_value(response["server"].clone()).unwrap();
    (account, server.id().unwrap(), issuer)
}

fn request(instance: &Path, operation: &str, input: Value) -> Output {
    run(instance, operation, Some(input))
}

fn run(instance: &Path, operation: &str, input: Option<Value>) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_myterm-server"))
        .arg("enrollment")
        .arg(operation)
        .arg(instance)
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    if let Some(input) = input {
        serde_json::to_writer(child.stdin.as_mut().unwrap(), &input).unwrap();
        child.stdin.take().unwrap().flush().unwrap();
    }
    child.wait_with_output().unwrap()
}

fn success(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}
