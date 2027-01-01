//! What a person asks of a server that has sessions with owners of more than one release: to move
//! them now, without the quiet that the server waits for by itself, and to restart all of it.

use crate::idle::Staying;
use crate::mover::Gate;
use crate::owners::{Identifier, Owner, Owners, Trouble};
use crate::server::{session_text, MAX_FRAME, MAX_STATUS_ENTRIES};
use myterm_server::conversation::Moved;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Moves of conversations that take longer go on after the answer.
const CONVERSATIONS_WAIT: Duration = Duration::from_secs(10);

const RESTART_SERVER: u8 = 23;
const RESTART_STATUS: u8 = 0x8d;

/// Asks the conversation host for one conversation, or for all.
pub type MoveConversations =
    dyn Fn(Option<&str>, Duration) -> io::Result<Moved> + Send + Sync;

#[derive(Deserialize)]
pub struct Request {
    #[serde(default)]
    sessions: Vec<String>,
    #[serde(default)]
    conversations: Vec<String>,
    #[serde(default)]
    all: bool,
}

/// What can move anything here.
pub struct Desk {
    pub owners: Arc<Owners>,
    pub gate: Arc<Gate>,
    pub conversations: Option<Arc<MoveConversations>>,
}

impl Desk {
    /// It waits for what it asks, so it is never called on the thread that moves the terminals.
    pub fn move_now(&self, request: &Request) -> Result<Value, String> {
        let wanted = request
            .sessions
            .iter()
            .map(|id| identifier(id))
            .collect::<Option<Vec<_>>>()
            .ok_or("A session in the request has no proper identifier.")?;
        let sessions = if request.all || !wanted.is_empty() {
            self.sessions((!request.all).then_some(wanted))?
        } else {
            Vec::new()
        };
        let conversations = self.conversations.as_ref().map_or_else(Vec::new, |ask| tell(&**ask, request));
        Ok(json!({ "sessions": sessions, "conversations": conversations }))
    }

    fn sessions(&self, wanted: Option<Vec<Identifier>>) -> Result<Vec<Value>, String> {
        let told = self.gate.ask_to_move(wanted.clone()).map_err(|error| {
            log_error!("The sessions a person asked to move were not looked at: {error}");
            "The server did not get to the sessions. Try again.".to_owned()
        })?;
        let told = told.unwrap_or_else(|| {
            // Nothing moves them now, so the ones that are not where they should be stay.
            let older = self.owners.older();
            let held = older.iter().flat_map(|owner| self.owners.held_by(owner.slot));
            held.filter(|id| wanted.as_ref().is_none_or(|wanted| wanted.contains(id)))
                .map(|id| (id, Some(Staying::Unknown)))
                .collect()
        });
        Ok(told
            .into_iter()
            .map(|(id, staying)| entry(&session_text(id), staying.map(Staying::code)))
            .collect())
    }

