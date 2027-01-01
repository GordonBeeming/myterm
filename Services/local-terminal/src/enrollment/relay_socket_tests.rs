use super::*;
use crate::enrollment::relay_access::{
    acknowledge_delivery, apply, install_location, pending_delivery, Operation,
};
use crate::enrollment::{RelayLocation, Signed};
use ed25519_dalek::Signature;
use rand::rngs::OsRng;
use sha2::{Digest, Sha256};
use std::os::unix::fs::PermissionsExt;
use tokio::io::{duplex, AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, DuplexStream};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::protocol::Role;

const ORIGIN: &str = "https://relay.example";

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn transports_bounded_ciphertext_with_liveness_and_ordered_worker_receipts() {
    let (_state, identity) = provision();
    let location = &identity.settings.selection.location;
    let key = identity.signer.verifying_key();
    let endpoint = identity.settings.intent.endpoint_id.clone();
    let account = location.account.clone();
    let (mut client, worker) = sockets().await;
    let (events, mut received) = mpsc::channel(8);
    let running = tokio::spawn(async move {
        drive(&mut client, &identity, &events, &mut DriveState::default()).await
    });
    let worker = tokio::spawn(async move {
        let mut worker = worker;
        let nonce = URL_SAFE_NO_PAD.encode([3; 32]);
        worker
            .send(text(json!({"challenge":"liveness","nonce":nonce})))
            .await
            .unwrap();
        let proof = next_json(&mut worker).await;
        let transcript = format!(
            "myterm-relay-endpoint-v1\n{ORIGIN}\n{account}\n{endpoint}\nliveness\n{nonce}\n{}",
            hex::encode(Sha256::digest([])),
        );
        let signature = URL_SAFE_NO_PAD
            .decode(proof["proof"].as_str().unwrap())
            .unwrap();
        key.verify_strict(
            transcript.as_bytes(),
            &Signature::from_slice(&signature).unwrap(),
        )
        .unwrap();
        worker.send(text(json!({"ready":true}))).await.unwrap();

        let peer = [5; 32];
        let receipt = [4; 16];
        let encrypted = vec![0xc4, 0xaa, 0xe1];
        worker
            .send(Message::Binary(
                [peer.as_slice(), receipt.as_slice(), &encrypted]
                    .concat()
                    .into(),
            ))
            .await
            .unwrap();
        assert_eq!(
            next_json(&mut worker).await,
            json!({"ack":URL_SAFE_NO_PAD.encode(receipt)})
        );

        let expected = [peer.as_slice(), &[0xc5, 0xab]].concat();
        assert_eq!(next_packet(&mut worker).await, expected);
        worker
            .send(text(json!({"deferred":hex::encode(peer)})))
            .await
            .unwrap();
        assert_eq!(next_packet(&mut worker).await, expected);
        worker
            .send(text(json!({"queued":hex::encode(peer)})))
            .await
            .unwrap();
    });

    let Event::Connected(connection) = next_event(&mut received).await else {
        panic!("expected connected relay");
    };
    let Event::Frame(frame) = next_event(&mut received).await else {
        panic!("expected relay frame");
    };
    assert_eq!(frame.sender, [5; 32]);
    assert_eq!(frame.ciphertext, [0xc4, 0xaa, 0xe1]);
    assert_eq!(
        connection.send([5; 32], vec![0; MAX_CIPHERTEXT + 1]).await,
        Err(SendError::InvalidFrame)
    );
    connection.acknowledge(frame.receipt).unwrap();
    assert_eq!(connection.send([5; 32], vec![0xc5, 0xab]).await, Ok(()));
    worker.await.unwrap();
    assert!(matches!(
        running.await.unwrap(),
        Err(Error::RelayDeliveryUnavailable)
    ));
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn durable_opt_out_stops_application_frames_and_closes_without_a_receipt() {
    let (state, identity, runtime, mut worker, mut events) =
        live_opt_out_fixture(MAX_INCOMING * 2).await;
    let Event::Connected(connection) = next_event(&mut events).await else {
        panic!("expected connected relay");
    };
    disable(&state, &identity);
    assert!(matches!(next_event(&mut events).await, Event::Disconnected));
    assert_eq!(
        connection.send([5; 32], vec![1]).await,
        Err(SendError::Disconnected)
    );
    verify_opt_out(&mut worker, &identity).await;

    let directory = state.path().to_owned();
    tokio::task::spawn_blocking(move || wait_for_shutdown(&directory))
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(runtime.await.unwrap(), SocketExit::Changed(None)));
    assert!(matches!(
        timeout(Duration::from_secs(1), worker.next())
            .await
            .unwrap(),
        None | Some(Err(_))
    ));
    let snapshot = pending_delivery(state.path(), &identity.enrollment, &identity.authority)
        .unwrap()
        .unwrap();
    assert!(!snapshot.intent.enabled);
    assert!(
        connection_settings(state.path(), &identity.enrollment, &identity.authority)
            .unwrap()
            .is_none()
    );
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn live_opt_out_receipt_cannot_clear_newer_intent() {
    let (state, identity, runtime, mut worker, mut events) =
        live_opt_out_fixture(MAX_INCOMING * 2).await;
    let Event::Connected(_connection) = next_event(&mut events).await else {
        panic!("expected connected relay");
    };
    disable(&state, &identity);
    assert!(matches!(next_event(&mut events).await, Event::Disconnected));
    verify_opt_out(&mut worker, &identity).await;
    let disabled_revision = identity.settings.intent.revision + 1;
    apply(
        state.path(),
        &identity.enrollment,
        Operation::Set {
            account: identity.enrollment.account.clone(),
            endpoint_id: identity.settings.intent.endpoint_id.clone(),
            revision: disabled_revision,
            enabled: true,
        },
    )
    .unwrap();
    worker
        .send(text(
            json!({"relaySetting":{"revision":disabled_revision,"enabled":false}}),
        ))
        .await
        .unwrap();
    let SocketExit::Changed(Some(old_receipt)) = runtime.await.unwrap() else {
        panic!("expected old exact receipt");
    };
    assert!(matches!(
        acknowledge_delivery(
            state.path(),
            &identity.enrollment,
            &identity.authority,
            &old_receipt
        ),
        Err(Error::RelayLocationChanged)
    ));
    let snapshot = pending_delivery(state.path(), &identity.enrollment, &identity.authority)
        .unwrap()
        .unwrap();
    assert!(snapshot.intent.enabled);
    assert_eq!(snapshot.intent.revision, disabled_revision + 1);
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn live_opt_out_acknowledges_exact_revision() {
    let (state, identity, runtime, mut worker, mut events) =
        live_opt_out_fixture(MAX_INCOMING * 2).await;
    let Event::Connected(_connection) = next_event(&mut events).await else {
        panic!("expected connected relay");
    };
    disable(&state, &identity);
    assert!(matches!(next_event(&mut events).await, Event::Disconnected));
    verify_opt_out(&mut worker, &identity).await;
    worker.send(text(json!({"relaySetting":{"revision":identity.settings.intent.revision + 1,"enabled":false}}))).await.unwrap();
    let SocketExit::Changed(Some(delivery)) = runtime.await.unwrap() else {
        panic!("expected exact receipt");
    };
    acknowledge_delivery(
        state.path(),
        &identity.enrollment,
        &identity.authority,
        &delivery,
    )
    .unwrap();
    assert!(
        pending_delivery(state.path(), &identity.enrollment, &identity.authority)
            .unwrap()
            .is_none()
    );
    assert!(
        connection_settings(state.path(), &identity.enrollment, &identity.authority)
            .unwrap()
            .is_none()
    );
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn opt_out_does_not_flush_an_interrupted_application_frame_to_send_a_notice() {
    let (state, identity, runtime, mut worker, mut events) = live_opt_out_fixture(4096).await;
    let Event::Connected(connection) = next_event(&mut events).await else {
        panic!("expected connected relay");
    };
    let sending =
        tokio::spawn(async move { connection.send([5; 32], vec![1; MAX_CIPHERTEXT]).await });
    let mut header = [0; 2];
    // Seeing this prefix proves the application write started. The fixture capacity
    // holds only part of its ciphertext, so flushing a final setting would leak it.
    timeout(
        Duration::from_secs(1),
        worker.get_mut().read_exact(&mut header),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(header[0] & 0x0f, 2);
    disable(&state, &identity);
    assert!(matches!(next_event(&mut events).await, Event::Disconnected));
    assert!(matches!(runtime.await.unwrap(), SocketExit::Changed(None)));
    assert_eq!(sending.await.unwrap(), Err(SendError::Disconnected));
    let mut remainder = Vec::new();
    timeout(
        Duration::from_secs(1),
        worker.get_mut().read_to_end(&mut remainder),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(remainder.len() < MAX_CIPHERTEXT);
    assert!(
        pending_delivery(state.path(), &identity.enrollment, &identity.authority)
            .unwrap()
            .is_some()
    );
}

async fn live_opt_out_fixture(
    capacity: usize,
) -> (
    tempfile::TempDir,
    Arc<Identity>,
    tokio::task::JoinHandle<SocketExit>,
    WebSocketStream<DuplexStream>,
    mpsc::Receiver<Event>,
) {
    let (state, identity) = provision();
    let identity = Arc::new(identity);
    let (client, mut worker) = sockets_with_capacity(capacity).await;
    let directory = state.path().to_owned();
    let lease = relay_lease(state.path(), true).unwrap();
    lock_once(&lease).unwrap();
    let (events, received) = mpsc::channel(8);
    let runtime = tokio::spawn({
        let identity = identity.clone();
        async move {
            let access = watch_settings(directory.clone(), identity.clone());
            tokio::pin!(access);
            let result =
                drive_while_current(client, identity, &directory, &events, access.as_mut())
                    .await
                    .unwrap();
            drop(lease);
            result
        }
    });
    let nonce = URL_SAFE_NO_PAD.encode([3; 32]);
    worker
        .send(text(json!({"challenge":"liveness","nonce":nonce})))
        .await
        .unwrap();
    next_json(&mut worker).await;
    worker.send(text(json!({"ready":true}))).await.unwrap();
    (state, identity, runtime, worker, received)
}

fn disable(state: &tempfile::TempDir, identity: &Identity) {
    apply(
        state.path(),
        &identity.enrollment,
        Operation::Set {
            account: identity.enrollment.account.clone(),
            endpoint_id: identity.settings.intent.endpoint_id.clone(),
            revision: identity.settings.intent.revision,
            enabled: false,
        },
    )
    .unwrap();
}

async fn verify_opt_out(worker: &mut WebSocketStream<DuplexStream>, identity: &Identity) {
    let notice = next_json(worker).await;
    let endpoint = &identity.settings.intent.endpoint_id;
    let revision = identity.settings.intent.revision + 1;
    let nonce = URL_SAFE_NO_PAD.encode([3; 32]);
    assert_eq!(notice["nonce"], nonce);
    assert_eq!(
        notice["relaySetting"],
        json!({"endpointId": endpoint, "revision": revision, "enabled": false})
    );
    let body = format!(r#"{{"endpointId":"{endpoint}","revision":{revision},"enabled":false}}"#);
    let transcript = [
        "myterm-relay-endpoint-v1",
        ORIGIN,
        &identity.enrollment.account,
        endpoint,
        "relay-setting",
        &nonce,
        &hex::encode(Sha256::digest(body.as_bytes())),
    ]
    .join("\n");
    let proof = URL_SAFE_NO_PAD
        .decode(notice["proof"].as_str().unwrap())
        .unwrap();
    identity
        .signer
        .verifying_key()
        .verify_strict(
            transcript.as_bytes(),
            &Signature::from_slice(&proof).unwrap(),
        )
        .unwrap();
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn explicit_opt_out_closes_a_pending_websocket_retry() {
    let (state, identity) = provision();
    let identity = Arc::new(identity);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let directory = state.path().to_owned();
    let (events, _rx) = mpsc::channel(1);
    let running = tokio::spawn({
        let identity = identity.clone();
        async move {
            retry_with_dial(identity, &directory, &events, || async {
                tokio_tungstenite::connect_async(format!("ws://{address}/relay"))
                    .await
                    .map(|(socket, _)| socket)
                    .map_err(socket_failure)
            })
            .await
        }
    });

    let (first, _) = timeout(Duration::from_secs(4), listener.accept())
        .await
        .unwrap()
        .unwrap();
    let mut method = [0; 4];
    let mut first = BufReader::new(first);
    timeout(Duration::from_secs(4), async {
        let mut line = String::new();
        first.read_line(&mut line).await.unwrap();
        assert_eq!(line, "GET /relay HTTP/1.1\r\n");
        loop {
            line.clear();
            assert_ne!(first.read_line(&mut line).await.unwrap(), 0);
            if line == "\r\n" {
                break;
            }
        }
    })
    .await
    .unwrap();
    first
        .get_mut()
        .write_all(
            b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        .await
        .unwrap();
    drop(first);

    let (mut retry, _) = timeout(Duration::from_secs(4), listener.accept())
        .await
        .unwrap()
        .unwrap();
    timeout(Duration::from_secs(4), retry.read_exact(&mut method))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&method, b"GET ");
    disable(&state, &identity);
    assert!(timeout(Duration::from_secs(4), running)
        .await
        .unwrap()
        .unwrap()
        .unwrap()
        .is_none());
    let mut request = Vec::new();
    timeout(Duration::from_secs(4), retry.read_to_end(&mut request))
        .await
        .unwrap()
        .unwrap();
    assert!(request.ends_with(b"\r\n\r\n"));
    assert!(timeout(Duration::from_millis(1250), listener.accept())
        .await
        .is_err());
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn a_closed_socket_is_dialled_again_whatever_code_closed_it() {
    use tokio_tungstenite::tungstenite::protocol::{frame::coding::CloseCode, CloseFrame};

    for code in [4400_u16, 4403, 4409] {
        let (state, identity) = provision();
        let identity = Arc::new(identity);
        let directory = state.path().to_owned();
        let (events, _received) = mpsc::channel(8);
        let dials = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counted = dials.clone();
        let running = tokio::spawn(async move {
            retry_with_dial(identity, &directory, &events, move || {
                counted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                async move {
                    let (client, mut worker) = sockets().await;
                    worker
                        .close(Some(CloseFrame {
                            code: CloseCode::from(code),
                            reason: "closed".into(),
                        }))
                        .await
                        .unwrap();
                    // Held so that the client reads the close rather than a broken pipe.
                    tokio::spawn(async move { while worker.next().await.is_some() {} });
                    Ok(client)
                }
            })
            .await
        });
        timeout(Duration::from_secs(5), async {
            while dials.load(std::sync::atomic::Ordering::SeqCst) < 2 {
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("no second dial after close {code}"));
        assert!(!running.is_finished());
        running.abort();
    }
}

fn provision() -> (tempfile::TempDir, Identity) {
    let state = tempfile::tempdir().unwrap();
    std::fs::set_permissions(state.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let authority = SigningKey::generate(&mut OsRng);
    let signer = SigningKey::generate(&mut OsRng);
    let enrollment = EnrollmentRequest {
        account: "1".repeat(64),
        credential: "2".repeat(64),
        name: "server".into(),
        relay_access: true,
        server: SigningIdentity::from_key(&signer),
    };
    let receipt = Signed::sign(
        &authority,
        &RelayLocation {
            account: enrollment.account.clone(),
            previous: enrollment.account.clone(),
            sequence: 0,
            relay_origin: ORIGIN.into(),
            relay_account_id: "31d3c66f-3d7e-45ad-b09a-1e4b7bf018d1".into(),
        },
    )
    .unwrap();
    let authority = authority.verifying_key();
    install_location(state.path(), &enrollment, &authority, receipt).unwrap();
    let pending = pending_delivery(state.path(), &enrollment, &authority)
        .unwrap()
        .unwrap();
    acknowledge_delivery(state.path(), &enrollment, &authority, &pending).unwrap();
    let settings = connection_settings(state.path(), &enrollment, &authority)
        .unwrap()
        .unwrap();
    (
        state,
        Identity {
            enrollment,
            settings,
            signer,
            authority,
        },
    )
}

async fn sockets() -> (WebSocketStream<DuplexStream>, WebSocketStream<DuplexStream>) {
    sockets_with_capacity(MAX_INCOMING * 2).await
}

async fn sockets_with_capacity(
    capacity: usize,
) -> (WebSocketStream<DuplexStream>, WebSocketStream<DuplexStream>) {
    let (client, server) = duplex(capacity);
    (
        WebSocketStream::from_raw_socket(client, Role::Client, None).await,
        WebSocketStream::from_raw_socket(server, Role::Server, None).await,
    )
}

fn text(value: serde_json::Value) -> Message {
    Message::Text(value.to_string().into())
}

async fn next_message(socket: &mut WebSocketStream<DuplexStream>) -> Message {
    timeout(Duration::from_secs(2), socket.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap()
}

async fn next_json(socket: &mut WebSocketStream<DuplexStream>) -> serde_json::Value {
    let Message::Text(message) = next_message(socket).await else {
        panic!("expected JSON relay message");
    };
    serde_json::from_str(&message).unwrap()
}

async fn next_packet(socket: &mut WebSocketStream<DuplexStream>) -> Vec<u8> {
    let Message::Binary(bytes) = next_message(socket).await else {
        panic!("expected binary relay frame");
    };
    bytes.to_vec()
}

async fn next_event(events: &mut mpsc::Receiver<Event>) -> Event {
    timeout(Duration::from_secs(2), events.recv())
        .await
        .unwrap()
        .unwrap()
}
