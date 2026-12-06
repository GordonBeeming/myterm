import { Buffer } from "node:buffer";
import { endpointRevocation } from "./account-suppression";
import { canWriteUnderLease, usesWriteLeases, witnessedWritePredicate, type WitnessedWriteLease } from "./account-write-leases";
import { canonicalBase64 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { restoreGenerationIsReady, restoreGenerationPredicate } from "./restore-interlock";
import { error, json } from "./http";
import { acknowledgmentKey, acknowledgeLeasedOperation, journalledAcknowledgement } from "./inbox-acknowledgements";
import { advanceInboxCheckpoint, checkInboxCheckpoint, inboxCheckpointPredicate, inboxMutationIntent, publishInboxCheckpoint, reserveInboxCheckpoint } from "./inbox-mutation-checkpoint";
import { currentState, putStateWitness, readStateWitness, sameState, stateSnapshot, verifiedCurrentState } from "./state-write-witness";

export { acknowledgmentKey } from "./inbox-acknowledgements";

// Leave room for the revision and JSON envelope within the native client's 64 KiB response limit.
export const maxStateBytes = 48 * 1024 - 128;
export const maxOperationBytes = 8 * 1024;
export const maxStateRequestBytes = Math.ceil(maxStateBytes * 4 / 3) + 1024;
export const maxInboxRequestBytes = Math.ceil(maxOperationBytes * 4 / 3) + 1024;
const operationLifetime = 7 * 24 * 60 * 60 * 1000;
const maxPendingOperations = 256;
const maxOperationsPerEndpoint = 64;
const maxRetainedOperations = 512;
// Five maximum-sized base64url operations plus their metadata fit in 64 KiB.
export const inboxPageSize = 5;

export function opaqueCiphertext(value: unknown, maxBytes: number): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= Math.ceil(maxBytes * 4 / 3) &&
    Buffer.from(value, "base64url").toString("base64url") === value;
}

export async function readState(db: D1Database, control: R2Bucket, accountId: string): Promise<Response> {
  const state = await verifiedCurrentState(db, control, accountId);
  if (state === undefined) return error(409, "account_state_witness_conflict");
  return state === null ? error(404, "account_state_unavailable") : json(state);
}

export async function writeState(
  db: D1Database, control: R2Bucket, accountId: string, body: Record<string, unknown>, guard: () => void, lease?: WitnessedWriteLease,
  restoreGeneration?: string | null,
): Promise<Response> {
  const { expectedRevision, ciphertext } = body;
  if (typeof expectedRevision !== "number" || !Number.isSafeInteger(expectedRevision) ||
      expectedRevision < 0 || expectedRevision >= Number.MAX_SAFE_INTEGER ||
      !opaqueCiphertext(ciphertext, maxStateBytes)) return error(400, "invalid_account_state");

  const revision = expectedRevision + 1;
  const predicate = witnessedWritePredicate(lease, true, restoreGeneration);
  const witness = await readStateWitness(control, accountId);
  if (witness === null || (!lease && witness)) return error(409, "account_state_witness_conflict");
  if (lease) {
    if (!await canWriteUnderLease(db, predicate)) {
      // An adopted location can replay a committed response before it gets its first grant.
      const state = await verifiedCurrentState(db, control, accountId);
      guard();
      return state?.revision === revision && state.ciphertext === ciphertext
        ? json({ revision }) : error(409, "relay_write_lease_required");
    }
    return writeWitnessedState(db, control, accountId, { revision, ciphertext }, witness, predicate, guard,
      restoreGeneration === undefined ? lease.restoreGeneration : restoreGeneration);
  }
  guard();
  const updated = await updateState(db, accountId, { revision, ciphertext }, predicate);
  if (updated === 1) return json({ revision });

  guard();
  const state = await currentState(db, accountId);
  if (state?.revision === revision && state.ciphertext === ciphertext) return json({ revision });
  if (restoreGeneration !== undefined && !await canWriteUnderLease(db, predicate)) return error(503, "relay_restore_unavailable");
  return error(409, "account_state_revision_conflict");
}

