//! What a person can type at an agent: asking for it without ever making them wait long.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use super::{lock, Command, Host};
use crate::conversation::agent::{Catalogue, CatalogueState};
use crate::conversation::protocol::{self, Failure};
use crate::conversation::{setup, util};

const KEEP: Duration = Duration::from_secs(5 * 60);
/// Long enough that a client asking again after "loading" gets the answer, and short enough
/// that signing in shows soon after.
const KEEP_UNAVAILABLE: Duration = Duration::from_secs(30);
/// Each probe is a process.
const MAX_PROBES: usize = 8;
/// What the cache may hold, however many folders are asked about.
const CACHED_ENTRIES: usize = 32;
const CACHED_BYTES: usize = 4 * 1024 * 1024;

const ENTRY_LIMIT: usize = 1000;
const NAME_LIMIT: usize = 256;
const DESCRIPTION_LIMIT: usize = 2048;
const HINT_LIMIT: usize = 512;
const PATH_LIMIT: usize = 4096;
const ALIAS_LIMIT: usize = 16;
/// Room under the largest joined reply for what wraps the entries.
const REPLY_LIMIT: usize = protocol::MAX_JOINED - 8 * 1024;

#[derive(Clone, PartialEq, Eq, Hash)]
enum Key {
    /// Everything that decides what a fresh process would answer. The environment is kept as
    /// a digest, as it can hold secrets.
    Probe {
        agent: String,
        folder: PathBuf,
        /// What the setup script is told when it says what the profile runs under.
        base_folder: String,
        profile: Option<String>,
        environment: [u8; 32],
    },
    /// A conversation whose agent is running answers for itself.
    Running(String),
}

#[derive(Default)]
struct Slot {
    value: Option<(Instant, Catalogue)>,
    bytes: usize,
    running: bool,
    /// A refresh that found no room, so the next request for this has to make it.
    owed: bool,
    /// Which fetch may fill it, as a forgotten one can still be at work.
    fetch: u64,
}

impl Slot {
    fn fresh(&self) -> bool {
        self.value.as_ref().is_some_and(|(at, catalogue)| {
            at.elapsed()
                < match catalogue.state {
                    CatalogueState::Ready => KEEP,
                    CatalogueState::Unavailable => KEEP_UNAVAILABLE,
                    CatalogueState::Loading => Duration::ZERO,
                }
        })
    }
}

#[derive(Default)]
pub(crate) struct Catalogues {
    slots: Mutex<HashMap<Key, Slot>>,
    done: Condvar,
    fetches: AtomicU64,
}

/// Ends a fetch, also when an adapter panics, so that its key can be asked again.
struct Fetch {
    host: Arc<Host>,
    key: Key,
    number: u64,
    result: Option<Catalogue>,
}

impl Drop for Fetch {
    fn drop(&mut self) {
        let mut slots = lock(&self.host.catalogues.slots);
        if let Some(slot) = slots
            .get_mut(&self.key)
            .filter(|slot| slot.fetch == self.number)
        {
            slot.running = false;
            slot.bytes = self.result.as_ref().map_or(0, size);
            slot.value = self.result.take().map(|result| (Instant::now(), result));
        }
        trim(&mut slots);
        drop(slots);
        self.host.catalogues.done.notify_all();
    }
}

/// The oldest answers go first when the cache is over its budget.
fn trim(slots: &mut HashMap<Key, Slot>) {
    loop {
        let held = slots.values().filter(|slot| !slot.running);
        let (count, bytes) = held.fold((0, 0), |(count, bytes), slot| {
            (count + 1, bytes + slot.bytes)
        });
        if count <= CACHED_ENTRIES && bytes <= CACHED_BYTES {
            return;
        }
        let oldest = slots
            .iter()
            .filter(|(_, slot)| !slot.running)
            .min_by_key(|(_, slot)| slot.value.as_ref().map(|(at, _)| *at))
            .map(|(key, _)| key.clone());
        let Some(oldest) = oldest else {
            return;
        };
        slots.remove(&oldest);
    }
}

/// What an agent is asked about.
struct Subject {
    agent: String,
    /// The folder it would work in.
    folder: PathBuf,
    base_folder: String,
    profile: Option<String>,
    environment: BTreeMap<String, String>,
    /// A profile whose environment only the setup script knows, and has yet to be asked.
    unresolved: Option<String>,
    /// The conversation, when its agent is running.
    running: Option<String>,
}

impl Host {
    /// What one agent listed says nothing about the one that replaces it.
    pub(super) fn forget_catalogue(&self, conversation: &str) {
        lock(&self.catalogues.slots).remove(&Key::Running(conversation.to_owned()));
        self.catalogues.done.notify_all();
    }

