//! A deterministic agent with no network and no child process, for tests and screenshots.

use serde_json::json;
use std::cell::RefCell;
use std::collections::BTreeMap;
use std::fs::OpenOptions;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::thread;
use std::time::{Duration, Instant};

use super::agent::{
    Agent, AgentEvent, AgentFactory, AgentInfo, AgentSink, Catalogue, CatalogueEntry, EntryKind,
    EntrySource, Input, ItemEnd, ItemStart, Listing, Model, PromptAsk, StartOptions, Steer,
};
use super::events::{Choice, ItemKind, ItemStatus, Permissions, PromptKind, Status, TurnStatus};
use super::protocol::{Decision, Failure};

#[derive(Debug, Clone, Copy)]
pub struct Timing {
    /// Between one event and the next.
    pub step: Duration,
    /// How long a `slow` turn, or a turn with an open review, stays busy.
    pub slow: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Self {
            step: Duration::from_millis(150),
            slow: Duration::from_secs(3),
        }
    }
}

pub struct ScriptedFactory {
    pub timing: Timing,
}

impl AgentFactory for ScriptedFactory {
    fn name(&self) -> &'static str {
        "scripted"
    }

    fn info(&self) -> AgentInfo {
        AgentInfo {
            agent: "scripted".into(),
            available: true,
            version: Some("1".into()),
            problem: None,
        }
    }

    fn models(&self) -> Vec<Model> {
        ["script-1", "script-2"]
            .map(|id| Model {
                id: id.into(),
                label: id.into(),
            })
            .into()
    }

    fn reasonings(&self) -> Vec<String> {
        ["low", "high"].map(String::from).into()
    }

    fn probe_catalogue(&self, _: &BTreeMap<String, String>, _: &Path) -> Catalogue {
        catalogue()
    }

    fn start(&self, options: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        let (commands, inbox) = mpsc::channel();
        let resumed = options.session_id.is_some();
        let folder = std::env::temp_dir();
        let session_id = options
            .session_id
            .unwrap_or_else(|| format!("scripted-{}", super::util::uuid()));
        let held = folder.join(format!("myterm-{session_id}.attachments"));
        events(AgentEvent::Session { session_id });
        let turn = Turn {
            held,
            inbox,
            events,
            timing: self.timing,
            resumed,
            steered: RefCell::default(),
        };
        thread::Builder::new()
            .name("scripted-agent".into())
            .spawn(move || turn.run())
            .map_err(|_| Failure::internal("The scripted agent could not start."))?;
        Ok(Box::new(Scripted { commands }))
    }
}

/// The name a message gives an attachment, and where it is.
type Attachment = (String, String);

/// Images come beside the text. Any other file is named in it, on a line of its own.
fn attachments(input: Input) -> Vec<Attachment> {
    let images = input
        .images
        .iter()
        .map(|image| (image.name.clone(), image.path.clone()));
    let files = input.text.lines().filter_map(|line| {
        let (name, path) = line.strip_prefix('[')?.split_once("] is /")?;
        name.starts_with("File ")
            .then(|| (name.to_owned(), format!("/{path}")))
    });
    images.chain(files).collect()
}

enum Command {
    Send(String, Vec<Attachment>),
    Steer(String, String, Vec<Attachment>),
    Answer(String),
    Interrupt,
}

struct Scripted {
    commands: Sender<Command>,
}

impl Scripted {
    fn command(&self, command: Command) -> Result<(), Failure> {
        self.commands
            .send(command)
            .map_err(|_| Failure::internal("The scripted agent has stopped."))
    }
}

impl Agent for Scripted {
    fn catalogue(&self, _: bool) -> Catalogue {
        catalogue()
    }

    fn send(&mut self, input: Input) -> Result<(), Failure> {
        self.command(Command::Send(input.text.to_owned(), attachments(input)))
    }

    fn steer(&mut self, key: &str, input: Input) -> Result<Steer, Failure> {
        let text = input.text.to_owned();
        self.command(Command::Steer(key.to_owned(), text, attachments(input)))?;
        Ok(Steer::Taken)
    }

