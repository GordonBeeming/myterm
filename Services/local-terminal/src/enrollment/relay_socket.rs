use super::command::{provisioned_authority, saved_server};
use super::relay_access::{acknowledge_delivery, connection_settings, pending_delivery, Delivery};
use super::relay_delivery::{
    endpoint_proof, Receipt as SettingReceipt, Setting, PURPOSE as SETTING_PURPOSE,
};
use super::statements::decode;
use super::storage::{signing_key, validate_state_directory};
use super::{EnrollmentRequest, Error, Result, SigningIdentity};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::{SigningKey, VerifyingKey};
use futures_util::{SinkExt, StreamExt};
use serde::{de::DeserializeOwned, Deserialize};
use serde_json::json;
use std::collections::VecDeque;
use std::fs::{File, OpenOptions, TryLockError};
use std::future::Future;
use std::io;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::{sleep, sleep_until, timeout, Instant};
use tokio_tungstenite::tungstenite::{
    client::IntoClientRequest, error::ProtocolError, http::HeaderValue, protocol::WebSocketConfig,
    Error as SocketError, Message,
};
use tokio_tungstenite::WebSocketStream;

const MAX_CIPHERTEXT: usize = 65_536;
const ENDPOINT_BYTES: usize = 32;
const RECEIPT_BYTES: usize = 16;
const MAX_INCOMING: usize = ENDPOINT_BYTES + RECEIPT_BYTES + MAX_CIPHERTEXT;
const MAX_OUTSTANDING: usize = 24;
const MAX_CONTROLS: usize = 32;
const DIAL_TIMEOUT: Duration = Duration::from_secs(15);
const LIVE_TIMEOUT: Duration = Duration::from_secs(120);
const DELIVERY_TIMEOUT: Duration = Duration::from_secs(5);
const DEFER_BACKOFF: Duration = Duration::from_millis(100);
const ACCESS_CHECK: Duration = Duration::from_millis(250);
/// Checks in a row, about ten seconds, that the setting may go unread before the link gives up.
const ACCESS_FAILURES: u32 = 40;
const OPT_OUT_RECEIPT_BUDGET: Duration = Duration::from_millis(500);

pub enum Event {
    Connected(Connection),
    Disconnected,
    Frame(Incoming),
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Receipt([u8; RECEIPT_BYTES]);

pub struct Incoming {
    pub sender: [u8; ENDPOINT_BYTES],
    pub ciphertext: Vec<u8>,
    pub receipt: Receipt,
}

#[derive(Clone)]
pub struct Connection {
    commands: mpsc::Sender<Command>,
}

#[derive(Debug, Eq, PartialEq)]
pub enum SendError {
    InvalidFrame,
    Backpressure,
    Disconnected,
    PeerUnavailable,
}

impl Connection {
    pub async fn send(
        &self,
        destination: [u8; ENDPOINT_BYTES],
        ciphertext: Vec<u8>,
    ) -> std::result::Result<(), SendError> {
        if ciphertext.is_empty() || ciphertext.len() > MAX_CIPHERTEXT {
            return Err(SendError::InvalidFrame);
        }
        let (reply, result) = oneshot::channel();
        self.enqueue(Command::Send(Outgoing {
            destination,
            ciphertext,
            reply,
        }))?;
        result.await.unwrap_or(Err(SendError::Disconnected))
    }

    /// Release the relay queue only after the encrypted application has accepted or discarded the frame.
    pub fn acknowledge(&self, receipt: Receipt) -> std::result::Result<(), SendError> {
        self.enqueue(Command::Acknowledge(receipt))
    }

    fn enqueue(&self, command: Command) -> std::result::Result<(), SendError> {
        self.commands
            .try_send(command)
            .map_err(|error| match error {
                mpsc::error::TrySendError::Full(_) => SendError::Backpressure,
                mpsc::error::TrySendError::Closed(_) => SendError::Disconnected,
            })
    }
}

enum Command {
    Send(Outgoing),
    Acknowledge(Receipt),
}

struct Outgoing {
    destination: [u8; ENDPOINT_BYTES],
    ciphertext: Vec<u8>,
    reply: oneshot::Sender<std::result::Result<(), SendError>>,
}

struct Pending {
    outgoing: Outgoing,
    deadline: Instant,
    retry_at: Option<Instant>,
}

struct Identity {
    enrollment: EnrollmentRequest,
    authority: VerifyingKey,
    signer: SigningKey,
    settings: Delivery,
}

impl Identity {
    fn open(directory: &Path) -> Result<Option<Self>> {
        validate_state_directory(directory)?;
        let (_, enrollment, _) = saved_server(directory)?;
        let authority = provisioned_authority(directory, &enrollment.account)?;
        let signer = signing_key(&directory.join("server-signing.key"), false)?;
        if SigningIdentity::from_key(&signer) != enrollment.server {
            return Err(Error::IdentityConflict);
        }
        Ok(
            connection_settings(directory, &enrollment, &authority)?.map(|settings| Self {
                enrollment,
                authority,
                signer,
                settings,
            }),
        )
    }

