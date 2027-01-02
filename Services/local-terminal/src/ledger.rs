//! Which session owners there are, and the sessions on their way from one to another.
//!
//! A settled session belongs to the owner whose own restore file has it, which an owner of an
//! earlier release keeps as well and which this file therefore does not repeat. A session listed
//! here as moving belongs to no owner's file, whatever those files say.

use crate::handoff::process_info;
use crate::restore::{self, Adoption, SavedSession};
use serde::{Deserialize, Serialize};
use std::fs::{File, OpenOptions};
use std::io;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

const FORMAT_VERSION: u8 = 1;
const NAME: &str = "owners.json";

/// A process as it was seen, so that a later one with the same number is not taken for it.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub(crate) struct Seen {
    pub pid: libc::pid_t,
    seconds: u64,
    microseconds: u64,
}

impl Seen {
    /// Nothing for a process that has gone.
    pub(crate) fn now(pid: libc::pid_t) -> Option<Self> {
        process_info(pid).map(|info| Self {
            pid,
            seconds: info.pbi_start_tvsec,
            microseconds: info.pbi_start_tvusec,
        })
    }

    /// Whether it was there at this moment, in microseconds since 1970, if it has not ended since.
    pub(crate) fn started_by(&self, moment: u64) -> bool {
        self.seconds.saturating_mul(1_000_000).saturating_add(self.microseconds) <= moment
    }

    /// Whether it started with `first`, or no longer than `window` after it.
    pub(crate) fn started_with(&self, first: &Self, window: Duration) -> bool {
        let at = |seen: &Self| {
            Duration::from_secs(seen.seconds) + Duration::from_micros(seen.microseconds)
        };
        at(self)
            .checked_sub(at(first))
            .is_some_and(|after| after <= window)
    }

    pub(crate) fn is_running(&self) -> bool {
        Self::now(self.pid).as_ref() == Some(self)
    }
}

/// One owner. The first keeps the names an earlier release gave it.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub(crate) struct Slot {
    pub number: u32,
    /// Tells the program it runs from any other, when a frontend that knows started it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    pub process: Seen,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Step {
    /// The old owner is being asked to stop it, and may still have it.
    Stopping,
    /// Nothing of it runs any more, and only this record can bring it back.
    Stopped,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(crate) struct Move {
    pub from: u32,
    pub to: u32,
    pub step: Step,
    pub session: Adoption,
    /// Everything that ran in the pane, all of which must go before it is started elsewhere.
    pub processes: Vec<Seen>,
}

impl Move {
    fn is_for(&self, session: &restore::Identifier) -> bool {
        self.session.record.session().is_ok_and(|id| id == *session)
    }

    pub(crate) fn has_stopped_running(&self) -> bool {
        !self.processes.iter().any(Seen::is_running)
    }
}

/// What the old owner says about a session that was being stopped.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum OldOwner {
    StillHasIt,
    LetItGo,
    /// Its process has ended, so its file no longer speaks for the session.
    Gone,
    /// It could not be asked.
    Unknown,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Next {
    /// It never left the old owner, and stays there.
    Withdraw,
    /// Something of it may still run.
    Wait,
    MarkStopped,
    Adopt,
}

