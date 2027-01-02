//! The socket clients talk to.

use serde::de::DeserializeOwned;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::io::{self, Write};
use std::net::Shutdown;
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use super::events::Author;
use super::fanout::Outbox;
use super::folders;
use super::forward::Legs;
use super::host::{Change, Command, Host, Reply};
use super::protocol::{self, kind, ErrorCode, Failure};
use super::store::Request;
use super::util::lock;

/// What this server does beyond the first protocol. A client sends a new kind of request only
/// when it is named here: an older server may close the stream on one it does not know.
const FEATURES: [&str; 8] = [
    "catalogue",
    "end",
    "images",
    "move",
    "promptGroups",
    "steer",
    "stopBackground",
    "uploadedImages",
];
const MAX_CONNECTIONS: usize = 256;
const WRITE_TIMEOUT: Duration = Duration::from_secs(30);
const NAME_LIMIT: usize = 200;
/// How often a host looks whether a newer one has started.
const SUCCESSOR_INTERVAL: Duration = Duration::from_secs(1);

/// Who is on the other end of an accepted socket.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PeerKind {
    /// A program speaking for itself, such as the app on this computer.
    LocalClient,
    /// This server's frontend, forwarding a client it has authenticated.
    Frontend,
}

/// The client a frontend, or a newer host, says it is forwarding.
#[derive(Clone, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct Vouched {
    #[serde(default)]
    id: String,
    client_id: String,
    name: Option<String>,
    kind: Option<String>,
    /// A newer host, which passes on its clients' requests and its own.
    #[serde(default)]
    router: bool,
    /// That host has the client's word for paths on this computer.
    #[serde(default)]
    local: bool,
}

fn vouched_client(payload: &[u8]) -> Option<Vouched> {
    let vouched: Vouched = serde_json::from_slice(payload).ok()?;
    let id = &vouched.client_id;
    let authenticated = id.len() == 32 && id.bytes().all(|byte| byte.is_ascii_hexdigit());
    // A newer host also speaks for programs on this computer, which it named itself.
    let named = vouched.router
        && (1..=100).contains(&id.len())
        && id.bytes().all(|byte| byte.is_ascii_graphic());
    (authenticated || named).then_some(vouched)
}

