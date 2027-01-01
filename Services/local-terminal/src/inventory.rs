//! The session list for clients that ask for it. The owner outlives updates of this frontend, so
//! the one running may predate the request. The list is then put together here, from what that
//! owner does answer and from the system.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::{self, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use serde_json::{json, Value};

use crate::owners::{self, Owners, Route};
use crate::resume_command::programs;
use crate::server::{session_text, MAX_FRAME};

const CHECKPOINT_ATTACH: u8 = 12;
const QUERY_CONTROL: u8 = 15;
const VIEW_ATTACH: u8 = 6;
const LIST_SESSIONS: u8 = 20;
pub const SESSION_DETAILS: u8 = 50;
const READY: u8 = 0x81;
const END: u8 = 0x83;
const CONTROL: u8 = 0x84;
const SESSION_LIST: u8 = 0x8a;
pub const SESSION_DETAILS_REPLY: u8 = 0xa0;
/// What an owner from before `SESSION_DETAILS` says to it.
const UNKNOWN_REQUEST: &[u8] = b"Start or attach to a terminal session first";
const OWNER_WAIT: Duration = Duration::from_secs(5);
/// Room a reply keeps for what is around its entries.
const REPLY_LIMIT: usize = MAX_FRAME - 64;
const AGENTS: [&str; 2] = ["claude", "codex"];

type Identifier = [u8; 16];
type Connect = dyn Fn() -> io::Result<UnixStream> + Send + Sync;

pub struct Inventory {
    current: Source,
    /// The owners of earlier releases that still have sessions, by their slot.
    older: Vec<(u32, Source)>,
    owners: Option<Arc<Owners>>,
    /// What was last said about each session, for while it is between two owners.
    known: Mutex<BTreeMap<String, Value>>,
}

/// One owner to ask.
pub struct Source {
    connect: Box<Connect>,
    owner: u32,
    /// Where the owner may keep its saved panes, the likelier place first.
    saved: Vec<PathBuf>,
    /// The shell of each session, so that an old owner is asked for it only once.
    shells: Mutex<HashMap<Identifier, u32>>,
}

/// What the owner saved about a session, for when its shell cannot be asked.
#[derive(Default)]
struct Saved {
    directory: Option<String>,
}

impl Inventory {
    pub fn new(
        connect: impl Fn() -> io::Result<UnixStream> + Send + Sync + 'static,
        owner: u32,
        saved: Vec<PathBuf>,
    ) -> Self {
        Self {
            current: Source::new(connect, owner, saved),
            older: Vec::new(),
            owners: None,
            known: Mutex::default(),
        }
    }

    /// `saved` names the files an owner may keep its panes in.
    pub fn of(owners: &Arc<Owners>, saved: impl Fn(&Path) -> Vec<PathBuf>) -> Self {
        let source = |owner: Arc<owners::Owner>| {
            let (pid, saved) = (owner.pid, saved(&owner.path));
            Source::new(move || owner.connect(), pid, saved)
        };
        Self {
            current: source(Arc::clone(&owners.current)),
            older: owners
                .older()
                .into_iter()
                .map(|owner| (owner.slot, source(owner)))
                .collect(),
            owners: Some(Arc::clone(owners)),
            known: Mutex::default(),
        }
    }

    /// The payload of a `SESSION_DETAILS_REPLY` for the page after `cursor`. It blocks, so it is
    /// never called on the thread that moves the terminals.
    pub fn details(&self, cursor: &[u8]) -> io::Result<Vec<u8>> {
        if !matches!(cursor.len(), 0 | 16) {
            return Err(io::Error::other("Invalid session inventory cursor"));
        }
        let Some(owners) = self.owners.as_ref().filter(|owners| !owners.is_settled()) else {
            return self.current.details(cursor);
        };
        let mut untold: Vec<String> = owners.moving().into_iter().map(session_text).collect();
        let mut entries = BTreeMap::new();
        let present: Vec<u32> = owners.older().iter().map(|owner| owner.slot).collect();
        let older = self.older.iter().filter(|(slot, _)| present.contains(slot));
        // The current owner last: what it says of a session that has just come to it is newer.
        for (slot, source) in older {
            match source.all() {
                Ok(told) => entries.extend(told),
                // The others can still be listed, and its own are not gone.
                Err(error) => {
                    log_error!("An earlier owner did not say what its sessions are: {error}");
                    untold.extend(owners.held_by(*slot).into_iter().map(session_text));
                }
            }
        }
        entries.extend(self.current.all()?);
        let mut known = self.known.lock().unwrap_or_else(PoisonError::into_inner);
        for id in untold {
            entries.entry(id.clone()).or_insert_with(|| {
                known
                    .get(&id)
                    .cloned()
                    .unwrap_or_else(|| json!({ "id": id, "running": true }))
            });
        }
        known.clone_from(&entries);
        drop(known);
        let after = cursor.try_into().ok().map(session_text);
        let mut page = Vec::new();
        let mut size = 0;
        let mut more = false;
        // Identifiers are written so that their text sorts as they do.
        for (_, entry) in entries
            .into_iter()
            .filter(|(id, _)| after.as_ref().is_none_or(|after| id > after))
        {
            let entry = entry.to_string();
            if size + entry.len() + 1 > REPLY_LIMIT {
                more = true;
                break;
            }
            size += entry.len() + 1;
            page.push(entry);
        }
        Ok(reply(&page, more))
    }