/// What to do with a move found in the ledger, whoever wrote it and however far it came.
pub(crate) fn next(step: Step, old: OldOwner, stopped_running: bool) -> Next {
    match (step, old) {
        (Step::Stopped, _) => Next::Adopt,
        (Step::Stopping, OldOwner::StillHasIt) => Next::Withdraw,
        (Step::Stopping, OldOwner::LetItGo | OldOwner::Gone) if stopped_running => {
            Next::MarkStopped
        }
        (Step::Stopping, _) => Next::Wait,
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Document {
    version: u8,
    owners: Vec<Slot>,
    moves: Vec<Move>,
}

pub(crate) struct Ledger {
    path: PathBuf,
    document: Document,
    /// One frontend writes at a time, even while another is taking its place.
    lock: File,
}

impl Drop for Ledger {
    /// Closing the file is not enough: a program being started holds a copy of every open file until
    /// it runs, and the lock with it.
    fn drop(&mut self) {
        if let Err(error) = self.lock.unlock() {
            log_error!("Could not release the ledger of terminal moves: {error}");
        }
    }
}

impl Ledger {
    /// Fails when the ledger is held, unreadable or from a later release. Nothing may then be
    /// moved, and no owner started beside one that runs.
    pub(crate) fn open(directory: &Path) -> io::Result<Self> {
        restore::private_directory(directory)?;
        let path = directory.join(NAME);
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(directory.join(format!("{NAME}.lock")))?;
        lock.try_lock().map_err(|_| {
            io::Error::new(
                io::ErrorKind::WouldBlock,
                "Another server is moving terminal sessions",
            )
        })?;
        let document = match std::fs::read(&path) {
            Ok(bytes) => {
                let document: Document = serde_json::from_slice(&bytes)
                    .map_err(|error| unreadable(&format!("cannot be read: {error}")))?;
                if document.version != FORMAT_VERSION {
                    return Err(unreadable("was written by a later server"));
                }
                document
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => Document {
                version: FORMAT_VERSION,
                owners: Vec::new(),
                moves: Vec::new(),
            },
            Err(error) => return Err(error),
        };
        for (index, entry) in document.moves.iter().enumerate() {
            let session = entry.session.record.session()?;
            if document.moves[..index].iter().any(|other| other.is_for(&session)) {
                return Err(unreadable("lists a session twice"));
            }
        }
        Ok(Self {
            path,
            document,
            lock,
        })
    }

    pub(crate) fn owners(&self) -> &[Slot] {
        &self.document.owners
    }

    pub(crate) fn moves(&self) -> &[Move] {
        &self.document.moves
    }

    pub(crate) fn moving(&self, session: &restore::Identifier) -> Option<&Move> {
        self.moves().iter().find(|entry| entry.is_for(session))
    }

    pub(crate) fn set_owners(&mut self, owners: Vec<Slot>) -> io::Result<()> {
        self.change(|document| {
            document.owners = owners;
            Ok(())
        })
    }

    /// Record that a session is about to be stopped. Nothing may be asked of its owner before
    /// this returns.
    pub(crate) fn begin(
        &mut self,
        from: u32,
        to: u32,
        session: Adoption,
        processes: Vec<Seen>,
    ) -> io::Result<()> {
        // One that cannot be sent on must not be stopped.
        session.encode()?;
        if processes.is_empty() {
            return Err(io::Error::other("The processes of the session are not known"));
        }
        self.add(vec![Move {
            from,
            to,
            step: Step::Stopping,
            session,
            processes,
        }])
    }

    /// Take over everything a dead owner left, in one write, so that no crash can bring back a
    /// part of it twice. The caller has seen that none of it runs.
    pub(crate) fn inherit(
        &mut self,
        from: u32,
        to: u32,
        records: Vec<SavedSession>,
        after_generation: u64,
    ) -> io::Result<()> {
        let records = records
            .into_iter()
            .filter(|record| record.session().is_ok_and(|id| self.moving(&id).is_none()))
            .map(|record| Move {
                from,
                to,
                step: Step::Stopped,
                session: Adoption {
                    record,
                    after_generation,
                    screen: false,
                },
                processes: Vec::new(),
            })
            .collect();
        self.add(records)
    }

    fn add(&mut self, moves: Vec<Move>) -> io::Result<()> {
        self.change(|document| {
            for entry in moves {
                let session = entry.session.record.session()?;
                if document.moves.iter().any(|other| other.is_for(&session)) {
                    return Err(io::Error::other("The session is already being moved"));
                }
                document.moves.push(entry);
            }
            Ok(())
        })
    }

    pub(crate) fn mark_stopped(&mut self, session: &restore::Identifier) -> io::Result<()> {
        self.change(|document| {
            let entry = document
                .moves
                .iter_mut()
                .find(|entry| entry.is_for(session))
                .ok_or_else(not_moving)?;
            if !entry.has_stopped_running() {
                return Err(io::Error::other("The session is still running"));
            }
            entry.step = Step::Stopped;
            Ok(())
        })
    }

    /// The session never left its owner. Refused once it has stopped, since nothing but the
    /// record here could bring it back.
    pub(crate) fn withdraw(&mut self, session: &restore::Identifier) -> io::Result<()> {
        self.remove(session, Step::Stopping)
    }

    /// The new owner has the session on disk.
    pub(crate) fn finish(&mut self, session: &restore::Identifier) -> io::Result<()> {
        self.remove(session, Step::Stopped)
    }

    fn remove(&mut self, session: &restore::Identifier, at: Step) -> io::Result<()> {
        self.change(|document| {
            let index = document
                .moves
                .iter()
                .position(|entry| entry.is_for(session))
                .ok_or_else(not_moving)?;
            if document.moves[index].step != at {
                return Err(io::Error::other("The move is not at that step"));
            }
            document.moves.remove(index);
            Ok(())
        })
    }

    /// Nothing is believed here that is not on disk.
    fn change(&mut self, edit: impl FnOnce(&mut Document) -> io::Result<()>) -> io::Result<()> {
        let mut next = self.document.clone();
        edit(&mut next)?;
        let bytes = serde_json::to_vec(&next).map_err(io::Error::other)?;
        restore::replace_private(&self.path, &bytes)?;
        self.document = next;
        Ok(())
    }
}

fn unreadable(why: &str) -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        format!("The list of session owners {why}"),
    )
}

fn not_moving() -> io::Error {
    io::Error::new(io::ErrorKind::NotFound, "The session is not being moved")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::LaunchOptions;
    use crate::tests::TestDirectory;
    use std::process::{Child, Command};

    const FIRST: restore::Identifier = [1; 16];
    const SECOND: restore::Identifier = [2; 16];

    fn record(session: restore::Identifier) -> SavedSession {
        SavedSession::new(session, [9; 16], true, &LaunchOptions::default())
    }

    fn adoption(session: restore::Identifier) -> Adoption {
        Adoption {
            record: record(session),
            after_generation: 7,
            screen: false,
        }
    }

    fn running() -> io::Result<(Child, Seen)> {
        // Only has to be there until it is ended: it waits on input that never comes.
        let child = Command::new("/bin/cat").stdin(std::process::Stdio::piped()).spawn()?;
        let pid = libc::pid_t::try_from(child.id()).map_err(io::Error::other)?;
        let seen = Seen::now(pid).ok_or(io::ErrorKind::NotFound)?;
        Ok((child, seen))
    }

    fn end(mut child: Child) -> io::Result<()> {
        child.kill()?;
        child.wait().map(|_| ())
    }

    #[test]
    fn every_step_of_a_move_is_found_again_by_the_next_server() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let (child, seen) = running()?;
        Ledger::open(&directory.0)?.begin(0, 1, adoption(FIRST), vec![seen])?;

        let mut ledger = Ledger::open(&directory.0)?;
        assert_eq!(ledger.moving(&FIRST).map(|entry| entry.step), Some(Step::Stopping));
        assert!(ledger.mark_stopped(&FIRST).is_err(), "a pane that still runs counted as stopped");
        assert!(ledger.finish(&FIRST).is_err(), "a move ended before its pane had stopped");
        end(child)?;
        ledger.mark_stopped(&FIRST)?;
        drop(ledger);

        let mut ledger = Ledger::open(&directory.0)?;
        assert_eq!(ledger.moving(&FIRST).map(|entry| entry.step), Some(Step::Stopped));
        assert!(ledger.withdraw(&FIRST).is_err(), "the only record of a stopped pane was dropped");
        ledger.finish(&FIRST)?;
        drop(ledger);
        assert!(Ledger::open(&directory.0)?.moves().is_empty());
        Ok(())
    }

    #[test]
    fn a_session_moves_once_at_a_time_and_only_with_its_processes_known() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let (child, seen) = running()?;
        let mut ledger = Ledger::open(&directory.0)?;
        assert!(ledger.begin(0, 1, adoption(FIRST), Vec::new()).is_err());
        ledger.begin(0, 1, adoption(FIRST), vec![seen])?;
        assert!(ledger.begin(0, 2, adoption(FIRST), vec![seen]).is_err());
        assert_eq!(ledger.moves().len(), 1);
        ledger.withdraw(&FIRST)?;
        assert!(ledger.moves().is_empty());
        end(child)
    }

    #[test]
    fn a_dead_owners_sessions_are_taken_over_without_disturbing_a_move() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let (child, seen) = running()?;
        let mut ledger = Ledger::open(&directory.0)?;
        ledger.begin(0, 1, adoption(FIRST), vec![seen])?;
        ledger.inherit(0, 1, vec![record(FIRST), record(SECOND)], 7)?;
        assert_eq!(ledger.moving(&FIRST).map(|entry| entry.step), Some(Step::Stopping));
        assert_eq!(ledger.moving(&SECOND).map(|entry| entry.step), Some(Step::Stopped));
        end(child)
    }

    #[test]
    fn a_change_that_cannot_be_saved_is_not_believed() -> io::Result<()> {
        use std::os::unix::fs::PermissionsExt;
        let directory = TestDirectory::new()?;
        let (child, seen) = running()?;
        let mut ledger = Ledger::open(&directory.0)?;
        std::fs::set_permissions(&directory.0, std::fs::Permissions::from_mode(0o500))?;
        let begun = ledger.begin(0, 1, adoption(FIRST), vec![seen]);
        std::fs::set_permissions(&directory.0, std::fs::Permissions::from_mode(0o700))?;
        assert!(begun.is_err());
        assert!(ledger.moves().is_empty());
        end(child)
    }

    #[test]
    fn a_held_damaged_or_later_ledger_is_refused_and_left_alone() -> io::Result<()> {
        let directory = TestDirectory::new()?;
        let held = Ledger::open(&directory.0)?;
        assert!(Ledger::open(&directory.0).is_err());
        drop(held);
        let path = directory.0.join(NAME);
        for text in ["{", r#"{"version":2,"owners":[],"moves":[]}"#] {
            std::fs::write(&path, text)?;
            assert!(Ledger::open(&directory.0).is_err());
            assert_eq!(std::fs::read_to_string(&path)?, text);
        }
        Ok(())
    }

    #[test]
    fn a_reused_process_number_is_not_the_process_that_was_seen() -> io::Result<()> {
        let (child, seen) = running()?;
        assert!(seen.is_running());
        let earlier = Seen { seconds: seen.seconds - 1, ..seen };
        assert!(!earlier.is_running());
        end(child)?;
        assert!(!seen.is_running());
        Ok(())
    }

    #[test]
    fn a_session_is_only_started_again_when_it_is_certain_to_have_stopped() {
        use OldOwner::{Gone, LetItGo, StillHasIt, Unknown};
        for old in [StillHasIt, LetItGo, Gone, Unknown] {
            assert_eq!(next(Step::Stopped, old, true), Next::Adopt);
        }
        for stopped in [false, true] {
            assert_eq!(next(Step::Stopping, StillHasIt, stopped), Next::Withdraw);
            assert_eq!(next(Step::Stopping, Unknown, stopped), Next::Wait);
        }
        for old in [LetItGo, Gone] {
            assert_eq!(next(Step::Stopping, old, false), Next::Wait);
            assert_eq!(next(Step::Stopping, old, true), Next::MarkStopped);
        }
    }
}
