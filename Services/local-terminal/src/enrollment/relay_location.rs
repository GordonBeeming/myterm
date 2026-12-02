use super::statements::{valid_id, Statement};
use super::{Error, Result, Signed};
use ed25519_dalek::VerifyingKey;
use rusqlite::{Connection, OptionalExtension};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct InitializeRelayLocation {
    pub account: String,
    pub relay_origin: String,
    pub relay_account_id: String,
}

impl Statement for InitializeRelayLocation {
    const PURPOSE: &'static str = "initialize-relay-location";
}

impl InitializeRelayLocation {
    pub(super) fn into_location(self) -> RelayLocation {
        RelayLocation {
            previous: self.account.clone(),
            account: self.account,
            sequence: 0,
            relay_origin: self.relay_origin,
            relay_account_id: self.relay_account_id,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RelayLocation {
    pub account: String,
    pub sequence: i64,
    pub previous: String,
    pub relay_origin: String,
    pub relay_account_id: String,
}

impl Statement for RelayLocation {
    const PURPOSE: &'static str = "relay-location";
}

impl RelayLocation {
    pub fn verify(signed: &Signed, account: &str, authority: &VerifyingKey) -> Result<Self> {
        let location: Self = signed.verify(authority)?;
        location.validate(account)?;
        Ok(location)
    }

    pub(super) fn validate(&self, account: &str) -> Result<()> {
        if self.account != account {
            return Err(Error::WrongAccount);
        }
        if !valid_id(account, 64)
            || !valid_id(&self.previous, 64)
            || !(0..=9_007_199_254_740_991).contains(&self.sequence)
            || (self.sequence == 0) != (self.previous == account)
            || !valid_relay_origin(&self.relay_origin)
            || !valid_relay_account_id(&self.relay_account_id)
        {
            return Err(Error::InvalidArtifact);
        }
        Ok(())
    }
}

pub(super) fn read(
    connection: &Connection,
    account: &str,
    authority: &VerifyingKey,
) -> Result<Option<(RelayLocation, Signed)>> {
    let saved: Option<(i64, Vec<u8>)> = connection
        .query_row(
            "SELECT sequence, receipt FROM relay_locations ORDER BY sequence DESC LIMIT 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    saved
        .map(|(sequence, bytes)| {
            let signed = serde_json::from_slice(&bytes).map_err(|_| Error::InvalidArtifact)?;
            let location = RelayLocation::verify(&signed, account, authority)?;
            if location.sequence != sequence {
                return Err(Error::InvalidArtifact);
            }
            Ok((location, signed))
        })
        .transpose()
}

pub(super) fn valid_relay_origin(origin: &str) -> bool {
    let Some(host) = origin.strip_prefix("https://") else {
        return false;
    };
    let Some((domain, suffix)) = host.rsplit_once('.') else {
        return false;
    };
    host.len() <= 253
        && (2..=63).contains(&suffix.len())
        && suffix.bytes().all(|byte| byte.is_ascii_lowercase())
        && domain.split('.').all(|label| {
            (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
        })
}

pub(super) fn valid_relay_account_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    bytes.len() == 36
        && bytes[14] == b'4'
        && matches!(bytes[19], b'8' | b'9' | b'a' | b'b')
        && bytes.iter().enumerate().all(|(index, byte)| {
            if matches!(index, 8 | 13 | 18 | 23) {
                *byte == b'-'
            } else {
                byte.is_ascii_digit() || (b'a'..=b'f').contains(byte)
            }
        })
}