type StateRow = NonNullable<Awaited<ReturnType<typeof currentState>>>;
type StatePredicate = ReturnType<typeof witnessedWritePredicate>;

function updateState(db: D1Database, accountId: string, next: StateRow, predicate: StatePredicate, priorCiphertext?: string) {
  const { revision, ciphertext } = next;
  if (revision === 1) {
    return db.prepare(`INSERT INTO opaque_account_state(account_id, revision, ciphertext)
      SELECT ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM opaque_account_state WHERE account_id = ?) AND ${predicate.sql} RETURNING 1 AS applied`)
      .bind(accountId, revision, ciphertext, accountId, ...predicate.bindings).first<number>("applied");
  }
  return db.prepare(`UPDATE opaque_account_state SET revision = ?, ciphertext = ? WHERE account_id = ?
      AND revision = ? AND ${predicate.sql}${priorCiphertext === undefined ? "" : " AND ciphertext = ?"} RETURNING 1 AS applied`)
    .bind(revision, ciphertext, accountId, revision - 1, ...predicate.bindings, ...(priorCiphertext === undefined ? [] : [priorCiphertext])).first<number>("applied");
}

async function writeWitnessedState(
  db: D1Database, control: R2Bucket, accountId: string, next: StateRow,
  witness: NonNullable<Awaited<ReturnType<typeof readStateWitness>>> | undefined,
  predicate: StatePredicate, guard: () => void, restoreGeneration: string | null,
) {
  const current = await currentState(db, accountId);
  const prior = await stateSnapshot(current);
  const target = await stateSnapshot(next);
  let pendingETag: string;
  if (witness?.record.state === "pending") {
    if (!sameState(target, witness.record.next) || (!sameState(prior, witness.record.prior) && !sameState(prior, target))) {
      return error(409, "account_state_witness_conflict");
    }
    pendingETag = witness.etag;
  } else {
    if (witness && !sameState(prior, witness.record.current)) return error(409, "account_state_witness_conflict");
    if (sameState(prior, target)) {
      guard();
      return json({ revision: next.revision });
    }
    if (prior.revision !== next.revision - 1) return error(409, "account_state_revision_conflict");
    if (!await restoreGenerationIsReady({ db, control }, restoreGeneration)) return error(503, "relay_restore_unavailable");
    guard();
    const pending = await putStateWitness(control, accountId, { state: "pending", prior, next: target }, witness?.etag);
    if (!pending) return error(409, "account_state_witness_conflict");
    pendingETag = pending.etag;
  }
  if (!sameState(prior, target)) {
    if (!await restoreGenerationIsReady({ db, control }, restoreGeneration)) return error(503, "relay_restore_unavailable");
    guard();
    await updateState(db, accountId, next, predicate, current?.ciphertext);
    if (!sameState(target, await stateSnapshot(await currentState(db, accountId)))) {
      return !await canWriteUnderLease(db, predicate) ? error(409, "relay_write_lease_required")
        : error(409, "account_state_witness_conflict");
    }
  }
  if (!await restoreGenerationIsReady({ db, control }, restoreGeneration)) return error(503, "relay_restore_unavailable");
  // This publishes the exact D1 result and can complete after the SQL write's lease expires.
  const published = await putStateWitness(control, accountId, { state: "committed", current: target }, pendingETag);
  if (!published) return error(503, "account_state_witness_unavailable");
  guard();
  return json({ revision: next.revision });
}

type PendingOperation = {
  issuer_id: string;
  operation_id: string;
  target_id: string;
  expires_at: number;
  ciphertext: string;
};

type Inbox = {
  db: D1Database;
  control: R2Bucket;
  accountId: string;
  actorId: string;
  lease?: WitnessedWriteLease;
  restoreGeneration?: string | null;
};

function pendingOperation(db: D1Database, accountId: string, issuer: string, operation: string) {
  return db.prepare("SELECT * FROM pending_operations WHERE account_id = ? AND issuer_id = ? AND operation_id = ?")
    .bind(accountId, issuer, operation).first<PendingOperation>();
}