    fn current(&self, directory: &Path) -> Result<bool> {
        Ok(
            connection_settings(directory, &self.enrollment, &self.authority)?.as_ref()
                == Some(&self.settings),
        )
    }

    fn pending_opt_out(&self, directory: &Path) -> Result<Option<Delivery>> {
        Ok(
            pending_delivery(directory, &self.enrollment, &self.authority)?.filter(|latest| {
                latest.selection == self.settings.selection
                    && !latest.intent.enabled
                    && latest.intent.revision > self.settings.intent.revision
            }),
        )
    }

    fn proof(&self, purpose: &str, nonce: &str, body: &[u8]) -> Result<String> {
        endpoint_proof(
            &self.signer,
            &self.settings.selection.location,
            &self.settings.intent.endpoint_id,
            purpose,
            nonce,
            body,
        )
    }
}

/// Drives the native relay connection for an explicitly enabled server. The foreground
/// session consumer supplies application-encrypted frames and owns its peer authentication.
/// Setting `enabled` to false cancels the entire generation, including inflight network I/O.
/// Startup requires an enabled, acknowledged setting. An already-authenticated socket can
/// carry one pending disable. Offline intent remains queued for an independently permitted contact.
pub async fn run(
    directory: PathBuf,
    mut enabled: watch::Receiver<bool>,
    events: mpsc::Sender<Event>,
) -> Result<()> {
    if !*enabled.borrow_and_update() {
        return Ok(());
    }
    let directory_for_open = directory.clone();
    let (lease, identity) = tokio::task::spawn_blocking(move || {
        let lease = relay_lease(&directory_for_open, true)?;
        lock_once(&lease)?;
        Ok::<_, Error>((lease, Identity::open(&directory_for_open)?))
    })
    .await
    .map_err(io::Error::other)??;
    let Some(identity) = identity else {
        return Ok(());
    };
    let identity = Arc::new(identity);
    let result = tokio::select! {
        biased;
        _ = wait_until_disabled(enabled, &events) => Ok(None),
        result = retry_connections(identity.clone(), &directory, &events) => result,
    };
    // The socket has already been dropped. A delayed storage write cannot hold shutdown open.
    drop(lease);
    if let Some(delivered) = result? {
        let acknowledged = tokio::task::spawn_blocking(move || {
            acknowledge_delivery(
                &directory,
                &identity.enrollment,
                &identity.authority,
                &delivered,
            )
        })
        .await
        .map_err(io::Error::other)?;
        if !matches!(acknowledged, Err(Error::RelayLocationChanged)) {
            acknowledged?;
        }
    }
    Ok(())
}

async fn wait_until_disabled(mut enabled: watch::Receiver<bool>, events: &mpsc::Sender<Event>) {
    loop {
        if !*enabled.borrow_and_update() {
            return;
        }
        tokio::select! {
            biased;
            result = enabled.changed() => if result.is_err() { return; },
            _ = events.closed() => return,
        }
    }
}

async fn watch_settings(directory: PathBuf, identity: Arc<Identity>) -> Result<()> {
    let mut failures = 0;
    loop {
        let (path, endpoint) = (directory.clone(), identity.clone());
        let still_current = tokio::task::spawn_blocking(move || endpoint.current(&path))
            .await
            .map_err(io::Error::other)?;
        match still_current {
            Ok(true) => failures = 0,
            Ok(false) => return Ok(()),
            // Another process writing to the store is no reason to drop live terminals.
            Err(Error::Store(_)) if failures < ACCESS_FAILURES => failures += 1,
            Err(error) => return Err(error),
        }
        sleep(ACCESS_CHECK).await;
    }
}

pub(super) fn wait_for_shutdown(directory: &Path) -> Result<()> {
    let lease = match relay_lease(directory, false) {
        Ok(lease) => lease,
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
    };
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    loop {
        match lock_once(&lease) {
            Err(Error::Io(error)) if error.kind() == io::ErrorKind::WouldBlock => {
                if std::time::Instant::now() >= deadline {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "The relay setting is disabled and the native connection is still stopping",
                    )
                    .into());
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            result => return result,
        }
    }
}

fn relay_lease(directory: &Path, create: bool) -> Result<File> {
    validate_state_directory(directory)?;
    let lease = OpenOptions::new()
        .read(true)
        .write(true)
        .create(create)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(directory.join("relay-socket.lock"))?;
    let metadata = lease.metadata()?;
    if !metadata.is_file()
        || metadata.mode() & 0o077 != 0
        || metadata.nlink() != 1
        || metadata.uid() != unsafe { libc::geteuid() }
    {
        return Err(Error::InvalidArtifact);
    }
    Ok(lease)
}

fn lock_once(lease: &File) -> Result<()> {
    lease
        .try_lock()
        .map_err(|error| match error {
            TryLockError::WouldBlock => io::ErrorKind::WouldBlock.into(),
            TryLockError::Error(error) => error,
        })
        .map_err(Error::Io)
}

async fn retry_connections(
    identity: Arc<Identity>,
    directory: &Path,
    events: &mpsc::Sender<Event>,
) -> Result<Option<Delivery>> {
    let relay = LocalRelay::from_environment(&identity.settings.selection.location.relay_origin)?;
    let mut builder = reqwest::Client::builder()
        .https_only(true)
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .timeout(DIAL_TIMEOUT);
    if let Some(relay) = &relay {
        builder = relay.apply(builder)?;
    }
    let client = builder
        .build()
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    retry_with_dial(identity.clone(), directory, events, || {
        dial(&identity, &client, relay.as_ref())
    })
    .await
}

/// A relay running on this Mac for an end to end test, reached under its real name with the
/// test's own certificate authority. Production builds never look for one.
struct LocalRelay {
    host: String,
    address: std::net::SocketAddr,
    authority: Vec<u8>,
}

impl LocalRelay {
    fn from_environment(origin: &str) -> Result<Option<Self>> {
        if cfg!(feature = "production") {
            return Ok(None);
        }
        let (address, authority) = match (
            std::env::var_os("MYTERM_TEST_RELAY_ADDRESS"),
            std::env::var_os("MYTERM_TEST_RELAY_CA"),
        ) {
            (Some(address), Some(authority)) => (address, authority),
            (None, None) => return Ok(None),
            // A half-configured test must not fall through to the real relay.
            _ => return Err(Error::InvalidRelayLocation),
        };
        let address = address
            .to_str()
            .and_then(|address| address.parse().ok())
            .ok_or(Error::InvalidRelayLocation)?;
        let authority = std::fs::read(authority)?;
        let host = origin
            .strip_prefix("https://")
            .and_then(|host| host.split([':', '/']).next())
            .ok_or(Error::InvalidRelayLocation)?
            .to_owned();
        Ok(Some(Self {
            host,
            address,
            authority,
        }))
    }

