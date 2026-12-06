import { putRouterBackupValue } from "./backup-router-source";
import { acknowledgmentKey } from "./account-storage";
import { randomToken, sha256, verifyEd25519 } from "./crypto";
import { error, json } from "./http";
import { signedStatement, statementMessage } from "./move-reservation";
import type { RelayStorageSections } from "./move-storage-section";

const challengeKey = "destination-move-install-challenge-v1";
const progressKey = "destination-move-install-progress-v1";
const challengeLifetime = 60_000;
const markerBatchSize = 16;

type ProofScope = {
  account: string;
  authorityKey: string;
  destinationAccountId: string;
  destinationOrigin: string;
  membershipHead: string;
  membershipSequence: number;
};

type SectionDigest = { kind: string; plaintextDigest: string };
type Challenge = { challenge: string; commitDigest: string; expiresAt: number };
type Progress = { commitDigest: string; snapshotDigest: string; offset: number };
type Installed = { commit_digest: string; snapshot_digest: string; state_revision: number; pending_operations: number; sealed: number };

export function installationOptions(storage: DurableObjectStorage, commitDigest: string, body: Record<string, unknown>) {
  if (Object.keys(body).length !== 1 || body.commitDigest !== commitDigest) return error(400, "move_installation_request_invalid");
  const saved = storage.kv.get<Challenge>(challengeKey);
  if (saved && saved.commitDigest === commitDigest && Date.now() < saved.expiresAt) return json(saved);
  const challenge = { challenge: randomToken(), commitDigest, expiresAt: Date.now() + challengeLifetime };
  storage.kv.put(challengeKey, challenge);
  return json(challenge);
}

async function verifyInstallation(
  storage: DurableObjectStorage, scope: ProofScope, commitDigest: string, sections: SectionDigest[],
  body: Record<string, unknown>,
) {
  const pending = storage.kv.get<Challenge>(challengeKey);
  const proof = signedStatement(body.proof, "relay-move-installation", 4096);
  if (Object.keys(body).length !== 1 || !pending || !proof || pending.commitDigest !== commitDigest) return undefined;
  const { expiresAt } = proof.fields;
  if (typeof expiresAt !== "number" || !Number.isSafeInteger(expiresAt) ||
      Date.now() >= expiresAt || expiresAt > pending.expiresAt) return undefined;
  const { account, authorityKey, destinationAccountId, destinationOrigin, membershipHead, membershipSequence } = scope;
  if (proof.text !== JSON.stringify({ account, challenge: pending.challenge, commitDigest, destinationAccountId,
    destinationOrigin, expiresAt, membershipHead, membershipSequence, sections }) ||
    !await verifyEd25519(authorityKey, proof.signature, proof.message)) return undefined;
  return expiresAt;
}

async function persistAcknowledgement(
  control: R2Bucket, accountId: string, record: RelayStorageSections["inboxAcknowledgements"][number],
): Promise<boolean> {
  const key = acknowledgmentKey(accountId, record.issuerEndpointId, record.operationId);
  const expiresAt = String(record.expiresAt);
  const customMetadata = { expiresAt, targetEndpointId: record.targetEndpointId };
  const matches = (value: R2Object) => value.size === 0 && value.customMetadata?.expiresAt === expiresAt &&
    value.customMetadata?.targetEndpointId === record.targetEndpointId;
  const existing = await control.head(key);
  if (existing) return matches(existing);
  const saved = await control.put(key, "", { onlyIf: { etagDoesNotMatch: "*" }, customMetadata });
  if (saved) return matches(saved);
  const committed = await control.head(key);
  return committed !== null && matches(committed);
}

export function installedStorage(db: D1Database, accountId: string) {
  return db.prepare("SELECT commit_digest, snapshot_digest, state_revision, pending_operations, sealed " +
    "FROM destination_move_installations WHERE account_id = ?").bind(accountId).first<Installed>();
}

export async function vacantMoveStorage(db: D1Database, accountId: string): Promise<boolean> {
  const occupied = await db.prepare(`SELECT EXISTS(SELECT 1 FROM opaque_account_state WHERE account_id = ?)
    OR EXISTS(SELECT 1 FROM pending_operations WHERE account_id = ?)
    OR EXISTS(SELECT 1 FROM inbox_acknowledgements WHERE account_id = ?)
    OR EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id = ?) AS occupied`)
    .bind(accountId, accountId, accountId, accountId).first<number>("occupied");
  return occupied === 0;
}

export function installationSnapshotDigest(sections: SectionDigest[]) {
  return sha256(statementMessage("relay-move-installation-sections", JSON.stringify(sections)));
}

function unsuppressedOperations(records: RelayStorageSections) {
  const acknowledgements = new Set(records.inboxAcknowledgements.map(entry => entry.issuerEndpointId + "/" + entry.operationId));
  return records.pendingOperations.filter(entry => !acknowledgements.has(entry.issuerEndpointId + "/" + entry.operationId));
}

