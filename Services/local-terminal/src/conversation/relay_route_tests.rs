//! A relay client with a terminal and conversations on its one stream: the real frontend loop and
//! TLS, a session owner played by the test, and the real host in a process that can be killed.

use super::*;
use crate::conversation_supervisor::Paths;
use crate::direct::PendingRelay;
use crate::relay_ingress::fixture;
use crate::tests::{receive, send, TestDirectory};
use base64::Engine;
use myterm_server::conversation::protocol::kind;
use myterm_server::conversation::{scripted, serve, Config, Host};
use myterm_server::enrollment::relay_channel::ALPN;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls13_signature, CryptoProvider};
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::{
    ClientConfig, ClientConnection, DigitallySignedStruct, DistinguishedName, ServerConfig,
    ServerConnection, SignatureScheme, StreamOwned,
};
use serde_json::{json, Value};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::rc::Rc;
use std::sync::mpsc::SyncSender;
use std::thread::{self, JoinHandle};

const CLIENT: [u8; 16] = [0xab; 16];
const SESSION: [u8; 16] = [7; 16];
const OUTPUT: u8 = 0x82;
const INPUT: u8 = 3;
const WAIT: Duration = Duration::from_secs(10);

struct Bridge {
    directory: TestDirectory,
    owners: UnixListener,
    frontend: Option<Frontend>,
    host: Option<Child>,
}

struct Frontend {
    offers: SyncSender<RelayCandidate>,
    stop: Arc<AtomicBool>,
    thread: JoinHandle<io::Result<Ended>>,
    // Kept open, as the lease is what tells the frontend its owner is alive.
    _lease: UnixStream,
}

impl Frontend {
    fn start(directory: &Path) -> io::Result<Self> {
        let owner = directory.join("o");
        let public = Socket::bind(&directory.join("terminal.sock"))?;
        let (lease, held) = UnixStream::pair()?;
        let owners = Arc::new(Owners::alone(Owner::leased(0, &owner, &lease)?));
        let (ingress, offers) = fixture();
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = Arc::clone(&stop);
        let paths = paths(directory);
        let thread = thread::spawn(move || {
            let conversations = Conversations {
                move_now: Arc::new(|_, _| Err(io::ErrorKind::Unsupported.into())),
                host: HostEndpoint {
                    socket: paths.socket.clone(),
                    authenticate: Rc::new(|_| Ok(())),
                },
                supervisor: Supervisor::new(paths, std::env::current_exe, |_| {
                    Err(io::ErrorKind::Unsupported.into())
                }),
            };
            run(
                &public,
                lease,
                owners,
                Vec::new(),
                |_| Ok(()),
                &mut None,
                Some(&ingress),
                &mut Some(conversations),
                None,
                None,
                &Arc::default(),
                || None,
                || false,
                || stopping.load(Ordering::Acquire),
            )
        });
        Ok(Self {
            offers,
            stop,
            thread,
            _lease: held,
        })
    }

    fn finish(self) {
        self.stop.store(true, Ordering::Release);
        let result = self.thread.join();
        if !thread::panicking() {
            assert!(matches!(result, Ok(Ok(Ended::Exit(Exit::Finished)))));
        }
    }
}

fn paths(directory: &Path) -> Paths {
    Paths::new(&directory.join("terminal.sock"), None).unwrap()
}

impl Bridge {
    fn new() -> io::Result<Self> {
        let directory = TestDirectory::new()?;
        let owners = UnixListener::bind(directory.0.join("o"))?;
        owners.set_nonblocking(true)?;
        Ok(Self {
            frontend: Some(Frontend::start(&directory.0)?),
            directory,
            owners,
            host: None,
        })
    }

    fn frontend(&self) -> &Frontend {
        self.frontend.as_ref().unwrap()
    }

    /// As an update does it: the old one leaves, and the host stays.
    fn replace_frontend(&mut self) -> io::Result<()> {
        if let Some(frontend) = self.frontend.take() {
            frontend.finish();
        }
        self.frontend = Some(Frontend::start(&self.directory.0)?);
        Ok(())
    }

    fn with_host() -> io::Result<Self> {
        let mut bridge = Self::new()?;
        bridge.start_host()?;
        Ok(bridge)
    }

    fn host_socket(&self) -> PathBuf {
        paths(&self.directory.0).socket
    }

    fn start_host(&mut self) -> io::Result<()> {
        let socket = self.host_socket();
        let mut child = Command::new(std::env::current_exe()?)
            .args([
                "--ignored",
                "--exact",
                "frontend::conversation_tests::host_process_fixture",
                "--nocapture",
            ])
            .env("MYTERM_TEST_CONVERSATION_HOST", &socket)
            .stdout(Stdio::null())
            .spawn()?;
        let deadline = Instant::now() + WAIT;
        while UnixStream::connect(&socket).is_err() {
            assert!(child.try_wait()?.is_none(), "the host exited");
            assert!(Instant::now() < deadline, "the host did not start");
            thread::sleep(Duration::from_millis(10));
        }
        self.host = Some(child);
        Ok(())
    }

    fn kill_host(&mut self) -> io::Result<()> {
        if let Some(mut host) = self.host.take() {
            host.kill()?;
            host.wait()?;
            std::fs::remove_file(self.host_socket())?;
        }
        Ok(())
    }

    fn client(&self) -> io::Result<Phone> {
        let (near, far) = UnixStream::pair()?;
        near.set_read_timeout(Some(WAIT))?;
        near.set_write_timeout(Some(WAIT))?;
        let (client, server) = tls_pair()?;
        let authorized = Arc::new(AtomicBool::new(true));
        self.frontend()
            .offers
            .send(RelayCandidate {
                tls: PendingRelay::new(far, server)?,
                client_id: CLIENT,
                authorized: Arc::clone(&authorized),
                refused: false,
            })
            .map_err(io::Error::other)?;
        let mut stream = StreamOwned::new(client, near);
        while stream.conn.is_handshaking() {
            stream.conn.complete_io(&mut stream.sock)?;
        }
        Ok(Phone {
            stream,
            plaintext: Vec::new(),
            frames: VecDeque::new(),
            parts: Vec::new(),
            events: VecDeque::new(),
            authorized,
        })
    }