/// Serves `listener` until `stopping` is true or nothing needs the host, then stops every agent. A peer that is not this
/// server's frontend must pass `authenticate`.
pub fn serve(
    host: Arc<Host>,
    listener: UnixListener,
    authenticate: impl Fn(&UnixStream) -> io::Result<()>,
    stopping: impl Fn() -> bool,
) -> io::Result<()> {
    listener.set_nonblocking(true)?;
    let open = Arc::new(AtomicUsize::new(0));
    let mut checked = Instant::now();
    let mut looked = Instant::now();
    while !stopping() {
        if looked.elapsed() >= SUCCESSOR_INTERVAL.min(host.config.retire_interval) {
            looked = Instant::now();
            // The updater went back, and what is created from now on has to be where that release
            // finds it.
            if host.was_gone_back_from() && host.leave_for_new_build() {
                host.make_way_for_older();
                break;
            }
            if host.is_superseded() {
                // They come back to the newer host, which answers on the usual socket by now.
                lock(&host.core).hub.close_clients();
                if host.has_handed_over() {
                    break;
                }
            }
        }
        if checked.elapsed() >= host.config.retire_interval {
            checked = Instant::now();
            if open.load(Ordering::Relaxed) == 0 && host.may_retire() {
                break;
            }
            // Clients reconnect to the new build, so this does not wait for them to leave.
            if host.leave_for_new_build() {
                break;
            }
        }
        let mut waiting = libc::pollfd {
            fd: listener.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: one initialised descriptor, matching the count.
        if unsafe { libc::poll(&mut waiting, 1, 100) } <= 0 {
            continue;
        }
        let stream = match listener.accept() {
            Ok((stream, _)) => stream,
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => continue,
            Err(error) => {
                log_error!("Could not accept a conversation client: {error}");
                thread::sleep(Duration::from_millis(100));
                continue;
            }
        };
        if open.load(Ordering::Relaxed) >= MAX_CONNECTIONS {
            log_error!("Refused a conversation client: too many are connected.");
            continue;
        }
        let peer = if (host.config.is_frontend)(&stream) {
            PeerKind::Frontend
        } else if let Err(error) = authenticate(&stream) {
            log_error!("Rejected a conversation client: {error}");
            continue;
        } else {
            PeerKind::LocalClient
        };
        if let Err(error) = start(&host, stream, peer, &open) {
            log_error!("Could not serve a conversation client: {error}");
        }
    }
    host.shutdown();
    Ok(())
}

fn start(
    host: &Arc<Host>,
    stream: UnixStream,
    peer: PeerKind,
    open: &Arc<AtomicUsize>,
) -> io::Result<()> {
    stream.set_nonblocking(false)?;
    stream.set_write_timeout(Some(WRITE_TIMEOUT))?;
    let outbox = Arc::new(Outbox::default());
    // Dropped on every way out, including a thread that never starts.
    let slot = Slot::new(Arc::clone(open), Arc::clone(&outbox));
    let mut writer = stream.try_clone()?;
    let queued = Arc::clone(&outbox);
    thread::Builder::new()
        .name("conversation-write".into())
        .spawn(move || {
            while let Some(frames) = queued.next() {
                if writer.write_all(&frames).is_err() {
                    break;
                }
            }
            // Ends the reader too. A peer that has already gone makes this fail harmlessly.
            let _ = writer.shutdown(Shutdown::Both);
        })?;
    let host = Arc::clone(host);
    thread::Builder::new()
        .name("conversation-read".into())
        .spawn(move || {
            let _slot = slot;
            let id = lock(&host.core).hub.join(Arc::clone(&outbox));
            let mut connection = Connection {
                host,
                outbox,
                peer,
                id,
                vouched: None,
                client: None,
                background: Arc::default(),
                legs: Arc::default(),
            };
            if let Err(error) = connection.read(stream) {
                log_error!("Closed a conversation client: {error}");
            }
            connection.legs.close();
            lock(&connection.host.core).forget_client(connection.id);
        })?;
    Ok(())
}

/// The identity of a request: who sent it, under what id, asking exactly what.
pub(super) fn accepted(author: &Author, frame: u8, id: &str, body: &Value) -> Request {
    let mut asked = body.clone();
    if let Some(fields) = asked.as_object_mut() {
        fields.remove("id");
    }
    let digest = Sha256::digest(format!("{frame}\0{asked}").as_bytes());
    Request {
        client: author.client_id.clone(),
        id: id.to_owned(),
        fingerprint: hex::encode(digest),
    }
}

/// A reply still to be given. A thread that fails while it holds one answers as it unwinds, so
/// the client is not left waiting.
struct Owed {
    outbox: Arc<Outbox>,
    request: String,
    answered: bool,
}

impl Drop for Owed {
    fn drop(&mut self) {
        // Dropped any other way, whoever dropped it refuses the request itself.
        if !self.answered && thread::panicking() {
            let failure = Failure::internal("The conversation stopped unexpectedly.");
            self.outbox.reply(&self.request, Err(failure));
        }
    }
}

#[derive(Clone)]
pub(super) struct Connection {
    pub(super) host: Arc<Host>,
    pub(super) outbox: Arc<Outbox>,
    peer: PeerKind,
    pub(super) id: u64,
    vouched: Option<Vouched>,
    pub(super) client: Option<Author>,
    /// Requests of this client still being worked on.
    background: Arc<AtomicUsize>,
    pub(super) legs: Arc<Legs>,
}

/// One open connection's place in the count, and its writer's reason to keep going.
struct Slot {
    open: Arc<AtomicUsize>,
    outbox: Arc<Outbox>,
}

impl Slot {
    fn new(open: Arc<AtomicUsize>, outbox: Arc<Outbox>) -> Self {
        open.fetch_add(1, Ordering::Relaxed);
        Self { open, outbox }
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        self.outbox.close();
        self.open.fetch_sub(1, Ordering::Relaxed);
    }
}

/// A place among the requests being worked on, given back when dropped.
pub(crate) struct Work(Arc<AtomicUsize>);

impl Work {
    pub(crate) fn admit(running: &Arc<AtomicUsize>, limit: usize) -> Option<Self> {
        running
            .try_update(Ordering::SeqCst, Ordering::SeqCst, |count| {
                (count < limit).then_some(count + 1)
            })
            .ok()
            .map(|_| Self(Arc::clone(running)))
    }
}

impl Drop for Work {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

fn body<T: DeserializeOwned>(value: Value) -> Result<T, Failure> {
    serde_json::from_value(value).map_err(|_| Failure::invalid("The request is incomplete."))
}

impl Connection {
    fn read(&mut self, mut stream: UnixStream) -> io::Result<()> {
        let refused = |reason| io::Error::new(io::ErrorKind::PermissionDenied, reason);
        let mut first = true;
        while let Some((frame, payload)) = protocol::read_frame(&mut stream)? {
            let first = std::mem::take(&mut first);
            if first && self.peer == PeerKind::Frontend {
                let vouched = (frame == kind::VOUCH)
                    .then(|| vouched_client(&payload))
                    .flatten()
                    .ok_or_else(|| refused("The frontend did not say which client it forwards"))?;
                self.outbox.reply(&vouched.id, Ok(json!({})));
                if vouched.router {
                    lock(&self.host.core).hub.mark_host(self.id);
                }
                self.vouched = Some(vouched);
                continue;
            }
            if frame == kind::VOUCH {
                return Err(refused("Only a frontend may name a client, and only first"));
            }
            let value: Value = serde_json::from_slice(&payload).map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidData, "A request was not JSON")
            })?;
            let Some(request) = value["id"].as_str().map(str::to_owned) else {
                self.refuse("", Failure::invalid("The request has no id."));
                continue;
            };
            let result = match frame {
                kind::HELLO => self.hello(&request, value),
                _ => self.dispatch(frame, &request, value),
            };
            if let Err(failure) = result {
                self.refuse(&request, failure);
            }
        }
        Ok(())
    }

    pub(super) fn refuse(&self, request: &str, failure: Failure) {
        match protocol::encode(kind::ERROR, &failure.body(request)) {
            Ok(frames) => self.outbox.push(frames),
            Err(failure) => log_error!("Could not refuse a request: {}", failure.message),
        }
    }

    fn responder(&self, request: &str) -> Reply {
        let mut owed = Owed {
            outbox: Arc::clone(&self.outbox),
            request: request.to_owned(),
            answered: false,
        };
        Box::new(move |result| {
            owed.answered = true;
            owed.outbox.reply(&owed.request, result);
        })
    }

    /// For requests that can take as long as a script or an agent start.
    fn in_background(
        &self,
        request: &str,
        work: impl FnOnce(&Arc<Host>) -> Result<Value, Failure> + Send + 'static,
    ) -> Result<(), Failure> {
        self.in_background_unless_passed(request, |host| work(host).map(Some))
    }

    /// As `in_background`, for work that gives nothing when another host answers instead.
    pub(super) fn in_background_unless_passed(
        &self,
        request: &str,
        work: impl FnOnce(&Arc<Host>) -> Result<Option<Value>, Failure> + Send + 'static,
    ) -> Result<(), Failure> {
        let busy = || {
            Failure::new(
                ErrorCode::Busy,
                "The server is still working on earlier requests. Try again shortly.",
            )
        };
        let config = &self.host.config;
        let mine = Work::admit(&self.background, config.max_background_per_client);
        let mine = mine.ok_or_else(busy)?;
        let everyone = Work::admit(&self.host.background, config.max_background);
        let everyone = everyone.ok_or_else(busy)?;
        let reply = self.responder(request);
        let host = Arc::clone(&self.host);
        thread::Builder::new()
            .name("conversation-request".into())
            .spawn(move || {
                let result = work(&host);
                // Given back before the reply, so a client can send its next one at once.
                drop((mine, everyone));
                if let Some(result) = result.transpose() {
                    reply(result);
                }
            })
            .map(|_| ())
            .map_err(|_| busy())
    }

    fn hello(&mut self, request: &str, value: Value) -> Result<(), Failure> {
        let hello: protocol::Hello = body(value)?;
        if hello.protocol != protocol::VERSION {
            return Err(Failure::new(
                ErrorCode::Unsupported,
                "This server speaks a different conversation protocol. Update MyTerm.",
            ));
        }
        // What the frontend vouches for outranks what the client says about itself.
        let vouched = self.vouched.as_ref();
        let name = vouched
            .and_then(|vouched| vouched.name.as_ref())
            .unwrap_or(&hello.client.name);
        let name = super::util::prefix(name, NAME_LIMIT).to_owned();
        let client_kind = vouched
            .and_then(|vouched| vouched.kind.clone())
            .unwrap_or(hello.client.kind);
        if !["mac", "iphone", "ipad", "test"].contains(&client_kind.as_str()) {
            return Err(Failure::invalid("That kind of client is not known."));
        }
        let client_id = vouched
            .map(|vouched| vouched.client_id.clone())
            .unwrap_or_else(|| {
                let digest = Sha256::digest(format!("{client_kind}\0{name}").as_bytes());
                format!("local-{}", hex::encode(&digest[..8]))
            });
        // Everything this client is called in a log, so that it can tell its own messages from those
        // of another device with the same name. An older host may hold the second form.
        let known_as = [
            client_id.clone(),
            super::store::forwarded_client(&client_id),
        ];
        self.client = Some(Author {
            client_id,
            name,
            kind: client_kind,
            account: None,
        });
        let mut reply = json!({
            "id": request,
            "protocol": protocol::VERSION,
            "agents": self.host.agents(),
            "features": FEATURES,
            "clientIds": known_as,
        });
        if self.is_router() {
            reply["host"] = lock(&self.host.core).store.host().into();
        }
        self.outbox.push(protocol::encode(kind::HELLO_OK, &reply)?);
        Ok(())
    }

    fn is_router(&self) -> bool {
        self.vouched.as_ref().is_some_and(|vouched| vouched.router)
    }

    /// Whether the client is a program on this computer, so that its paths mean files here.
    pub(super) fn is_local(&self) -> bool {
        self.peer == PeerKind::LocalClient
            || self.vouched.as_ref().is_some_and(|vouched| vouched.local)
    }

    /// Refuses paths from another computer. One of those means this computer's file only when this
    /// server chose it, for an image that computer sent.
    pub(super) fn may_send(&self, images: &[super::events::Image]) -> Result<(), Failure> {
        if self.is_local() || images.iter().all(|image| self.host.was_uploaded(&image.path)) {
            return Ok(());
        }
        Err(Failure::invalid(
            "Images can only be sent on the server itself.",
        ))
    }

    /// Carries out a request about a conversation that this host has, or about none.
    pub(super) fn handle(
        &self,
        frame: u8,
        request: &str,
        value: Value,
        author: Author,
        accepted: Request,
    ) -> Result<(), Failure> {
        let reply = |result| self.outbox.reply(request, result);
        match frame {
            kind::LIST => reply(self.host.list()),
            kind::WATCH_LIST => {
                let watch: protocol::Watch = body(value)?;
                lock(&self.host.core).hub.watch_list(self.id, watch.on);
                reply(Ok(json!({})));
            }
            kind::CREATE => {
                let create: protocol::Create = body(value.clone())?;
                self.create(request, value, create, author, accepted)?;
            }
            kind::SUBSCRIBE => self.subscribe(request, body(value)?)?,
            kind::UNSUBSCRIBE => {
                let target: protocol::Target = body(value)?;
                lock(&self.host.core)
                    .hub
                    .subscribe(self.id, &target.conversation, false);
                reply(Ok(json!({})));
            }
            kind::HISTORY => {
                let history: protocol::History = body(value)?;
                let page = {
                    let core = lock(&self.host.core);
                    core.store.record(&history.conversation)?;
                    let events =
                        core.store
                            .before(&history.conversation, history.before, history.limit)?;
                    json!({
                        "context": core.store.messages_named(&history.conversation, &events)?,
                        "events": events,
                        "head": core.store.head(&history.conversation)?,
                        "live": false,
                    })
                };
                reply(Ok(page));
            }
            kind::ITEM_DETAIL => reply(self.host.item_detail(body(value)?)),
            kind::SEND => {
                let send: protocol::Send = body(value)?;
                self.may_send(&send.images)?;
                self.host.command(
                    &send.conversation,
                    Command::Send {
                        request: accepted,
                        background: Arc::clone(&self.background),
                        text: send.text,
                        images: send.images,
                        steer: send.steer,
                        author,
                        reply: self.responder(request),
                    },
                )?;
            }
            kind::STEER => {
                let steer: protocol::Steer = body(value)?;
                self.host.command(
                    &steer.conversation,
                    Command::Steer {
                        message: steer.message,
                        reply: self.responder(request),
                    },
                )?;
            }
            kind::ANSWER => {
                let answer: protocol::Answer = body(value)?;
                self.host.command(
                    &answer.conversation,
                    Command::Answer {
                        request: accepted,
                        prompt: answer.prompt,
                        decision: answer.decision,
                        author,
                        reply: self.responder(request),
                    },
                )?;
            }
            kind::INTERRUPT => {
                let interrupt: protocol::Interrupt = body(value)?;
                let reply = self.responder(request);
                let command = if interrupt.end {
                    Command::End { reply }
                } else {
                    Command::Interrupt {
                        background: interrupt.background,
                        reply,
                    }
                };
                self.host.command(&interrupt.conversation, command)?;
            }
            kind::SET_MODEL => {
                let set: protocol::SetModel = body(value)?;
                self.set(request, &set.conversation, Change::Model(set.model), author)?;
            }
            kind::SET_REASONING => {
                let set: protocol::SetReasoning = body(value)?;
                let change = Change::Reasoning(set.reasoning);
                self.set(request, &set.conversation, change, author)?;
            }
            kind::SET_PERMISSIONS => {
                let set: protocol::SetPermissions = body(value)?;
                let change = Change::Permissions(set.permissions);
                self.set(request, &set.conversation, change, author)?;
            }
            kind::ARCHIVE => {
                let target: protocol::Target = body(value)?;
                self.host.command(
                    &target.conversation,
                    Command::Archive {
                        reply: self.responder(request),
                    },
                )?;
            }
            kind::MOVE => {
                let target: protocol::Move = body(value)?;
                self.in_background(request, move |host| host.move_now(target))?;
            }
            kind::RELEASE if self.is_router() => {
                let release: protocol::Release = body(value)?;
                self.host.command(
                    &release.conversation,
                    Command::Release {
                        to: release.to,
                        reply: self.responder(request),
                    },
                )?;
            }
            kind::OPTIONS => {
                let options: protocol::Options = body(value)?;
                self.in_background(request, move |host| host.options(options))?;
            }
            kind::CATALOGUE => {
                let query: protocol::CatalogueRequest = body(value)?;
                self.in_background(request, move |host| host.catalogue(query))?;
            }
            kind::FOLDERS => {
                let folders: protocol::Folders = body(value)?;
                self.in_background(request, move |_| {
                    folders::list(&folders.path, folders.filter.as_deref())
                        .map(|listing| json!(listing))
                })?;
            }
            _ => {
                return Err(Failure::new(
                    ErrorCode::Unsupported,
                    "This server does not know that request.",
                ))
            }
        }
        Ok(())
    }

    fn set(
        &self,
        request: &str,
        conversation: &str,
        change: Change,
        author: Author,
    ) -> Result<(), Failure> {
        self.host.command(
            conversation,
            Command::Set {
                change,
                author,
                reply: self.responder(request),
            },
        )
    }

    /// Answers one page. The reply is queued and the client made live under the lock that appends
    /// events, so the first pushed event is the one after the page.
    fn subscribe(&self, request: &str, subscribe: protocol::Subscribe) -> Result<(), Failure> {
        let mut core = lock(&self.host.core);
        let conversation = &subscribe.conversation;
        core.store.record(conversation)?;
        let head = core.store.head(conversation)?;
        let newest = match subscribe.latest {
            Some(limit) => core.store.latest(conversation, limit)?,
            None => None,
        };
        let (events, context) = match newest {
            Some((events, context)) => (events, Some(context)),
            None => (core.store.after(conversation, subscribe.after)?, None),
        };
        let reached = events.last().map_or(subscribe.after, |line| line.seq);
        let live = reached >= head;
        core.hub.subscribe(self.id, conversation, false);
        let mut page = json!({"events": events, "head": head, "live": live});
        if let Some(context) = context {
            page["context"] = json!(context);
        }
        self.outbox.reply(request, Ok(page));
        core.hub.subscribe(self.id, conversation, live);
        if live {
            // Under the same lock, so the next delta follows on from these.
            for frames in core.answers_so_far(conversation)? {
                self.outbox.push(frames);
            }
            if let Some(frames) = core.unsaved_state(conversation)? {
                self.outbox.push(frames);
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_connection_that_never_gets_a_reader_gives_everything_back() {
        let open = Arc::new(AtomicUsize::new(0));
        let outbox = Arc::new(Outbox::default());
        let slot = Slot::new(Arc::clone(&open), Arc::clone(&outbox));
        assert_eq!(open.load(Ordering::Relaxed), 1);
        // What a failed spawn does with the closure that owns the slot.
        let reader = move || drop(slot);
        drop(reader);
        assert_eq!(open.load(Ordering::Relaxed), 0);
        // A closed outbox ends the writer instead of blocking it.
        assert!(outbox.next().is_none());
    }
}