    /// Whether a client may act on a session as whoever controls it would: it is the
    /// controller, or nobody is. `client` is absent for a local one, which is this account.
    pub fn may_control(&self, session: &str, client: Option<Identifier>) -> Result<(), String> {
        let mut id = Identifier::default();
        hex::decode_to_slice(session.replace('-', ""), &mut id)
            .map_err(|_| "That is not a terminal session.".to_owned())?;
        let source = match self.owners.as_ref().map(|owners| owners.route(&id)) {
            None | Some(Route::Current) => Some(&self.current),
            Some(Route::Older(owner)) => self
                .older
                .iter()
                .find(|(slot, _)| *slot == owner.slot)
                .map(|(_, source)| source),
            Some(Route::Moving) => None,
        };
        source
            .ok_or_else(|| "The terminal is moving to the updated server. Try again.".to_owned())?
            .may_control(id, client)
    }
}

fn reply(entries: &[String], more: bool) -> Vec<u8> {
    format!("{{\"sessions\":[{}],\"more\":{more}}}", entries.join(",")).into_bytes()
}

impl Source {
    fn new(
        connect: impl Fn() -> io::Result<UnixStream> + Send + Sync + 'static,
        owner: u32,
        saved: Vec<PathBuf>,
    ) -> Self {
        Self {
            connect: Box::new(connect),
            owner,
            saved,
            shells: Mutex::default(),
        }
    }

    fn all(&self) -> io::Result<BTreeMap<String, Value>> {
        let unreadable = || io::Error::other("The session owner's list could not be read");
        let mut found = BTreeMap::<String, Value>::new();
        loop {
            let mut cursor = Vec::new();
            if let Some((last, _)) = found.last_key_value() {
                cursor = hex::decode(last.replace('-', "")).map_err(io::Error::other)?;
            }
            let page: Value = serde_json::from_slice(&self.details(&cursor)?)?;
            let sessions = page["sessions"].as_array().ok_or_else(unreadable)?;
            let before = found.len();
            for entry in sessions {
                let id = entry["id"].as_str().ok_or_else(unreadable)?;
                found.insert(id.to_owned(), entry.clone());
            }
            if page["more"] != true {
                return Ok(found);
            }
            if found.len() == before {
                return Err(unreadable());
            }
        }
    }

    fn details(&self, cursor: &[u8]) -> io::Result<Vec<u8>> {
        match self.ask(SESSION_DETAILS, cursor)? {
            (SESSION_DETAILS_REPLY, reply) => Ok(reply),
            (END, reason) if reason == UNKNOWN_REQUEST => self.gather(cursor),
            (_, reason) => Err(io::Error::other(
                String::from_utf8_lossy(&reason).into_owned(),
            )),
        }
    }

    fn may_control(&self, id: Identifier, client: Option<Identifier>) -> Result<(), String> {
        let request = [id, client.unwrap_or_else(rand::random)].concat();
        let (kind, reply) = self.ask(QUERY_CONTROL, &request).map_err(|error| {
            log_error!("Could not ask the session owner who has control: {error}");
            "The terminal could not be checked. Try again.".to_owned()
        })?;
        if kind != CONTROL {
            return Err(String::from_utf8_lossy(&reply).into_owned());
        }
        let controller = reply
            .get(..16)
            .ok_or_else(|| "The terminal could not be checked. Try again.".to_owned())?;
        match client {
            Some(client) if controller != client && controller != Identifier::default() => {
                Err("Take control of this terminal first.".into())
            }
            _ => Ok(()),
        }
    }