export async function enqueueOperation(
  inbox: Inbox, body: Record<string, unknown>, now: number, isTarget: (id: string) => boolean,
  isRevokedIssuer: (id: string) => boolean, guard: () => void,
): Promise<Response> {
  const { operationId, targetEndpointId, expiresAt, ciphertext } = body;
  if (!canonicalBase64(operationId, 16) || !endpointId(targetEndpointId) ||
      typeof expiresAt !== "number" || !Number.isSafeInteger(expiresAt) ||
      expiresAt <= now || expiresAt > now + operationLifetime ||
      !opaqueCiphertext(ciphertext, maxOperationBytes)) return error(400, "invalid_pending_operation");
  const { db, control, accountId, actorId } = inbox;
  const intent = inbox.lease
    ? await inboxMutationIntent(["enqueue", actorId, operationId, targetEndpointId, expiresAt, ciphertext]) : undefined;
  const checkpoint = await checkInboxCheckpoint(inbox, guard, intent, inbox.restoreGeneration);
  if (checkpoint === null) return error(503, "relay_inbox_checkpoint_unavailable");
  const restore = restoreGenerationPredicate(inbox.restoreGeneration);
  if (await journalledAcknowledgement(db, accountId, actorId, operationId)) {
    return error(409, "pending_operation_already_acknowledged");
  }
  if (await control.head(acknowledgmentKey(accountId, actorId, operationId))) {
    if (!await usesWriteLeases(inbox, accountId)) {
      guard();
      await db.prepare(`DELETE FROM pending_operations WHERE account_id = ? AND issuer_id = ? AND operation_id = ?
        AND ${restore.sql}`).bind(accountId, actorId, operationId, ...restore.bindings).run();
    }
    return error(409, "pending_operation_already_acknowledged");
  }
  guard();
  const previous = await pendingOperation(db, accountId, actorId, operationId);
  guard();
  const cutoff = Date.now();
  if (expiresAt <= cutoff) return error(400, "invalid_pending_operation");
  if (previous) {
    return previous.target_id === targetEndpointId && previous.expires_at === expiresAt && previous.ciphertext === ciphertext
      ? json({ queued: true })
      : error(409, "pending_operation_conflict");
  }

  if (!isTarget(targetEndpointId)) return error(404, "pending_operation_target_unavailable");
  const issuers = await db.prepare("SELECT DISTINCT issuer_id FROM pending_operations WHERE account_id = ? AND expires_at > ?")
    .bind(accountId, cutoff).all<{ issuer_id: string }>();
  guard();
  if (!isTarget(targetEndpointId)) return error(404, "pending_operation_target_unavailable");
  const insertionTime = Date.now();
  if (expiresAt <= insertionTime) return error(400, "invalid_pending_operation");
  // Revoked clients can never regain access with the same key. Keep their evidence outside the live limits.
  const revoked = issuers.results.map(row => row.issuer_id).filter(isRevokedIssuer);
  const predicate = witnessedWritePredicate(inbox.lease, true, inbox.restoreGeneration);
  const write = intent ? await reserveInboxCheckpoint(inbox, checkpoint, intent, predicate, inbox.restoreGeneration, guard) : undefined;
  if (write instanceof Response) return write;
  const prior = inboxCheckpointPredicate(accountId, write);
  guard();
  const [, queued] = await db.batch([
    db.prepare(`DELETE FROM pending_operations WHERE account_id = ? AND expires_at <= ? AND ${predicate.sql}`)
      .bind(accountId, insertionTime, ...predicate.bindings),
    db.prepare(
      `WITH revoked_issuers AS (SELECT value FROM json_each(?))
       INSERT INTO pending_operations(account_id, issuer_id, operation_id, target_id, expires_at, ciphertext)
       SELECT ?, ?, ?, ?, ?, ?
       WHERE NOT EXISTS (SELECT 1 FROM inbox_acknowledgements
         WHERE account_id = ? AND issuer_id = ? AND operation_id = ?)
       AND ${predicate.sql} AND ${prior.sql} AND ? > unixepoch('subsec') * 1000
       AND EXISTS (SELECT COUNT(*) FROM pending_operations WHERE account_id = ?
         HAVING COUNT(*) < ?
         AND COUNT(*) FILTER (WHERE issuer_id NOT IN revoked_issuers) < ?
         AND COUNT(*) FILTER (WHERE issuer_id = ?) < ?
         AND COUNT(*) FILTER (WHERE target_id = ? AND issuer_id NOT IN revoked_issuers) < ?) RETURNING 1 AS applied`,
    ).bind(JSON.stringify(revoked), accountId, actorId, operationId, targetEndpointId, expiresAt, ciphertext,
      accountId, actorId, operationId, ...predicate.bindings, ...prior.bindings, expiresAt, accountId,
      maxRetainedOperations, maxPendingOperations, actorId, maxOperationsPerEndpoint, targetEndpointId, maxOperationsPerEndpoint),
    ...(write && inbox.lease ? [advanceInboxCheckpoint(inbox, write, inbox.lease.restoreGeneration)] : []),
  ]);
  if (write && !await publishInboxCheckpoint(inbox, write)) return error(503, "relay_inbox_checkpoint_unavailable");
  if (queued?.results.length === 1) return json({ queued: true }, 201);
  if (expiresAt <= Date.now()) return error(400, "invalid_pending_operation");
  if (inbox.lease && !await canWriteUnderLease(db, predicate)) return error(409, "relay_write_lease_required");
  if (!inbox.lease && inbox.restoreGeneration !== undefined && !await canWriteUnderLease(db, predicate)) {
    return error(503, "relay_restore_unavailable");
  }
  return await journalledAcknowledgement(db, accountId, actorId, operationId)
    ? error(409, "pending_operation_already_acknowledged") : error(429, "account_inbox_full");
}

