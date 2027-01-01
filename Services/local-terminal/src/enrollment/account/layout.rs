//! This server's own entry in the account's layout, which is how the account's clients learn that
//! it exists. Each server keeps its own, so that one with no app on it is seen too.
//!
//! The sealed form is the clients' (AccountLayoutSeal.swift):
//! `1 ‖ generation (u32 BE) ‖ revision (u64 BE) ‖ AES-256-GCM(zlib(JSON))`, with the account's
//! anchor and that header authenticated. The JSON is edited as it is, so that everything this
//! version does not know is written back.

use super::relay::{Endpoint, Refusal};
use super::{devices, Failure, Record, Result};
use crate::enrollment::command::{provisioned_authority, saved_server};
use crate::enrollment::relay_access::selected_location_receipt;
use crate::enrollment::storage::signing_key;
use crate::enrollment::{RelayLocation, SigningIdentity};
use crate::layout_key::{self, LayoutKey};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use flate2::{read::ZlibDecoder, write::ZlibEncoder, Compression};
use rand::RngCore;
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, AES_256_GCM, NONCE_LEN};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::io::{Read, Write};
use std::path::Path;
use zeroize::Zeroizing;

const VERSION: u8 = 1;
const HEADER_BYTES: usize = 13;
const LAYOUT_VERSION: u64 = 1;
/// What the relay's account state holds.
const MAX_SEALED: usize = 48 * 1024 - 128;
const MAX_PLAIN: u64 = 8 * 1024 * 1024;
/// Other writers are people editing workspaces, so a clash is rare and short.
const ATTEMPTS: usize = 5;
/// Names kept of servers no longer on the account, for the panes that still point at them.
const REMOVED_KEPT: usize = 16;
const REMOVED: &str = "removedServers";

/// What this server says about itself.
struct Own {
    id: String,
    name: String,
    platform: &'static str,
    signing_key: String,
}

#[derive(Deserialize)]
struct State {
    revision: u64,
    ciphertext: String,
}

#[derive(Deserialize)]
struct Written {
    revision: u64,
}

pub(super) fn platform_name() -> &'static str {
    // The clients' word for it.
    if cfg!(target_os = "macos") {
        "macos"
    } else {
        std::env::consts::OS
    }
}

/// Reads the layout and writes it back only when this server's entry is missing or out of date, or
/// the copy is sealed with a key that has since been replaced. On the server holding the authority
/// it also takes out servers that were removed. Says whether it wrote.
pub(super) fn publish(account: &Path) -> Result<bool> {
    let record = Record::load(account)?;
    let directory = record.server_directory.clone();
    // Without the key the layout can be neither read nor written. It arrives with approval.
    let Some(key) = layout_key::load(account)? else {
        return Ok(false);
    };
    let mut keys = vec![key];
    keys.extend(layout_key::previous(account)?);

    let (_, enrollment, _) = saved_server(&directory)?;
    let authority_key = provisioned_authority(&directory, &enrollment.account)?;
    let Some(receipt) = selected_location_receipt(&directory, &enrollment, &authority_key)? else {
        return Ok(false);
    };
    let location = RelayLocation::verify(&receipt, &enrollment.account, &authority_key)?;
    let signer = signing_key(&directory.join("server-signing.key"), false)?;
    let client = super::relay::http()?;
    let endpoint = Endpoint { client: &client, location: &location, key: &signer };
    let identity = SigningIdentity::from_key(&signer);
    let own = Own {
        id: identity.id()?,
        name: record.name.clone(),
        platform: platform_name(),
        signing_key: URL_SAFE_NO_PAD.encode(identity.key()?.as_bytes()),
    };
    let removed = removed_servers(&record)?;

    for _ in 0..ATTEMPTS {
        let read = endpoint.act::<State>("state-read", &json!({ "endpointId": own.id }), None)?;
        let (revision, mut layout, sealed_with) = match read {
            Ok(state) => {
                let sealed = URL_SAFE_NO_PAD
                    .decode(&state.ciphertext)
                    .map_err(|_| Failure::new("The relay returned an invalid response."))?;
                let generation = generation(&sealed)?;
                let Some(key) = keys.iter().find(|key| key.generation == generation) else {
                    if generation > keys[0].generation {
                        // The key that replaced ours is on its way from the other servers.
                        return Ok(false);
                    }
                    return Err(Failure::new(
                        "The workspaces are sealed with a layout key this server does not hold.",
                    ));
                };
                (state.revision, open(&sealed, key, &enrollment.account)?, Some(generation))
            }
            Err(Refusal::Status(404)) => (0, empty(), None),
            Err(refusal) => return Err(refusal.into()),
        };
        // A newer MyTerm wrote it, and only it may write it again.
        if layout.get("version").and_then(Value::as_u64) != Some(LAYOUT_VERSION) {
            return Ok(false);
        }
        let changed = apply(&mut layout, &own, &removed)?;
        let stale = sealed_with.is_some_and(|generation| generation < keys[0].generation);
        if !changed && !stale {
            return Ok(false);
        }
        if let Some(root) = layout.as_object_mut() {
            root.entry("lineage").or_insert_with(|| lineage().into());
        }
        let sealed = seal(&layout, &keys[0], &enrollment.account, revision + 1)?;
        let body = json!({
            "endpointId": own.id,
            "expectedRevision": revision,
            "ciphertext": URL_SAFE_NO_PAD.encode(&sealed),
        });
        match endpoint.act::<Written>("state-write", &body, None)? {
            Ok(written) if written.revision == revision + 1 => return Ok(true),
            Ok(_) => return Err(Failure::new("The relay returned an invalid response.")),
            // Someone wrote first: read what they wrote and change that.
            Err(Refusal::Status(409)) => {}
            Err(refusal) => return Err(refusal.into()),
        }
    }
    Err(Failure::new(
        "The workspaces could not be updated: other devices kept changing them, or the relay \
         is not taking changes.",
    ))
}

