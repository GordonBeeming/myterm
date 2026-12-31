use rustls::pki_types::{pem::PemObject, CertificateDer, PrivateKeyDer};
use rustls::{ServerConfig, ServerConnection, StreamOwned};
use std::fs::{File, OpenOptions};
use std::io::{self, BufReader, Read, Write};
use std::net::{IpAddr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

const MAX_RECORD: usize = 16 * 1024;
const MAX_PENDING_DIRECT: usize = 8;
const ALPN: &[u8] = b"myterm-direct-terminal/1";
pub const TIMEOUT: Duration = Duration::from_secs(5);
const HEALTH_INTERVAL: Duration = Duration::from_secs(1);
type TlsStream = StreamOwned<ServerConnection, TlsCarrier>;

enum TlsCarrier {
    Tcp(TcpStream),
    Relay(UnixStream),
}

impl TlsCarrier {
    fn shutdown_write(&self) -> io::Result<()> {
        match self {
            Self::Tcp(stream) => stream.shutdown(Shutdown::Write),
            Self::Relay(stream) => stream.shutdown(Shutdown::Write),
        }
    }
}

impl AsRawFd for TlsCarrier {
    fn as_raw_fd(&self) -> RawFd {
        match self {
            Self::Tcp(stream) => stream.as_raw_fd(),
            Self::Relay(stream) => stream.as_raw_fd(),
        }
    }
}

impl Read for TlsCarrier {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::Tcp(stream) => stream.read(bytes),
            Self::Relay(stream) => stream.read(bytes),
        }
    }
}

impl Write for TlsCarrier {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        match self {
            Self::Tcp(stream) => stream.write(bytes),
            Self::Relay(stream) => stream.write(bytes),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Tcp(stream) => stream.flush(),
            Self::Relay(stream) => stream.flush(),
        }
    }
}

pub struct DirectListener {
    pub listener: TcpListener,
    tls: Arc<ServerConfig>,
    credential: Zeroizing<[u8; 32]>,
}

impl DirectListener {
    pub fn bind(
        address: SocketAddr,
        certificate: &Path,
        private_key: &Path,
        credential: &Path,
    ) -> io::Result<Self> {
        if pending_limit(crate::server::descriptor_budget()?) == 0 {
            return Err(io::Error::other(
                "No descriptors are available for Direct admission",
            ));
        }
        let mut secret = Zeroizing::new([0u8; 32]);
        let mut file = open_secret(credential)?;
        file.read_exact(secret.as_mut())?;
        let mut extra = [0u8; 1];
        if file.read(&mut extra)? != 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Direct client credential must contain 32 binary bytes",
            ));
        }
        let certificate = CertificateDer::from_pem_file(certificate).map_err(io::Error::other)?;
        let private_key = PrivateKeyDer::from_pem_reader(BufReader::new(open_secret(private_key)?))
            .map_err(io::Error::other)?;
        let mut config =
            ServerConfig::builder_with_provider(rustls::crypto::ring::default_provider().into())
                .with_protocol_versions(&[&rustls::version::TLS13])
                .map_err(io::Error::other)?
                .with_no_client_auth()
                .with_single_cert(vec![certificate], private_key)
                .map_err(io::Error::other)?;
        config.alpn_protocols = vec![ALPN.to_vec()];
        // Require a fresh proof of possession on every new transport.
        config.send_tls13_tickets = 0;
        let listener = TcpListener::bind(address)?;
        listener.set_nonblocking(true)?;
        Ok(Self {
            listener,
            tls: Arc::new(config),
            credential: secret,
        })
    }

    pub fn accept(&self) -> io::Result<Option<PendingDirect>> {
        let (socket, address) = self.listener.accept()?;
        // A peer can reset between accept and the socket option calls.
        if let Err(error) = socket
            .set_nonblocking(true)
            .and_then(|_| socket.set_nodelay(true))
        {
            log_error!("Could not configure a direct terminal client: {error}");
            return Ok(None);
        }

        let mut tls = ServerConnection::new(Arc::clone(&self.tls)).map_err(io::Error::other)?;
        tls.set_buffer_limit(Some(32 * 1024));
        Ok(Some(PendingDirect {
            stream: StreamOwned::new(tls, TlsCarrier::Tcp(socket)),
            source: address.ip().to_canonical(),
            deadline: Instant::now() + TIMEOUT,
            received: Zeroizing::new([0; 32]),
            count: 0,
        }))
    }

    pub fn authenticate(&self, pending: &mut PendingDirect) -> io::Result<bool> {
        if Instant::now() >= pending.deadline {
            return Err(io::ErrorKind::TimedOut.into());
        }
        match pending.stream.read(&mut pending.received[pending.count..]) {
            Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(count) => pending.count += count,
            Err(error) if retryable(&error) => return Ok(false),
            Err(error) => return Err(error),
        }
        if pending.count != self.credential.len() {
            return Ok(false);
        }
        if pending.stream.conn.alpn_protocol() != Some(ALPN)
            || !bool::from(pending.received.ct_eq(self.credential.as_ref()))
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Untrusted direct terminal client",
            ));
        }
        pending.stream.conn.writer().write_all(&[1])?;
        Ok(true)
    }
}