export async function listOperations(
  inbox: Inbox, body: Record<string, unknown>, now: number, isIssuer: (id: string) => boolean, guard: () => void,
): Promise<Response | (() => Response)> {
  const { after } = body;
  if (after !== undefined && typeof after !== "string") return error(400, "invalid_inbox_cursor");
  const [afterIssuer = "", afterOperation = "", extra] = typeof after === "string" ? after.split("/") : [];
  if (after !== undefined && (extra !== undefined || !endpointId(afterIssuer) ||
      !canonicalBase64(afterOperation, 16))) return error(400, "invalid_inbox_cursor");

  const { db, control, accountId, actorId } = inbox;
  const checkpoint = await checkInboxCheckpoint(inbox, guard, undefined, inbox.restoreGeneration);
  if (checkpoint === null) return error(503, "relay_inbox_checkpoint_unavailable");
  const result = await db.prepare(
    `SELECT issuer_id, operation_id, target_id, expires_at, ciphertext FROM pending_operations
     WHERE account_id = ? AND target_id = ? AND expires_at > ? AND (issuer_id, operation_id) > (?, ?)
       AND NOT EXISTS (SELECT 1 FROM inbox_acknowledgements ack WHERE ack.account_id = pending_operations.account_id
         AND ack.issuer_id = pending_operations.issuer_id AND ack.operation_id = pending_operations.operation_id)
     ORDER BY issuer_id, operation_id LIMIT ?`,
  ).bind(accountId, actorId, now, afterIssuer, afterOperation, inboxPageSize + 1).all<PendingOperation>();
  const page = result.results.slice(0, inboxPageSize);
  guard();
  const lookups = await Promise.allSettled(page.map(async (row) => {
    const [acknowledged, revoked] = await Promise.all([
      control.head(acknowledgmentKey(accountId, row.issuer_id, row.operation_id)),
      endpointRevocation(control, accountId, row.issuer_id),
    ]);
    return { row, acknowledged: !!acknowledged, revoked: !!revoked };
  }));
  const checked = lookups.map((lookup) => {
    if (lookup.status === "rejected") throw lookup.reason;
    return lookup.value;
  });
  const current = await checkInboxCheckpoint(inbox, guard, undefined, inbox.restoreGeneration);
  if (current === null || current?.etag !== checkpoint?.etag) return error(503, "relay_inbox_checkpoint_unavailable");
  const suppressed = checked.filter(({ acknowledged }) => acknowledged).map(({ row }) => [row.issuer_id, row.operation_id]);
  if (suppressed.length > 0 && !await usesWriteLeases(inbox, accountId)) {
    guard();
    const restore = restoreGenerationPredicate(inbox.restoreGeneration);
    await db.prepare(`DELETE FROM pending_operations WHERE account_id = ? AND target_id = ?
      AND (issuer_id, operation_id) IN (SELECT value ->> 0, value ->> 1 FROM json_each(?)) AND ${restore.sql}`)
      .bind(accountId, actorId, JSON.stringify(suppressed), ...restore.bindings).run();
  }
  const last = page.at(-1);
  return () => {
    const now = Date.now();
    const operations = checked.filter(({ row, acknowledged, revoked }) =>
      !acknowledged && !revoked && row.expires_at > now && isIssuer(row.issuer_id),
    ).map(({ row }) => ({
      operationId: row.operation_id, issuerEndpointId: row.issuer_id, expiresAt: row.expires_at, ciphertext: row.ciphertext,
    }));
    return json({ operations, next: result.results.length > inboxPageSize && last
      ? last.issuer_id + "/" + last.operation_id : null });
  };
}

