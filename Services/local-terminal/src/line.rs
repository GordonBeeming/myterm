//! Whether the line of a terminal is known to be empty: what was typed in it, and what the shell
//! and the agent there say of themselves. An owner keeps this for each of its sessions, and a mover
//! for the sessions of an owner too old to do so.

use std::time::{Duration, Instant};

/// What was typed this long before a prompt appeared was read by whatever ran before it.
const TYPED_BEFORE: Duration = Duration::from_secs(1);
/// An agent says that it began with what was sent well within this. A Return can also pick
/// something from a list and leave a draft, and then a turn that begins later says nothing of it.
const BEGINS_WITHIN: Duration = Duration::from_secs(5);

/// What clients sent to one session.
#[derive(Clone, Copy, Default)]
pub(crate) struct Typed {
    /// Anything at all, a mouse that moved included.
    pub any: Option<Instant>,
    /// What could be part of a line, and what it did to that line.
    pub key: Option<(Instant, Key)>,
    /// What it ended with, because a key can arrive in parts.
    last: Option<u8>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Key {
    Typed,
    Sent,
    /// Control-C, which leaves a shell with an empty line whether it was at its prompt or ran
    /// something.
    Interrupted,
}

impl Typed {
    pub(crate) fn sent(&mut self, input: &[u8]) {
        let now = Instant::now();
        self.any = Some(now);
        if !is_neutral(input) {
            self.key = Some((now, key(self.last, input)));
            self.last = input.last().copied();
        }
    }
}

/// Whether it is only the terminal telling about its window and the mouse.
fn is_neutral(mut input: &[u8]) -> bool {
    while let Some(rest) = input.strip_prefix(b"\x1b[") {
        input = match rest {
            [b'I' | b'O', rest @ ..] => rest,
            [b'<', rest @ ..] => {
                let end = rest.iter().position(|byte| !matches!(byte, b'0'..=b'9' | b';'));
                match end.map(|end| &rest[end..]) {
                    Some([b'M' | b'm', rest @ ..]) => rest,
                    _ => return false,
                }
            }
            _ => return false,
        };
    }
    input.is_empty()
}

/// What `input` does to a line that `last` was typed in before. Only a plain Return sends it. One
/// after an escape or a backslash starts another line.
fn key(last: Option<u8>, input: &[u8]) -> Key {
    match input {
        [.., b'\x03'] => Key::Interrupted,
        [before @ .., b'\r'] => match before.last().copied().or(last) {
            Some(b'\x1b' | b'\\') => Key::Typed,
            _ => Key::Sent,
        },
        _ => Key::Typed,
    }
}

/// What an agent says of itself in a report.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum AgentState {
    Ready,
    Finished,
    /// At work, waiting for a person, or something not known here.
    Busy,
}

#[derive(Debug, Eq, PartialEq)]
enum Mark {
    Prompt,
    Busy,
    /// An agent reports for the session with this name, and may have taken what was typed and
    /// begun with it.
    Agent { session: String, began: bool, state: AgentState },
    AgentLeft,
}

/// Follows what shells and agents say of themselves in a terminal's output.
#[derive(Default)]
struct Marks {
    escape: bool,
    payload: Option<Vec<u8>>,
}

impl Marks {
    const LIMIT: usize = 8192 + 5;

    fn observe(&mut self, bytes: &[u8]) -> Vec<Mark> {
        let mut found = Vec::new();
        for &byte in bytes {
            let escaped = std::mem::replace(&mut self.escape, byte == 0x1b);
            match byte {
                0x1b => {}
                b']' if escaped => self.payload = Some(Vec::new()),
                0x07 => found.extend(self.payload.take().and_then(|payload| mark(&payload))),
                b'\\' if escaped => {
                    found.extend(self.payload.take().and_then(|payload| mark(&payload)));
                }
                0x18 | 0x1a => self.payload = None,
                _ if escaped => self.payload = None,
                _ => {
                    if let Some(payload) = &mut self.payload {
                        payload.push(byte);
                        let compared = payload.len().min(5);
                        let known = [b"7337;", b"7339;"]
                            .iter()
                            .any(|code| payload[..compared] == code[..compared]);
                        if !known || payload.len() > Self::LIMIT {
                            self.payload = None;
                        }
                    }
                }
            }
        }
        found
    }
}

