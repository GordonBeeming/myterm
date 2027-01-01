//! A connection from this host to an older one, over which it speaks for a client or for itself.

use base64::Engine;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{self, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use super::processes;
use super::protocol::{self, frame, kind, read_frame};
use super::util::{self, lock};

const GREETING_TIMEOUT: Duration = Duration::from_secs(5);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);

pub type Authenticate = dyn Fn(&UnixStream) -> io::Result<()> + Send + Sync;

/// What an older host says about itself.
pub struct Identity {
    /// Its number in the shared log. One from before there was one has none.
    pub host: Option<i64>,
    pub process: libc::pid_t,
}

pub struct Link {
    writer: Mutex<UnixStream>,
    open: Arc<AtomicBool>,
}

/// Puts replies that come in parts back together.
#[derive(Default)]
struct Parts(HashMap<String, Vec<u8>>);

impl Parts {
    fn take(&mut self, frame: u8, payload: &[u8]) -> io::Result<Option<(u8, Value)>> {
        let invalid = || io::Error::new(io::ErrorKind::InvalidData, "An older host sent nonsense");
        let body: Value = serde_json::from_slice(payload).map_err(io::Error::other)?;
        if frame != kind::PART {
            return Ok(Some((frame, body)));
        }
        let number = |name: &str| body[name].as_u64().ok_or_else(invalid);
        let key = body["key"].as_str().ok_or_else(invalid)?;
        let chunk = body["chunk"].as_str().ok_or_else(invalid)?;
        let chunk = base64::engine::general_purpose::STANDARD
            .decode(chunk)
            .map_err(io::Error::other)?;
        let whole = self.0.entry(key.to_owned()).or_default();
        whole.extend(chunk);
        if whole.len() > protocol::MAX_JOINED {
            return Err(invalid());
        }
        if number("index")? + 1 < number("count")? {
            return Ok(None);
        }
        let whole = self.0.remove(key).ok_or_else(invalid)?;
        let frame = u8::try_from(number("kind")?).map_err(|_| invalid())?;
        serde_json::from_slice(&whole)
            .map(|body| Some((frame, body)))
            .map_err(io::Error::other)
    }
}

fn send(stream: &mut UnixStream, kind: u8, body: &Value) -> io::Result<()> {
    let payload = serde_json::to_vec(body).map_err(io::Error::other)?;
    stream.write_all(&frame(kind, &payload))
}

/// Says who is speaking and waits until the host accepts it.
fn greet(
    socket: &Path,
    authenticate: &dyn Fn(&UnixStream) -> io::Result<()>,
    mut client: Value,
) -> io::Result<(UnixStream, Value)> {
    let refused = |reason| io::Error::new(io::ErrorKind::PermissionDenied, reason);
    let mut stream = UnixStream::connect(socket)?;
    authenticate(&stream)?;
    stream.set_read_timeout(Some(GREETING_TIMEOUT))?;
    stream.set_write_timeout(Some(WRITE_TIMEOUT))?;
    client["id"] = util::uuid().into();
    send(&mut stream, kind::VOUCH, &client)?;
    let hello = json!({
        "id": util::uuid(),
        "protocol": protocol::VERSION,
        "client": {"name": client["name"], "kind": client["kind"]},
    });
    send(&mut stream, kind::HELLO, &hello)?;
    let mut parts = Parts::default();
    let mut accepted = false;
    loop {
        let (reply, payload) =
            read_frame(&mut stream)?.ok_or_else(|| refused("The older host hung up"))?;
        match parts.take(reply, &payload)? {
            Some((kind::OK, _)) => accepted = true,
            Some((kind::HELLO_OK, body)) if accepted => {
                stream.set_read_timeout(None)?;
                return Ok((stream, body));
            }
            Some(_) => return Err(refused("The older host did not accept this one")),
            None => {}
        }
    }
}

/// Asks whoever answers on a socket which host it is.
pub fn identify(socket: &Path, authenticate: &Authenticate) -> io::Result<Identity> {
    let client = json!({
        "clientId": super::store::forwarded_client("myterm-router"),
        "name": "MyTerm",
        "kind": "mac",
        "router": true,
    });
    let (stream, hello) = greet(socket, authenticate, client)?;
    Ok(Identity {
        host: hello["host"].as_i64(),
        process: processes::peer(&stream)?,
    })
}