export async function acknowledgeOperation(
  inbox: Inbox, body: Record<string, unknown>, guard: () => void, allowNew = true,
): Promise<Response> {
  const { operationId, issuerEndpointId } = body;
  if (!canonicalBase64(operationId, 16) || !endpointId(issuerEndpointId)) {
    return error(400, "invalid_pending_operation");
  }

  const { db, control, accountId, actorId } = inbox;
  if (!allowNew || await usesWriteLeases(inbox, accountId)) {
    return acknowledgeLeasedOperation(inbox, issuerEndpointId, operationId, guard, allowNew);
  }
  guard();
  const key = acknowledgmentKey(accountId, issuerEndpointId, operationId);
  const operation = await pendingOperation(db, accountId, issuerEndpointId, operationId);
  guard();
  const known = await control.head(key);
  if (known && known.customMetadata?.targetEndpointId !== actorId) return error(404, "pending_operation_unavailable");
  if (!known) {
    if (operation?.target_id !== actorId || operation.expires_at <= Date.now()) return error(404, "pending_operation_unavailable");
    // Record suppression first so a retry or database restore cannot expose an acknowledged operation.
    guard();
    if (!await restoreGenerationIsReady(inbox, inbox.restoreGeneration)) return error(503, "relay_restore_unavailable");
    guard();
    const committed = await control.put(key, "", {
      onlyIf: { etagDoesNotMatch: "*" },
      customMetadata: { targetEndpointId: actorId, expiresAt: String(operation.expires_at) },
    });
    if (!committed) {
      guard();
      const existing = await control.head(key);
      if (existing?.customMetadata?.targetEndpointId !== actorId) return error(503, "pending_operation_ack_unavailable");
    }
  }
  guard();
  const restore = restoreGenerationPredicate(inbox.restoreGeneration);
  await db.prepare(`DELETE FROM pending_operations WHERE account_id = ? AND issuer_id = ? AND operation_id = ? AND target_id = ?
    AND ${restore.sql}`).bind(accountId, issuerEndpointId, operationId, actorId, ...restore.bindings).run();
  return json({ acknowledged: true });
}

export async function pruneExpiredOperations(db: D1Database, cutoff: number): Promise<void> {
  await db.prepare(
    `DELETE FROM pending_operations WHERE rowid IN (
      SELECT rowid FROM pending_operations WHERE expires_at <= ?
        AND NOT EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = pending_operations.account_id)
        AND NOT EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id = pending_operations.account_id AND sealed = 1)
        ORDER BY expires_at LIMIT 500
    )`,
  ).bind(cutoff).run();
}