    /// The owner's end of the next connection the frontend opens.
    fn owner(&self) -> io::Result<UnixStream> {
        let deadline = Instant::now() + WAIT;
        loop {
            match self.owners.accept() {
                Ok((stream, _)) => {
                    stream.set_nonblocking(false)?;
                    stream.set_read_timeout(Some(WAIT))?;
                    stream.set_write_timeout(Some(WAIT))?;
                    return Ok(stream);
                }
                Err(error) if retryable(&error) && Instant::now() < deadline => {
                    thread::sleep(Duration::from_millis(5))
                }
                Err(error) => return Err(error),
            }
        }
    }

    fn has_no_new_owner(&self) -> bool {
        thread::sleep(Duration::from_millis(300));
        self.owners.accept().is_err_and(|error| retryable(&error))
    }

    fn folder(&self) -> String {
        self.directory.0.to_string_lossy().into_owned()
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        if let Some(frontend) = self.frontend.take() {
            frontend.finish();
        }
        if let Some(mut host) = self.host.take() {
            let _ = host.kill();
            let _ = host.wait();
        }
    }
}

/// The far end of a relay stream. Every frame it takes off the stream has to parse.
struct Phone {
    stream: StreamOwned<ClientConnection, UnixStream>,
    plaintext: Vec<u8>,
    /// Frames read while looking for something else.
    frames: VecDeque<(u8, Vec<u8>)>,
    parts: Vec<u8>,
    /// Events that came before a reply the test waited for.
    events: VecDeque<Value>,
    authorized: Arc<AtomicBool>,
}

impl Phone {
    fn send_bytes(&mut self, bytes: &[u8]) -> io::Result<()> {
        for record in bytes.chunks(16 * 1024) {
            self.stream
                .write_all(&(record.len() as u16).to_be_bytes())?;
            self.stream.write_all(record)?;
        }
        self.stream.flush()
    }

    fn send(&mut self, kind: u8, payload: &[u8]) -> io::Result<()> {
        self.send_bytes(&frame(kind, payload))
    }

    fn ask(&mut self, kind: u8, body: Value) -> io::Result<()> {
        self.send(kind, body.to_string().as_bytes())
    }

    fn read(&mut self) -> io::Result<(u8, Vec<u8>)> {
        // Health records keep the stream busy, so its own timeout never comes.
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(Instant::now() < deadline, "nothing but health records came");
            if let Some([kind, a, b, c, d]) = self.plaintext.first_chunk::<HEADER_SIZE>() {
                let end = HEADER_SIZE + u32::from_be_bytes([*a, *b, *c, *d]) as usize;
                assert!(
                    end <= HEADER_SIZE + MAX_FRAME,
                    "the stream lost its framing"
                );
                let kind = *kind;
                if self.plaintext.len() >= end {
                    let payload = self.plaintext[HEADER_SIZE..end].to_vec();
                    self.plaintext.drain(..end);
                    return Ok((kind, payload));
                }
            }
            let mut size = [0; 2];
            self.stream.read_exact(&mut size)?;
            let mut record = vec![0; u16::from_be_bytes(size) as usize];
            self.stream.read_exact(&mut record)?;
            if record.is_empty() {
                // Answer health with health, as the app does.
                self.stream.write_all(&[0, 0])?;
                self.stream.flush()?;
            }
            self.plaintext.extend(record);
        }
    }

    /// The next frame `wanted` accepts. The others stay for later, in order.
    fn find(&mut self, wanted: impl Fn(u8, &[u8]) -> bool) -> io::Result<(u8, Vec<u8>)> {
        if let Some(index) = self
            .frames
            .iter()
            .position(|(kind, payload)| wanted(*kind, payload))
        {
            return self
                .frames
                .remove(index)
                .ok_or_else(|| io::ErrorKind::NotFound.into());
        }
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(Instant::now() < deadline, "the frame did not come");
            let (kind, payload) = self.read()?;
            if wanted(kind, &payload) {
                return Ok((kind, payload));
            }
            self.frames.push_back((kind, payload));
        }
    }

    fn terminal(&mut self) -> io::Result<(u8, Vec<u8>)> {
        self.find(|kind, _| kind < kind::HELLO_OK)
    }

    /// The next conversation frame, joined when it comes in parts.
    fn conversation(&mut self) -> io::Result<(u8, Value)> {
        loop {
            let (kind, payload) = self.find(|kind, _| kind >= kind::HELLO_OK)?;
            let body: Value = serde_json::from_slice(&payload)?;
            if kind != kind::PART {
                return Ok((kind, body));
            }
            self.parts.extend(
                base64::engine::general_purpose::STANDARD
                    .decode(body["chunk"].as_str().unwrap())
                    .unwrap(),
            );
            if body["index"].as_u64().unwrap() + 1 == body["count"].as_u64().unwrap() {
                let whole = std::mem::take(&mut self.parts);
                return Ok((
                    body["kind"].as_u64().unwrap() as u8,
                    serde_json::from_slice(&whole)?,
                ));
            }
        }
    }

    fn reply(&mut self, id: &str) -> io::Result<(u8, Value)> {
        loop {
            let (kind, body) = self.conversation()?;
            if body["id"] == id {
                return Ok((kind, body));
            }
            if kind == kind::EVENT {
                self.events.push_back(body);
            }
        }
    }

    fn ok(&mut self, kind: u8, id: &str, mut body: Value) -> io::Result<Value> {
        body["id"] = id.into();
        self.ask(kind, body)?;
        let (reply, mut body) = self.reply(id)?;
        assert_eq!(reply, kind::OK, "{body}");
        Ok(body["result"].take())
    }

    fn hello(&mut self) -> io::Result<()> {
        self.ask(kind::HELLO, hello("hello"))?;
        assert_eq!(self.reply("hello")?.0, kind::HELLO_OK);
        Ok(())
    }

    fn create(&mut self, folder: &str) -> io::Result<String> {
        let body = json!({"agent": "scripted", "baseFolder": folder, "folder": folder});
        let created = self.ok(kind::CREATE, "create", body)?;
        Ok(created["summary"]["id"].as_str().unwrap().into())
    }

    fn subscribe(&mut self, conversation: &str) -> io::Result<()> {
        let body = json!({"conversation": conversation, "after": 0});
        assert_eq!(self.ok(kind::SUBSCRIBE, "subscribe", body)?["live"], true);
        Ok(())
    }

    /// The next event push, with its sequence number.
    fn push(&mut self) -> io::Result<Value> {
        let deadline = Instant::now() + WAIT;
        loop {
            if let Some(body) = self.events.pop_front() {
                return Ok(body);
            }
            assert!(Instant::now() < deadline, "no event came");
            let (kind, body) = self.conversation()?;
            if kind == kind::EVENT {
                return Ok(body);
            }
        }
    }

    fn event(&mut self, wanted: &str) -> io::Result<Value> {
        let deadline = Instant::now() + WAIT;
        let mut others = Vec::new();
        loop {
            assert!(
                Instant::now() < deadline,
                "{wanted} did not come, only {others:?}"
            );
            let mut body = self.push()?;
            if body["event"]["type"] == wanted {
                return Ok(body["event"].take());
            }
            others.push(body["event"]["type"].take());
        }
    }

    /// Reads the failure of a request, or with no id the news that the host is gone.
    fn failure(&mut self, id: &str) -> io::Result<String> {
        let (kind, body) = self.reply(id)?;
        assert_eq!(kind, kind::ERROR, "{body}");
        Ok(body["code"].as_str().unwrap().into())
    }

    fn is_closed(&mut self) -> bool {
        let deadline = Instant::now() + WAIT;
        while Instant::now() < deadline {
            if let Err(error) = self.read() {
                return !retryable(&error);
            }
        }
        false
    }
}

