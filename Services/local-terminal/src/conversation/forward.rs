//! Passing one client's requests on to the older hosts that still have the conversations they are
//! about, and the answers and events back.

use serde_json::{json, Value};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use super::connection::Connection;
use super::events::{Author, Image};
use super::host::older::{Older, Place};
use super::images;
use super::link::Link;
use super::protocol::{self, kind, ErrorCode, Failure, LEAVING};
use super::store::{forwarded_client, Request, Rewritten};
use super::util::lock;
use crate::update_journal::{Update, SETTLE_LIMIT, UNFINISHED};

/// How long a request is kept while an older host cannot be reached. It may just have ended, and
/// what it had is then served from here.
const REACH: Duration = Duration::from_secs(30);
const RETRY: Duration = Duration::from_millis(100);

/// A request that an older host has not answered yet.
#[derive(Clone)]
struct Pending {
    id: String,
    frame: u8,
    conversation: String,
    /// As the client sent it.
    value: Value,
}

impl Pending {
    /// Whether it may be asked again when nobody knows if it was carried out. Messages, answers and
    /// new conversations carry an id that is honoured once, and the others only read.
    fn can_repeat(&self) -> bool {
        matches!(
            self.frame,
            kind::CREATE
                | kind::SEND
                | kind::ANSWER
                | kind::SUBSCRIBE
                | kind::UNSUBSCRIBE
                | kind::HISTORY
                | kind::ITEM_DETAIL
                | kind::CATALOGUE
        )
    }
}

struct Leg {
    older: Arc<Older>,
    link: Link,
    pending: Arc<Mutex<Vec<Pending>>>,
}

/// One client's connections to older hosts. `None` once the client has gone.
pub(super) struct Legs(Mutex<Option<Vec<Arc<Leg>>>>);

impl Default for Legs {
    fn default() -> Self {
        Self(Mutex::new(Some(Vec::new())))
    }
}

impl Legs {
    pub fn close(&self) {
        // Dropping a leg closes its link, which ends its thread.
        drop(lock(&self.0).take());
    }
}

/// What came of trying to pass a request on.
enum Passed {
    Done,
    Unreachable,
}

/// The conversation that a request is about, for the kinds that whoever has it must answer.
fn subject(frame: u8, value: &Value) -> Option<&str> {
    let routed = (kind::SUBSCRIBE..=kind::ARCHIVE).contains(&frame)
        || (kind::UNSUBSCRIBE..=kind::STEER).contains(&frame);
    routed.then(|| value["conversation"].as_str()).flatten()
}

impl Connection {
    /// Carries a request out here, or has the older host that has the conversation do it.
    pub(super) fn dispatch(&self, frame: u8, request: &str, value: Value) -> Result<(), Failure> {
        let Some(author) = self.client.clone() else {
            return Err(Failure::invalid("Say hello first."));
        };
        let accepted = super::connection::accepted(&author, frame, request, &value);
        let Some(conversation) = subject(frame, &value).map(str::to_owned) else {
            return self.handle(frame, request, value, author, accepted);
        };
        if frame == kind::SEND {
            self.move_for_images(&conversation, &accepted, &value)?;
        }
        let since = Instant::now();
        loop {
            let Some(older) = self.host.enter(&conversation)? else {
                return self.handle(frame, request, value, author, accepted);
            };
            let pending = Pending {
                id: request.to_owned(),
                frame,
                conversation: conversation.clone(),
                value: value.clone(),
            };
            let passed = self.pass_on(&older, pending, &author, &accepted);
            if matches!(passed, Ok(Passed::Done)) {
                return Ok(());
            }
            self.host
                .answered(&mut lock(&self.host.core), &conversation);
            passed?;
            // Its host has gone, and only an update that is accepted lets this one take it.
            if self.host.awaits_update(&older) {
                if since.elapsed() >= SETTLE_LIMIT {
                    return Err(Failure::new(ErrorCode::Busy, UNFINISHED));
                }
            } else if since.elapsed() >= REACH {
                return Err(Failure::new(
                    ErrorCode::Busy,
                    "The server that has this conversation does not answer. Try again shortly.",
                ));
            }
            thread::sleep(RETRY);
        }
    }

