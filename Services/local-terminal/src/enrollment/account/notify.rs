//! Telling the account's other servers about new and removed devices, and giving them a rotated
//! layout key. The server that holds the authority leaves messages in each server's relay inbox,
//! sealed to that server's own directory key so that neither the relay nor a removed device can
//! read them.
//!
//! What each server is owed is whatever the account has and that server has not yet read. A
//! change needs no note of its own to be delivered, so nothing is lost by stopping between making
//! it and sending it. `outbox.json` keeps the messages not yet read, so that a retry sends the
//! same ones again instead of adding copies to an inbox.

use super::devices::members;
use super::enroll::{random_bytes, Server};
use super::relay::{http, Endpoint, Refusal};
use super::{try_lock, Failure, Record, Result};
use crate::enrollment::command::{provisioned_authority, saved_server};
use crate::enrollment::directory_possession::{self, DirectoryAgreementKey};
use crate::enrollment::relay_access::selected_location_receipt;
use crate::enrollment::statements::{decode, Statement};
use crate::enrollment::storage::{read_json, replace_json, signing_key};
use crate::enrollment::{
    relay_peers, Error, MembershipEvent, MembershipOperation, RelayLocation, Signed,
};
use crate::layout_key::LayoutKey;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::SigningKey;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::io;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const INFO: &[u8] = b"myterm-server-inbox-v1";
const OUTBOX: &str = "outbox.json";
/// Leaves room under the relay's 8 KiB for the encapsulated key and tag.
const MAX_PLAINTEXT: usize = 8 * 1024 - 128;
const LIFETIME_MILLIS: i64 = 6 * 24 * 60 * 60 * 1000;
/// A message this close to expiring unread is given up on and sent afresh.
const EXPIRY_MARGIN_MILLIS: i64 = 60 * 60 * 1000;
/// The relay holds 64 unread messages from one server, across all the others.
const MESSAGES_PER_SEND: usize = 16;
const SENDS_UNREAD: usize = 4;
const FIRST_DELAY_MILLIS: i64 = 5_000;
const LONGEST_DELAY_MILLIS: i64 = 5 * 60 * 1000;

/// Signed by the authority: an inbox takes messages from any endpoint of the account, and a key
/// from anyone else must not replace the server's own.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct KeyGrant {
    account: String,
    key: LayoutKey,
    previous: Vec<LayoutKey>,
}

impl Statement for KeyGrant {
    const PURPOSE: &'static str = "server-layout-key";
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
enum Message {
    Events(Vec<Signed>),
    LayoutKey(Signed),
}

/// How far into the account's history and layout keys something reaches.
#[derive(Clone, Copy, Default, Serialize, Deserialize)]
struct Position {
    sequence: i64,
    generation: u32,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Envelope {
    operation_id: String,
    ciphertext: String,
}

/// Messages sent together, and what a server has once it has read them all.
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Sent {
    through: Position,
    expires_at: i64,
    unread: Vec<Envelope>,
}

#[derive(Default, Serialize, Deserialize)]
struct Target {
    read: Position,
    sent: Vec<Sent>,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct Outbox {
    targets: BTreeMap<String, Target>,
    /// The device being removed, until the layout key it knows has been replaced.
    rotation_owed: Option<String>,
    retry_at: i64,
    delay: i64,
}

impl Outbox {
    fn load(account: &Path) -> Result<Self> {
        match read_json(&account.join(OUTBOX), 4 * 1024 * 1024) {
            Ok(outbox) => Ok(outbox),
            Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(error) => Err(error.into()),
        }
    }