    fn answer(&mut self, _: &str, decision: &Decision) -> Result<(), Failure> {
        let choice = decision
            .choice
            .clone()
            .or_else(|| decision.choices.as_ref().map(|choices| choices.join(", ")))
            .unwrap_or_default();
        self.command(Command::Answer(choice))
    }

    fn interrupt(&mut self) -> Result<(), Failure> {
        self.command(Command::Interrupt)
    }

    fn set_model(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }

    fn set_reasoning(&mut self, _: &str) -> Result<(), Failure> {
        Ok(())
    }

    fn set_permissions(&mut self, _: Permissions) -> Result<(), Failure> {
        Ok(())
    }
}

/// Why a turn stopped before its script ran out.
enum Stop {
    Interrupted,
    Closed,
}

struct Turn {
    inbox: Receiver<Command>,
    events: AgentSink,
    timing: Timing,
    resumed: bool,
    /// Where this session's attachments are listed. A real agent remembers them in its own
    /// transcript, which a restart does not lose.
    held: std::path::PathBuf,
    /// What was steered into the turn, which its answer repeats.
    steered: RefCell<Vec<String>>,
}

impl Turn {
    fn run(self) {
        while let Ok(command) = self.inbox.recv() {
            let text = match command {
                Command::Send(text, attached) => {
                    self.remember(&attached);
                    text
                }
                // Too late for the turn it was meant for.
                Command::Steer(key, text, attached) => {
                    self.remember(&attached);
                    (self.events)(AgentEvent::TurnStarted);
                    (self.events)(AgentEvent::Steered { key });
                    text
                }
                // Only a question nobody waited on can be answered between turns.
                Command::Answer(choice) => {
                    self.note(&choice);
                    continue;
                }
                _ => continue,
            };
            self.steered.borrow_mut().clear();
            match self.play(&text) {
                Ok(status) => (self.events)(AgentEvent::TurnCompleted { status }),
                Err(Stop::Interrupted) => (self.events)(AgentEvent::TurnCompleted {
                    status: TurnStatus::Interrupted,
                }),
                Err(Stop::Closed) => return,
            }
        }
    }

    fn note(&self, choice: &str) {
        let emit = &self.events;
        emit(AgentEvent::TurnStarted);
        emit(AgentEvent::ItemStarted(self.item(
            "note",
            ItemKind::Text,
            "Answer",
            None,
        )));
        emit(AgentEvent::ItemCompleted(ItemEnd {
            text: Some(format!("Noted: {choice}")),
            ..self.end("note", "Answer")
        }));
        emit(AgentEvent::TurnCompleted {
            status: TurnStatus::Completed,
        });
    }

    /// Waits, returning early with the answer to an open prompt.
    fn wait(&self, duration: Option<Duration>) -> Result<Option<String>, Stop> {
        let deadline = duration.map(|duration| Instant::now() + duration);
        loop {
            let command = match deadline {
                Some(deadline) => self
                    .inbox
                    .recv_timeout(deadline.saturating_duration_since(Instant::now())),
                None => self
                    .inbox
                    .recv()
                    .map_err(|_| RecvTimeoutError::Disconnected),
            };
            match command {
                Ok(Command::Interrupt) => return Err(Stop::Interrupted),
                Ok(Command::Answer(answer)) => return Ok(Some(answer)),
                // The host sends the next message only once the turn has ended.
                Ok(Command::Send(..)) => {}
                Ok(Command::Steer(key, text, attached)) => {
                    self.remember(&attached);
                    self.steered.borrow_mut().push(text);
                    (self.events)(AgentEvent::Steered { key });
                }
                Err(RecvTimeoutError::Timeout) => return Ok(None),
                Err(RecvTimeoutError::Disconnected) => return Err(Stop::Closed),
            }
        }
    }