    /// Creates a conversation where it is kept whatever becomes of an update: the earlier release
    /// does not look in this log, so while the updater can still go back, that release's host
    /// creates it.
    pub(super) fn create(
        &self,
        request: &str,
        value: Value,
        create: protocol::Create,
        author: Author,
        accepted: Request,
    ) -> Result<(), Failure> {
        let connection = self.clone();
        let pending = Pending {
            id: request.to_owned(),
            frame: kind::CREATE,
            conversation: String::new(),
            value,
        };
        self.in_background_unless_passed(request, move |host| {
            let deadline = Instant::now() + SETTLE_LIMIT;
            // A repeat waits until it is known where the first one went.
            let _claim = host.claim(&accepted)?;
            loop {
                // Before looking for an answer: what a host that has gone did is then all there.
                let place = host.place_for_create(&accepted)?;
                if let Some(result) = host.created_before(&accepted)? {
                    return Ok(Some(result));
                }
                let here = match place {
                    Place::Here => true,
                    Place::With(older) => {
                        let pending = pending.clone();
                        lock(&host.core).store.pass_create(&accepted)?;
                        let passed = connection.pass_on(&older, pending, &author, &accepted)?;
                        if matches!(passed, Passed::Done) {
                            return Ok(None);
                        }
                        false
                    }
                    // Nobody can go back by a record that cannot be read.
                    Place::Unsettled(update) => {
                        update == Update::Unreadable && Instant::now() >= deadline
                    }
                };
                if here {
                    return host.create_new(accepted, create).map(Some);
                }
                if Instant::now() >= deadline || host.is_stopping() {
                    return Err(Failure::new(ErrorCode::Busy, UNFINISHED));
                }
                thread::sleep(RETRY);
            }
        })
    }

    /// A release from before the second log takes images only from a program on this computer that
    /// speaks for itself. An idle conversation is taken over first, so that they arrive as images.
    fn move_for_images(
        &self,
        conversation: &str,
        accepted: &Request,
        value: &Value,
    ) -> Result<(), Failure> {
        let images = sent_images(value)?;
        let needs = !images.is_empty()
            && self
                .host
                .older_with(conversation)
                .is_some_and(|older| !older.takes_images());
        if !needs || self.rewritten(accepted)?.is_some() {
            return Ok(());
        }
        self.may_send(&images)?;
        images::check(&images)?;
        match self.host.take(conversation, true) {
            Err(failure) if failure.code != ErrorCode::Busy => {
                log_error!("Conversation {conversation} did not move: {}", failure.message);
                Ok(())
            }
            // One that is working gets them as text.
            _ => Ok(()),
        }
    }

    fn rewritten(&self, accepted: &Request) -> Result<Option<Rewritten>, Failure> {
        let found = lock(&self.host.core)
            .store
            .rewritten(&accepted.client, &accepted.id)?;
        match found {
            Some(found) if found.fingerprint != accepted.fingerprint => Err(Failure::invalid(
                "That request id was already used for something else.",
            )),
            found => Ok(found),
        }
    }

    /// The message with its images as lines at its end, which every agent can read. What it was is
    /// on the disk first, so that the images are images again once the conversation has moved.
    fn as_text(&self, accepted: &Request, value: &Value) -> Result<Value, Failure> {
        let images = sent_images(value)?;
        let rewritten = match self.rewritten(accepted)? {
            Some(rewritten) => rewritten,
            None => {
                let text = value["text"].as_str().unwrap_or_default().to_owned();
                let images = self.keep(images)?;
                let rewritten = Rewritten {
                    fingerprint: accepted.fingerprint.clone(),
                    sent: with_lines(&text, &images),
                    text,
                    images,
                };
                lock(&self.host.core).store.rewrite(
                    &accepted.client,
                    &accepted.id,
                    &rewritten,
                )?;
                rewritten
            }
        };
        let mut value = value.clone();
        value["text"] = rewritten.sent.into();
        value["images"] = json!([]);
        Ok(value)
    }

    /// Puts images where the server keeps them for as long as a conversation names them. A path
    /// that a program on this computer gave may be of a file it is about to remove.
    fn keep(&self, images: Vec<Image>) -> Result<Vec<Image>, Failure> {
        let Some(folder) = &self.host.config.uploads_directory else {
            return Ok(images);
        };
        images
            .into_iter()
            .map(|image| match self.host.was_uploaded(&image.path) {
                true => Ok(image),
                false => images::keep(&image, folder),
            })
            .collect()
    }