    fn save(&self, account: &Path) -> Result<()> {
        Ok(replace_json(&account.join(OUTBOX), self)?)
    }
}

fn now_millis() -> Result<i64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|elapsed| i64::try_from(elapsed.as_millis()).ok())
        .ok_or_else(|| Failure::new("The clock could not be read."))
}

/// Recorded before a removal, so that stopping halfway still replaces the key.
pub(super) fn owe_rotation(account: &Path, removing: &str) -> Result<()> {
    let mut outbox = Outbox::load(account)?;
    outbox.rotation_owed = Some(removing.to_owned());
    outbox.save(account)
}

pub(super) fn rotate_layout_key(account: &Path) -> Result<LayoutKey> {
    let key = crate::layout_key::rotate(account)?;
    let mut outbox = Outbox::load(account)?;
    outbox.rotation_owed = None;
    outbox.save(account)?;
    Ok(key)
}

/// Best effort: whatever does not get through stays owed and the running server retries it.
pub(super) fn tell_other_servers(account: &Path, server: &Server) {
    if let Err(failure) = deliver_owed(account, server) {
        log_error!("Other servers have not been told about this change yet: {failure}");
    }
}

/// The other servers that have a directory key to seal to.
fn targets(server: &Server, events: &[Signed]) -> Result<Vec<(String, [u8; 65])>> {
    let own = server.enrollment.server.id()?;
    let mut keys = HashMap::new();
    for signed in events {
        if let MembershipOperation::RegisterDirectoryKey(registration) =
            signed.read::<MembershipEvent>()?.change
        {
            keys.insert(registration.endpoint.id()?, registration.agreement_key);
        }
    }
    let mut targets = Vec::new();
    for member in members(&server.authority)? {
        if member.server_name.is_none() || member.id == own {
            continue;
        }
        match keys.get(&member.id) {
            Some(key) => targets.push((member.id, decode::<65>(key)?)),
            None => log_error!("A server has no directory key, so it cannot be told about changes."),
        }
    }
    Ok(targets)
}

fn sign_grant(
    authority: &SigningKey,
    anchor: &str,
    key: LayoutKey,
    previous: Vec<LayoutKey>,
) -> Result<Signed> {
    Ok(Signed::sign(authority, &KeyGrant { account: anchor.to_owned(), key, previous })?)
}

/// Sends every server what it has not read. Returns whether any is still owed something.
fn deliver_owed(account: &Path, server: &Server) -> Result<bool> {
    let events = server.events(0, i64::MAX)?;
    let key = crate::layout_key::load(account)?;
    let head = Position {
        sequence: match events.last() {
            Some(signed) => signed.read::<MembershipEvent>()?.sequence,
            None => 0,
        },
        generation: key.as_ref().map_or(0, |key| key.generation),
    };
    let grant = match key {
        Some(key) => {
            let authority = signing_key(
                &server.record.authority_directory()?.join("authority-signing.key"),
                false,
            )?;
            let previous = crate::layout_key::previous(account)?;
            Some(sign_grant(&authority, &server.record.anchor, key, previous)?)
        }
        None => None,
    };
    let targets = targets(server, &events)?;
    let mut outbox = Outbox::load(account)?;
    outbox
        .targets
        .retain(|id, _| targets.iter().any(|(target, _)| target == id));
    let client = http()?;
    let endpoint = Endpoint { client: &client, location: &server.location, key: &server.signer };
    let own = endpoint.id()?;
    let now = now_millis()?;
    let mut failed = None;
    for (id, agreement_key) in &targets {
        let target = outbox.targets.entry(id.clone()).or_default();
        // One that is about to expire unread takes the ones sent after it with it, so that the
        // same history goes again from there.
        if let Some(expiring) = target
            .sent
            .iter()
            .position(|sent| sent.expires_at - EXPIRY_MARGIN_MILLIS <= now)
        {
            target.sent.truncate(expiring);
        }
        let last = target.sent.last().map_or(target.read, |sent| sent.through);
        let owed = head.sequence > last.sequence || head.generation > last.generation;
        if owed && target.sent.len() < SENDS_UNREAD {
            let mut messages = Vec::new();
            if let Some(grant) = grant.as_ref().filter(|_| head.generation > last.generation) {
                messages.push(encode(&Message::LayoutKey(grant.clone()))?);
            }
            let mut through = Position { sequence: last.sequence, generation: head.generation };
            for (message, sequence) in chunks(&events, last.sequence)? {
                if messages.len() == MESSAGES_PER_SEND {
                    break;
                }
                messages.push(message);
                through.sequence = sequence;
            }
            let unread = messages
                .iter()
                .map(|message| {
                    let sealed = seal(agreement_key, &server.record.anchor, id, message)?;
                    Ok(Envelope {
                        operation_id: URL_SAFE_NO_PAD.encode(random_bytes::<16>()),
                        ciphertext: URL_SAFE_NO_PAD.encode(sealed),
                    })
                })
                .collect::<Result<Vec<_>>>()?;
            target.sent.push(Sent { through, expires_at: now + LIFETIME_MILLIS, unread });
        }
        // Saved before sending, so a retry repeats these exact messages.
        outbox.save(account)?;
        let target = outbox.targets.entry(id.clone()).or_default();
        // Sending an unread message again leaves the one copy; the relay says when it was read.
        'sends: for sent in &mut target.sent {
            let mut unread = Vec::new();
            for (index, envelope) in sent.unread.iter().enumerate() {
                let body = serde_json::json!({
                    "endpointId": own,
                    "operationId": envelope.operation_id,
                    "targetEndpointId": id,
                    "expiresAt": sent.expires_at,
                    "ciphertext": envelope.ciphertext,
                });
                match endpoint.act::<serde_json::Value>("inbox-enqueue", &body, None)? {
                    Ok(_) => unread.push(envelope.clone()),
                    Err(Refusal::Acknowledged) => {}
                    // A full inbox or an unreachable relay: the rest waits, in order. Other
                    // servers are still tried.
                    Err(refusal) => {
                        failed = Some(refusal);
                        unread.extend_from_slice(&sent.unread[index..]);
                        sent.unread = unread;
                        break 'sends;
                    }
                }
            }
            sent.unread = unread;
        }
        while target.sent.first().is_some_and(|sent| sent.unread.is_empty()) {
            target.read = target.sent.remove(0).through;
        }
    }
    let owing = outbox.targets.values().any(|target| {
        target.read.sequence < head.sequence || target.read.generation < head.generation
    });
    outbox.delay = match owing {
        true => (outbox.delay * 2).clamp(FIRST_DELAY_MILLIS, LONGEST_DELAY_MILLIS),
        false => 0,
    };
    outbox.retry_at = now + outbox.delay;
    outbox.save(account)?;
    match failed {
        Some(refusal) => Err(refusal.into()),
        None => Ok(owing),
    }
}