    /// The first frame the owner answers a new connection's request with.
    fn ask(&self, kind: u8, payload: &[u8]) -> io::Result<(u8, Vec<u8>)> {
        let mut owner = (self.connect)()?;
        owner.set_read_timeout(Some(OWNER_WAIT))?;
        owner.set_write_timeout(Some(OWNER_WAIT))?;
        owner.write_all(&owners::frame(kind, payload)?)?;
        owners::receive(&mut owner)
    }

    fn gather(&self, cursor: &[u8]) -> io::Result<Vec<u8>> {
        let (kind, listed) = self.ask(LIST_SESSIONS, cursor)?;
        let Some((&flags, ids)) = listed.split_first().filter(|_| kind == SESSION_LIST) else {
            return Err(io::Error::other("The session owner did not list its sessions"));
        };
        let processes = Processes::read()?;
        let saved = self.saved_panes();
        let mut entries = Vec::new();
        let mut size = 0;
        let mut more = flags & 1 != 0;
        for id in ids.chunks_exact(16) {
            let id: Identifier = id.try_into().map_err(io::Error::other)?;
            let entry = self.entry(id, &processes, saved.get(&id)).to_string();
            if size + entry.len() + 1 > REPLY_LIMIT {
                more = true;
                break;
            }
            size += entry.len() + 1;
            entries.push(entry);
        }
        Ok(reply(&entries, more))
    }

    /// Only what is known is said: an owner that old reports no title, agent state or time.
    fn entry(&self, id: Identifier, processes: &Processes, saved: Option<&Saved>) -> Value {
        let shell = self.shell(id, processes);
        let directory = shell
            .and_then(crate::restore::process_directory)
            .map(|directory| directory.to_string_lossy().into_owned())
            .or_else(|| saved.and_then(|saved| saved.directory.clone()));
        let mut entry = json!({ "id": session_text(id), "running": true });
        if let Some(directory) = directory {
            entry["directory"] = json!(directory);
        }
        if let Some(agent) = shell.and_then(|shell| processes.agent(shell)) {
            entry["agent"] = json!(agent);
        }
        entry
    }

    /// The session's shell, which the owner names when a viewer attaches. The viewer leaves at
    /// once and never takes control.
    fn shell(&self, id: Identifier, processes: &Processes) -> Option<u32> {
        let mut shells = self.shells.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(&shell) = shells.get(&id) {
            if processes.is_child(shell, self.owner) {
                return Some(shell);
            }
            shells.remove(&id);
        }
        // Each attachment replaces one by the same viewer, so this one is nobody else's.
        let viewer: Identifier = rand::random();
        let request = [id, viewer].concat();
        for kind in [CHECKPOINT_ATTACH, VIEW_ATTACH] {
            match self.ask(kind, &request) {
                Ok((READY, identity)) => {
                    let shell = u32::from_be_bytes(identity.get(4..8)?.try_into().ok()?);
                    shells.insert(id, shell);
                    return Some(shell);
                }
                // A session of the other sort refuses this one.
                Ok(_) => {}
                Err(error) => {
                    log_error!("Could not ask the session owner for a shell: {error}");
                    return None;
                }
            }
        }
        None
    }

