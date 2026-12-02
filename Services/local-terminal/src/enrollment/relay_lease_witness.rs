use super::statements::Statement;
use super::{storage, Error, Result, Signed};
use ed25519_dalek::SigningKey;
use rusqlite::{types::ValueRef, Transaction};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io;
use std::path::{Path, PathBuf};

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Commitment {
    account: String,
    state_digest: String,
    version: u8,
}

impl Statement for Commitment {
    const PURPOSE: &'static str = "relay-write-lease-control-witness";
}

pub(super) struct LeaseWitness(PathBuf);

pub(super) struct WitnessState {
    digest: String,
    version: u8,
}

impl WitnessState {
    pub(super) fn protects_security(&self) -> bool {
        self.version == 2
    }
}

impl LeaseWitness {
    pub(super) fn new(directory: &Path) -> Self {
        Self(directory.join("relay-write-lease-witness.json"))
    }

    // The same main-database immediate transaction guards this read and any
    // subsequent publish across all live authority processes.
    pub(super) fn check(
        &self,
        tx: &Transaction,
        account: &str,
        signer: &SigningKey,
    ) -> Result<Option<WitnessState>> {
        let receipt: Signed = match storage::read_json(&self.0, 4096) {
            Ok(receipt) => receipt,
            Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => {
                let has_history: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM relay_write_leases)
                       OR EXISTS(SELECT 1 FROM relay_write_lease_resumes)
                       OR EXISTS(SELECT 1 FROM relay_write_lease_adoption_refreshes)
                       OR EXISTS(SELECT 1 FROM relay_recovery_write_fences)
                       OR EXISTS(SELECT 1 FROM relay_write_lease_clock WHERE observed_ms <> 0)",
                    [],
                    |row| row.get(0),
                )?;
                return if has_history {
                    Err(Error::RelayLeaseWitness)
                } else {
                    Ok(None)
                };
            }
            Err(error) => return Err(error),
        };
        let recorded: Commitment = receipt
            .verify(&signer.verifying_key())
            .map_err(|_| Error::RelayLeaseWitness)?;
        if recorded.account != account
            || !matches!(recorded.version, 1 | 2)
            || recorded.state_digest != digest(tx, recorded.version)?
        {
            return Err(Error::RelayLeaseWitness);
        }
        Ok(Some(WitnessState {
            digest: recorded.state_digest,
            version: recorded.version,
        }))
    }

    pub(super) fn require_security(
        &self,
        tx: &Transaction,
        account: &str,
        signer: &SigningKey,
    ) -> Result<WitnessState> {
        self.check(tx, account, signer)?
            .filter(|state| state.version == 2)
            .ok_or(Error::RelaySecurityWitnessRequired)
    }

    pub(super) fn publish_adoption(
        &self,
        tx: &Transaction,
        account: &str,
        signer: &SigningKey,
        previous: Option<WitnessState>,
    ) -> Result<()> {
        self.publish_version(tx, account, signer, previous, 2)
    }

    pub(super) fn publish_security_change(
        &self,
        tx: &Transaction,
        account: &str,
        signer: &SigningKey,
        previous: Option<WitnessState>,
    ) -> Result<()> {
        if let Some(state) = previous.filter(|state| state.version == 2) {
            self.publish(tx, account, signer, Some(state))?;
        }
        Ok(())
    }

    // Publish before SQLite commit. If the commit fails after this point, the
    // mismatch is deliberately durable and later lease operations fail closed.
    pub(super) fn publish(
        &self,
        tx: &Transaction,
        account: &str,
        signer: &SigningKey,
        previous: Option<WitnessState>,
    ) -> Result<()> {
        self.publish_version(tx, account, signer, previous, 1)
    }

    fn publish_version(
        &self,
        tx: &Transaction,
        account: &str,
        signer: &SigningKey,
        previous: Option<WitnessState>,
        initial_version: u8,
    ) -> Result<()> {
        let version = previous
            .as_ref()
            .map_or(initial_version, |state| state.version);
        let state_digest = digest(tx, version)?;
        if previous
            .as_ref()
            .is_some_and(|state| state.digest == state_digest)
        {
            return Ok(());
        }
        let receipt = Signed::sign(
            signer,
            &Commitment {
                account: account.into(),
                state_digest,
                version,
            },
        )?;
        if previous.is_some() {
            storage::replace_json(&self.0, &receipt)
        } else {
            storage::install_json(&self.0, &receipt)
        }
    }
}