/// Servers the authority's history removed and has not admitted again. Empty on a server without
/// the authority, which leaves other servers' entries alone.
fn removed_servers(record: &Record) -> Result<Vec<String>> {
    if record.authority_directory.is_none() {
        return Ok(Vec::new());
    }
    let (authority, _) = record.authority()?;
    devices::removed(&authority)
}

/// Which history of the stored copy this is. Clients compare it, so one is never changed.
fn lineage() -> String {
    let mut bytes = [0_u8; 16];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    // A version 4 UUID, as the clients write them.
    bytes[6] = bytes[6] & 0x0f | 0x40;
    bytes[8] = bytes[8] & 0x3f | 0x80;
    let text = hex::encode_upper(bytes);
    format!(
        "{}-{}-{}-{}-{}",
        &text[..8], &text[8..12], &text[12..16], &text[16..20], &text[20..]
    )
}

fn empty() -> Value {
    json!({
        "version": LAYOUT_VERSION,
        "servers": [], "folders": [], "workspaces": [], "snippets": [],
    })
}

fn apply(layout: &mut Value, own: &Own, removed: &[String]) -> Result<bool> {
    let unreadable = || Failure::new("The account's workspaces are not in a form this server knows.");
    let root = layout.as_object_mut().ok_or_else(unreadable)?;
    let mut servers = match root.get("servers") {
        None => Vec::new(),
        Some(Value::Array(servers)) => servers.clone(),
        Some(_) => return Err(unreadable()),
    };
    let before = servers.clone();

    let id_of = |server: &Value| server.get("id").and_then(Value::as_str).map(str::to_owned);
    let mut gone = Vec::new();
    servers.retain(|server| {
        let is_gone = id_of(server).is_some_and(|id| id != own.id && removed.contains(&id));
        if is_gone {
            gone.push(json!({ "id": server["id"], "name": server["name"] }));
        }
        !is_gone
    });

    match servers.iter_mut().find(|server| id_of(server).as_deref() == Some(&own.id)) {
        Some(Value::Object(entry)) => {
            // The name is the person's to change in any app, so it is only ever filled in.
            fill(entry, "name", &own.name);
            fill(entry, "platform", own.platform);
            entry.insert("signingKey".into(), own.signing_key.as_str().into());
        }
        Some(_) => return Err(unreadable()),
        None => servers.push(json!({
            "id": own.id, "name": own.name,
            "platform": own.platform, "signingKey": own.signing_key,
        })),
    }

    let changed = servers != before;
    if !gone.is_empty() {
        let mut kept = match root.get(REMOVED) {
            Some(Value::Array(kept)) => kept.clone(),
            _ => Vec::new(),
        };
        kept.retain(|old| !gone.iter().any(|new| new["id"] == old["id"]));
        kept.extend(gone);
        let extra = kept.len().saturating_sub(REMOVED_KEPT);
        kept.drain(..extra);
        root.insert(REMOVED.into(), kept.into());
    }
    root.insert("servers".into(), servers.into());
    Ok(changed)
}

fn fill(entry: &mut Map<String, Value>, field: &str, value: &str) {
    let present = entry
        .get(field)
        .and_then(Value::as_str)
        .is_some_and(|current| !current.is_empty());
    if !present {
        entry.insert(field.into(), value.into());
    }
}

fn generation(sealed: &[u8]) -> Result<u32> {
    match sealed {
        [VERSION, a, b, c, d, ..] if sealed.len() > HEADER_BYTES + NONCE_LEN + 16 => {
            Ok(u32::from_be_bytes([*a, *b, *c, *d]))
        }
        [VERSION, ..] => Err(Failure::new("The account's workspaces are damaged.")),
        _ => Err(Failure::new("The workspaces were written by a newer MyTerm.")),
    }
}

fn cipher(key: &LayoutKey) -> Result<LessSafeKey> {
    let bytes = Zeroizing::new(
        URL_SAFE_NO_PAD
            .decode(&key.key)
            .map_err(|_| Failure::new("The layout key is not valid."))?,
    );
    UnboundKey::new(&AES_256_GCM, &bytes)
        .map(LessSafeKey::new)
        .map_err(|_| Failure::new("The layout key is not valid."))
}