    fn pass_on(
        &self,
        older: &Arc<Older>,
        pending: Pending,
        author: &Author,
        accepted: &Request,
    ) -> Result<Passed, Failure> {
        let Pending { frame, id, .. } = &pending;
        let (frame, id) = (*frame, id.clone());
        let mut body = pending.value.clone();
        if frame == kind::SEND && !older.takes_images() && !sent_images(&body)?.is_empty() {
            body = self.as_text(accepted, &body)?;
        } else if matches!(frame, kind::SEND | kind::ANSWER) {
            if let Some(result) = older.replay(accepted)? {
                self.outbox.reply(&id, Ok(result));
                self.host
                    .answered(&mut lock(&self.host.core), &pending.conversation);
                return Ok(Passed::Done);
            }
        }
        if frame == kind::ARCHIVE && !older.takes_images() {
            // A person's. An earlier one of ours that may still be on its way is none any more.
            lock(&self.host.core).store.withdraw(&pending.conversation)?;
        }
        if body.to_string().len() > protocol::MAX_PAYLOAD {
            return Err(Failure::invalid("The message is too long."));
        }
        let leg = match self.leg(older, author) {
            Ok(Some(leg)) => leg,
            Ok(None) => return Ok(Passed::Done),
            Err(_) => return Ok(Passed::Unreachable),
        };
        lock(&leg.pending).push(pending);
        if leg.link.send(frame, &body).is_ok() && leg.link.is_open() {
            return Ok(Passed::Done);
        }
        let mut waiting = lock(&leg.pending);
        // Whoever takes it out of here sees to it: this, or the thread that saw the link close.
        let Some(position) = waiting.iter().position(|pending| pending.id == id) else {
            return Ok(Passed::Done);
        };
        waiting.remove(position);
        Ok(Passed::Unreachable)
    }

    /// The link to an older host that speaks for this client. `None` if the client has gone.
    fn leg(&self, older: &Arc<Older>, author: &Author) -> std::io::Result<Option<Arc<Leg>>> {
        let mut legs = lock(&self.legs.0);
        let Some(legs) = legs.as_mut() else {
            return Ok(None);
        };
        legs.retain(|leg| leg.link.is_open());
        if let Some(leg) = legs.iter().find(|leg| Arc::ptr_eq(&leg.older, older)) {
            return Ok(Some(Arc::clone(leg)));
        }
        let socket = older.socket().ok_or(std::io::ErrorKind::NotFound)?;
        let client = match older.shared {
            Some(_) => author.client_id.clone(),
            None => forwarded_client(&author.client_id),
        };
        let pending: Arc<Mutex<Vec<Pending>>> = Arc::default();
        let (heard, waiting, from) = (self.clone(), Arc::clone(&pending), Arc::clone(older));
        let (closed, left, gone) = (self.clone(), Arc::clone(&pending), Arc::clone(older));
        let link = Link::open(
            &socket,
            &*self.host.config.authenticate_host,
            json!({
                "clientId": client, "name": author.name, "kind": author.kind,
                "router": true, "local": self.is_local(),
            }),
            move |frame, body| heard.hear(&from, &waiting, frame, body),
            move || closed.lose(&gone, &left),
        )?;
        let leg = Arc::new(Leg {
            older: Arc::clone(older),
            link,
            pending,
        });
        legs.push(Arc::clone(&leg));
        Ok(Some(leg))
    }