fn hello(id: &str) -> Value {
    json!({"id": id, "protocol": 1, "client": {"name": "Phone", "kind": "iphone"}})
}

fn frame(kind: u8, payload: &[u8]) -> Vec<u8> {
    let mut bytes = VecDeque::new();
    queue_frame(&mut bytes, kind, payload);
    bytes.into()
}

fn attach(session: u8) -> Vec<u8> {
    [[session; 16], CLIENT].concat()
}

/// Attaches, and proves the bytes work both ways.
fn open_terminal(phone: &mut Phone, owner: &mut UnixStream) -> io::Result<()> {
    phone.send(CHECKPOINT_ATTACH, &attach(SESSION[0]))?;
    assert_eq!(receive(owner)?, (CHECKPOINT_ATTACH, attach(SESSION[0])));
    send(owner, READY, &[0; 9])?;
    assert_eq!(phone.terminal()?.0, READY);
    round_trip(phone, owner, b"opened")
}

fn round_trip(phone: &mut Phone, owner: &mut UnixStream, text: &[u8]) -> io::Result<()> {
    phone.send(INPUT, text)?;
    assert_eq!(receive(owner)?, (INPUT, text.to_vec()));
    send(owner, OUTPUT, text)?;
    assert_eq!(phone.terminal()?, (OUTPUT, text.to_vec()));
    Ok(())
}

#[test]
#[ignore = "subprocess fixture for the relay conversation tests"]
fn host_process_fixture() -> io::Result<()> {
    let Some(socket) = std::env::var_os("MYTERM_TEST_CONVERSATION_HOST").map(PathBuf::from) else {
        return Ok(());
    };
    let environment = BTreeMap::from([("PATH".into(), "/usr/bin:/bin".into())]);
    let mut config = Config::new(socket.with_file_name("conversations"), environment);
    config.agents = vec![Arc::new(scripted::ScriptedFactory {
        timing: scripted::Timing {
            step: Duration::from_millis(5),
            slow: Duration::from_millis(1500),
        },
    })];
    let host = Host::new(config).map_err(|failure| io::Error::other(failure.message))?;
    let test = unsafe { libc::getppid() };
    // The frontend under test runs this executable too, so it passes as one. Nothing else may.
    serve(
        host,
        UnixListener::bind(socket)?,
        |_| Err(io::ErrorKind::PermissionDenied.into()),
        || unsafe { libc::getppid() } != test,
    )
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn interleaved_frames_reach_their_own_side_unchanged() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    let input: Vec<u8> = (0..40_000).map(|index| index as u8).collect();
    // One burst, so that both kinds share TLS records and split across them.
    let burst = [
        frame(CHECKPOINT_ATTACH, &attach(SESSION[0])),
        frame(kind::HELLO, hello("h").to_string().as_bytes()),
        frame(INPUT, &input),
        frame(kind::LIST, json!({"id": "l"}).to_string().as_bytes()),
        frame(INPUT, b"last"),
    ]
    .concat();
    phone.send_bytes(&burst)?;
    assert_eq!(
        receive(&mut owner)?,
        (CHECKPOINT_ATTACH, attach(SESSION[0]))
    );
    assert_eq!(receive(&mut owner)?, (INPUT, input));
    assert_eq!(receive(&mut owner)?, (INPUT, b"last".to_vec()));
    assert_eq!(phone.reply("h")?.0, kind::HELLO_OK);
    let (reply, listed) = phone.reply("l")?;
    assert_eq!(reply, kind::OK);
    assert_eq!(listed["result"], json!({"conversations": []}));
    round_trip(&mut phone, &mut owner, b"still here")
}