    fn remember(&self, attached: &[Attachment]) {
        if attached.is_empty() {
            return;
        }
        let written = OpenOptions::new()
            .append(true)
            .create(true)
            .mode(0o600)
            .open(&self.held)
            .and_then(|mut held| {
                attached
                    .iter()
                    .try_for_each(|(name, path)| writeln!(held, "{name}\t{path}"))
            });
        if let Err(error) = written {
            (self.events)(AgentEvent::Error {
                message: format!("The attachments could not be noted: {error}"),
                code: None,
            });
        }
    }

    /// A line for every attachment of the conversation so far, saying whether it can be read.
    fn readings(&self) -> String {
        let held = std::fs::read_to_string(&self.held).unwrap_or_default();
        held.lines()
            .filter_map(|line| line.split_once('\t'))
            .map(|(name, path)| match std::fs::read(path) {
                Ok(bytes) => format!("\nread {name} {}", bytes.len()),
                Err(_) => format!("\ncannot read {name}"),
            })
            .collect()
    }

    fn step(&self) -> Result<(), Stop> {
        self.wait(Some(self.timing.step)).map(|_| ())
    }

    fn item(&self, key: &str, kind: ItemKind, headline: &str, tool: Option<&str>) -> ItemStart {
        ItemStart {
            key: key.into(),
            kind,
            headline: headline.into(),
            tool: tool.map(String::from),
            parent: None,
            shell: false,
            input: None,
        }
    }

    fn end(&self, key: &str, headline: &str) -> ItemEnd {
        ItemEnd {
            key: key.into(),
            status: ItemStatus::Ok,
            headline: headline.into(),
            input: None,
            output: None,
            text: None,
        }
    }

    fn play(&self, text: &str) -> Result<TurnStatus, Stop> {
        let emit = |event| (self.events)(event);
        emit(AgentEvent::TurnStarted);
        if text.contains("leave plan") {
            emit(AgentEvent::Permissions(Permissions::Ask));
        }
        emit(AgentEvent::ItemStarted(self.item(
            "thinking",
            ItemKind::Thinking,
            "Thinking",
            None,
        )));
        self.step()?;
        emit(AgentEvent::ItemCompleted(ItemEnd {
            text: Some(if text.contains("ponder") {
                "The script weighs https://example.com/thought first.".into()
            } else {
                "The script reads a file, then runs a command.".into()
            }),
            ..self.end("thinking", "Thought for a moment")
        }));
        if text.contains("slow") {
            self.wait(Some(self.timing.slow))?;
        }

        let mut read = self.item("read", ItemKind::Tool, "Read notes.txt", Some("Read"));
        read.input = Some(json!({"file_path": "notes.txt"}));
        emit(AgentEvent::ItemStarted(read));
        self.step()?;
        emit(AgentEvent::ItemCompleted(ItemEnd {
            output: Some(json!("Notes about the script.")),
            ..self.end("read", "Read notes.txt")
        }));

        let mut run = self.item("run", ItemKind::Tool, "Run echo scripted", Some("Bash"));
        run.input = Some(json!({"command": "echo scripted"}));
        emit(AgentEvent::ItemStarted(run));
        let mut denied = false;
        if text.contains("ask permission") {
            emit(AgentEvent::PromptRequested(PromptAsk {
                key: "permission".into(),
                kind: PromptKind::Permission,
                title: "Run a command".into(),
                detail: None,
                detail_format: None,
                command: Some("echo scripted".into()),
                options: vec![
                    choice("allow", "Allow once"),
                    choice("allowSession", "Allow for this conversation"),
                    choice("deny", "Deny"),
                ],
                multi: false,
                blocking: true,
                group: None,
            }));
            denied = self.wait(None)?.as_deref() == Some("deny");
        }
        if text.contains("ask question") {
            emit(AgentEvent::PromptRequested(PromptAsk {
                key: "question".into(),
                kind: PromptKind::Question,
                title: "Which colour?".into(),
                detail: None,
                detail_format: None,
                command: None,
                options: vec![
                    choice("red", "Red"),
                    choice("green", "Green"),
                    choice("blue", "Blue"),
                ],
                multi: false,
                blocking: true,
                group: None,
            }));
            self.wait(None)?;
        }
        if text.contains("ask later") {
            emit(AgentEvent::PromptRequested(PromptAsk {
                key: "later".into(),
                kind: PromptKind::Question,
                title: "Which size, when you have a moment?".into(),
                detail: None,
                detail_format: None,
                command: None,
                options: vec![choice("small", "Small"), choice("large", "Large")],
                multi: false,
                blocking: false,
                group: None,
            }));
        }
        if text.contains("open review") {
            emit(AgentEvent::OpenUrl {
                url: "http://localhost:19432/review".into(),
            });
            self.wait(Some(self.timing.slow))?;
        }
        self.step()?;
        let output = if text.contains("huge") {
            "x".repeat(2 * 1024 * 1024)
        } else {
            "scripted\n".into()
        };
        emit(AgentEvent::ItemCompleted(ItemEnd {
            status: if denied {
                ItemStatus::Denied
            } else {
                ItemStatus::Ok
            },
            output: (!denied).then(|| json!(output)),
            ..self.end("run", "Ran echo scripted")
        }));
        if text.contains("fail") {
            emit(AgentEvent::Error {
                message: "The scripted agent was asked to fail.".into(),
                code: None,
            });
            return Ok(TurnStatus::Failed);
        }

        emit(AgentEvent::ItemStarted(self.item(
            "answer",
            ItemKind::Text,
            "Answer",
            None,
        )));
        let pieces = if text.contains("huge") {
            vec!["y".repeat(1536 * 1024)]
        } else if self.resumed {
            vec!["Resumed. ".into(), "Done.".into()]
        } else {
            vec!["Done. ".into(), "You said: ".into(), text.to_owned()]
        };
        let steered = self
            .steered
            .borrow()
            .iter()
            .map(|text| format!(", then {text}"))
            .collect::<String>();
        let readings = self.readings();
        let pieces = pieces
            .into_iter()
            .chain((!steered.is_empty()).then_some(steered))
            .chain((!readings.is_empty()).then_some(readings))
            .collect::<Vec<_>>();
        for piece in &pieces {
            self.step()?;
            emit(AgentEvent::ItemDelta {
                key: "answer".into(),
                text: piece.clone(),
            });
        }
        emit(AgentEvent::ItemCompleted(ItemEnd {
            text: Some(pieces.concat()),
            ..self.end("answer", "Answer")
        }));
        emit(AgentEvent::Status(Status {
            context_used: Some(1_000),
            context_window: Some(200_000),
            ..Status::default()
        }));
        Ok(TurnStatus::Completed)
    }
}