/// The first call of a process is made as its relay link comes up, and does not wait out a delay
/// recorded earlier.
static STARTED: AtomicBool = AtomicBool::new(false);

/// Delivers what is owed, if this server holds the authority and a retry is due. A change made by
/// the Mac app is picked up here too. Returns whether this server's own pins or key changed.
fn retry_owed(account: &Path) -> Result<bool> {
    let Some(record) = Record::find(account)? else {
        return Ok(false);
    };
    if record.authority_directory.is_none() {
        return Ok(false);
    }
    // A command holding the folder delivers for itself.
    let Some(_lock) = try_lock(account)? else {
        return Ok(false);
    };
    let first = !STARTED.swap(true, Ordering::Relaxed);
    let outbox = Outbox::load(account)?;
    if !first && outbox.retry_at > now_millis()? {
        return Ok(false);
    }
    let mut server = Server::open(account)?;
    let mut changed = false;
    // The Mac app changes the account without telling this server's own copy.
    let head = server.events(0, i64::MAX)?.len();
    let installed = relay_peers::installed_checkpoint(&record.server_directory, &server.enrollment)?;
    if i64::try_from(head).map_err(|_| Error::InvalidArtifact)? > installed.sequence {
        server.publish_membership()?;
        server.sync_local_membership()?;
        changed = true;
    }
    if let Some(removing) = &outbox.rotation_owed {
        // Only if the removal got as far as the authority.
        if members(&server.authority)?.iter().all(|member| &member.id != removing) {
            server.publish_membership()?;
            server.sync_local_membership()?;
            rotate_layout_key(account)?;
            changed = true;
        }
    }
    deliver_owed(account, &server)?;
    Ok(changed)
}