    fn apply(&self, builder: reqwest::ClientBuilder) -> Result<reqwest::ClientBuilder> {
        let certificate = reqwest::Certificate::from_pem(&self.authority)
            .map_err(|_| Error::InvalidRelayLocation)?;
        Ok(builder
            .resolve(&self.host, self.address)
            .add_root_certificate(certificate))
    }

    fn tls(&self) -> Result<tokio_tungstenite::Connector> {
        use rustls::pki_types::{pem::PemObject, CertificateDer};
        let mut roots = rustls::RootCertStore::empty();
        for certificate in CertificateDer::pem_slice_iter(&self.authority) {
            roots
                .add(certificate.map_err(|_| Error::InvalidRelayLocation)?)
                .map_err(|_| Error::InvalidRelayLocation)?;
        }
        let config = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .map_err(|_| Error::InvalidRelayLocation)?
        .with_root_certificates(roots)
        .with_no_client_auth();
        Ok(tokio_tungstenite::Connector::Rustls(Arc::new(config)))
    }
}

async fn retry_with_dial<S, F>(
    identity: Arc<Identity>,
    directory: &Path,
    events: &mpsc::Sender<Event>,
    mut dial: impl FnMut() -> F,
) -> Result<Option<Delivery>>
where
    S: AsyncRead + AsyncWrite + Unpin,
    F: Future<Output = Result<WebSocketStream<S>>>,
{
    let access = watch_settings(directory.to_owned(), identity.clone());
    tokio::pin!(access);
    let minimum_delay = Duration::from_millis(500);
    let mut delay = minimum_delay;
    loop {
        let dialed = tokio::select! {
            biased;
            changed = &mut access => return changed.map(|_| None),
            result = timeout(DIAL_TIMEOUT, dial()) => result,
        };
        let result = match dialed {
            Ok(Ok(socket)) => {
                match drive_while_current(
                    socket,
                    identity.clone(),
                    directory,
                    events,
                    access.as_mut(),
                )
                .await?
                {
                    SocketExit::Changed(acknowledged) => return Ok(acknowledged),
                    SocketExit::Closed { ready, result } => {
                        if ready {
                            publish(events, Event::Disconnected)?;
                            delay = minimum_delay;
                        }
                        result
                    }
                }
            }
            Ok(Err(error)) => Err(error),
            Err(_) => Err(Error::RelayDeliveryUnavailable),
        };
        match result {
            Err(Error::RelayDeliveryUnavailable) => {
                tokio::select! {
                    biased;
                    changed = &mut access => return changed.map(|_| None),
                    _ = sleep(delay) => {}
                }
                delay = (delay * 2).min(Duration::from_secs(30));
            }
            other => return other.map(|_| None),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Challenge {
    nonce: String,
    expires_at: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ConnectTicket {
    ticket: String,
    expires_at: u64,
}

async fn dial(
    identity: &Identity,
    client: &reqwest::Client,
    relay: Option<&LocalRelay>,
) -> Result<WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>> {
    let location = &identity.settings.selection.location;
    let endpoint_id = &identity.settings.intent.endpoint_id;
    let scope = format!("/v1/accounts/{}", location.relay_account_id);
    let challenge: Challenge = post(
        client.post(format!(
            "{}{scope}/endpoint-challenge",
            location.relay_origin
        )),
        json!({ "endpointId": endpoint_id, "purpose": "connect" }).to_string(),
    )
    .await?;
    fresh(challenge.expires_at)?;
    let body = json!({ "endpointId": endpoint_id }).to_string();
    let proof = identity.proof("connect", &challenge.nonce, body.as_bytes())?;
    let ticket: ConnectTicket = post(
        client
            .post(format!("{}{scope}/actions/connect", location.relay_origin))
            .header("MyTerm-Nonce", challenge.nonce)
            .header("MyTerm-Signature", proof),
        body,
    )
    .await?;
    fresh(ticket.expires_at)?;
    decode::<32>(&ticket.ticket).map_err(|_| Error::InvalidRelayResponse)?;
    let host = location
        .relay_origin
        .strip_prefix("https://")
        .ok_or(Error::InvalidRelayLocation)?;
    let mut request = format!("wss://{host}{scope}/socket?flow=1")
        .into_client_request()
        .map_err(socket_failure)?;
    let mut authorization = HeaderValue::from_str(&format!("Bearer {}", ticket.ticket))
        .map_err(|_| Error::InvalidRelayResponse)?;
    authorization.set_sensitive(true);
    request.headers_mut().insert("Authorization", authorization);
    let config = WebSocketConfig::default()
        .read_buffer_size(MAX_INCOMING)
        .write_buffer_size(0)
        .max_write_buffer_size(MAX_INCOMING * 2)
        .max_message_size(Some(MAX_INCOMING))
        .max_frame_size(Some(MAX_INCOMING));
    let connected = match relay {
        None => tokio_tungstenite::connect_async_with_config(request, Some(config), true).await,
        Some(relay) => {
            let stream = tokio::net::TcpStream::connect(relay.address).await?;
            stream.set_nodelay(true)?;
            tokio_tungstenite::client_async_tls_with_config(
                request,
                stream,
                Some(config),
                Some(relay.tls()?),
            )
            .await
        }
    };
    connected.map(|(socket, _)| socket).map_err(socket_failure)
}

async fn post<T: DeserializeOwned>(request: reqwest::RequestBuilder, body: String) -> Result<T> {
    let mut response = request
        .header("Content-Type", "application/json")
        .header("Accept", "application/json")
        .body(body)
        .send()
        .await
        .map_err(|_| Error::RelayDeliveryUnavailable)?;
    if !response.status().is_success() {
        return Err(match response.status().as_u16() {
            408 | 429 | 500..=599 => Error::RelayDeliveryUnavailable,
            _ => Error::RelayDeliveryRejected,
        });
    }
    let mut buffer = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| Error::RelayDeliveryUnavailable)?
    {
        if chunk.len() > 8192 - buffer.len() {
            return Err(Error::InvalidRelayResponse);
        }
        buffer.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&buffer).map_err(|_| Error::InvalidRelayResponse)
}

fn fresh(expires_at: u64) -> Result<()> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Clock)?;
    if u128::from(expires_at) <= now.as_millis() {
        return Err(Error::InvalidRelayResponse);
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Control {
    Challenge(Liveness),
    Ready(Ready),
    Queued(Queued),
    Deferred(Deferred),
    Unavailable(Unavailable),
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Liveness {
    challenge: String,
    nonce: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Ready {
    ready: bool,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Queued {
    queued: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Deferred {
    deferred: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Unavailable {
    unavailable: String,
}

enum SocketExit {
    Changed(Option<Delivery>),
    Closed { ready: bool, result: Result<()> },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SettingAcknowledgment {
    relay_setting: SettingReceipt,
}

#[derive(Default)]
struct DriveState {
    ready: bool,
    last_nonce: Option<String>,
    writing_application: bool,
}

async fn drive_while_current<S, F>(
    mut socket: WebSocketStream<S>,
    identity: Arc<Identity>,
    directory: &Path,
    events: &mpsc::Sender<Event>,
    access: Pin<&mut F>,
) -> Result<SocketExit>
where
    S: AsyncRead + AsyncWrite + Unpin,
    F: Future<Output = Result<()>> + ?Sized,
{
    let mut state = DriveState::default();
    tokio::select! {
        biased;
        changed = access => {
            // Cancel the application drive before inspecting the pending notice. A cancelled
            // binary send might have buffered bytes that a later send would flush.
            changed?;
            if !state.ready { return Ok(SocketExit::Changed(None)); }
            publish(events, Event::Disconnected)?;
            let Some(nonce) = state.last_nonce.filter(|_| !state.writing_application) else {
                return Ok(SocketExit::Changed(None));
            };
            let acknowledged = timeout(OPT_OUT_RECEIPT_BUDGET,
                finish_live_opt_out(&mut socket, identity, directory, &nonce)).await;
            let receipt = match acknowledged {
                Ok(Ok(receipt)) => receipt,
                Err(_) | Ok(Err(Error::RelayDeliveryUnavailable | Error::RelayDeliveryRejected | Error::InvalidRelayResponse)) => None,
                Ok(Err(error)) => return Err(error),
            };
            Ok(SocketExit::Changed(receipt))
        }
        result = drive(&mut socket, &identity, events, &mut state) => {
            Ok(SocketExit::Closed { ready: state.ready, result })
        }
    }
}

async fn finish_live_opt_out<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut WebSocketStream<S>,
    identity: Arc<Identity>,
    directory: &Path,
    nonce: &str,
) -> Result<Option<Delivery>> {
    let read = identity.clone();
    let path = directory.to_owned();
    let pending = tokio::task::spawn_blocking(move || read.pending_opt_out(&path))
        .await
        .map_err(io::Error::other)??;
    let Some(delivery) = pending else {
        return Ok(None);
    };
    Ok(send_opt_out(socket, &identity, &delivery, nonce)
        .await?
        .then_some(delivery))
}

async fn send_opt_out<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut WebSocketStream<S>,
    identity: &Identity,
    delivery: &Delivery,
    nonce: &str,
) -> Result<bool> {
    #[derive(serde::Serialize)]
    #[serde(rename_all = "camelCase")]
    struct OptOut<'a> {
        relay_setting: Setting<'a>,
        nonce: &'a str,
        proof: String,
    }

    let relay_setting = Setting::new(delivery);
    let proof = identity.proof(SETTING_PURPOSE, nonce, &relay_setting.body()?)?;
    let message = serde_json::to_string(&OptOut {
        relay_setting,
        nonce,
        proof,
    })
    .map_err(|_| Error::InvalidArtifact)?;
    socket
        .send(Message::Text(message.into()))
        .await
        .map_err(socket_failure)?;
    while let Some(message) = socket.next().await {
        match message.map_err(socket_failure)? {
            Message::Text(message) if message.len() <= 512 => {
                if let Ok(ack) = serde_json::from_str::<SettingAcknowledgment>(&message) {
                    return Ok(ack.relay_setting.matches(delivery));
                }
            }
            Message::Close(_) => break,
            _ => {}
        }
    }
    Ok(false)
}

async fn drive<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut WebSocketStream<S>,
    identity: &Identity,
    events: &mpsc::Sender<Event>,
    state: &mut DriveState,
) -> Result<()> {
    let (sender, mut commands) = mpsc::channel(MAX_CONTROLS);
    let mut connection = Some(Connection { commands: sender });
    let mut receipts = VecDeque::new();
    let mut pending: Option<Pending> = None;
    let mut liveness_deadline = Instant::now() + DIAL_TIMEOUT;
    loop {
        let delivery_deadline = pending.as_ref().map(|delivery| {
            delivery.retry_at.map_or(delivery.deadline, |retry_at| {
                retry_at.min(delivery.deadline)
            })
        });
        tokio::select! {
            _ = sleep_until(liveness_deadline) => return Err(Error::RelayDeliveryUnavailable),
            _ = optional_deadline(delivery_deadline) => {
                let delivery = pending.as_mut().ok_or(Error::InvalidRelayResponse)?;
                if Instant::now() >= delivery.deadline {
                    return Err(Error::RelayDeliveryUnavailable);
                }
                send_packet(socket, &delivery.outgoing, &mut state.writing_application).await?;
                delivery.retry_at = None;
            }
            command = commands.recv(), if state.ready => match command {
                Some(Command::Acknowledge(receipt)) => {
                    if receipts.pop_front() != Some(receipt) {
                        return Err(Error::InvalidRelayResponse);
                    }
                    write(socket, Message::Text(json!({ "ack": URL_SAFE_NO_PAD.encode(receipt.0) }).to_string().into())).await?;
                }
                Some(Command::Send(outgoing)) if pending.is_none() => {
                    if outgoing.reply.is_closed() { continue; }
                    send_packet(socket, &outgoing, &mut state.writing_application).await?;
                    pending = Some(Pending { outgoing, deadline: Instant::now() + DELIVERY_TIMEOUT, retry_at: None });
                }
                Some(Command::Send(outgoing)) => { let _ = outgoing.reply.send(Err(SendError::Backpressure)); }
                None => return Ok(()),
            },
            incoming = socket.next() => {
                match incoming.ok_or(Error::RelayDeliveryUnavailable)?.map_err(socket_failure)? {
                    Message::Text(text) if text.len() <= 512 => {
                        match serde_json::from_str::<Control>(&text).map_err(|_| Error::InvalidRelayResponse)? {
                            Control::Challenge(Liveness { challenge, nonce }) if challenge == "liveness"
                                && state.last_nonce.as_ref() != Some(&nonce) => {
                                let proof = identity.proof("liveness", &nonce, b"")?;
                                write(socket, Message::Text(json!({ "nonce": nonce, "proof": proof }).to_string().into())).await?;
                                state.last_nonce = Some(nonce);
                                if state.ready { liveness_deadline = Instant::now() + LIVE_TIMEOUT; }
                            }
                            Control::Ready(Ready { ready: true }) if state.last_nonce.is_some() => {
                                let connection = connection.take().ok_or(Error::InvalidRelayResponse)?;
                                publish(events, Event::Connected(connection))?;
                                state.ready = true;
                                liveness_deadline = Instant::now() + LIVE_TIMEOUT;
                            }
                            Control::Queued(Queued { queued }) if state.ready => {
                                let delivery = matching_delivery(pending.take(), &queued)?;
                                let _ = delivery.outgoing.reply.send(Ok(()));
                            }
                            Control::Unavailable(Unavailable { unavailable }) if state.ready => {
                                let delivery = matching_delivery(pending.take(), &unavailable)?;
                                let _ = delivery.outgoing.reply.send(Err(SendError::PeerUnavailable));
                            }
                            Control::Deferred(Deferred { deferred }) if state.ready => {
                                let mut delivery = matching_delivery(pending.take(), &deferred)?;
                                delivery.retry_at = Some(Instant::now() + DEFER_BACKOFF);
                                pending = Some(delivery);
                            }
                            _ => return Err(Error::InvalidRelayResponse),
                        }
                    }
                    Message::Binary(bytes) if state.ready && receipts.len() < MAX_OUTSTANDING => {
                        let frame = incoming_frame(&bytes)?;
                        receipts.push_back(frame.receipt);
                        publish(events, Event::Frame(frame))?;
                    }
                    Message::Ping(_) => timeout(DELIVERY_TIMEOUT, socket.flush()).await
                        .map_err(|_| Error::RelayDeliveryUnavailable)?.map_err(socket_failure)?,
                    Message::Pong(_) => {}
                    // A lease that ran out, a replaced socket and a refused frame all close an
                    // accepted endpoint. One that was removed is refused when it next dials.
                    Message::Close(frame) => return Err(match frame.map(|frame| u16::from(frame.code)) {
                        Some(4401) if !state.ready => Error::RelayDeliveryRejected,
                        _ => Error::RelayDeliveryUnavailable,
                    }),
                    _ => return Err(Error::InvalidRelayResponse),
                }
            }
        }
    }
}

async fn optional_deadline(deadline: Option<Instant>) {
    match deadline {
        Some(deadline) => sleep_until(deadline).await,
        None => std::future::pending::<()>().await,
    }
}

fn matching_delivery(delivery: Option<Pending>, destination: &str) -> Result<Pending> {
    let delivery = delivery.ok_or(Error::InvalidRelayResponse)?;
    if delivery.retry_at.is_some() || hex::encode(delivery.outgoing.destination) != destination {
        return Err(Error::InvalidRelayResponse);
    }
    Ok(delivery)
}

fn incoming_frame(bytes: &[u8]) -> Result<Incoming> {
    if bytes.len() <= ENDPOINT_BYTES + RECEIPT_BYTES || bytes.len() > MAX_INCOMING {
        return Err(Error::InvalidRelayResponse);
    }
    let (source, rest) = bytes.split_at(ENDPOINT_BYTES);
    let (receipt, ciphertext) = rest.split_at(RECEIPT_BYTES);
    Ok(Incoming {
        sender: source.try_into().map_err(|_| Error::InvalidRelayResponse)?,
        receipt: Receipt(
            receipt
                .try_into()
                .map_err(|_| Error::InvalidRelayResponse)?,
        ),
        ciphertext: ciphertext.to_vec(),
    })
}

async fn send_packet<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut WebSocketStream<S>,
    outgoing: &Outgoing,
    writing_application: &mut bool,
) -> Result<()> {
    let mut bytes = Vec::with_capacity(ENDPOINT_BYTES + outgoing.ciphertext.len());
    bytes.extend_from_slice(&outgoing.destination);
    bytes.extend_from_slice(&outgoing.ciphertext);
    *writing_application = true;
    write(socket, Message::Binary(bytes.into())).await?;
    *writing_application = false;
    Ok(())
}

async fn write<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut WebSocketStream<S>,
    message: Message,
) -> Result<()> {
    timeout(DELIVERY_TIMEOUT, socket.send(message))
        .await
        .map_err(|_| Error::RelayDeliveryUnavailable)?
        .map_err(socket_failure)
}

fn socket_failure(error: SocketError) -> Error {
    match error {
        SocketError::Protocol(ProtocolError::ResetWithoutClosingHandshake) => {
            Error::RelayDeliveryUnavailable
        }
        SocketError::Http(response)
            if !matches!(response.status().as_u16(), 408 | 429 | 500..=599) =>
        {
            Error::RelayDeliveryRejected
        }
        SocketError::Protocol(_) | SocketError::Capacity(_) | SocketError::Utf8(_) => {
            Error::InvalidRelayResponse
        }
        _ => Error::RelayDeliveryUnavailable,
    }
}

fn publish(events: &mpsc::Sender<Event>, event: Event) -> Result<()> {
    events
        .try_send(event)
        .map_err(|_| io::ErrorKind::BrokenPipe.into())
        .map_err(Error::Io)
}

#[cfg(test)]
#[path = "relay_socket_tests.rs"]
mod tests;