/// A conversation that stays with an older host.
#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Stays {
    pub conversation: String,
    pub held_by: Option<String>,
    pub staying: Option<String>,
}

#[derive(Debug, Deserialize, PartialEq, Eq)]
pub struct Moved {
    pub moved: Vec<String>,
    pub staying: Vec<Stays>,
}

/// Asks the host for one conversation, or for all of them, to leave an older host now. Waits until
/// that is done, which takes as long as the moves do, or for `limit`. A move that has begun goes on
/// after that.
pub fn move_now(
    socket: &Path,
    authenticate: &dyn Fn(&UnixStream) -> io::Result<()>,
    conversation: Option<&str>,
    limit: Duration,
) -> io::Result<Moved> {
    let until = Instant::now() + limit;
    let client = json!({
        "clientId": super::store::forwarded_client("myterm-server"),
        "name": "MyTerm",
        "kind": "mac",
    });
    let (mut stream, hello) = greet(socket, authenticate, client)?;
    let can_move = hello["features"]
        .as_array()
        .is_some_and(|features| features.iter().any(|feature| feature == "move"));
    if !can_move {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "The conversation server can't move conversations yet.",
        ));
    }
    let id = util::uuid();
    let request = match conversation {
        Some(one) => json!({"id": id, "conversation": one}),
        None => json!({"id": id, "all": true}),
    };
    send(&mut stream, kind::MOVE, &request)?;
    let mut parts = Parts::default();
    loop {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(io::ErrorKind::TimedOut.into());
        }
        stream.set_read_timeout(Some(left))?;
        let (reply, payload) = read_frame(&mut stream)?.ok_or(io::ErrorKind::UnexpectedEof)?;
        match parts.take(reply, &payload)? {
            Some((kind::OK, mut body)) if body["id"] == id.as_str() => {
                return serde_json::from_value(body["result"].take()).map_err(io::Error::other);
            }
            Some((kind::ERROR, body)) if body["id"] == id.as_str() => {
                let said = body["message"].as_str().unwrap_or("The conversation did not move.");
                return Err(io::Error::other(said.to_owned()));
            }
            _ => {}
        }
    }
}

impl Link {
    /// Connects as `client`, and then calls `heard` with every whole frame and `closed` once, both
    /// on a thread of their own.
    pub fn open(
        socket: &Path,
        authenticate: &Authenticate,
        client: Value,
        mut heard: impl FnMut(u8, Value) + Send + 'static,
        closed: impl FnOnce() + Send + 'static,
    ) -> io::Result<Self> {
        let (stream, _) = greet(socket, authenticate, client)?;
        let open = Arc::new(AtomicBool::new(true));
        let mut reader = stream.try_clone()?;
        let still_open = Arc::clone(&open);
        thread::Builder::new()
            .name("conversation-older".into())
            .spawn(move || {
                let mut parts = Parts::default();
                let result = loop {
                    match read_frame(&mut reader) {
                        Ok(Some((frame, payload))) => match parts.take(frame, &payload) {
                            Ok(Some((frame, body))) => heard(frame, body),
                            Ok(None) => {}
                            Err(error) => break Err(error),
                        },
                        Ok(None) => break Ok(()),
                        Err(error) => break Err(error),
                    }
                };
                still_open.store(false, Ordering::SeqCst);
                if let Err(error) = result {
                    log_error!("Lost an older conversation host: {error}");
                }
                // It may be the other side that is still open.
                let _ = reader.shutdown(Shutdown::Both);
                closed();
            })?;
        Ok(Self {
            writer: Mutex::new(stream),
            open,
        })
    }

    pub fn is_open(&self) -> bool {
        self.open.load(Ordering::SeqCst)
    }

    pub fn send(&self, kind: u8, body: &Value) -> io::Result<()> {
        let mut writer = lock(&self.writer);
        let sent = send(&mut writer, kind, body);
        if sent.is_err() {
            // Part of a frame may have gone, and nothing after it would be understood.
            let _ = writer.shutdown(Shutdown::Both);
        }
        sent
    }

    pub fn close(&self) {
        // Already closed from the other side is as good.
        let _ = lock(&self.writer).shutdown(Shutdown::Both);
    }
}

impl Drop for Link {
    fn drop(&mut self) {
        self.close();
    }
}