fn digest(tx: &Transaction, version: u8) -> Result<String> {
    let mut hash = Sha256::new();
    hash.update(b"myterm-relay-write-lease-control-v1\0");
    // Include the ordered location history so a database restore cannot make a
    // committed predecessor current again, even if its lease rows did not change.
    let has_refreshes: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM relay_write_lease_adoption_refreshes)",
        [],
        |row| row.get(0),
    )?;
    let has_recovery_fences: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM relay_recovery_write_fences)",
        [],
        |row| row.get(0),
    )?;
    for query in [
        "SELECT sequence, receipt FROM relay_locations ORDER BY sequence",
        "SELECT observed_ms FROM relay_write_lease_clock WHERE singleton = 1",
        "SELECT * FROM relay_write_leases ORDER BY location_sequence",
        "SELECT * FROM relay_write_lease_resumes ORDER BY location_sequence, stop_digest",
    ]
    .into_iter()
    .chain(has_refreshes.then_some(
        "SELECT * FROM relay_write_lease_adoption_refreshes ORDER BY location_sequence, expires_at",
    ))
    .chain(has_recovery_fences.then_some(
        "SELECT * FROM relay_recovery_write_fences ORDER BY stop_digest, ticket_digest",
    ))
    .chain((version == 2).then_some([
        "SELECT anchor, sequence, head, last_clock FROM account WHERE singleton = 1",
        "SELECT id, holder, issue_sequence, revoked, allocated, rate_window, rate_count FROM credentials ORDER BY id",
        "SELECT id, request_digest, sequence FROM admissions ORDER BY id",
        "SELECT id, request_digest, sequence FROM client_admissions ORDER BY id",
        "SELECT id FROM tombstones ORDER BY id",
        "SELECT endpoint_id, agreement_key FROM directory_agreement_keys ORDER BY endpoint_id",
        "SELECT endpoint_id, agreement_key FROM verified_directory_key_possession ORDER BY endpoint_id",
        "SELECT agreement_key FROM retired_directory_agreement_keys ORDER BY agreement_key",
        "SELECT epoch, proposal_digest, receipt FROM directory_epoch WHERE singleton = 1",
        "SELECT request_id, authorization, abort FROM relay_move_intents ORDER BY request_id",
    ]).into_iter().flatten()) {
        hash.update([0]);
        let mut statement = tx.prepare(query)?;
        let columns = statement.column_count();
        let mut rows = statement.query([])?;
        while let Some(row) = rows.next()? {
            hash.update([1]);
            for index in 0..columns {
                let bytes = match row.get_ref(index)? {
                    ValueRef::Null => {
                        hash.update([2]);
                        continue;
                    }
                    ValueRef::Integer(number) => {
                        hash.update([3]);
                        hash.update(number.to_be_bytes());
                        continue;
                    }
                    ValueRef::Text(bytes) => {
                        hash.update([4]);
                        bytes
                    }
                    ValueRef::Blob(bytes) => {
                        hash.update([5]);
                        bytes
                    }
                    ValueRef::Real(_) => return Err(Error::RelayLeaseWitness),
                };
                hash.update((bytes.len() as u64).to_be_bytes());
                hash.update(bytes);
            }
        }
    }
    Ok(hex::encode(hash.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::{Connection, TransactionBehavior};

    #[test]
    fn an_interrupted_commit_after_witness_publication_fails_closed() {
        let temporary = tempfile::tempdir().unwrap();
        let directory = temporary.path().join("authority");
        storage::prepare_state_directory(&directory).unwrap();
        let witness = LeaseWitness::new(&directory);
        let signer = SigningKey::from_bytes(&[7; 32]);
        let database = directory.join("enrollment.sqlite3");
        let mut connection = Connection::open(&database).unwrap();
        connection.execute_batch(
            "CREATE TABLE relay_locations (sequence INTEGER PRIMARY KEY, receipt BLOB NOT NULL) STRICT;",
        ).unwrap();
        connection
            .execute_batch(super::super::relay_write_lease::SCHEMA)
            .unwrap();

        let tx = connection
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .unwrap();
        let previous = witness.check(&tx, "test-account", &signer).unwrap();
        assert!(previous.is_none());
        tx.execute("UPDATE relay_write_lease_clock SET observed_ms = 123", [])
            .unwrap();
        witness
            .publish(&tx, "test-account", &signer, previous)
            .unwrap();
        assert!(matches!(
            witness.require_security(&tx, "test-account", &signer),
            Err(Error::RelaySecurityWitnessRequired)
        ));
        tx.rollback().unwrap();
        drop(connection);

        let mut connection = Connection::open(&database).unwrap();
        let tx = connection
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .unwrap();
        assert!(matches!(
            witness.check(&tx, "test-account", &signer),
            Err(Error::RelayLeaseWitness)
        ));
    }
}