    pub(crate) fn catalogue(
        self: &Arc<Self>,
        request: protocol::CatalogueRequest,
    ) -> Result<Value, Failure> {
        let subject = self.subject(&request)?;
        let factory = self
            .agent(&subject.agent)
            .cloned()
            .ok_or_else(|| Failure::invalid("That agent is not known."))?;
        let agent = subject.agent.clone();
        let key = match &subject.running {
            Some(conversation) => Key::Running(conversation.clone()),
            None => Key::Probe {
                agent: agent.clone(),
                folder: subject.folder.clone(),
                base_folder: subject.base_folder.clone(),
                profile: subject.profile.clone(),
                environment: Sha256::digest(json!(subject.environment).to_string()).into(),
            },
        };
        let host = Arc::clone(self);
        let refresh = request.refresh;
        let found = self.fetch(key, refresh, move |refresh| {
            let info = factory.info();
            if !info.available {
                return Catalogue::unavailable(
                    info.problem
                        .unwrap_or_else(|| "That agent is not available.".into()),
                );
            }
            if let Some(running) = subject.running.as_deref() {
                if let Some(found) = host.running_catalogue(running, refresh) {
                    return found;
                }
            }
            let mut environment = subject.environment;
            if let Some(profile) = &subject.unresolved {
                let selected = host.profile_environment(
                    &subject.agent,
                    &subject.base_folder,
                    &subject.folder,
                    profile,
                );
                // Better no list than the default login's passed off as this profile's.
                let Some(selected) = selected else {
                    return Catalogue::unavailable(format!(
                        "The commands for the profile {profile} appear once the conversation \
                         starts."
                    ));
                };
                environment.extend(selected);
            }
            factory.probe_catalogue(&environment, &subject.folder)
        })?;
        Ok(reply(&agent, found.unwrap_or_else(Catalogue::loading)))
    }

    fn subject(&self, request: &protocol::CatalogueRequest) -> Result<Subject, Failure> {
        let subject = match (&request.conversation, &request.agent, &request.base_folder) {
            (Some(conversation), None, None) => {
                let record = lock(&self.core).store.record(conversation)?;
                let running = lock(&self.live)
                    .contains_key(conversation)
                    .then(|| conversation.clone());
                let unresolved = record
                    .needs_setup
                    .then(|| record.summary.profile.clone())
                    .flatten();
                Subject {
                    environment: self.agent_environment(&record),
                    agent: record.summary.agent,
                    folder: record.summary.folder.into(),
                    base_folder: record.summary.base_folder,
                    profile: record.summary.profile,
                    unresolved,
                    running,
                }
            }
            (None, Some(agent), Some(base_folder)) => {
                // As CREATE takes it: the project, where one is picked, is where it works.
                let project = request.project.as_deref().filter(|path| !path.is_empty());
                let profile = request.profile.clone().filter(|name| !name.is_empty());
                let mut environment = self.config.environment.clone();
                if agent == "claude" && profile.is_some() {
                    environment.remove("CLAUDE_CONFIG_DIR");
                }
                Subject {
                    agent: agent.clone(),
                    folder: project.map_or_else(
                        || PathBuf::from(base_folder),
                        |project| Path::new(base_folder).join(project),
                    ),
                    base_folder: base_folder.clone(),
                    unresolved: profile.clone(),
                    profile,
                    environment,
                    running: None,
                }
            }
            _ => {
                return Err(Failure::invalid(
                    "Name a conversation, or an agent and a folder.",
                ))
            }
        };
        if !Path::new(&subject.folder).is_absolute() || !subject.folder.is_dir() {
            return Err(Failure::invalid("That folder does not exist."));
        }
        Ok(subject)
    }

    /// What the setup script says `profile` runs under. Asked through `options`, which must
    /// change nothing; `prepare` is where the environment is otherwise given.
    fn profile_environment(
        &self,
        agent: &str,
        base_folder: &str,
        folder: &Path,
        profile: &str,
    ) -> Option<BTreeMap<String, String>> {
        let script = setup::configured(&self.config).ok().flatten()?;
        let input = json!({
            "agent": agent,
            "baseFolder": base_folder,
            "project": folder,
            "starting": {"profile": profile},
            "allProfiles": true,
        });
        let answer = script
            .run("options", &input, &self.config.environment)
            .ok()?;
        let listed = answer["profiles"]
            .as_array()?
            .iter()
            .find(|listed| listed["id"] == profile)?;
        serde_json::from_value(listed["environment"].clone()).ok()
    }

