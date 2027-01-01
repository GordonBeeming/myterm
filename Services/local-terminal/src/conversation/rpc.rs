//! The JSON-RPC connection to one agent child.

use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use crate::conversation::protocol::{ErrorCode, Failure};
use crate::conversation::util::{lock, prefix};
use crate::process_end::collect;

/// A longer line than this is not something the agent means to send.
const LINE_LIMIT: u64 = 32 * 1024 * 1024;
const POLL: Duration = Duration::from_millis(200);

pub enum Incoming {
    /// A notification, a request from the server, or the answer to one of ours.
    Message(Value),
    /// The child went away by itself.
    Closed,
}

/// What to write back.
#[derive(Default)]
pub struct Replies {
    pub now: Vec<Value>,
    pub later: Option<(Duration, Value)>,
}

enum Waiter {
    /// Told the answer, or why the agent refused.
    Reply(Sender<Result<Value, String>>),
    /// Nobody waits, but a refusal is still passed on as a message.
    Report,
}

#[derive(Default)]
struct Shared {
    waiting: Mutex<HashMap<u64, Waiter>>,
    /// Set when the child is being stopped on purpose.
    closing: AtomicBool,
}

#[derive(Clone, Copy)]
pub enum Protocol {
    Codex,
    Grok,
}

impl Protocol {
    fn name(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::Grok => "Grok",
        }
    }
}

pub struct Client {
    shared: Arc<Shared>,
    lines: Sender<String>,
    next: AtomicU64,
    child: Arc<Mutex<Child>>,
    protocol: Protocol,
}

impl Client {
    /// `incoming` runs on the reading thread and returns what to write back.
    pub fn spawn(
        protocol: Protocol,
        program: &Path,
        folder: &Path,
        environment: &BTreeMap<String, String>,
        incoming: impl FnMut(Incoming) -> Replies + Send + 'static,
    ) -> Result<Self, Failure> {
        let args = match protocol {
            // Without the feature, newer Codex models ask questions that do not wait for an answer.
            Protocol::Codex => ["app-server", "--enable", "default_mode_request_user_input"],
            Protocol::Grok => ["agent", "--no-leader", "stdio"],
        };
        let name = protocol.name();
        let mut child = Command::new(program)
            .args(args)
            .current_dir(folder)
            .env_clear()
            .envs(environment)
            .process_group(0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| {
                Failure::new(
                    ErrorCode::AgentUnavailable,
                    format!("{name} could not be started: {error}."),
                )
            })?;
        let pipes = (child.stdin.take(), child.stdout.take(), child.stderr.take());
        let child = Arc::new(Mutex::new(child));
        let shared = Arc::new(Shared::default());
        let (lines, outbox) = mpsc::channel::<String>();
        // Built first, so that every early return below also stops the child.
        let client = Self {
            shared: Arc::clone(&shared),
            lines: lines.clone(),
            protocol,
            next: AtomicU64::new(1),
            child: Arc::clone(&child),
        };
        let (Some(mut stdin), Some(stdout), Some(mut stderr)) = pipes else {
            return Err(Failure::internal("The agent started without its pipes."));
        };
        let failed = |_| Failure::internal("The agent could not be connected.");
        thread::Builder::new()
            .name("agent-write".into())
            .spawn(move || {
                for line in outbox {
                    if let Err(error) = stdin.write_all(line.as_bytes()) {
                        log_error!("Could not write to the agent: {error}.");
                        return;
                    }
                }
            })
            .map_err(failed)?;
        // Its log can quote the conversation, so it is emptied and thrown away.
        thread::Builder::new()
            .name("agent-stderr".into())
            .spawn(move || {
                if let Err(error) = io::copy(&mut stderr, &mut io::sink()) {
                    log_error!("Could not read the agent's log: {error}.");
                }
            })
            .map_err(failed)?;
        thread::Builder::new()
            .name("agent-read".into())
            .spawn(move || read(BufReader::new(stdout), shared, lines, name, incoming))
            .map_err(failed)?;
        let shared = Arc::clone(&client.shared);
        thread::Builder::new()
            .name("agent-wait".into())
            .spawn(move || watch(child, shared))
            .map_err(failed)?;
        Ok(client)
    }

    /// A partially applied policy must not be used by another turn. The reader
    /// reports the exit so that the host retires the connection.
    pub fn terminate(&self) {
        kill_group(&lock(&self.child));
    }

    pub fn process(&self) -> Option<libc::pid_t> {
        libc::pid_t::try_from(lock(&self.child).id()).ok()
    }

    pub fn write(&self, mut message: Value) -> Result<(), Failure> {
        if matches!(self.protocol, Protocol::Grok) {
            message["jsonrpc"] = json!("2.0");
        }
        self.lines
            .send(format!("{message}\n"))
            .map_err(|_| stopped())
    }

    pub fn notify(&self, method: &str) -> Result<(), Failure> {
        self.write(json!({"method": method}))
    }

    fn call(&self, method: &str, params: Value, waiter: Waiter) -> Result<u64, Failure> {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        lock(&self.shared.waiting).insert(id, waiter);
        self.write(json!({"id": id, "method": method, "params": params}))?;
        Ok(id)
    }

