use crate::server::{flush, queue_frame, MAX_FRAME};
use myterm_terminal_state::{Geometry, ReplyBatch, TerminalState};
use std::collections::VecDeque;
use std::io::{self, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};

pub const REPLAY_OUTPUT: u8 = 0x8a;
pub const REPLAY_GEOMETRY: u8 = 0x8b;
pub const REPLAY_END: u8 = 0x8c;
pub const REPLAY_GAP: &str = "Terminal output continuity is unavailable";
const MAX_REPLAY_BYTES: usize = 256 * 1024;
const MAX_REPLAY_EVENTS: usize = 4_096;

const CHECKPOINT_BEGIN: u8 = 0x86;
const CHECKPOINT_CHUNK: u8 = 0x87;

pub struct LiveTerminalState {
    terminal: TerminalState,
    sequence: u64,
    replay: VecDeque<ReplayFrame>,
    replay_bytes: usize,
}

struct ReplayFrame {
    sequence: u64,
    kind: u8,
    bytes: Vec<u8>,
}

impl LiveTerminalState {
    pub fn new(geometry: Geometry, scrollback: usize) -> io::Result<Self> {
        Self::starting_after(geometry, scrollback, 0)
    }

    /// A shell that replaces a lost one must not look like its continuation to a client holding
    /// the old shell's cursor, so its sequence starts beyond anything that run could have reached.
    pub fn starting_after(geometry: Geometry, scrollback: usize, sequence: u64) -> io::Result<Self> {
        Ok(Self {
            terminal: TerminalState::with_scrollback(geometry, scrollback)?,
            sequence,
            replay: VecDeque::new(),
            replay_bytes: 0,
        })
    }

    /// Puts what an earlier terminal showed above what comes next. It is no output of this one, so
    /// nothing is replayed or answered.
    pub fn show(&mut self, earlier: &[u8]) -> io::Result<()> {
        catch_unwind(AssertUnwindSafe(|| {
            self.terminal.advance_with_reply_budget(earlier, 0).map(drop)
        }))
        .map_err(|_| io::Error::other("Terminal output parser panicked"))?
    }

    fn next_sequence(&self) -> io::Result<u64> {
        self.sequence
            .checked_add(1)
            .ok_or_else(|| io::Error::other("Terminal delivery sequence exhausted"))
    }

    pub fn advance(&mut self, bytes: &[u8], reply_budget: usize) -> io::Result<ReplyBatch> {
        let sequence = self.next_sequence()?;
        // The event loop discards this state and stops just this PTY if the
        // parser unwinds. Never resume from a potentially partial mutation.
        let replies = catch_unwind(AssertUnwindSafe(|| {
            self.terminal.advance_with_reply_budget(bytes, reply_budget)
        }))
        .map_err(|_| io::Error::other("Terminal output parser panicked"))??;
        self.record(sequence, REPLAY_OUTPUT, bytes);
        Ok(replies)
    }

    pub fn resize(&mut self, geometry: Geometry, wire_geometry: &[u8]) -> io::Result<()> {
        let sequence = self.next_sequence()?;
        self.terminal.resize(geometry)?;
        self.record(sequence, REPLAY_GEOMETRY, wire_geometry);
        Ok(())
    }

    fn record(&mut self, sequence: u64, kind: u8, payload: &[u8]) {
        let mut bytes = Vec::with_capacity(8 + payload.len());
        bytes.extend_from_slice(&sequence.to_be_bytes());
        bytes.extend_from_slice(payload);
        self.sequence = sequence;
        self.replay_bytes += bytes.len() + 5;
        self.replay.push_back(ReplayFrame {
            sequence,
            kind,
            bytes,
        });
        while self.replay_bytes > MAX_REPLAY_BYTES || self.replay.len() > MAX_REPLAY_EVENTS {
            if let Some(removed) = self.replay.pop_front() {
                self.replay_bytes -= removed.bytes.len() + 5;
            }
        }
    }

    pub fn last_event(&self) -> Option<&[u8]> {
        self.replay.back().map(|event| event.bytes.as_slice())
    }

    pub fn sequence(&self) -> u64 {
        self.sequence
    }

    pub fn queue_replay(&self, after: u64, frames: &mut VecDeque<u8>) -> io::Result<u64> {
        if after > self.sequence
            || (after < self.sequence
                && self
                    .replay
                    .front()
                    .is_none_or(|event| after < event.sequence - 1))
        {
            return Err(io::Error::other(REPLAY_GAP));
        }
        for event in self.replay.iter().filter(|event| event.sequence > after) {
            queue_frame(frames, event.kind, &event.bytes);
        }
        queue_frame(frames, REPLAY_END, &self.sequence.to_be_bytes());
        Ok(self.sequence)
    }

    pub fn snapshot(&self) -> io::Result<(u64, Vec<u8>)> {
        Ok((self.sequence, self.terminal.checkpoint(self.sequence)?))
    }
}

pub struct SnapshotDelivery {
    bytes: Vec<u8>,
    position: usize,
    frame: VecDeque<u8>,
}

impl SnapshotDelivery {
    pub fn new(sequence: u64, bytes: Vec<u8>, mut leading_frames: VecDeque<u8>) -> Self {
        let mut begin = [0; 12];
        begin[..8].copy_from_slice(&sequence.to_be_bytes());
        begin[8..].copy_from_slice(&(bytes.len() as u32).to_be_bytes());
        queue_frame(&mut leading_frames, CHECKPOINT_BEGIN, &begin);
        Self {
            bytes,
            position: 0,
            frame: leading_frames,
        }
    }

    pub fn retained_bytes(&self) -> usize {
        self.bytes.len()
    }

    pub fn flush(&mut self, stream: &mut impl Write) -> io::Result<bool> {
        for _ in 0..2 {
            flush(&mut self.frame, stream)?;
            if !self.frame.is_empty() {
                return Ok(false);
            }
            if self.position == self.bytes.len() {
                return Ok(true);
            }
            let end = (self.position + MAX_FRAME).min(self.bytes.len());
            queue_frame(
                &mut self.frame,
                CHECKPOINT_CHUNK,
                &self.bytes[self.position..end],
            );
            self.position = end;
        }
        Ok(false)
    }
}