    fn saved_panes(&self) -> HashMap<Identifier, Saved> {
        let mut panes = HashMap::new();
        for path in &self.saved {
            match read_saved(path) {
                Ok(found) => {
                    for (id, saved) in found {
                        panes.entry(id).or_insert(saved);
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => log_error!("Could not read the saved terminal panes: {error}"),
            }
        }
        panes
    }
}

fn read_saved(path: &Path) -> io::Result<Vec<(Identifier, Saved)>> {
    let document: Value = serde_json::from_slice(&std::fs::read(path)?)?;
    let sessions = document["sessions"].as_array().map_or(&[][..], Vec::as_slice);
    Ok(sessions
        .iter()
        .filter_map(|session| {
            let mut id = Identifier::default();
            hex::decode_to_slice(session["session"].as_str()?, &mut id).ok()?;
            let directory = session["directory"]
                .as_str()
                .or_else(|| session["options"]["cwd"].as_str())
                .map(str::to_owned);
            Some((id, Saved { directory }))
        })
        .collect())
}

/// The processes running now, each with its parent.
struct Processes(Vec<(u32, u32)>);

impl Processes {
    fn read() -> io::Result<Self> {
        Ok(Self(
            crate::handoff::process_ids()?
                .into_iter()
                .filter_map(|pid| {
                    let parent = crate::handoff::process_info(pid)?.pbi_ppid;
                    Some((u32::try_from(pid).ok()?, parent))
                })
                .collect(),
        ))
    }

    fn is_child(&self, pid: u32, parent: u32) -> bool {
        self.0.contains(&(pid, parent))
    }

    /// The coding agent running under this shell, if one is known by its program's name.
    fn agent(&self, shell: u32) -> Option<&'static str> {
        let mut seen = HashSet::from([shell]);
        let mut waiting = vec![shell];
        let mut buffer = vec![0; crate::handoff::argument_limit().ok()?];
        while let Some(parent) = waiting.pop() {
            for &(pid, _) in self.0.iter().filter(|(_, of)| *of == parent) {
                if !seen.insert(pid) {
                    continue;
                }
                waiting.push(pid);
                let Ok(pid) = libc::pid_t::try_from(pid) else {
                    continue;
                };
                // One that has just left has no arguments to read.
                let Ok(arguments) = crate::handoff::arguments(pid, &mut buffer) else {
                    continue;
                };
                if let Some(agent) = named_agent(&arguments) {
                    return Some(agent);
                }
            }
        }
        None
    }
}

/// An agent is its own program, or a script that an interpreter runs.
pub(crate) fn named_agent(arguments: &[&[u8]]) -> Option<&'static str> {
    programs(arguments).find_map(|index| {
        let name = arguments[index].rsplit(|byte| *byte == b'/').next()?;
        AGENTS.into_iter().find(|agent| name == agent.as_bytes())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::thread;

    /// An owner that answers every request with one session.
    fn answers(id: u8) -> Source {
        let connect = move || {
            let (client, mut owner) = UnixStream::pair()?;
            thread::spawn(move || {
                owners::receive(&mut owner)?;
                let entry = json!({ "id": session_text([id; 16]), "running": true, "title": "told" });
                let page = reply(&[entry.to_string()], false);
                owner.write_all(&owners::frame(SESSION_DETAILS_REPLY, &page)?)
            });
            Ok(client)
        };
        Source::new(connect, 0, Vec::new())
    }

    #[test]
    fn an_owner_that_does_not_answer_hides_no_session() -> io::Result<()> {
        let mut inventory = Inventory {
            current: answers(1),
            older: vec![(0, answers(2))],
            owners: Some(owners::tests::owners()?),
            known: Mutex::default(),
        };
        let listed = |inventory: &Inventory| -> io::Result<Vec<Value>> {
            let page: Value = serde_json::from_slice(&inventory.details(&[])?)?;
            Ok(page["sessions"].as_array().into_iter().flatten().cloned().collect())
        };
        let told = |id: u8| json!({ "id": session_text([id; 16]), "running": true, "title": "told" });
        let bare = |id: u8| json!({ "id": session_text([id; 16]), "running": true });
        assert_eq!(listed(&inventory)?, [told(1), told(2), bare(4)]);

        let silent = || Source::new(|| Err(io::ErrorKind::ConnectionRefused.into()), 0, Vec::new());
        inventory.older = vec![(0, silent())];
        assert_eq!(listed(&inventory)?, [told(1), told(2), bare(4)], "what was last said is lost");
        inventory.known = Mutex::default();
        assert_eq!(listed(&inventory)?, [told(1), bare(2), bare(4)]);

        // Without the owner of everything else, a list would leave out what it cannot know of.
        inventory.current = silent();
        assert!(inventory.details(&[]).is_err());
        Ok(())
    }

    #[test]
    fn an_agent_is_known_by_its_program_or_its_script() {
        let agent = |arguments: &[&str]| {
            named_agent(&arguments.iter().map(|each| each.as_bytes()).collect::<Vec<_>>())
        };
        assert_eq!(agent(&["claude", "--resume"]), Some("claude"));
        assert_eq!(agent(&["node", "/opt/bin/codex"]), Some("codex"));
        assert_eq!(agent(&["vim", "notes", "claude"]), None);
        assert_eq!(agent(&["/usr/bin/tail", "/tmp/claude"]), None);
        assert_eq!(agent(&["/bin/sh", "/opt/bin/claude", "--resume"]), Some("claude"));
        assert_eq!(agent(&["python3.13", "-u", "/opt/bin/codex"]), Some("codex"));
        assert_eq!(agent(&["sh", "-c", "sleep 1; true", "claude"]), None); // not-a-wait: arguments being parsed
        assert_eq!(agent(&["claude-notes"]), None);
    }
}