    /// A restart is asked of every owner. Each one stops its sessions when it may, and they come
    /// back with the current release. What is answered is what the current owner says, with the
    /// agents of the others put to its own.
    pub fn restart(&self, payload: &[u8]) -> io::Result<(u8, Vec<u8>)> {
        let current = &self.owners.current;
        let Some((client, body)) = payload.split_first_chunk::<16>() else {
            return current.ask(RESTART_SERVER, payload);
        };
        let request: Value = serde_json::from_slice(body).unwrap_or_default();
        let action = request["action"].as_str().unwrap_or_default();
        // One that is refused here, or meant for an owner that has gone, is for nobody else.
        let meant = request.get("ownerPid").is_none_or(|pid| pid.as_u64() == Some(current.pid.into()));
        let known = matches!(action, "status" | "whenIdle" | "now" | "cancel");
        let mut others = Vec::new();
        if meant && known {
            // The current one is last, because this server leaves with it.
            for owner in self.owners.older() {
                match ask_to_restart(&owner, client, action) {
                    Ok(status) => others.extend(status),
                    Err(error) => log_error!("An earlier owner was not asked to restart: {error}"),
                }
            }
        }
        if meant && known && action != "status" {
            self.gate.forget_restart();
        }
        let waits = action == "whenIdle"
            && others.iter().any(|status| status["state"] == "waiting" && status["busy"] != 0)
            && self.gate.restart_after_the_others(*client);
        let (kind, reply) = if waits {
            let look = [&client[..], br#"{"action":"status"}"#].concat();
            current.ask(RESTART_SERVER, &look)?
        } else {
            current.ask(RESTART_SERVER, payload)?
        };
        if kind != RESTART_STATUS {
            return Ok((kind, reply));
        }
        let mut status: Value = serde_json::from_slice(&reply)?;
        for other in others {
            merge(&mut status, other);
        }
        self.add_held(&mut status);
        let mut reply = serde_json::to_vec(&status)?;
        // The counts say that there are more.
        for list in ["resumes", "agents", "held"] {
            if reply.len() > MAX_FRAME {
                status[list] = json!([]);
                reply = serde_json::to_vec(&status)?;
            }
        }
        Ok((kind, reply))
    }

    /// Everything that is not with the current owner, and why.
    fn add_held(&self, status: &mut Value) {
        let older = self.owners.older();
        let releases: BTreeMap<u32, String> = older
            .iter()
            .filter_map(|owner| {
                let pid = i32::try_from(owner.pid).ok()?;
                Some((owner.slot, myterm_server::release::of_process(pid)?))
            })
            .collect();
        let (held, stayed) = self.gate.held_back().unwrap_or_default();
        let mut list = Vec::new();
        for owner in &older {
            for session in self.owners.held_by(owner.slot) {
                // Before the first look, or without anything that moves them, nobody knows why.
                let staying = held.get(&session).map_or(Some(Staying::Unknown), |held| held.staying);
                list.push((session, releases.get(&owner.slot), staying));
            }
        }
        list.extend(self.owners.moving().into_iter().map(|session| (session, None, None)));
        list.sort_by_key(|(session, ..)| *session);
        status["heldTotal"] = list.len().into();
        status["held"] = list
            .into_iter()
            .take(MAX_STATUS_ENTRIES)
            .map(|(session, release, staying)| {
                held_entry(&session_text(session), release, staying.map(Staying::code))
            })
            .collect();
        if !stayed.is_empty() {
            let versions = stayed.iter().map(|slot| releases.get(slot).map_or("", String::as_str));
            status["didNotLeave"] = versions.collect();
        }
        if self.gate.waits_for_update() {
            status["trouble"] = "updateUnfinished".into();
        }
        if let Some(trouble) = self.owners.trouble() {
            status["trouble"] = match trouble {
                Trouble::LedgerHeld => "ledgerHeld",
                Trouble::LedgerUnreadable => "ledgerUnreadable",
                Trouble::OwnerUnreachable => "ownerUnreachable",
            }
            .into();
        }
    }
}

/// Nothing from an owner too old to know how to restart. Its sessions stay as they are.
pub(crate) fn ask_to_restart(owner: &Owner, client: &Identifier, action: &str) -> io::Result<Option<Value>> {
    let request = [&client[..], json!({ "action": action }).to_string().as_bytes()].concat();
    let (kind, reply) = owner.ask(RESTART_SERVER, &request)?;
    if kind != RESTART_STATUS {
        return Ok(None);
    }
    Ok(Some(serde_json::from_slice(&reply)?))
}

fn merge(status: &mut Value, mut other: Value) {
    for count in ["busy", "agentsTotal", "resumesTotal"] {
        let total = status[count].as_u64().unwrap_or(0) + other[count].as_u64().unwrap_or(0);
        status[count] = total.into();
    }
    for list in ["agents", "resumes"] {
        if let (Some(all), Value::Array(more)) = (status[list].as_array_mut(), other[list].take()) {
            // What the current owner says of a session is newer.
            let new: Vec<Value> = more
                .into_iter()
                .filter(|entry| all.iter().all(|known| known["session"] != entry["session"]))
                .collect();
            all.extend(new);
            all.truncate(MAX_STATUS_ENTRIES);
        }
    }
    // With none of its own, the current owner takes over what another is at.
    let none = json!("none");
    if status["state"] == none && other["state"] != none {
        status["state"] = other["state"].take();
    }
    if status.get("error").is_none() {
        if let Some(error) = other.get_mut("error") {
            status["error"] = error.take();
        }
    }
}

fn tell(ask: &MoveConversations, request: &Request) -> Vec<Value> {
    let until = Instant::now() + CONVERSATIONS_WAIT;
    let mut told = Vec::new();
    let all = request.all.then_some(None);
    let named = request.conversations.iter().filter(|_| !request.all).map(|id| Some(id.as_str()));
    for wanted in all.into_iter().chain(named) {
        match ask(wanted, until.saturating_duration_since(Instant::now())) {
            Ok(moved) => {
                told.extend(moved.moved.iter().map(|id| entry(id, None)));
                told.extend(moved.staying.iter().map(|stays| {
                    entry(&stays.conversation, Some(stays.staying.as_deref().unwrap_or("unknown")))
                }));
            }
            // It goes on after this, and may find that it cannot move. The restart status tells.
            Err(error) if error.kind() == io::ErrorKind::TimedOut => {
                told.extend(wanted.map(|id| entry(id, Some(Staying::Unknown.code()))));
            }
            Err(error) => {
                log_error!("A conversation could not be asked to move: {error}");
                told.extend(wanted.map(|id| entry(id, Some(Staying::Unknown.code()))));
            }
        }
    }
    told
}

fn entry(id: &str, staying: Option<&str>) -> Value {
    match staying {
        Some(staying) => json!({ "id": id, "staying": staying }),
        None => json!({ "id": id }),
    }
}

/// Without `staying` it is about to move, and without `release` its owner could not be looked at.
fn held_entry(session: &str, release: Option<&String>, staying: Option<&str>) -> Value {
    let mut entry = json!({ "session": session });
    if let Some(release) = release {
        entry["heldBy"] = release.as_str().into();
    }
    if let Some(staying) = staying {
        entry["staying"] = staying.into();
    }
    entry
}

fn identifier(text: &str) -> Option<Identifier> {
    let mut id = Identifier::default();
    hex::decode_to_slice(text.replace('-', ""), &mut id).ok()?;
    Some(id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use myterm_server::conversation::Stays;

    /// The Mac app reads the same file in its tests.
    #[test]
    fn what_is_held_is_written_as_the_app_reads_it() -> io::Result<()> {
        let sample: Value = serde_json::from_str(include_str!("../tests/fixtures/restart-held.json"))?;
        let release = "1.9.38".to_owned();
        let same = |digit: &str| {
            let of = |length| digit.repeat(length);
            format!("{}-{}-4{}-8{}-{}", of(8), of(4), of(3), of(3), of(12))
        };
        let written = [
            ("1", Some(&release), Some(Staying::InputUnknown.code())),
            ("2", Some(&release), Some(Staying::ProgramRunning.code())),
            ("3", None, Some("aCodeFromLater")),
            ("4", Some(&release), None),
        ]
        .map(|(digit, release, staying)| held_entry(&same(digit), release, staying));
        assert_eq!(sample["held"], Value::from(written.to_vec()));
        Ok(())
    }

    #[test]
    fn conversations_are_told_of_however_their_host_answers() -> io::Result<()> {
        let request: Request = serde_json::from_str(
            r#"{"conversations":["moved","working","slow","broken"]}"#,
        )?;
        let ask = |one: Option<&str>, _| {
            let (moved, staying) = match one {
                Some("moved") => (vec!["moved".to_owned()], vec![]),
                Some("working") => (
                    vec![],
                    vec![Stays {
                        conversation: "working".into(),
                        held_by: None,
                        staying: Some("working".into()),
                    }],
                ),
                Some("slow") => return Err(io::ErrorKind::TimedOut.into()),
                _ => return Err(io::ErrorKind::Unsupported.into()),
            };
            Ok(Moved { moved, staying })
        };
        let told = tell(&ask, &request);
        assert_eq!(
            Value::from(told),
            json!([
                { "id": "moved" },
                { "id": "working", "staying": "working" },
                { "id": "slow", "staying": "unknown" },
                { "id": "broken", "staying": "unknown" },
            ])
        );
        Ok(())
    }
}