fn context(anchor: &str, header: &[u8]) -> Vec<u8> {
    [b"myterm-layout-v1".as_slice(), anchor.as_bytes(), header].concat()
}

fn open(sealed: &[u8], key: &LayoutKey, anchor: &str) -> Result<Value> {
    let failed = || Failure::new("The account's workspaces could not be decrypted.");
    let (header, body) = sealed.split_at_checked(HEADER_BYTES).ok_or_else(failed)?;
    let (nonce, encrypted) = body.split_at_checked(NONCE_LEN).ok_or_else(failed)?;
    let nonce = Nonce::try_assume_unique_for_key(nonce).map_err(|_| failed())?;
    let mut buffer = encrypted.to_vec();
    let compressed = cipher(key)?
        .open_in_place(nonce, Aad::from(context(anchor, header)), &mut buffer)
        .map_err(|_| failed())?;
    let mut plain = Vec::new();
    ZlibDecoder::new(&*compressed)
        .take(MAX_PLAIN + 1)
        .read_to_end(&mut plain)
        .map_err(|_| failed())?;
    if plain.len() as u64 > MAX_PLAIN {
        return Err(failed());
    }
    serde_json::from_slice(&plain).map_err(|_| failed())
}

fn seal(layout: &Value, key: &LayoutKey, anchor: &str, revision: u64) -> Result<Vec<u8>> {
    let failed = || Failure::new("The account's workspaces could not be encrypted.");
    let plain = serde_json::to_vec(layout).map_err(|_| failed())?;
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(&plain)?;
    let mut compressed = encoder.finish()?;

    let mut sealed = vec![VERSION];
    sealed.extend(key.generation.to_be_bytes());
    sealed.extend(revision.to_be_bytes());
    let mut nonce = [0_u8; NONCE_LEN];
    rand::rngs::OsRng.fill_bytes(&mut nonce);
    let associated = context(anchor, &sealed);
    cipher(key)?
        .seal_in_place_append_tag(
            Nonce::assume_unique_for_key(nonce),
            Aad::from(associated),
            &mut compressed,
        )
        .map_err(|_| failed())?;
    sealed.extend(nonce);
    sealed.extend(compressed);
    if sealed.len() > MAX_SEALED {
        return Err(Failure::new("The account's workspaces are too large to save."));
    }
    Ok(sealed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(generation: u32, byte: u8) -> LayoutKey {
        LayoutKey { generation, key: URL_SAFE_NO_PAD.encode([byte; 32]) }
    }

    fn own(name: &str) -> Own {
        Own { id: "me".into(), name: name.into(), platform: "macos", signing_key: "k".into() }
    }

    #[test]
    fn a_sealed_copy_opens_only_with_its_key_anchor_and_header() -> Result<()> {
        let layout = json!({"version": 1, "servers": [], "order": 1.5, "later": {"a": [null]}});
        let sealed = seal(&layout, &key(3, 7), "anchor", 9)?;
        assert_eq!(generation(&sealed)?, 3);
        assert_eq!(sealed[5..13], 9_u64.to_be_bytes());
        assert_eq!(open(&sealed, &key(3, 7), "anchor")?, layout);
        assert!(open(&sealed, &key(3, 8), "anchor").is_err());
        assert!(open(&sealed, &key(3, 7), "another").is_err());
        let mut moved = sealed.clone();
        moved[12] ^= 1;
        assert!(open(&moved, &key(3, 7), "anchor").is_err());
        Ok(())
    }

    #[test]
    fn only_this_servers_entry_changes_and_its_name_is_left_as_it_is() -> Result<()> {
        let other = json!({"id": "them", "name": "Box", "platform": "linux", "signingKey": "x", "later": 1});
        let mut layout = json!({"version": 1, "servers": [other.clone()], "theirs": true});
        assert!(apply(&mut layout, &own("Mac"), &[])?);
        assert_eq!(layout["servers"][0], other);
        assert_eq!(layout["servers"][1]["name"], "Mac");
        assert_eq!(layout["theirs"], true);
        assert!(!apply(&mut layout, &own("Mac"), &[])?, "nothing to say again");

        layout["servers"][1]["name"] = "Renamed by a person".into();
        layout["servers"][1]["signingKey"] = "old".into();
        assert!(apply(&mut layout, &own("Mac"), &[])?);
        assert_eq!(layout["servers"][1]["name"], "Renamed by a person");
        assert_eq!(layout["servers"][1]["signingKey"], "k");
        Ok(())
    }

    #[test]
    fn a_removed_server_goes_and_its_name_stays_for_its_panes() -> Result<()> {
        let mut layout = empty();
        layout["servers"] = json!([{"id": "them", "name": "Box", "platform": "linux", "signingKey": "x"}]);
        assert!(apply(&mut layout, &own("Mac"), &["them".into(), "me".into()])?);
        assert_eq!(layout["servers"].as_array().map(Vec::len), Some(1));
        assert_eq!(layout["servers"][0]["id"], "me", "a server never removes itself");
        assert_eq!(layout[REMOVED], json!([{"id": "them", "name": "Box"}]));
        Ok(())
    }
}
