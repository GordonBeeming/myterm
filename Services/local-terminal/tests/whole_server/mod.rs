//! A whole server as a person has it, in a folder of its own, and clients of its terminals.

// Each test program uses a part of it.
#![allow(dead_code)]

use myterm_server::conversation::protocol::{self, read_frame};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{self, Write};
use std::os::fd::{FromRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const LAUNCH: u8 = 11;
const ATTACH: u8 = 12;
const READY: u8 = 0x81;
const OUTPUT: u8 = 0x82;
const END: u8 = 0x83;
const CONTROL: u8 = 0x84;
/// Who starts the sessions, and comes back to them.
const CLIENT: [u8; 16] = [94; 16];
const ONLOOKER: [u8; 16] = [95; 16];

/// The program that clients talk to, which starts the owner of the terminals and the conversation
/// host by itself.
pub struct WholeServer {
    pub root: PathBuf,
    /// This test signed as the app, which is who may use terminals.
    pub app: PathBuf,
}

/// The program itself. What it started goes on without it.
pub struct Program(Child);

impl Program {
    pub fn stop(mut self) {
        self.end();
    }

    fn end(&mut self) {
        // It fails only for one that has already been collected.
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Drop for Program {
    fn drop(&mut self) {
        self.end();
    }
}

/// Passes on what the test says to a server, for the app's signature that this process has.
#[test]
#[ignore = "subprocess fixture"]
fn app_fixture() {
    let Some(socket) = std::env::var_os("CONVERSATION_TEST_APP_SOCKET") else {
        return;
    };
    // SAFETY: the parent gave this process one end of a socket pair as its input.
    let parent = unsafe { UnixStream::from_raw_fd(0) };
    let server = UnixStream::connect(socket).unwrap();
    let (mut from_server, mut to_parent) = (server.try_clone().unwrap(), parent.try_clone().unwrap());
    thread::spawn(move || {
        // Either end may have hung up, which the other is told by the shutdown.
        let _ = io::copy(&mut from_server, &mut to_parent);
        let _ = to_parent.shutdown(std::net::Shutdown::Both);
    });
    let _ = io::copy(&mut &parent, &mut &server);
}

impl WholeServer {
    pub fn socket(&self) -> PathBuf {
        self.root.join("terminal.sock")
    }

    pub fn start(&self, program: &Path, log: &str) -> Program {
        let mut process = Program(
            Command::new(program)
                .arg(self.socket())
                .env_clear()
                .envs([("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"), ("SHELL", "/bin/zsh")])
                .env("HOME", &self.root)
                .env("TMPDIR", &self.root)
                .env("MYTERM_RESTORE_DIRECTORY", self.root.join("restore"))
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(fs::File::create(self.root.join(log)).unwrap())
                .spawn()
                .unwrap(),
        );
        let deadline = Instant::now() + Duration::from_secs(60);
        while UnixStream::connect(self.socket()).is_err() {
            assert!(process.0.try_wait().unwrap().is_none(), "the server did not start");
            assert!(Instant::now() < deadline, "the server does not answer");
            thread::sleep(Duration::from_millis(50));
        }
        process
    }

    pub fn ask(&self, frame: u8, payload: &[u8]) -> UnixStream {
        let (mut stream, theirs) = UnixStream::pair().unwrap();
        // It ends when the stream does, and is collected with this test.
        Command::new(&self.app)
            .args(["--ignored", "--exact", "--nocapture", "whole_server::app_fixture"])
            .env("CONVERSATION_TEST_APP_SOCKET", self.socket())
            .stdin(Stdio::from(OwnedFd::from(theirs)))
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        stream.write_all(&protocol::frame(frame, payload)).unwrap();
        stream
    }

    /// The first thing the server says to a request on a connection of its own.
    pub fn answer(&self, frame: u8, payload: &[u8]) -> (u8, Vec<u8>) {
        read_frame(&mut self.ask(frame, payload)).unwrap().unwrap()
    }

    /// Starts a shell for a client of another device, and says which process it is.
    pub fn terminal(&self, session: u8, line: &str) -> u32 {
        let mut terminal = self.launch(session, json!({}));
        terminal.enter(line);
        terminal.until("is-ready");
        terminal.shell
    }

    /// Starts a shell as the Mac app does, which says where its shell integration is.
    pub fn terminal_of_the_app(&self, session: u8) -> Terminal {
        let resources = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Resources");
        let resources = resources.canonicalize().unwrap();
        self.launch(
            session,
            json!({
                "ZDOTDIR": resources.join("zsh"), "MYTERM_RESOURCE_DIR": resources,
                "MYTERM_PANE_ID": "pane", "TERM": "xterm-256color",
            }),
        )
    }

    fn launch(&self, session: u8, environment: Value) -> Terminal {
        let mut settings = json!({
            "shell": "/bin/zsh", "arguments": ["-i"], "cwd": self.root,
            "columns": 80, "rows": 24, "cellWidth": 9, "cellHeight": 16, "scrollback": 1000,
            "environment": environment,
        });
        settings["environment"]["HOME"] = json!(self.root);
        settings["environment"]["PATH"] = json!("/usr/bin:/bin");
        let mut request = [[session; 16], CLIENT].concat();
        request.extend(settings.to_string().into_bytes());
        self.open(LAUNCH, &request).unwrap()
    }

    pub fn attach(&self, session: u8) -> Terminal {
        self.open(ATTACH, &[[session; 16], CLIENT].concat()).unwrap()
    }

    fn open(&self, kind: u8, request: &[u8]) -> Result<Terminal, String> {
        let mut stream = self.ask(kind, request);
        let mut next = || read_frame(&mut stream).unwrap().ok_or("it hung up");
        let (kind, identity) = next()?;
        if kind != READY {
            return Err(String::from_utf8_lossy(&identity).into_owned());
        }
        assert_eq!(next()?.0, CONTROL);
        let (_, begin) = next()?;
        let length = u32::from_be_bytes(begin[8..12].try_into().unwrap()) as usize;
        let mut checkpoint = Vec::new();
        while checkpoint.len() < length {
            checkpoint.extend(next()?.1);
        }
        stream.write_all(&protocol::frame(13, &begin[..8])).unwrap();
        Ok(Terminal {
            stream,
            shell: u32::from_be_bytes(identity[4..8].try_into().unwrap()),
            seen: myterm_terminal_state::History::from_checkpoint(&checkpoint).unwrap().output,
        })
    }

    /// The command that brings back what runs in a session, as the app saves it.
    pub fn save_command(&self, session: u8, command: &str) {
        let mut request = [[session; 16], CLIENT].concat();
        let settings = json!({
            "revision": 1, "command": command, "directory": self.root, "rearm": "run-1",
        });
        request.extend(settings.to_string().into_bytes());
        let (_, reply) = self.answer(21, &request);
        assert_eq!(String::from_utf8_lossy(&reply), "Terminal restore saved");
    }

    /// The shell a session has, for as long as it is somewhere.
    pub fn shell_now(&self, session: u8) -> Option<u32> {
        let mut stream = self.ask(ATTACH, &[[session; 16], ONLOOKER].concat());
        let (kind, identity) = read_frame(&mut stream).ok()??;
        (kind == READY).then(|| u32::from_be_bytes(identity[4..8].try_into().unwrap()))
    }

    /// Waits for a session to have another shell than this one.
    pub fn moved(&self, session: u8, from: u32) -> u32 {
        let deadline = Instant::now() + Duration::from_secs(100);
        loop {
            // Every look is a client that comes and goes, which a move waits for.
            thread::sleep(Duration::from_millis(700));
            match self.shell_now(session) {
                Some(shell) if shell != from => return shell,
                _ => assert!(Instant::now() < deadline, "session {session:#x} did not move"),
            }
        }
    }

    pub fn move_now(&self, request: Value) -> Value {
        let (kind, answer) = self.answer(60, request.to_string().as_bytes());
        assert_eq!(kind, 0x93, "{}", String::from_utf8_lossy(&answer));
        serde_json::from_slice(&answer).unwrap()
    }

    /// The name of the socket of the owner that has this place.
    pub fn owner(&self, slot: u32) -> PathBuf {
        let suffix = if slot == 0 { String::new() } else { format!("-{slot}") };
        self.root.join(format!(".o.{}{suffix}", short(b"terminal.sock")))
    }
}

/// The owners and the host outlive the program that started them, and name its folder.
impl Drop for WholeServer {
    fn drop(&mut self) {
        let folder = self.root.display().to_string();
        let ended = Command::new("/usr/bin/pkill").args(["-KILL", "-f", &folder]).status();
        if let Err(error) = ended {
            eprintln!("Could not stop what the server started: {error}");
        }
        // What an owner types resumes from, outside its own folder and named for its socket.
        for owner in (0..=3).map(|slot| self.owner(slot)) {
            // SAFETY: geteuid has no preconditions.
            let account = unsafe { libc::geteuid() };
            let name = short(owner.as_os_str().as_encoded_bytes());
            let folder = format!("/private/tmp/myterm-run-{account}-{name}");
            match fs::remove_dir_all(&folder) {
                Err(error) if error.kind() != io::ErrorKind::NotFound => {
                    eprintln!("Could not remove {folder}: {error}");
                }
                _ => {}
            }
        }
    }
}

fn short(bytes: &[u8]) -> String {
    hex::encode(&Sha256::digest(bytes)[..8])
}

/// A client of one session that stays attached.
pub struct Terminal {
    stream: UnixStream,
    pub shell: u32,
    /// What was there when it came, and what was printed since, up to where it was last read.
    pub seen: Vec<u8>,
}

impl Terminal {
    pub fn enter(&mut self, text: &str) {
        self.stream.write_all(&protocol::frame(3, text.as_bytes())).unwrap();
    }

    /// Reads until the session has printed `text` since the last time it was asked.
    pub fn until(&mut self, text: &str) {
        loop {
            let at = self.seen.windows(text.len()).position(|window| window == text.as_bytes());
            if let Some(at) = at {
                self.seen.drain(..at + text.len());
                return;
            }
            let frame = read_frame(&mut self.stream);
            let shown = || String::from_utf8_lossy(&self.seen).into_owned();
            match frame {
                Ok(Some((OUTPUT, bytes))) => self.seen.extend(bytes),
                Ok(Some((END, reason))) => {
                    panic!("waiting for {text:?}: {}", String::from_utf8_lossy(&reason))
                }
                Ok(Some(_)) => {}
                other => panic!("waiting for {text:?}: {other:?}, seen {:?}", shown()),
            }
        }
    }

    /// Runs something and waits for the prompt after it.
    pub fn run(&mut self, command: &str) {
        self.seen.clear();
        self.enter(&format!("{command}\r"));
        self.until("\x1b]7339;busy\x07");
        self.until("\x1b]7339;prompt\x07");
    }

    /// Whether the session went on for this client, whose connection may have been given up.
    pub fn was_told_of_an_end(&mut self) -> Option<String> {
        loop {
            match read_frame(&mut self.stream) {
                Ok(Some((END, reason))) => return Some(String::from_utf8_lossy(&reason).into_owned()),
                Ok(Some(_)) => {}
                Ok(None) | Err(_) => return None,
            }
        }
    }
}