/// A short fixed list, both triggers, for tests and screenshots.
fn catalogue() -> Catalogue {
    let entry = |name: &str, trigger: &str, kind, source, description: &str| CatalogueEntry {
        name: name.into(),
        trigger: trigger.into(),
        kind,
        description: Some(description.into()),
        argument_hint: None,
        source: Some(source),
        plugin: None,
        aliases: Vec::new(),
        path: None,
        enabled: true,
    };
    let mut review = entry(
        "review",
        "/",
        EntryKind::Command,
        EntrySource::Plugin,
        "Review a change at a chosen depth",
    );
    review.argument_hint = Some("[target] [--depth ...]".into());
    review.plugin = Some("scripted".into());
    review.aliases = vec!["check".into()];
    let mut retired = entry(
        "retired",
        "$",
        EntryKind::Skill,
        EntrySource::User,
        "A skill that is turned off",
    );
    retired.enabled = false;
    Catalogue::ready(
        [("/", Listing::List), ("$", Listing::List)]
            .map(|(trigger, listing)| (trigger.to_owned(), listing))
            .into(),
        BTreeMap::new(),
        vec![
            entry(
                "clear",
                "/",
                EntryKind::Command,
                EntrySource::Builtin,
                "Start the conversation afresh",
            ),
            review,
            entry(
                "notes",
                "$",
                EntryKind::Skill,
                EntrySource::Project,
                "Write up what was done",
            ),
            retired,
        ],
    )
}

fn choice(id: &str, label: &str) -> Choice {
    Choice {
        id: id.into(),
        label: label.into(),
        description: None,
        preview: None,
    }
}