fn encode(message: &Message) -> Result<Vec<u8>> {
    serde_json::to_vec(message).map_err(|_| Failure::new("The history could not be encoded."))
}

/// The events after `sequence` as messages, each with the last sequence number it carries.
fn chunks(events: &[Signed], sequence: i64) -> Result<Vec<(Vec<u8>, i64)>> {
    let mut chunks = Vec::new();
    let mut batch = Vec::new();
    let (mut size, mut last) = (0, sequence);
    for signed in events {
        let number = signed.read::<MembershipEvent>()?.sequence;
        if number <= sequence {
            continue;
        }
        let length = serde_json::to_vec(signed)
            .map_err(|_| Failure::new("The history could not be encoded."))?
            .len()
            + 1;
        if length > MAX_PLAINTEXT - 64 {
            return Err(Failure::new("A membership record is too large to send."));
        }
        if size + length > MAX_PLAINTEXT - 64 {
            chunks.push((encode(&Message::Events(std::mem::take(&mut batch)))?, last));
            size = 0;
        }
        size += length;
        last = number;
        batch.push(signed.clone());
    }
    if !batch.is_empty() {
        chunks.push((encode(&Message::Events(batch))?, last));
    }
    Ok(chunks)
}

fn associated(anchor: &str, target: &str) -> Vec<u8> {
    format!("{anchor}\n{target}").into_bytes()
}

fn seal(recipient: &[u8; 65], anchor: &str, target: &str, plaintext: &[u8]) -> Result<Vec<u8>> {
    Ok(directory_possession::seal(recipient, INFO, &associated(anchor, target), plaintext)?)
}