fn mark(payload: &[u8]) -> Option<Mark> {
    let payload = std::str::from_utf8(payload).ok()?;
    match payload.split_once(';')? {
        ("7339", "prompt") => Some(Mark::Prompt),
        ("7339", "busy") => Some(Mark::Busy),
        ("7337", fields) => {
            let value = |name: &str| {
                fields
                    .split(';')
                    .filter_map(|field| field.split_once('='))
                    .find(|(key, _)| key.trim().eq_ignore_ascii_case(name))
                    .map(|(_, value)| value.trim())
            };
            let state = match value("event").unwrap_or_default().to_ascii_lowercase().as_str() {
                "exited" | "session_end" | "sessionend" => return Some(Mark::AgentLeft),
                "finished" | "idle" | "stop" => AgentState::Finished,
                "ready" | "started" | "session_start" | "sessionstart" => AgentState::Ready,
                _ => AgentState::Busy,
            };
            let session = value("session").filter(|session| !session.is_empty())?.to_owned();
            Some(Mark::Agent { session, began: value("turn_start") == Some("1"), state })
        }
        _ => None,
    }
}

#[derive(Default)]
pub(crate) struct Line {
    marks: Marks,
    busy_at: Option<Instant>,
    /// The shell said that it began something, and has not been back at its prompt since.
    running: bool,
    /// When it was known to be empty, and whether an agent's was.
    clean: Option<(Instant, bool)>,
    /// The session the agent there reports for.
    agent: Option<String>,
    /// Whether that agent has ended the turn it was seen to begin. Nothing when none was seen.
    turn: Option<bool>,
}

impl Line {
    pub(crate) fn printed(&mut self, bytes: &[u8], typed: Typed) {
        for mark in self.marks.observe(bytes) {
            self.noticed(mark, typed);
        }
    }

    /// What was typed and what the terminal says arrive on different ways, so a mark can be older
    /// than a key it seems to follow. It only counts when it cannot be.
    fn noticed(&mut self, mark: Mark, typed: Typed) {
        let now = Instant::now();
        match mark {
            Mark::Busy => {
                self.busy_at = Some(now);
                self.running = true;
                self.clean = None;
            }
            Mark::Prompt => {
                // What was typed ahead is not lost sight of: the shell only says this when nothing
                // waits to be read.
                let follows = typed.key.is_none_or(|(at, key)| {
                    now.duration_since(at) > TYPED_BEFORE
                        || key == Key::Interrupted
                        || (key == Key::Sent && self.busy_at.is_some_and(|busy| busy > at))
                });
                self.running = false;
                self.clean = follows.then_some((now, false));
                self.agent = None;
                self.turn = None;
            }
            Mark::Agent { session, began, state } => {
                let same = self.agent.as_ref() == Some(&session);
                self.turn = match state {
                    _ if began => Some(false),
                    AgentState::Busy => Some(false),
                    // The end of a turn whose beginning was not seen may be that of another.
                    AgentState::Finished => self.turn.filter(|_| same).map(|_| true),
                    AgentState::Ready => None,
                };
                self.agent = Some(session);
                // The last thing typed is the command that the shell started the agent with.
                let just_started = typed
                    .key
                    .is_some_and(|(at, key)| key == Key::Sent && self.busy_at.is_some_and(|busy| busy > at));
                let just_sent = typed
                    .key
                    .is_some_and(|(at, key)| key == Key::Sent && now.duration_since(at) < BEGINS_WITHIN);
                // An agent also begins by itself, or with something it was sent earlier, and then
                // what is in its line stays there.
                if began || just_started {
                    self.clean = (just_started || just_sent).then_some((now, true));
                }
            }
            Mark::AgentLeft => {
                self.agent = None;
                self.turn = None;
                self.clean = None;
            }
        }
    }

    /// Whether the line of the shell, or of the `agent` in front of it, holds nothing.
    pub(crate) fn is_empty(&self, agent: bool, typed: Typed) -> bool {
        self.clean.is_some_and(|(at, of_agent)| {
            agent == of_agent && typed.key.is_none_or(|(key, _)| key < at)
        })
    }

    pub(crate) fn agent(&self) -> Option<&str> {
        self.agent.as_deref()
    }

    pub(crate) fn is_running(&self) -> bool {
        self.running
    }