    /// `None` when its agent stopped before it could be asked.
    fn running_catalogue(self: &Arc<Self>, conversation: &str, refresh: bool) -> Option<Catalogue> {
        let (reply, answer) = mpsc::channel();
        self.command(conversation, Command::Catalogue { refresh, reply })
            .ok()?;
        match answer.recv_timeout(self.config.catalogue_deadline) {
            Ok(found) => found,
            // The conversation is busy. Not cached, so the next request asks again.
            Err(RecvTimeoutError::Timeout) => Some(Catalogue::loading()),
            Err(RecvTimeoutError::Disconnected) => None,
        }
    }

    /// The cached value, or what `work` finds within the wait. `None` while it is still at it.
    fn fetch(
        self: &Arc<Self>,
        key: Key,
        refresh: bool,
        work: impl FnOnce(bool) -> Catalogue + Send + 'static,
    ) -> Result<Option<Catalogue>, Failure> {
        let mut slots = lock(&self.catalogues.slots);
        slots.retain(|_, slot| slot.running || slot.owed || slot.fresh());
        if !slots.get(&key).is_some_and(|slot| slot.running) {
            let refresh = refresh || slots.get(&key).is_some_and(|slot| slot.owed);
            if let Some(slot) = slots.get(&key).filter(|_| !refresh) {
                return Ok(slot.value.as_ref().map(|(_, value)| value.clone()));
            }
            if slots.values().filter(|slot| slot.running).count() >= MAX_PROBES {
                if refresh {
                    // What was held is what the person asked to have replaced.
                    let owed = Slot {
                        owed: true,
                        ..Slot::default()
                    };
                    slots.insert(key, owed);
                    trim(&mut slots);
                }
                return Ok(None);
            }
            let number = self.catalogues.fetches.fetch_add(1, Ordering::Relaxed);
            slots.insert(
                key.clone(),
                Slot {
                    fetch: number,
                    running: true,
                    ..Slot::default()
                },
            );
            let fetch = Fetch {
                host: Arc::clone(self),
                key: key.clone(),
                number,
                result: None,
            };
            // Dropping the guard of a thread that never started needs the lock.
            drop(slots);
            thread::Builder::new()
                .name("conversation-catalogue".into())
                .spawn(move || {
                    // Moved whole, so that its drop runs here.
                    let mut fetch = fetch;
                    fetch.result = Some(capped(work(refresh)));
                })
                .map_err(|_| Failure::internal("The commands could not be asked for."))?;
            slots = lock(&self.catalogues.slots);
        }
        let (slots, _) = self
            .catalogues
            .done
            .wait_timeout_while(slots, self.config.catalogue_wait, |slots| {
                slots.get(&key).is_some_and(|slot| slot.running)
            })
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        Ok(slots
            .get(&key)
            .and_then(|slot| slot.value.as_ref())
            .map(|(_, value)| value.clone()))
    }
}

/// Holds what an agent says to the sizes a client is promised, keeping how many there were.
fn capped(mut catalogue: Catalogue) -> Catalogue {
    catalogue
        .entries
        .retain(|entry| !entry.name.is_empty() && entry.name.len() <= NAME_LIMIT);
    catalogue
        .entries
        .sort_by(|one, other| (&one.name, &one.trigger).cmp(&(&other.name, &other.trigger)));
    catalogue.total = catalogue.entries.len();
    catalogue.entries.truncate(ENTRY_LIMIT);
    let cut = |text: &mut Option<String>, limit| {
        if let Some(text) = text {
            text.truncate(util::prefix(text, limit).len());
        }
    };
    for entry in &mut catalogue.entries {
        cut(&mut entry.description, DESCRIPTION_LIMIT);
        cut(&mut entry.argument_hint, HINT_LIMIT);
        entry.aliases.retain(|alias| alias.len() <= NAME_LIMIT);
        entry.aliases.truncate(ALIAS_LIMIT);
        entry.path = entry.path.take().filter(|path| path.len() <= PATH_LIMIT);
    }
    // A thousand long descriptions are more than one reply holds. Shorter ones beat fewer.
    for limit in [512, 160] {
        if size(&catalogue) <= REPLY_LIMIT {
            return catalogue;
        }
        for entry in &mut catalogue.entries {
            cut(&mut entry.description, limit);
        }
    }
    while size(&catalogue) > REPLY_LIMIT && !catalogue.entries.is_empty() {
        catalogue.entries.truncate(catalogue.entries.len() * 9 / 10);
    }
    catalogue
}

fn size(catalogue: &Catalogue) -> usize {
    serde_json::to_vec(&catalogue.entries).map_or(0, |bytes| bytes.len())
}

fn reply(agent: &str, catalogue: Catalogue) -> Value {
    // Counts and states only: descriptions are the person's own files.
    log_error!(
        "Catalogue for {agent}: {} entries, {:?}.",
        catalogue.entries.len(),
        catalogue.state
    );
    let mut reply = json!(catalogue);
    reply["agent"] = agent.into();
    reply
}