/// The host can be newer than the frontend that carries it, so what a relay client may use is
/// only what the route says of itself. A frontend without this passes the hello on untouched.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn the_route_says_what_it_carries_and_the_host_does_not() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.send(kind::HELLO, hello("h").to_string().as_bytes())?;
    let (reply, answer) = phone.reply("h")?;
    assert_eq!(reply, kind::HELLO_OK);
    assert_eq!(
        answer["features"],
        json!([
            "catalogue",
            "end",
            "images",
            "move",
            "promptGroups",
            "steer",
            "stopBackground",
            "uploadedImages"
        ])
    );
    assert_eq!(
        answer["routeFeatures"],
        json!([
            "catalogue",
            "end",
            "images",
            "move",
            "promptGroups",
            "steer",
            "stopBackground",
            "uploadedImages"
        ])
    );
    let ask = json!({"id": "c", "agent": "scripted", "baseFolder": "/"});
    phone.send(kind::CATALOGUE, ask.to_string().as_bytes())?;
    assert_eq!(phone.reply("c")?.0, kind::OK);
    round_trip(&mut phone, &mut owner, b"still here")?;

    let mut local = UnixStream::connect(bridge.host_socket())?;
    local.set_read_timeout(Some(WAIT))?;
    let vouch = json!({"id": "v", "clientId": "cd".repeat(16)});
    send(&mut local, kind::VOUCH, vouch.to_string().as_bytes())?;
    send(&mut local, kind::HELLO, hello("l").to_string().as_bytes())?;
    receive(&mut local)?;
    let (reply, answer) = receive(&mut local)?;
    assert_eq!(reply, kind::HELLO_OK);
    assert!(!String::from_utf8_lossy(&answer).contains("routeFeatures"));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn replies_from_both_sides_never_split_a_frame() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.hello()?;
    let conversation = phone.create(&bridge.folder())?;
    // A page of this conversation takes several full frames.
    let text = "conversation ".repeat(4_000);
    for index in 0..4 {
        let id = format!("send-{index}");
        phone.ok(
            kind::SEND,
            &id,
            json!({"conversation": conversation, "text": text}),
        )?;
    }

    let frames: Vec<Vec<u8>> = (0..120u32)
        .map(|index| {
            let mut payload = index.to_be_bytes().to_vec();
            payload.resize(4 + (index as usize * 7_919) % 60_000, index as u8);
            payload
        })
        .collect();
    let output: Vec<u8> = frames
        .iter()
        .flat_map(|payload| frame(OUTPUT, payload))
        .collect();
    let writer = thread::spawn(move || -> io::Result<UnixStream> {
        // An odd size, so that reads end in the middle of headers and payloads.
        for chunk in output.chunks(7_001) {
            owner.write_all(chunk)?;
        }
        Ok(owner)
    });
    for index in 0..30 {
        phone.ask(
            kind::HISTORY,
            json!({"id": format!("page-{index}"), "conversation": conversation,
                "before": 1_000_000, "limit": 256}),
        )?;
    }
    for (index, payload) in frames.iter().enumerate() {
        let (kind, received) = phone.terminal()?;
        assert_eq!(kind, OUTPUT);
        assert!(received == *payload, "terminal frame {index} changed");
    }
    for index in 0..30 {
        let (kind, page) = phone.reply(&format!("page-{index}"))?;
        assert_eq!(kind, kind::OK);
        let events = page["result"]["events"].as_array().unwrap();
        assert!(events.iter().any(|line| line["event"]["text"] == *text));
    }
    let mut owner = writer.join().unwrap()?;
    round_trip(&mut phone, &mut owner, b"both done")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_relay_client_that_names_itself_is_closed() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    // 127 is no request either, so it must not pass as one.
    for (vouch, greeted) in [(64, false), (64, true), (127, false), (127, true)] {
        let mut phone = bridge.client()?;
        let mut owner = bridge.owner()?;
        if greeted {
            phone.hello()?;
        }
        let forged = json!({"id": "v", "clientId": "0".repeat(32)});
        phone.ask(vouch, forged)?;
        assert!(phone.is_closed());
        assert_eq!(owner.read(&mut [0; 16])?, 0, "the owner got the frame");
    }
    assert_eq!(kind::VOUCH, 64);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn without_a_host_requests_are_unsupported_and_the_terminal_works() -> io::Result<()> {
    let mut bridge = Bridge::new()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.ask(kind::HELLO, hello("h1"))?;
    let (reply, body) = phone.reply("h1")?;
    assert_eq!((reply, &body["code"]), (kind::ERROR, &json!("unsupported")));
    phone.send(kind::LIST, b"not json")?;
    let (reply, body) = phone.reply("")?;
    assert_eq!((reply, &body["code"]), (kind::ERROR, &json!("invalid")));
    round_trip(&mut phone, &mut owner, b"terminal")?;

    // The same connection finds a host that was started since.
    bridge.start_host()?;
    phone.hello()?;
    round_trip(&mut phone, &mut owner, b"terminal again")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_host_that_dies_fails_its_requests_and_leaves_the_terminal() -> io::Result<()> {
    let mut bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.hello()?;
    let conversation = phone.create(&bridge.folder())?;
    phone.subscribe(&conversation)?;

    // Stopped first, so that the request is on its way when the host dies.
    let host = bridge.host.as_ref().unwrap().id() as libc::pid_t;
    check(unsafe { libc::kill(host, libc::SIGSTOP) })?;
    phone.ask(kind::LIST, json!({"id": "lost"}))?;
    round_trip(&mut phone, &mut owner, b"while the host hangs")?;
    bridge.kill_host()?;
    let (reply, body) = phone.reply("lost")?;
    assert_eq!((reply, &body["code"]), (kind::ERROR, &json!("internal")));
    // Said as well as the failed request, and after it: this is what makes the client start over.
    assert_eq!(phone.conversation()?.1["id"], "");
    round_trip(&mut phone, &mut owner, b"after the host died")?;

    bridge.start_host()?;
    phone.hello()?;
    let listed = phone.ok(kind::LIST, "list", json!({}))?;
    assert_eq!(listed["conversations"][0]["id"], json!(conversation));

    // With nothing asked, a client that only watches still hears that the host has gone.
    bridge.kill_host()?;
    let (reply, body) = phone.reply("")?;
    assert_eq!((reply, &body["code"]), (kind::ERROR, &json!("internal")));
    round_trip(&mut phone, &mut owner, b"to the end")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_host_that_never_answers_does_not_delay_the_terminal() -> io::Result<()> {
    let bridge = Bridge::new()?;
    let _silent = UnixListener::bind(bridge.host_socket())?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    // More than the route holds, so some are refused at once and none blocks the stream.
    let padding = "x".repeat(60_000);
    for index in 0..8 {
        phone.ask(
            kind::SEND,
            json!({"id": format!("s{index}"), "conversation": "c", "text": padding}),
        )?;
    }
    let started = Instant::now();
    round_trip(&mut phone, &mut owner, b"quick")?;
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(phone.reply("s7")?.1["code"], "busy");
    assert_eq!(phone.reply("s0")?.1["code"], "internal");
    round_trip(&mut phone, &mut owner, b"still quick")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn the_author_is_the_client_the_relay_vouched_for() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    phone.ask(kind::HELLO, hello("hello"))?;
    let known_as = phone.reply("hello")?.1["clientIds"].take();
    let conversation = phone.create(&bridge.folder())?;
    phone.subscribe(&conversation)?;
    let forged = "f".repeat(32);
    phone.ok(
        kind::SEND,
        "send",
        json!({"conversation": conversation, "text": "hi", "clientId": forged,
            "author": {"clientId": forged, "name": "Someone", "kind": "mac"}}),
    )?;
    let message = phone.event("message.user")?;
    assert_eq!(message["author"]["clientId"], "ab".repeat(16));
    // Told to the client, which cannot tell its own messages by a name others may share.
    let known_as = known_as.as_array().expect("names for this client");
    assert!(known_as.contains(&message["author"]["clientId"]));
    assert_eq!(message["author"]["name"], "Phone");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_relay_client_can_only_name_images_that_it_uploaded() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.hello()?;
    let conversation = phone.create(&bridge.folder())?;
    let image = Path::new(&bridge.folder()).join("here.png");
    std::fs::write(&image, b"\x89PNG\r\n\x1a\n")?;
    phone.ask(
        kind::SEND,
        json!({"id": "s", "conversation": conversation, "text": "look",
               "images": [{"name": "here.png", "path": image}]}),
    )?;
    assert_eq!(phone.failure("s")?, "invalid");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_relay_client_can_ask_for_a_move() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    phone.hello()?;
    let conversation = phone.create(&bridge.folder())?;
    let ask = json!({"id": "m", "conversation": conversation});
    phone.send(kind::MOVE, ask.to_string().as_bytes())?;
    let (reply, answer) = phone.reply("m")?;
    // No older host has it, so there is nothing left to do.
    assert_eq!(reply, kind::OK);
    assert_eq!(answer["result"]["moved"], json!([conversation]));
    Ok(())
}

/// Lanes of one device are separate clients of the host, and neither takes the other's place.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn two_lanes_of_one_device_follow_a_conversation_at_once() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut first = bridge.client()?;
    let _first_owner = bridge.owner()?;
    first.hello()?;
    let conversation = first.create(&bridge.folder())?;
    first.subscribe(&conversation)?;
    let mut second = bridge.client()?;
    let _second_owner = bridge.owner()?;
    second.hello()?;
    second.subscribe(&conversation)?;
    second.ok(
        kind::SEND,
        "from-the-second",
        json!({"conversation": conversation, "text": "hi"}),
    )?;
    assert_eq!(first.event("message.user")?["text"], "hi");
    assert_eq!(second.event("message.user")?["text"], "hi");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_conversation_opens_with_its_newest_part_and_the_rest_is_there_to_ask_for() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let _owner = bridge.owner()?;
    phone.hello()?;
    let conversation = phone.create(&bridge.folder())?;
    phone.subscribe(&conversation)?;
    phone.ok(kind::SEND, "send", json!({"conversation": conversation, "text": "hi"}))?;
    phone.event("turn.completed")?;

    let body = json!({"conversation": conversation, "after": 0, "latest": 2});
    let page = phone.ok(kind::SUBSCRIBE, "newest", body)?;
    let events = page["events"].as_array().unwrap();
    let head = page["head"].as_u64().unwrap();
    assert_eq!(events.len(), 2);
    assert_eq!((&page["live"], &events[1]["seq"]), (&json!(true), &json!(head)));
    let context = page["context"].as_array().unwrap();
    assert!(context.iter().any(|line| line["event"]["type"] == "conversation.created"));
    assert!(context.iter().all(|line| line["seq"].as_u64() < events[0]["seq"].as_u64()));

    let body = json!({"conversation": conversation, "before": events[0]["seq"], "limit": 256});
    let earlier = phone.ok(kind::HISTORY, "earlier", body)?;
    assert_eq!(earlier["events"].as_array().unwrap().len() as u64, head - 2);
    assert_eq!(earlier["context"], json!([]));

    // Followed from there on.
    phone.ok(kind::SEND, "again", json!({"conversation": conversation, "text": "more"}))?;
    assert_eq!(phone.event("message.user")?["text"], "more");

    // A client that doesn't ask for it gets what it always did.
    let body = json!({"conversation": conversation, "after": 0});
    let page = phone.ok(kind::SUBSCRIBE, "all", body)?;
    assert_eq!(page["events"][0]["seq"], 1);
    assert!(page.get("context").is_none());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn conversations_go_on_when_the_terminal_ends_and_another_opens() -> io::Result<()> {
    for goodbye in [
        (END, b"Detached from local terminal session".as_slice()),
        (OUTPUT_BEHIND, b"".as_slice()),
    ] {
        let bridge = Bridge::with_host()?;
        let mut phone = bridge.client()?;
        let mut owner = bridge.owner()?;
        open_terminal(&mut phone, &mut owner)?;
        phone.hello()?;
        let conversation = phone.create(&bridge.folder())?;
        phone.subscribe(&conversation)?;

        let detaching = goodbye.0 == END;
        if detaching {
            // The next terminal is asked for before the last has closed.
            let burst = [frame(DETACH, &[]), frame(CHECKPOINT_ATTACH, &attach(9))].concat();
            phone.send_bytes(&burst)?;
            assert_eq!(receive(&mut owner)?, (DETACH, Vec::new()));
        }
        send(&mut owner, goodbye.0, goodbye.1)?;
        assert_eq!(phone.terminal()?, (goodbye.0, goodbye.1.to_vec()));
        if detaching {
            assert!(bridge.has_no_new_owner(), "the last one has not closed yet");
        }
        drop(owner);
        if !detaching {
            // Typed at a terminal that has ended. It must not open a connection, or lead one.
            phone.send(INPUT, b"too late")?;
            phone.send(DETACH, &[])?;
            assert!(bridge.has_no_new_owner());
            phone.ok(kind::LIST, "between", json!({}))?;
            phone.send(CHECKPOINT_ATTACH, &attach(9))?;
        }
        let mut next = bridge.owner()?;
        assert_eq!(receive(&mut next)?, (CHECKPOINT_ATTACH, attach(9)));
        round_trip(&mut phone, &mut next, b"next terminal")?;

        // Still subscribed: the events arrive without asking again.
        phone.ok(
            kind::SEND,
            "send",
            json!({"conversation": conversation, "text": "hi"}),
        )?;
        assert_eq!(phone.event("message.user")?["text"], "hi");
        phone.event("turn.completed")?;
    }
    Ok(())
}

/// The order the Companion works in: detach, read to the end of the terminal, then ask for the next
/// one on the same connection, which can be before the owner has closed the last.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_client_that_reads_to_the_end_of_a_terminal_opens_the_next_on_the_same_connection(
) -> io::Result<()> {
    for (ending, text) in [
        (END, b"Detached from local terminal session".as_slice()),
        (OUTPUT_BEHIND, b"".as_slice()),
    ] {
        let bridge = Bridge::with_host()?;
        let mut phone = bridge.client()?;
        let mut owner = bridge.owner()?;
        open_terminal(&mut phone, &mut owner)?;
        phone.hello()?;
        let conversation = phone.create(&bridge.folder())?;
        phone.subscribe(&conversation)?;

        phone.send(DETACH, &[])?;
        assert_eq!(receive(&mut owner)?, (DETACH, Vec::new()));
        send(&mut owner, OUTPUT, b"on its way")?;
        send(&mut owner, ending, text)?;
        assert_eq!(phone.terminal()?, (OUTPUT, b"on its way".to_vec()));
        assert_eq!(phone.terminal()?, (ending, text.to_vec()));

        phone.send(LIST_SESSIONS, &[])?;
        phone.send(CHECKPOINT_ATTACH, &attach(9))?;
        owner.set_read_timeout(Some(Duration::from_millis(300)))?;
        let closing = owner.read(&mut [0; 16]);
        assert!(
            closing.is_err_and(|error| retryable(&error)),
            "the closing owner connection got the next request"
        );
        drop(owner);

        let mut next = bridge.owner()?;
        assert_eq!(receive(&mut next)?, (LIST_SESSIONS, Vec::new()));
        assert_eq!(receive(&mut next)?, (CHECKPOINT_ATTACH, attach(9)));
        round_trip(&mut phone, &mut next, b"next terminal")?;
        phone.ok(
            kind::SEND,
            "send",
            json!({"conversation": conversation, "text": "hi"}),
        )?;
        assert_eq!(phone.event("message.user")?["text"], "hi");
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_terminal_that_ends_without_a_word_still_closes_the_client() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.hello()?;
    drop(owner);
    assert!(phone.is_closed());
    // So does one that stops inside a frame, where nothing could follow it.
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.hello()?;
    owner.write_all(&frame(OUTPUT, b"cut short")[..9])?;
    drop(owner);
    assert!(phone.is_closed());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn an_owner_connection_that_times_out_without_a_terminal_is_replaced() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let owner = bridge.owner()?;
    phone.hello()?;
    drop(owner);
    phone.ok(kind::LIST, "l1", json!({}))?;
    phone.send(LIST_SESSIONS, &[])?;
    let mut owner = bridge.owner()?;
    assert_eq!(receive(&mut owner)?, (LIST_SESSIONS, Vec::new()));
    // This one was asked something, so the client has to hear that it must ask again.
    drop(owner);
    assert_eq!(phone.terminal()?.0, END);
    phone.ok(kind::LIST, "l2", json!({}))?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn without_a_host_connection_a_detached_terminal_closes_the_client() -> io::Result<()> {
    let bridge = Bridge::new()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.ask(kind::HELLO, hello("h"))?;
    assert_eq!(phone.reply("h")?.0, kind::ERROR);
    phone.send(DETACH, &[])?;
    assert_eq!(receive(&mut owner)?, (DETACH, Vec::new()));
    send(&mut owner, END, b"Detached")?;
    drop(owner);
    assert_eq!(phone.terminal()?, (END, b"Detached".to_vec()));
    assert!(phone.is_closed());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_retiring_frontend_closes_a_client_that_only_has_conversations() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let owner = bridge.owner()?;
    phone.hello()?;
    drop(owner);
    let conversation = phone.create(&bridge.folder())?;
    phone.ask(
        kind::SEND,
        json!({"id": "last", "conversation": conversation, "text": "before the update"}),
    )?;
    let started = Instant::now();
    bridge.frontend().stop.store(true, Ordering::Release);
    assert!(phone.is_closed());
    assert!(started.elapsed() < RETIRE_DRAIN);
    // The host took the message although the frontend was already leaving.
    let mut local = UnixStream::connect(bridge.host_socket())?;
    local.set_read_timeout(Some(WAIT))?;
    for (kind, body) in [
        (kind::VOUCH, json!({"id": "v", "clientId": "cd".repeat(16)})),
        (kind::HELLO, hello("h")),
        (
            kind::HISTORY,
            json!({"id": "p", "conversation": conversation, "before": 1000, "limit": 256}),
        ),
    ] {
        send(&mut local, kind, body.to_string().as_bytes())?;
    }
    receive(&mut local)?;
    receive(&mut local)?;
    let (_, page) = receive(&mut local)?;
    assert!(String::from_utf8_lossy(&page).contains("before the update"));
    Ok(())
}

/// The host's end of a client's connection, played by the test.
fn accept_vouched(host: &UnixListener) -> io::Result<UnixStream> {
    let (mut leg, _) = host.accept()?;
    leg.set_read_timeout(Some(WAIT))?;
    assert_eq!(receive(&mut leg)?.0, kind::VOUCH);
    send(&mut leg, kind::OK, br#"{"id":"vouch","result":{}}"#)?;
    Ok(leg)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_host_that_accepts_nobody_does_not_delay_the_terminal() -> io::Result<()> {
    let bridge = Bridge::new()?;
    let _full = UnixListener::bind(bridge.host_socket())?;
    let mut waiting = Vec::new();
    while let Ok(connection) = UnixStream::connect(bridge.host_socket()) {
        waiting.push(connection);
        assert!(waiting.len() < 10_000, "the backlog has no end");
    }
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    let started = Instant::now();
    phone.ask(kind::HELLO, hello("h"))?;
    round_trip(&mut phone, &mut owner, b"quick")?;
    assert!(started.elapsed() < Duration::from_secs(1));
    assert_eq!(phone.failure("h")?, "unsupported");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_client_whose_host_died_keeps_its_connection_through_a_detach() -> io::Result<()> {
    for ending in [END, OUTPUT_BEHIND] {
        let mut bridge = Bridge::with_host()?;
        let mut phone = bridge.client()?;
        let mut owner = bridge.owner()?;
        open_terminal(&mut phone, &mut owner)?;
        phone.hello()?;
        bridge.kill_host()?;
        assert_eq!(phone.failure("")?, "internal");
        phone.send(DETACH, &[])?;
        assert_eq!(receive(&mut owner)?, (DETACH, Vec::new()));
        send(&mut owner, ending, &[])?;
        assert_eq!(phone.terminal()?, (ending, Vec::new()));
        drop(owner);

        phone.send(CHECKPOINT_ATTACH, &attach(9))?;
        let mut next = bridge.owner()?;
        assert_eq!(receive(&mut next)?, (CHECKPOINT_ATTACH, attach(9)));
        round_trip(&mut phone, &mut next, b"next terminal")?;
        bridge.start_host()?;
        phone.hello()?;
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_client_that_lets_replies_pile_up_loses_the_host_and_keeps_the_terminal() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.hello()?;
    // Each of these is answered, and nothing is read until all are sent.
    let bad = frame(kind::LIST, b"{}");
    for _ in 0..100 {
        phone.send_bytes(&bad.repeat(100))?;
    }
    phone.send(INPUT, b"typed")?;
    assert_eq!(receive(&mut owner)?, (INPUT, b"typed".to_vec()));
    let reading = Instant::now();
    let mut refused = 0;
    while phone.failure("")? == "invalid" {
        refused += 1;
        // Replies that wait together go out one after another, not one for each turn of the clock.
        assert!(reading.elapsed() < Duration::from_secs(5));
    }
    assert!((1_000..10_000).contains(&refused), "{refused}");
    round_trip(&mut phone, &mut owner, b"still here")?;
    phone.hello()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_terminal_that_cannot_be_opened_leaves_the_conversations() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    open_terminal(&mut phone, &mut owner)?;
    phone.hello()?;
    let conversation = phone.create(&bridge.folder())?;
    phone.subscribe(&conversation)?;
    send(&mut owner, END, b"Detached")?;
    drop(owner);
    assert_eq!(phone.terminal()?.0, END);

    let (path, away) = (
        bridge.directory.0.join("o"),
        bridge.directory.0.join("away"),
    );
    std::fs::rename(&path, &away)?;
    phone.send(CHECKPOINT_ATTACH, &attach(9))?;
    assert_eq!(phone.terminal()?.0, END);
    phone.ok(
        kind::SEND,
        "send",
        json!({"conversation": conversation, "text": "hi"}),
    )?;
    assert_eq!(phone.event("message.user")?["text"], "hi");

    std::fs::rename(&away, &path)?;
    phone.send(CHECKPOINT_ATTACH, &attach(9))?;
    let mut next = bridge.owner()?;
    assert_eq!(receive(&mut next)?, (CHECKPOINT_ATTACH, attach(9)));
    round_trip(&mut phone, &mut next, b"opened after all")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn an_attach_that_meets_a_closing_owner_connection_leaves_the_conversations() -> io::Result<()> {
    let bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let mut owner = bridge.owner()?;
    phone.hello()?;
    phone.send(LIST_SESSIONS, &[])?;
    assert_eq!(receive(&mut owner)?, (LIST_SESSIONS, Vec::new()));
    send(&mut owner, 0x8a, &[0; 4])?;
    assert_eq!(phone.terminal()?, (0x8a, vec![0; 4]));
    // The owner gave up waiting for an attach just as it came, and never answers it.
    phone.send(CHECKPOINT_ATTACH, &attach(SESSION[0]))?;
    assert_eq!(
        receive(&mut owner)?,
        (CHECKPOINT_ATTACH, attach(SESSION[0]))
    );
    drop(owner);
    assert_eq!(phone.terminal()?.0, END);
    phone.ok(kind::LIST, "still", json!({}))?;
    let mut next = {
        phone.send(CHECKPOINT_ATTACH, &attach(SESSION[0]))?;
        bridge.owner()?
    };
    assert_eq!(receive(&mut next)?, (CHECKPOINT_ATTACH, attach(SESSION[0])));
    round_trip(&mut phone, &mut next, b"second try")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_revoked_client_gets_no_waiting_request_through() -> io::Result<()> {
    let bridge = Bridge::new()?;
    let host = UnixListener::bind(bridge.host_socket())?;
    let mut phone = bridge.client()?;
    let _owner = bridge.owner()?;
    phone.ask(kind::HELLO, hello("h"))?;
    let (mut leg, _) = host.accept()?;
    leg.set_read_timeout(Some(WAIT))?;
    assert_eq!(receive(&mut leg)?.0, kind::VOUCH);
    // The hello waits for this answer, which comes right after the client lost its access.
    phone.authorized.store(false, Ordering::Release);
    send(&mut leg, kind::OK, br#"{"id":"vouch","result":{}}"#)?;
    let mut rest = Vec::new();
    match leg.read_to_end(&mut rest) {
        Err(error) if error.kind() != io::ErrorKind::ConnectionReset => return Err(error),
        _ => assert_eq!(rest, b"", "a request went out after the client was revoked"),
    }
    assert!(phone.is_closed());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn every_request_passed_on_is_answered_or_fails() -> io::Result<()> {
    let bridge = Bridge::new()?;
    let host = UnixListener::bind(bridge.host_socket())?;
    let mut phone = bridge.client()?;
    let _owner = bridge.owner()?;
    phone.ask(kind::LIST, json!({"id": "r0"}))?;
    let mut leg = accept_vouched(&host)?;
    for index in 1..=256 {
        phone.ask(kind::LIST, json!({"id": format!("r{index}")}))?;
    }
    assert_eq!(phone.failure("r256")?, "busy", "more than can be tracked");
    for index in 0..256 {
        let (_, request) = receive(&mut leg)?;
        let request: Value = serde_json::from_slice(&request)?;
        assert_eq!(request["id"], format!("r{index}"));
    }

    // Answered in parts, with an event between them, which makes room for one more.
    let body = json!({"id": "r0", "result": {"text": "long ".repeat(20_000)}}).to_string();
    let parts: Vec<_> = body.as_bytes().chunks(45_000).collect();
    for (index, slice) in parts.iter().enumerate() {
        let chunk = base64::engine::general_purpose::STANDARD.encode(slice);
        let part = json!({"key": "k", "index": index, "count": parts.len(),
            "kind": kind::OK, "chunk": chunk});
        send(&mut leg, kind::PART, part.to_string().as_bytes())?;
        send(
            &mut leg,
            kind::EVENT,
            br#"{"conversation":"c","event":{"type":"x"}}"#,
        )?;
    }
    for _ in 0..parts.len() {
        phone.find(|kind, _| kind == kind::PART)?;
    }
    phone.ask(kind::LIST, json!({"id": "again"}))?;
    let (_, request) = receive(&mut leg)?;
    assert!(String::from_utf8_lossy(&request).contains("again"));

    drop(leg);
    drop(host);
    let mut failed = Vec::new();
    loop {
        let (kind, body) = phone.conversation()?;
        if kind == kind::ERROR {
            assert_eq!(body["code"], "internal");
            match body["id"].as_str().unwrap() {
                "" => break,
                id => failed.push(id.to_owned()),
            }
        }
    }
    let mut expected: Vec<_> = (1..256).map(|index| format!("r{index}")).collect();
    expected.push("again".into());
    assert_eq!(failed, expected);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
fn a_turn_goes_on_while_the_frontend_is_replaced_and_the_client_catches_up() -> io::Result<()> {
    let mut bridge = Bridge::with_host()?;
    let mut phone = bridge.client()?;
    let owner = bridge.owner()?;
    phone.hello()?;
    // As the real one does when no terminal is attached. A retiring frontend waits for it.
    drop(owner);
    let conversation = phone.create(&bridge.folder())?;
    phone.subscribe(&conversation)?;
    // The turn waits for the answer, so it cannot end before the client is back to give it.
    phone.ok(
        kind::SEND,
        "send",
        json!({"conversation": conversation, "text": "ask question"}),
    )?;
    let mut last = loop {
        let push = phone.push()?;
        if push["event"]["type"] == "turn.started" {
            break push["seq"].as_u64().unwrap();
        }
    };
    bridge.replace_frontend()?;
    assert!(phone.is_closed());

    let mut phone = bridge.client()?;
    phone.hello()?;
    let page = phone.ok(
        kind::SUBSCRIBE,
        "subscribe",
        json!({"conversation": conversation, "after": last}),
    )?;
    assert_eq!(page["live"], true);
    let mut events = VecDeque::from(page["events"].as_array().unwrap().clone());
    assert!(
        events
            .iter()
            .all(|line| line["event"]["type"] != "turn.completed"),
        "the turn was over before the client was back"
    );
    let mut answered = false;
    loop {
        let line = match events.pop_front() {
            Some(line) => line,
            None => phone.push()?,
        };
        // Live-only events have no number.
        if let Some(seq) = line["seq"].as_u64() {
            assert_eq!(seq, last + 1, "an event is missing or came twice");
            last = seq;
        }
        if line["event"]["type"] == "prompt.requested" {
            phone.ok(
                kind::ANSWER,
                "answer",
                json!({"conversation": conversation, "prompt": line["event"]["prompt"],
                    "decision": {"choices": ["green"]}}),
            )?;
            answered = true;
        }
        if line["event"]["type"] == "turn.completed" {
            assert!(answered, "the turn ended without its answer");
            assert_eq!(line["event"]["status"], "completed");
            return Ok(());
        }
    }
}

#[test]
fn a_relay_client_may_ask_what_can_be_typed() {
    use crate::conversation_route::is_request;

    assert!(is_request(kind::CATALOGUE));
    assert!(is_request(kind::STEER));
    assert!(is_request(kind::MOVE));
    assert!(!is_request(kind::MOVE + 1));
    assert!(!is_request(kind::RELEASE));
    assert!(!is_request(kind::VOUCH));
}

#[test]
fn conversations_take_descriptors_only_from_what_the_terminals_leave() {
    let mut fits = false;
    for budget in 2..2_000 {
        for pending in [0, crate::direct::pending_limit(budget)] {
            let lanes = relay_lanes(budget, pending);
            assert!(lanes <= MAX_RELAY_LANES && lanes * 8 <= budget - pending);
            let limit = connection_limit(budget, pending, lanes);
            let reserve = if lanes > 0 { 3 * lanes + 4 } else { 0 };
            assert_eq!(limit, 256.min((budget - pending - reserve) / 2));
            if lanes > 0 && conversations_fit(budget, pending, limit, lanes) {
                fits = true;
                assert!(2 * limit + pending + reserve + lanes <= budget);
            }
        }
    }
    assert!(fits);
    // With the limit the server asks for, every lane fits and no terminal gives way to them.
    let budget = crate::server::FILE_LIMIT as usize - 32;
    let pending = crate::direct::pending_limit(budget);
    assert_eq!(relay_lanes(budget, pending), MAX_RELAY_LANES);
    assert_eq!(connection_limit(budget, pending, MAX_RELAY_LANES), 256);
    assert!(conversations_fit(budget, pending, 256, MAX_RELAY_LANES));

    let mut route = HostRoute::new(None, &CLIENT);
    route.submit(kind::HELLO, br#"{"id":"h"}"#, Instant::now()); // not-a-wait: the time is only passed in
    let reply = route.next_reply().unwrap();
    assert!(String::from_utf8_lossy(&reply).contains("unsupported"));
    assert!(!route.is_in_use());
}

#[derive(Debug)]
struct AcceptAnyone(Arc<CryptoProvider>);

impl AcceptAnyone {
    fn verify(
        &self,
        message: &[u8],
        certificate: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(
            message,
            certificate,
            signature,
            &self.0.signature_verification_algorithms,
        )
    }
}

impl ServerCertVerifier for AcceptAnyone {
    fn verify_server_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General("TLS 1.3 only".into()))
    }
    fn verify_tls13_signature(
        &self,
        message: &[u8],
        certificate: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.verify(message, certificate, signature)
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ED25519]
    }
}

impl ClientCertVerifier for AcceptAnyone {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }
    fn verify_client_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: UnixTime,
    ) -> Result<ClientCertVerified, rustls::Error> {
        Ok(ClientCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General("TLS 1.3 only".into()))
    }
    fn verify_tls13_signature(
        &self,
        message: &[u8],
        certificate: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.verify(message, certificate, signature)
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ED25519]
    }
}

/// Both ends of the inner channel. Who may connect is tested with the real identities elsewhere.
fn tls_pair() -> io::Result<(ClientConnection, ServerConnection)> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let verifier = Arc::new(AcceptAnyone(Arc::clone(&provider)));
    let identity = || -> io::Result<_> {
        let key = rcgen::KeyPair::generate_for(&rcgen::PKCS_ED25519).map_err(io::Error::other)?;
        let certificate = rcgen::CertificateParams::new(Vec::<String>::new())
            .and_then(|params| params.self_signed(&key))
            .map_err(io::Error::other)?;
        Ok((
            vec![certificate.der().clone()],
            PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
        ))
    };
    let (certificates, key) = identity()?;
    let mut server = ServerConfig::builder_with_provider(Arc::clone(&provider))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(io::Error::other)?
        .with_client_cert_verifier(Arc::clone(&verifier) as Arc<dyn ClientCertVerifier>)
        .with_single_cert(certificates, key)
        .map_err(io::Error::other)?;
    server.alpn_protocols = vec![ALPN.to_vec()];
    let (certificates, key) = identity()?;
    let mut client = ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(io::Error::other)?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_client_auth_cert(certificates, key)
        .map_err(io::Error::other)?;
    client.alpn_protocols = vec![ALPN.to_vec()];
    let mut server = ServerConnection::new(Arc::new(server)).map_err(io::Error::other)?;
    server.set_buffer_limit(Some(32 * 1024));
    let name = ServerName::try_from("myterm-relay-terminal.invalid").map_err(io::Error::other)?;
    let client = ClientConnection::new(Arc::new(client), name).map_err(io::Error::other)?;
    Ok((client, server))
}