    fn hear(&self, older: &Arc<Older>, waiting: &Mutex<Vec<Pending>>, frame: u8, body: Value) {
        let id = body["id"].as_str().unwrap_or_default();
        if id.is_empty() {
            if let Some(conversation) = body["conversation"].as_str() {
                lock(&self.host.core).relay_event(self.id, older, conversation, frame, &body);
            }
            return;
        }
        let pending = {
            let mut waiting = lock(waiting);
            let position = waiting.iter().position(|pending| pending.id == id);
            position.map(|position| waiting.remove(position))
        };
        let Some(pending) = pending else {
            return;
        };
        // It did nothing with the request, and another host will have the conversation shortly.
        let leaving = frame == kind::ERROR && body["message"] == LEAVING;
        let encoded = {
            let mut core = lock(&self.host.core);
            self.host.answered(&mut core, &pending.conversation);
            let mut moved = false;
            if frame == kind::OK {
                let result = &body["result"];
                if pending.frame == kind::CREATE {
                    // Before the client knows of it, because what it asks next has to find it.
                    match serde_json::from_value(result["summary"].clone()) {
                        Ok(summary) => core.hear_of(older, summary),
                        Err(error) => log_error!("Could not list a new conversation: {error}"),
                    }
                }
                let last = match result["live"].as_bool() {
                    Some(true) => result["events"]
                        .as_array()
                        .and_then(|events| events.last())
                        .map_or(&pending.value["after"], |event| &event["seq"])
                        .as_u64(),
                    _ => None,
                };
                match pending.frame {
                    // What it would say from now on is not listened to any more.
                    kind::SUBSCRIBE => {
                        moved = !core.follow(self.id, older, &pending.conversation, last);
                    }
                    kind::UNSUBSCRIBE => core.unfollow(self.id, &pending.conversation),
                    _ => {}
                }
            }
            if !moved && !leaving {
                let encoded = protocol::encode(frame, &body);
                if let Ok(frames) = &encoded {
                    // Under the lock, so that the events after a page come after it.
                    self.outbox.push(frames.clone());
                }
                Some(encoded)
            } else {
                None
            }
        };
        match encoded {
            Some(Ok(_)) => {}
            Some(Err(failure)) => self.refuse(&pending.id, failure),
            None => {
                // On its own thread, because this one has to see the older host close the link.
                let connection = self.clone();
                let id = pending.id.clone();
                let spawned = thread::Builder::new()
                    .name("conversation-retry".into())
                    .spawn(move || connection.repeat(pending));
                if spawned.is_err() {
                    self.refuse(&id, Failure::new(ErrorCode::Busy, LEAVING));
                }
            }
        }
    }

    /// Sees to what an older host left unanswered.
    fn lose(&self, older: &Arc<Older>, waiting: &Mutex<Vec<Pending>>) {
        let left = std::mem::take(&mut *lock(waiting));
        {
            let mut core = lock(&self.host.core);
            for pending in &left {
                self.host.answered(&mut core, &pending.conversation);
            }
            core.lose_track(self.id, older);
        }
        for pending in left {
            if lock(&self.legs.0).is_none() {
                return;
            }
            if pending.can_repeat() {
                self.repeat(pending);
            } else {
                let failure = Failure::internal(
                    "The server stopped before it answered. Check whether it was done.",
                );
                self.refuse(&pending.id, failure);
            }
        }
    }

    fn repeat(&self, pending: Pending) {
        if let Err(failure) = self.dispatch(pending.frame, &pending.id, pending.value) {
            self.refuse(&pending.id, failure);
        }
    }
}

fn sent_images(value: &Value) -> Result<Vec<Image>, Failure> {
    match &value["images"] {
        Value::Null => Ok(Vec::new()),
        images => serde_json::from_value(images.clone())
            .map_err(|_| Failure::invalid("The request is incomplete.")),
    }
}

/// The same lines that clients put at the end of a message for files.
fn with_lines(text: &str, images: &[Image]) -> String {
    let mut lines = text.to_owned();
    let has_files = text.lines().next_back().is_some_and(|line| {
        line.starts_with("[File ") && line.contains("] is /")
    });
    for (index, image) in images.iter().enumerate() {
        lines.push_str(if index == 0 && !has_files { "\n\n" } else { "\n" });
        lines.push_str(&format!("[{}] is {}", image.name, image.path));
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn images_become_lines_after_any_file_lines() {
        let images = [1, 2].map(|number| Image {
            name: format!("Image {number}"),
            path: format!("/u/{number}.png"),
        });
        assert_eq!(
            with_lines("Look", &images),
            "Look\n\n[Image 1] is /u/1.png\n[Image 2] is /u/2.png"
        );
        assert_eq!(
            with_lines("Look\n\n[File 1] is /u/a.txt", &images[..1]),
            "Look\n\n[File 1] is /u/a.txt\n[Image 1] is /u/1.png"
        );
    }

    #[test]
    fn only_requests_about_a_conversation_go_to_whoever_has_it() {
        let value = json!({"conversation": "c"});
        for frame in [kind::SUBSCRIBE, kind::SEND, kind::ARCHIVE, kind::STEER, kind::CATALOGUE] {
            assert_eq!(subject(frame, &value), Some("c"));
        }
        for frame in [kind::LIST, kind::CREATE, kind::OPTIONS, kind::FOLDERS, kind::MOVE] {
            assert_eq!(subject(frame, &value), None);
        }
        assert_eq!(subject(kind::CATALOGUE, &json!({"agent": "claude"})), None);
    }
}