    /// Whether the agent was seen to end its turn, or is seen to be in one.
    pub(crate) fn turn_ended(&self) -> Option<bool> {
        self.turn
    }
}

/// The line of a session whose every key was seen since its shell began.
#[derive(Default)]
pub(crate) struct WholeLine {
    line: Line,
    typed: Typed,
}

impl WholeLine {
    pub(crate) fn sent(&mut self, input: &[u8]) {
        self.typed.sent(input);
    }

    pub(crate) fn printed(&mut self, bytes: &[u8]) {
        self.line.printed(bytes, self.typed);
    }

    pub(crate) fn is_empty(&self, agent: bool) -> bool {
        self.typed.key.is_none() || self.line.is_empty(agent, self.typed)
    }

    pub(crate) fn agent(&self) -> Option<&str> {
        self.line.agent()
    }

    pub(crate) fn is_running(&self) -> bool {
        self.line.is_running()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_line_that_was_sent_or_never_typed_is_empty() {
        for neutral in [&b"\x1b[I"[..], b"\x1b[O", b"\x1b[<0;10;5M\x1b[<0;10;5m", b""] {
            assert!(is_neutral(neutral), "{neutral:?}");
        }
        for typed in [&b"a"[..], b"\x1b[A", b"\x1b[Ia", b"\x1b[<0;1", b"\x1b", b"\x1b[200~x"] {
            assert!(!is_neutral(typed), "{typed:?}");
        }
        assert_eq!((key(None, b"\r"), key(Some(b's'), b"\r"), key(None, b"ls\r")), (Key::Sent, Key::Sent, Key::Sent));
        for open in [&b"ls"[..], b"\x1b\r", b"more\\\r", b"\n", b"\r\n"] {
            assert_eq!(key(None, open), Key::Typed, "{open:?}");
        }
        assert_eq!(key(Some(b's'), b"\x03"), Key::Interrupted);
        // A key that arrives in parts is still that key.
        for before in [&b"\x1b"[..], b"more\\"] {
            let mut typed = Typed::default();
            typed.sent(before);
            typed.sent(b"\x1b[<0;10;5M");
            typed.sent(b"\r");
            assert_eq!(typed.key.map(|(_, key)| key), Some(Key::Typed), "{before:?}");
        }
    }

    fn agent(session: &str, began: bool) -> Mark {
        let state = if began { AgentState::Busy } else { AgentState::Ready };
        Mark::Agent { session: session.into(), began, state }
    }

    #[test]
    fn marks_are_found_however_the_output_is_cut() {
        let turn = b"\x1b]7337;agent=claude;event=working;session=abc;turn_start=1\x1b\\";
        let output = [
            &b"x\x1b]7339;busy\x07y\x1b]0;title 7339;prompt\x07\x1b[31m"[..],
            turn,
            b"\x1b]7337;agent=claude;event=ready;session=abc\x1b\\",
            b"\x1b]7337;agent=claude;event=exited;session=abc\x1b\\\x1b]7339;prompt\x07",
        ]
        .concat();
        let expected =
            [Mark::Busy, agent("abc", true), agent("abc", false), Mark::AgentLeft, Mark::Prompt];
        assert_eq!(Marks::default().observe(&output), expected);
        let mut marks = Marks::default();
        let found: Vec<_> = output.iter().flat_map(|byte| marks.observe(&[*byte])).collect();
        assert_eq!(found, expected);
    }

    fn pressed(ago: Duration, key: Key) -> Typed {
        let at = Instant::now().checked_sub(ago); // not-a-wait: a time in the past, made up by hand
        Typed { any: at, key: at.map(|at| (at, key)), last: None }
    }

    fn typed(ago: Duration, sent: bool) -> Typed {
        pressed(ago, if sent { Key::Sent } else { Key::Typed })
    }

    #[test]
    fn an_agent_that_does_not_say_which_it_is_is_no_agent() {
        for payload in ["7337;event=stop", "7337;event=stop;session=", "7337;session= ;event=stop"] {
            assert!(mark(payload.as_bytes()).is_none(), "{payload}");
        }
        assert!(mark(b"7337;event=stop;session=a").is_some());
    }

    #[test]
    fn a_turn_that_begins_by_itself_says_nothing_of_the_line() {
        // A Return that picked something from a list, and a job that ended much later.
        let mut line = Line::default();
        line.noticed(agent("a", true), typed(Duration::from_secs(30), true));
        assert!(!line.is_empty(true, typed(Duration::from_secs(30), true)));
        line.noticed(agent("a", true), pressed(Duration::from_millis(50), Key::Interrupted));
        assert!(line.clean.is_none());
    }

    #[test]
    fn a_prompt_after_an_interrupt_is_empty() {
        let interrupted = pressed(Duration::from_millis(50), Key::Interrupted);
        let mut line = Line::default();
        line.noticed(Mark::Busy, Typed::default());
        assert!(line.is_running());
        line.noticed(Mark::Prompt, interrupted);
        assert!(line.is_empty(false, interrupted) && !line.is_running());
    }

    #[test]
    fn a_mark_that_may_be_older_than_the_last_key_proves_nothing() {
        let just_now = Duration::from_millis(50);
        // A letter that crossed the prompt on its way.
        let mut line = Line::default();
        line.noticed(Mark::Prompt, typed(just_now, false));
        assert!(line.clean.is_none());
        line.noticed(Mark::Prompt, typed(just_now, true));
        assert!(line.clean.is_none(), "the prompt may be from before that line");
        // The line ran, and then the prompt came.
        line.noticed(Mark::Busy, typed(just_now, true));
        line.noticed(Mark::Prompt, typed(just_now, true));
        assert!(line.is_empty(false, typed(just_now, true)));
        assert!(!line.is_empty(true, typed(just_now, true)));
        assert!(!line.is_empty(false, typed(Duration::ZERO, false)));

        // An agent that begins by itself, or with what it was sent earlier, leaves a draft alone.
        line.noticed(agent("a", true), typed(Duration::from_secs(60), false));
        assert!(line.clean.is_none());
        line.noticed(agent("a", true), Typed::default());
        assert!(line.clean.is_none());
        line.noticed(agent("a", true), typed(just_now, true));
        assert!(line.is_empty(true, typed(just_now, true)));
        // The next report says nothing of the line, and leaves what is known.
        line.noticed(agent("a", false), typed(just_now, true));
        assert!(line.is_empty(true, typed(just_now, true)));
        // One that was only just started has been sent nothing.
        let started = typed(just_now, true);
        line.noticed(Mark::Busy, started);
        line.noticed(agent("b", false), started);
        assert!(line.is_empty(true, started));
        line.noticed(agent("b", false), typed(Duration::ZERO, false));
        assert!(!line.is_empty(true, typed(Duration::ZERO, false)));
        line.noticed(Mark::AgentLeft, typed(just_now, true));
        assert!(!line.is_empty(true, typed(just_now, true)) && line.agent().is_none());
    }

    #[test]
    fn a_turn_counts_as_ended_only_when_all_of_it_was_seen() {
        let mut line = Line::default();
        let report = |event: &str, session: &str, rest: &str| {
            format!("\x1b]7337;agent=claude;event={event};session={session}{rest}\x1b\\").into_bytes()
        };
        let mut told = |event: &str, session: &str, rest: &str| {
            line.printed(&report(event, session, rest), Typed::default());
            line.turn_ended()
        };
        assert_eq!(told("ready", "a", ""), None);
        assert_eq!(told("finished", "a", ""), None, "its beginning was not seen");
        assert_eq!(told("working", "a", ";turn_start=1"), Some(false));
        assert_eq!(told("finished", "b", ""), None, "another session ended");
        assert_eq!(told("working", "a", ";turn_start=1"), Some(false));
        assert_eq!(told("finished", "a", ""), Some(true));
        assert_eq!(told("awaiting_input", "a", ""), Some(false));
        assert_eq!(told("exited", "a", ""), None);
    }

    #[test]
    fn a_line_seen_from_its_start_is_empty_until_something_is_typed() {
        let mut line = WholeLine::default();
        assert!(line.is_empty(false) && line.is_empty(true));
        line.sent(b"\x1b[I");
        assert!(line.is_empty(false));
        line.sent(b"ls");
        assert!(!line.is_empty(false));
        line.sent(b"\r");
        line.printed(b"\x1b]7339;busy\x07x\x1b]7339;prompt\x07");
        assert!(line.is_empty(false));
        line.sent(b"draft");
        line.printed(b"draft");
        assert!(!line.is_empty(false));
    }
}