fn open(key: &DirectoryAgreementKey, anchor: &str, target: &str, sealed: &[u8]) -> Option<Message> {
    let plaintext = key.open(INFO, &associated(anchor, target), sealed).ok()?;
    serde_json::from_slice(&plaintext).ok()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Operation {
    operation_id: String,
    issuer_endpoint_id: String,
    ciphertext: String,
}

#[derive(Deserialize)]
struct Page {
    operations: Vec<Operation>,
    next: Option<String>,
}

/// What a batch of messages adds up to: every event, and the newest key the authority signed.
struct Inbox {
    events: Vec<Signed>,
    key: Option<LayoutKey>,
    previous: Vec<LayoutKey>,
}

impl Inbox {
    /// Returns the sequence number the message needs this server to reach before it is done with.
    fn take(
        &mut self,
        message: Message,
        authority: &ed25519_dalek::VerifyingKey,
        anchor: &str,
    ) -> Result<i64> {
        match message {
            Message::Events(events) => {
                // Any device of the account can put a message here, and one that is not the
                // authority's must not take the others down with it.
                let mut last = 0;
                for signed in &events {
                    match signed.verify::<MembershipEvent>(authority) {
                        Ok(event) if event.account == anchor => last = last.max(event.sequence),
                        _ => {
                            log_error!("Discarded a history the account authority did not sign.");
                            return Ok(0);
                        }
                    }
                }
                self.events.extend(events);
                return Ok(last);
            }
            Message::LayoutKey(grant) => match grant.verify::<KeyGrant>(authority) {
                Ok(grant) if grant.account == anchor => {
                    if self.key.as_ref().is_none_or(|key| grant.key.generation > key.generation) {
                        self.key = Some(grant.key);
                        self.previous = grant.previous;
                    }
                }
                _ => log_error!("Discarded a layout key the account authority did not sign."),
            },
        }
        Ok(0)
    }
}

/// Sends the other servers what they are owed, then reads this server's inbox and applies what
/// the authority's server passed on. Returns whether the approved devices or the layout key
/// changed. It blocks on the network, so callers run it on
/// a thread that may.
pub fn pull_membership(relay_state: &Path) -> Result<bool> {
    let changed = pull(relay_state)?;
    if let Some(account) = relay_state.parent() {
        keep_listed(account, changed);
    }
    Ok(changed)
}

/// How long an entry, once seen to be right, is taken to still be.
const LISTED_FOR: Duration = Duration::from_secs(10 * 60);

/// Looks at this server's entry when the server starts, after anything about the account changed,
/// and now and then in case another writer lost it. A failure is tried again at the next pull.
fn keep_listed(account: &Path, changed: bool) {
    static SEEN: Mutex<Option<Instant>> = Mutex::new(None);
    let Ok(mut seen) = SEEN.lock() else {
        return;
    };
    if !changed && seen.is_some_and(|seen| seen.elapsed() < LISTED_FOR) {
        return;
    }
    match super::layout::publish(account) {
        Ok(_) => *seen = Some(Instant::now()),
        Err(failure) => log_error!("Could not keep this server in the account's server list: {failure}"),
    }
}

fn pull(relay_state: &Path) -> Result<bool> {
    let account = relay_state
        .parent()
        .ok_or_else(|| Failure::new("The relay state folder has no account folder."))?;
    // A failure to send must not stop this server hearing from the others.
    let rotated = retry_owed(account).unwrap_or_else(|failure| {
        log_error!("Other servers are still owed an account change: {failure}");
        false
    });
    let (_, enrollment, _) = saved_server(relay_state)?;
    let authority = provisioned_authority(relay_state, &enrollment.account)?;
    let Some(receipt) = selected_location_receipt(relay_state, &enrollment, &authority)? else {
        return Ok(rotated);
    };
    let location = RelayLocation::verify(&receipt, &enrollment.account, &authority)?;
    let signer = signing_key(&relay_state.join("server-signing.key"), false)?;
    let client = http()?;
    let endpoint = Endpoint { client: &client, location: &location, key: &signer };
    let own = endpoint.id()?;
    let directory_key = DirectoryAgreementKey::load(relay_state, true)?;
    let mut inbox = Inbox { events: Vec::new(), key: None, previous: Vec::new() };
    let mut used = Vec::new();
    let mut after: Option<String> = None;
    // The relay keeps at most this many pages for one server.
    for _ in 0..16 {
        let mut body = serde_json::json!({ "endpointId": own });
        if let Some(after) = &after {
            body["after"] = after.as_str().into();
        }
        let page: Page = endpoint
            .act("inbox-list", &body, None)?
            .map_err(Failure::from)?;
        for operation in page.operations {
            let opened = URL_SAFE_NO_PAD
                .decode(&operation.ciphertext)
                .ok()
                .and_then(|sealed| open(&directory_key, &enrollment.account, &own, &sealed));
            let needs = match opened {
                Some(message) => inbox.take(message, &authority, &enrollment.account)?,
                None => {
                    log_error!("Discarded a message from another server that cannot be read.");
                    0
                }
            };
            used.push((operation.issuer_endpoint_id, operation.operation_id, needs));
        }
        after = page.next;
        if after.is_none() {
            break;
        }
    }
    let mut changed = rotated;
    if !inbox.events.is_empty() {
        changed |= relay_peers::follow(relay_state, &enrollment, inbox.events)?;
    }
    if let Some(key) = inbox.key {
        changed |= crate::layout_key::offer(account, &key)?;
        crate::layout_key::remember(account, &inbox.previous)?;
    }
    // Acknowledged only after it is stored, so a crash delivers it again, and history that
    // arrived ahead of what comes before it stays until that has too.
    let applied = relay_peers::installed_checkpoint(relay_state, &enrollment)?.sequence;
    for (issuer, operation, needs) in used {
        if needs > applied {
            continue;
        }
        let body = serde_json::json!({
            "endpointId": own, "operationId": operation, "issuerEndpointId": issuer,
        });
        match endpoint.act::<serde_json::Value>("inbox-ack", &body, None)? {
            Ok(_) | Err(Refusal::Status(404)) => {}
            Err(refusal) => return Err(refusal.into()),
        }
    }
    Ok(changed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::enrollment::SigningIdentity;

    #[test]
    fn a_history_the_authority_did_not_sign_costs_only_its_own_message() -> Result<()> {
        let (authority, other) = (SigningKey::from_bytes(&[3; 32]), SigningKey::from_bytes(&[5; 32]));
        let anchor = "ab".repeat(32);
        let signed = |key: &SigningKey, account: &str, sequence: i64| {
            Signed::sign(
                key,
                &MembershipEvent {
                    account: account.into(),
                    sequence,
                    previous: anchor.clone(),
                    change: crate::enrollment::statements::MembershipOperation::RevokeCredential(
                        "credential".into(),
                    ),
                },
            )
        };
        let mut inbox = Inbox { events: Vec::new(), key: None, previous: Vec::new() };
        let key = authority.verifying_key();
        for bad in [
            vec![signed(&other, &anchor, 2)?],
            vec![signed(&authority, &"cd".repeat(32), 2)?],
            vec![signed(&authority, &anchor, 1)?, signed(&other, &anchor, 2)?],
        ] {
            // Needing nothing, so it is acknowledged and gone.
            assert_eq!(inbox.take(Message::Events(bad), &key, &anchor)?, 0);
        }
        assert!(inbox.events.is_empty());
        let good = Message::Events(vec![signed(&authority, &anchor, 2)?]);
        assert_eq!(inbox.take(good, &key, &anchor)?, 2);
        assert_eq!(inbox.events.len(), 1);
        Ok(())
    }

    #[test]
    fn a_removed_device_cannot_read_the_message_carrying_the_new_key() -> Result<()> {
        let server = tempfile::tempdir()?;
        let removed = tempfile::tempdir()?;
        let server_key = DirectoryAgreementKey::load(server.path(), true)?;
        let removed_key = DirectoryAgreementKey::load(removed.path(), true)?;
        let authority = SigningKey::from_bytes(&[3; 32]);
        let identity = SigningIdentity::from_key(&SigningKey::from_bytes(&[4; 32]));
        let recipient = decode::<65>(&server_key.registration(identity)?.agreement_key)?;
        let anchor = "ab".repeat(32);
        let next = LayoutKey { generation: 2, key: URL_SAFE_NO_PAD.encode([9; 32]) };
        let grant = sign_grant(&authority, &anchor, next.clone(), Vec::new())?;
        let message = encode(&Message::LayoutKey(grant))?;
        let sealed = seal(&recipient, &anchor, "target", &message)?;
        assert!(open(&removed_key, &anchor, "target", &sealed).is_none());
        assert!(open(&server_key, &anchor, "another", &sealed).is_none());
        assert!(!sealed.windows(next.key.len()).any(|window| window == next.key.as_bytes()));
        let mut inbox = Inbox { events: Vec::new(), key: None, previous: Vec::new() };
        let opened = open(&server_key, &anchor, "target", &sealed);
        inbox.take(
            opened.ok_or_else(|| Failure::new("unreadable"))?,
            &authority.verifying_key(),
            &anchor,
        )?;
        assert_eq!(inbox.key, Some(next.clone()));
        // A key the authority did not sign never replaces one.
        let forged = sign_grant(
            &SigningKey::from_bytes(&[5; 32]),
            &anchor,
            LayoutKey { generation: 7, ..next },
            Vec::new(),
        )?;
        inbox.take(Message::LayoutKey(forged), &authority.verifying_key(), &anchor)?;
        assert_eq!(inbox.key.map(|key| key.generation), Some(2));
        Ok(())
    }
}
