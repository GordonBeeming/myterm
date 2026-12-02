use crate::direct::PendingRelay;
use myterm_server::enrollment::{relay_channel::ServerIdentity, relay_socket};
use std::collections::BTreeMap;
use std::io;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc as blocking, Arc};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{mpsc, watch, Mutex};
use tokio::task::JoinHandle;

pub(crate) const MAX_RELAY_PEERS: usize = 4;
const PEER_QUEUE: usize = 4;
const MAX_CHUNK: usize = 16 * 1024;
const PIN_REFRESH: Duration = Duration::from_millis(250);

type Peer = [u8; 32];
type PinSource = dyn Fn(&Peer) -> io::Result<Option<[u8; 32]>> + Send + Sync;

pub(crate) struct RelayIngress {
    candidates: blocking::Receiver<RelayCandidate>,
    stop: watch::Sender<bool>,
}

pub(crate) struct RelayCandidate {
    pub tls: PendingRelay,
    pub client_id: [u8; 16],
    pub authorized: Arc<AtomicBool>,
}

impl RelayIngress {
    pub fn start(
        directory: PathBuf,
        approved_pin: impl Fn(&Peer) -> io::Result<Option<[u8; 32]>> + Send + Sync + 'static,
    ) -> io::Result<Self> {
        let server = ServerIdentity::load(&directory).map_err(io::Error::other)?;
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        let (enabled, permission) = watch::channel(true);
        let (offers, candidates) = blocking::sync_channel(MAX_RELAY_PEERS);
        let pins: Arc<PinSource> = Arc::new(approved_pin);
        std::thread::Builder::new()
            .name("myterm-relay-ingress".into())
            .spawn(move || {
                let result = runtime.block_on(async {
                    let (events, inbox) = mpsc::channel(32);
                    tokio::select! {
                        result = relay_socket::run(directory, permission, events) =>
                            result.map_err(io::Error::other),
                        result = bridge(server, pins, inbox, offers) => result,
                    }
                });
                if let Err(error) = result {
                    eprintln!("Native relay ingress stopped: {error}");
                }
            })?;
        Ok(Self {
            candidates,
            stop: enabled,
        })
    }

    pub fn take_candidate(&self) -> Option<RelayCandidate> {
        self.candidates.try_recv().ok()
    }
}

impl Drop for RelayIngress {
    fn drop(&mut self) {
        let _ = self.stop.send(false);
    }
}

struct Lane {
    input: mpsc::Sender<Vec<u8>>,
    pump: JoinHandle<io::Result<()>>,
    authorized: Arc<AtomicBool>,
    pin: [u8; 32],
}

impl Drop for Lane {
    fn drop(&mut self) {
        self.authorized.store(false, Ordering::Release);
        self.pump.abort();
    }
}

async fn bridge(
    server: ServerIdentity,
    pins: Arc<PinSource>,
    mut events: mpsc::Receiver<relay_socket::Event>,
    offers: blocking::SyncSender<RelayCandidate>,
) -> io::Result<()> {
    let mut active = None;
    let mut peers = BTreeMap::<Peer, Lane>::new();
    let outgoing = Arc::new(Mutex::new(()));
    let mut refresh = tokio::time::interval(PIN_REFRESH);
    refresh.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tokio::select! {
            biased;
            _ = refresh.tick(), if !peers.is_empty() => {
                let known = peers.iter().map(|(peer, lane)| (*peer, lane.pin)).collect::<Vec<_>>();
                let pins = pins.clone();
                let revoked = tokio::task::spawn_blocking(move || known.into_iter().filter_map(|(peer, pin)| {
                    (pins(&peer).ok().flatten() != Some(pin)).then_some(peer)
                }).collect::<Vec<_>>()).await.map_err(io::Error::other)?;
                peers.retain(|peer, lane| !lane.pump.is_finished() && !revoked.contains(peer));
            }
            event = events.recv() => {
                match event {
                    Some(relay_socket::Event::Connected(connection)) => {
                        peers.clear();
                        active = Some(connection);
                    }
                    Some(relay_socket::Event::Disconnected) => {
                        peers.clear();
                        active = None;
                    }
                    Some(relay_socket::Event::Frame(incoming)) => {
                        let connection = active.as_ref().ok_or(io::ErrorKind::NotConnected)?;
                        let peer = incoming.sender;
                        if peers.get(&peer).is_some_and(|lane| lane.pump.is_finished()) {
                            peers.remove(&peer);
                        }
                        if !peers.contains_key(&peer) && peers.len() < MAX_RELAY_PEERS {
                            let lookup = pins.clone();
                            let pin = tokio::task::spawn_blocking(move || lookup(&peer))
                                .await.map_err(io::Error::other)?;
                            if let Ok(Some(pin)) = pin {
                                match open_lane(&server, peer, pin, &offers, connection.clone(), outgoing.clone()) {
                                    Ok(lane) => { peers.insert(peer, lane); }
                                    Err(error) => eprintln!("Rejected native relay terminal lane: {error}"),
                                }
                            }
                        }
                        if peers.get(&peer).is_some_and(|lane| lane.input.try_send(incoming.ciphertext).is_err()) {
                            peers.remove(&peer);
                        }
                        // TLS handshake records also use this queue. A receipt releases only
                        // carrier storage; TLS opens the owner path after proof of possession.
                        connection.acknowledge(incoming.receipt).map_err(send_error)?;
                    }
                    None => return Ok(()),
                }
            }
        }
    }
}