pub(crate) fn pending_limit(budget: usize) -> usize {
    MAX_PENDING_DIRECT.min(budget / 4)
}

pub struct PendingDirect {
    stream: TlsStream,
    pub source: IpAddr,
    deadline: Instant,
    received: Zeroizing<[u8; 32]>,
    count: usize,
}

impl PendingDirect {
    pub fn into_stream(self) -> DirectStream {
        DirectStream::new(self.stream)
    }

    pub fn wants_write(&self) -> bool {
        self.stream.conn.wants_write()
    }
}

impl AsRawFd for PendingDirect {
    fn as_raw_fd(&self) -> RawFd {
        self.stream.sock.as_raw_fd()
    }
}

pub struct PendingRelay {
    stream: TlsStream,
    deadline: Instant,
}

impl PendingRelay {
    pub fn new(socket: UnixStream, connection: ServerConnection) -> io::Result<Self> {
        socket.set_nonblocking(true)?;
        Ok(Self {
            stream: StreamOwned::new(connection, TlsCarrier::Relay(socket)),
            deadline: Instant::now() + TIMEOUT,
        })
    }

    pub fn authenticate(&mut self) -> io::Result<bool> {
        if Instant::now() >= self.deadline {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let result = self.stream.conn.complete_io(&mut self.stream.sock);
        match result {
            Ok(_) if self.stream.conn.is_handshaking() => return Ok(false),
            Err(error) if retryable(&error) => return Ok(false),
            Err(error) => return Err(error),
            Ok(_) => {}
        }
        if self.stream.conn.alpn_protocol() != Some(myterm_server::enrollment::relay_channel::ALPN)
            || self.stream.conn.peer_certificates().is_none()
        {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        Ok(true)
    }

    pub fn into_stream(self) -> DirectStream {
        DirectStream::new(self.stream)
    }

    pub fn wants_write(&self) -> bool {
        self.stream.conn.wants_write()
    }
}

impl AsRawFd for PendingRelay {
    fn as_raw_fd(&self) -> RawFd {
        self.stream.sock.as_raw_fd()
    }
}

// The frontend terminates zero-length health records. Session owners see
// only their existing terminal protocol, including during frontend updates.
pub struct DirectStream {
    stream: TlsStream,
    reader: RecordReader,
    pending: Vec<u8>,
    sent: usize,
    health_queued: bool,
    next_health: Instant,
    last_input: Instant,
    pub last_output: Instant,
    closing: bool,
}

#[derive(Default)]
struct RecordReader {
    header: [u8; 2],
    received: usize,
    remaining: usize,
}

impl DirectStream {
    fn new(stream: TlsStream) -> Self {
        Self {
            stream,
            reader: RecordReader::default(),
            pending: Vec::new(),
            sent: 0,
            health_queued: false,
            next_health: Instant::now() + HEALTH_INTERVAL,
            last_input: Instant::now(),
            last_output: Instant::now(),
            closing: false,
        }
    }

    pub fn is_at_record_boundary(&self) -> bool {
        self.reader.received == 0 && self.reader.remaining == 0
    }

    pub fn wants_write(&self) -> bool {
        self.health_queued || self.sent != self.pending.len() || self.stream.conn.wants_write()
    }

    pub fn has_buffered_input(&mut self) -> bool {
        self.stream
            .conn
            .reader()
            .into_first_chunk()
            .is_ok_and(|bytes| !bytes.is_empty())
    }

    pub fn schedule_health(&mut self, now: Instant) {
        // Send health independently of incoming messages. The owner can
        // legitimately stop reading while the PTY's input queue is full.
        if !self.closing && now >= self.next_health {
            self.health_queued = true;
            self.next_health = now + HEALTH_INTERVAL;
        }
    }

    pub fn finish_output(&mut self) -> io::Result<bool> {
        if !self.closing {
            if self.wants_write() {
                return Ok(false);
            }
            self.closing = true;
            self.stream.conn.send_close_notify();
        }
        self.advance_output()?;
        if self.wants_write() {
            return Ok(false);
        }
        self.stream.sock.shutdown_write()?;
        Ok(true)
    }

    pub fn drain_input(&mut self) -> io::Result<bool> {
        let mut scratch = [0; MAX_RECORD];
        match read_plaintext(&mut self.stream, &mut scratch) {
            Ok(count) => Ok(count == 0),
            Err(error) if retryable(&error) => Ok(false),
            Err(error) if peer_closed(&error) => Ok(true),
            Err(error) => Err(error),
        }
    }

    pub fn expired(&mut self, blocked: bool, now: Instant) -> bool {
        // A busy PTY can backpressure the bridge's read. Give it a fresh
        // liveness budget when the bridge can read peer health again.
        if blocked {
            self.last_input = now;
        }
        now.saturating_duration_since(self.last_input) >= TIMEOUT
    }

    fn advance_output(&mut self) -> io::Result<()> {
        if self.sent == self.pending.len() && self.health_queued {
            self.pending.clear();
            self.pending.extend_from_slice(&[0, 0]);
            self.sent = 0;
            self.health_queued = false;
        }
        if self.sent < self.pending.len() {
            match self.stream.conn.writer().write(&self.pending[self.sent..]) {
                Ok(count) => self.sent += count,
                Err(error) if retryable(&error) => {}
                Err(error) => return Err(error),
            }
        }
        if self.stream.conn.wants_write() {
            match self.stream.conn.write_tls(&mut self.stream.sock) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(_) => self.last_output = Instant::now(),
                Err(error) if retryable(&error) => {}
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }
}

impl AsRawFd for DirectStream {
    fn as_raw_fd(&self) -> RawFd {
        self.stream.sock.as_raw_fd()
    }
}

impl Read for DirectStream {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        if self.reader.remaining == 0 {
            let received = match read_plaintext(
                &mut self.stream,
                &mut self.reader.header[self.reader.received..],
            ) {
                Err(error) if peer_closed(&error) => return Ok(0),
                result => result?,
            };
            if received == 0 {
                return Ok(0);
            }
            self.reader.received += received;
            self.last_input = Instant::now();
            if self.reader.received < self.reader.header.len() {
                return Err(io::ErrorKind::WouldBlock.into());
            }
            self.reader.received = 0;
            self.reader.remaining = u16::from_be_bytes(self.reader.header) as usize;
            if self.reader.remaining > MAX_RECORD {
                return Err(io::ErrorKind::InvalidData.into());
            }
            if self.reader.remaining == 0 {
                // Leave room for the other forwarders if a peer sends a burst
                // of health records. Buffered plaintext wakes the next poll.
                return Err(io::ErrorKind::WouldBlock.into());
            }
        }
        let limit = bytes.len().min(self.reader.remaining);
        let count = match read_plaintext(&mut self.stream, &mut bytes[..limit]) {
            Err(error) if peer_closed(&error) => return Ok(0),
            result => result?,
        };
        self.reader.remaining -= count;
        if count != 0 {
            self.last_input = Instant::now();
        }
        Ok(count)
    }
}

impl Write for DirectStream {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.advance_output()?;
        if self.sent < self.pending.len() || self.health_queued {
            return Err(io::ErrorKind::WouldBlock.into());
        }
        let count = bytes.len().min(MAX_RECORD);
        if count == 0 {
            return Ok(0);
        }
        self.sent = 0;
        self.pending.clear();
        self.pending
            .extend_from_slice(&(count as u16).to_be_bytes());
        self.pending.extend_from_slice(&bytes[..count]);
        Ok(count)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.advance_output()
    }
}

// StreamOwned::read can try to flush TLS writes first. A disconnected
// reader must not prevent us from draining valid input from TCP.
fn read_plaintext(stream: &mut TlsStream, bytes: &mut [u8]) -> io::Result<usize> {
    match stream.conn.reader().read(bytes) {
        Err(error) if error.kind() == io::ErrorKind::WouldBlock && stream.conn.wants_read() => {
            stream.conn.read_tls(&mut stream.sock)?;
            stream
                .conn
                .process_new_packets()
                .map_err(io::Error::other)?;
            stream.conn.reader().read(bytes)
        }
        result => result,
    }
}

fn peer_closed(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::UnexpectedEof
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::BrokenPipe
    )
}

fn retryable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

fn open_secret(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file()
        || metadata.uid() != unsafe { libc::geteuid() }
        || metadata.mode() & 0o077 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Direct credentials must be private regular files owned by the server user",
        ));
    }
    Ok(file)
}