    /// Sends a request whose answer is not waited for.
    pub fn send(&self, method: &str, params: Value) -> Result<(), Failure> {
        self.call(method, params, Waiter::Report).map(|_| ())
    }

    pub fn request(&self, method: &str, params: Value, limit: Duration) -> Result<Value, Failure> {
        self.ask(method, params, limit)?.map_err(Failure::internal)
    }

    /// Like `request`, but tells a refusal, after which nothing was done, from not knowing.
    pub fn ask(
        &self,
        method: &str,
        params: Value,
        limit: Duration,
    ) -> Result<Result<Value, String>, Failure> {
        let (sender, receiver) = mpsc::channel();
        let id = self.call(method, params, Waiter::Reply(sender))?;
        match receiver.recv_timeout(limit) {
            Ok(answer) => Ok(answer),
            Err(mpsc::RecvTimeoutError::Disconnected) => Err(stopped()),
            Err(mpsc::RecvTimeoutError::Timeout) => {
                lock(&self.shared.waiting).remove(&id);
                Err(Failure::internal(format!(
                    "{} did not answer in time.",
                    self.protocol.name()
                )))
            }
        }
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        self.shared.closing.store(true, Ordering::SeqCst);
        let mut child = lock(&self.child);
        kill_group(&child);
        if let Err(error) = collect(&mut child) {
            log_error!("Could not wait for the agent to stop: {error}.");
        }
    }
}

fn stopped() -> Failure {
    Failure::internal("The agent has stopped.")
}

/// Stops the child and everything it started, unless it has already been collected.
fn kill_group(child: &Child) {
    // SAFETY: signalling a process group has no memory effects.
    if unsafe { libc::killpg(child.id() as libc::pid_t, libc::SIGKILL) } == -1 {
        let error = io::Error::last_os_error();
        // macOS answers EPERM for a group that holds only a finished process.
        if !matches!(error.raw_os_error(), Some(libc::ESRCH | libc::EPERM)) {
            log_error!("Could not stop the agent: {error}.");
        }
    }
}

/// A tool the agent started can hold its output open after it has died, which would hide the death.
fn watch(child: Arc<Mutex<Child>>, shared: Arc<Shared>) {
    while !shared.closing.load(Ordering::SeqCst) {
        {
            let mut child = lock(&child);
            match child.try_wait() {
                Ok(None) => {}
                Ok(Some(_)) => {
                    kill_group(&child);
                    return;
                }
                Err(error) => {
                    log_error!("Could not check on the agent: {error}.");
                    return;
                }
            }
        }
        thread::sleep(POLL);
    }
}

fn write_later(lines: Sender<String>, wait: Duration, message: Value) {
    let started = thread::Builder::new()
        .name("agent-later".into())
        .spawn(move || {
            thread::sleep(wait);
            // The agent may have gone meanwhile, and then there is nobody to ask.
            let _ = lines.send(format!("{message}\n"));
        });
    if let Err(error) = started {
        log_error!("Could not write to the agent later: {error}.");
    }
}

fn read(
    mut reader: impl BufRead,
    shared: Arc<Shared>,
    lines: Sender<String>,
    name: &'static str,
    mut incoming: impl FnMut(Incoming) -> Replies,
) {
    let mut line = Vec::new();
    loop {
        line.clear();
        match (&mut reader).take(LINE_LIMIT).read_until(b'\n', &mut line) {
            Ok(0) => break,
            Ok(_) => {}
            Err(error) => {
                log_error!("Could not read from the agent: {error}.");
                break;
            }
        }
        // A wrapper script can print ahead of the protocol.
        let Ok(message) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        let waiter = match (message.get("method"), message["id"].as_u64()) {
            (None, Some(id)) => lock(&shared.waiting).remove(&id),
            _ => None,
        };
        let refusal = message.get("error").map(|error| {
            let text = error["message"].as_str().unwrap_or("no reason given");
            format!("{name} refused: {}", prefix(text, 500))
        });
        // The translator sees answers too, before their sender goes on.
        let replies = incoming(Incoming::Message(message.clone()));
        if let Some((wait, reply)) = replies.later {
            write_later(lines.clone(), wait, reply);
        }
        for reply in replies.now {
            // The writer only goes once the child has.
            if lines.send(format!("{reply}\n")).is_err() {
                break;
            }
        }
        match waiter {
            Some(Waiter::Reply(sender)) => {
                let answer = match refusal {
                    Some(refusal) => Err(refusal),
                    None => Ok(message["result"].clone()),
                };
                // The requester may have given up.
                let _ = sender.send(answer);
            }
            Some(Waiter::Report) => {
                if let Some(refusal) = refusal {
                    let report =
                        json!({"method": "warning/refused", "params": {"message": refusal}});
                    incoming(Incoming::Message(report));
                }
            }
            None => {}
        }
    }
    lock(&shared.waiting).clear();
    if !shared.closing.load(Ordering::SeqCst) {
        incoming(Incoming::Closed);
    }
}