export async function matchesSealedMoveStorage(
  db: D1Database, accountId: string, records: RelayStorageSections,
): Promise<boolean> {
  const [state, inbox, journal] = await db.batch<Record<string, unknown>>([
    db.prepare("SELECT ciphertext, revision FROM opaque_account_state WHERE account_id = ?").bind(accountId),
    db.prepare(`SELECT ciphertext, expires_at AS expiresAt, issuer_id AS issuerEndpointId, operation_id AS operationId,
      target_id AS targetEndpointId FROM pending_operations WHERE account_id = ? ORDER BY issuer_id, operation_id`).bind(accountId),
    db.prepare("SELECT 1 FROM inbox_acknowledgements WHERE account_id = ? LIMIT 1").bind(accountId),
  ]);
  if (!journal || journal.results.length !== 0) return false;
  if (!state || !inbox || state.results.length !== (records.currentState ? 1 : 0)) return false;
  const installed = state.results[0];
  if (records.currentState && (installed?.ciphertext !== records.currentState.ciphertext ||
      installed.revision !== records.currentState.revision)) return false;
  const pending = unsuppressedOperations(records);
  return inbox.results.length === pending.length && pending.every((record, index) => {
    const actual = inbox.results[index];
    return actual?.ciphertext === record.ciphertext && actual.expiresAt === record.expiresAt &&
      actual.issuerEndpointId === record.issuerEndpointId && actual.operationId === record.operationId &&
      actual.targetEndpointId === record.targetEndpointId;
  });
}

async function sealStorage(
  db: D1Database, accountId: string, commitDigest: string, snapshotDigest: string, records: RelayStorageSections, expiresAt: number,
) {
  const nonce = randomToken();
  const pending = unsuppressedOperations(records);
  const statements = [db.prepare(`INSERT INTO destination_move_installations(account_id, commit_digest, snapshot_digest,
    install_nonce, state_revision, pending_operations, sealed)
    SELECT ?, ?, ?, ?, ?, ?, 0
      WHERE unixepoch('subsec') * 1000 < ?
      AND NOT EXISTS(SELECT 1 FROM opaque_account_state WHERE account_id = ?)
      AND NOT EXISTS(SELECT 1 FROM pending_operations WHERE account_id = ?)
      AND NOT EXISTS(SELECT 1 FROM inbox_acknowledgements WHERE account_id = ?)
    ON CONFLICT(account_id) DO NOTHING`)
    .bind(accountId, commitDigest, snapshotDigest, nonce, records.currentState?.revision ?? 0, pending.length,
      expiresAt, accountId, accountId, accountId)];
  const insertedMarker = "EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id = ? AND install_nonce = ? AND sealed = 0)";
  if (records.currentState) {
    statements.push(db.prepare("INSERT INTO opaque_account_state(account_id, revision, ciphertext) SELECT ?, ?, ? WHERE " + insertedMarker)
      .bind(accountId, records.currentState.revision, records.currentState.ciphertext, accountId, nonce));
  }
  for (const record of pending) {
    statements.push(db.prepare("INSERT INTO pending_operations(account_id, issuer_id, operation_id, target_id, expires_at, ciphertext) " +
      "SELECT ?, ?, ?, ?, ?, ? WHERE " + insertedMarker).bind(accountId, record.issuerEndpointId, record.operationId,
      record.targetEndpointId, record.expiresAt, record.ciphertext, accountId, nonce));
  }
  statements.push(db.prepare("UPDATE destination_move_installations SET sealed = 1 WHERE account_id = ? AND install_nonce = ?")
    .bind(accountId, nonce));
  await db.batch(statements);
  return installedStorage(db, accountId);
}

export async function installMoveStorage(
  storage: DurableObjectStorage, db: D1Database, control: R2Bucket, scope: ProofScope, commitDigest: string,
  sections: SectionDigest[], records: RelayStorageSections, body: Record<string, unknown>,
) {
  const expiresAt = await verifyInstallation(storage, scope, commitDigest, sections, body);
  if (!expiresAt) return error(401, "move_installation_proof_invalid");
  const accountId = scope.destinationAccountId;
  const snapshotDigest = await installationSnapshotDigest(sections);
  const matchesInstall = (row: Installed) => row.sealed === 1 && row.commit_digest === commitDigest && row.snapshot_digest === snapshotDigest &&
    row.state_revision === (records.currentState?.revision ?? 0) && row.pending_operations === unsuppressedOperations(records).length;
  const response = (row: Installed, status = 200) => json({ commitDigest, snapshotDigest, stateRevision: row.state_revision,
    pendingOperations: row.pending_operations }, status);
  const installed = await installedStorage(db, accountId);
  if (installed) {
    return matchesInstall(installed) && await matchesSealedMoveStorage(db, accountId, records)
      ? response(installed) : error(409, "move_installation_conflict");
  }
  if (!await vacantMoveStorage(db, accountId)) return error(409, "move_installation_conflict");

  const receipts = records.inboxAcknowledgements;
  const progress = storage.kv.get<Progress>(progressKey) ?? { commitDigest, snapshotDigest, offset: 0 };
  if (progress.commitDigest !== commitDigest || progress.snapshotDigest !== snapshotDigest || progress.offset > receipts.length) {
    return error(409, "move_installation_conflict");
  }
  const next = Math.min(progress.offset + markerBatchSize, receipts.length);
  for (const record of receipts.slice(progress.offset, next)) {
    if (Date.now() >= expiresAt) return error(401, "move_installation_proof_invalid");
    if (!await persistAcknowledgement(control, accountId, record)) return error(409, "move_acknowledgement_conflict");
  }
  putRouterBackupValue(storage, progressKey, { ...progress, offset: next });
  if (next < receipts.length) return json({ commitDigest, acknowledgementsRemaining: receipts.length - next }, 202);
  if (Date.now() >= expiresAt) return error(401, "move_installation_proof_invalid");
  const settled = await sealStorage(db, accountId, commitDigest, snapshotDigest, records, expiresAt);
  return settled && matchesInstall(settled) ? response(settled, 201) : error(409, "move_installation_conflict");
}