fn open_lane(
    server: &ServerIdentity,
    peer: Peer,
    pin: [u8; 32],
    offers: &blocking::SyncSender<RelayCandidate>,
    connection: relay_socket::Connection,
    outgoing: Arc<Mutex<()>>,
) -> io::Result<Lane> {
    let tls = server.connection(peer, pin)?;
    let (local, remote) = UnixStream::pair()?;
    remote.set_nonblocking(true)?;
    let remote = tokio::net::UnixStream::from_std(remote)?;
    let authorized = Arc::new(AtomicBool::new(true));
    let candidate = RelayCandidate {
        tls: PendingRelay::new(local, tls)?,
        client_id: peer[..16]
            .try_into()
            .map_err(|_| io::ErrorKind::InvalidData)?,
        authorized: authorized.clone(),
    };
    offers
        .try_send(candidate)
        .map_err(|_| io::ErrorKind::WouldBlock)?;
    let (input, incoming) = mpsc::channel(PEER_QUEUE);
    let pump = tokio::spawn(forward_encrypted(
        remote, peer, connection, outgoing, incoming,
    ));
    Ok(Lane {
        input,
        pump,
        authorized,
        pin,
    })
}

async fn forward_encrypted(
    mut remote: tokio::net::UnixStream,
    peer: Peer,
    connection: relay_socket::Connection,
    outgoing: Arc<Mutex<()>>,
    mut incoming: mpsc::Receiver<Vec<u8>>,
) -> io::Result<()> {
    let (mut read, mut write) = remote.split();
    let receive = async {
        while let Some(ciphertext) = incoming.recv().await {
            write.write_all(&ciphertext).await?;
        }
        Ok(())
    };
    let send = async {
        let mut buffer = vec![0; MAX_CHUNK];
        loop {
            let count = read.read(&mut buffer).await?;
            if count == 0 {
                return Ok(());
            }
            let _ordered = outgoing.lock().await;
            connection
                .send(peer, buffer[..count].to_vec())
                .await
                .map_err(send_error)?;
        }
    };
    tokio::select! {
        result = receive => result,
        result = send => result,
    }
}

fn send_error(error: relay_socket::SendError) -> io::Error {
    match error {
        relay_socket::SendError::InvalidFrame => io::ErrorKind::InvalidData.into(),
        relay_socket::SendError::Backpressure => io::ErrorKind::WouldBlock.into(),
        relay_socket::SendError::Disconnected | relay_socket::SendError::PeerUnavailable => {
            io::ErrorKind::NotConnected.into()
        }
    }
}

#[cfg(test)]
pub(crate) fn fixture() -> (RelayIngress, blocking::SyncSender<RelayCandidate>) {
    let (offers, candidates) = blocking::sync_channel(MAX_RELAY_PEERS);
    let (stop, _) = watch::channel(true);
    (RelayIngress { candidates, stop }, offers)
}
