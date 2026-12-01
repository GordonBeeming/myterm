import { Buffer } from "node:buffer";
import { canonicalBase64 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { error, json } from "./http";

// Leave room for the revision and JSON envelope within the native client's 64 KiB response limit.
const maxStateBytes = 48 * 1024 - 128;
const maxOperationBytes = 8 * 1024;
export const maxStateRequestBytes = Math.ceil(maxStateBytes * 4 / 3) + 1024;
export const maxInboxRequestBytes = Math.ceil(maxOperationBytes * 4 / 3) + 1024;
const operationLifetime = 7 * 24 * 60 * 60 * 1000;
const maxPendingOperations = 256;
const maxOperationsPerEndpoint = 64;
const maxRetainedOperations = 512;
// Five maximum-sized base64url operations plus their metadata fit in 64 KiB.
const inboxPageSize = 5;

function opaqueCiphertext(value: unknown, maxBytes: number): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= Math.ceil(maxBytes * 4 / 3) &&
    Buffer.from(value, "base64url").toString("base64url") === value;
}

type CurrentState = { revision: number; ciphertext: string };

function currentState(db: D1Database, accountId: string): Promise<CurrentState | null> {
  return db.prepare("SELECT revision, ciphertext FROM opaque_account_state WHERE account_id = ?")
    .bind(accountId).first<CurrentState>();
}

export async function readState(db: D1Database, accountId: string): Promise<Response> {
  const state = await currentState(db, accountId);
  return state === null ? error(404, "account_state_unavailable") : json(state);
}

export async function writeState(
  db: D1Database, accountId: string, body: Record<string, unknown>, guard: () => void,
): Promise<Response> {
  const { expectedRevision, ciphertext } = body;
  if (typeof expectedRevision !== "number" || !Number.isSafeInteger(expectedRevision) ||
      expectedRevision < 0 || expectedRevision >= Number.MAX_SAFE_INTEGER ||
      !opaqueCiphertext(ciphertext, maxStateBytes)) return error(400, "invalid_account_state");

  // Keep compare-and-set atomic at the database, including after a restart or timed-out response.
  const revision = expectedRevision + 1;
  guard();
  const updated = expectedRevision === 0
    ? await db.prepare(`INSERT INTO opaque_account_state(account_id, revision, ciphertext)
      VALUES (?, ?, ?) ON CONFLICT(account_id) DO NOTHING`)
      .bind(accountId, revision, ciphertext).run()
    : await db.prepare("UPDATE opaque_account_state SET revision = ?, ciphertext = ? WHERE account_id = ? AND revision = ?")
      .bind(revision, ciphertext, accountId, expectedRevision).run();
  if (updated.meta.changes === 1) return json({ revision });

  guard();
  const state = await currentState(db, accountId);
  if (state?.revision === revision && state.ciphertext === ciphertext) return json({ revision });
  return error(409, "account_state_revision_conflict");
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
};

function pendingOperation(db: D1Database, accountId: string, issuer: string, operation: string) {
  return db.prepare("SELECT * FROM pending_operations WHERE account_id = ? AND issuer_id = ? AND operation_id = ?")
    .bind(accountId, issuer, operation).first<PendingOperation>();
}

function acknowledgmentKey(accountId: string, issuer: string, operation: string) {
  return "pending-operations/acknowledged/v1/" + [accountId, issuer, operation].join("/");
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
  if (await control.head(acknowledgmentKey(accountId, actorId, operationId))) {
    guard();
    await db.prepare("DELETE FROM pending_operations WHERE account_id = ? AND issuer_id = ? AND operation_id = ?")
      .bind(accountId, actorId, operationId).run();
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
  const [, queued] = await db.batch([
    db.prepare("DELETE FROM pending_operations WHERE account_id = ? AND expires_at <= ?").bind(accountId, insertionTime),
    db.prepare(
      `WITH revoked_issuers AS (SELECT value FROM json_each(?))
       INSERT INTO pending_operations(account_id, issuer_id, operation_id, target_id, expires_at, ciphertext)
       SELECT ?, ?, ?, ?, ?, ?
       WHERE EXISTS (SELECT COUNT(*) FROM pending_operations WHERE account_id = ?
         HAVING COUNT(*) < ?
         AND COUNT(*) FILTER (WHERE issuer_id NOT IN revoked_issuers) < ?
         AND COUNT(*) FILTER (WHERE issuer_id = ?) < ?
         AND COUNT(*) FILTER (WHERE target_id = ? AND issuer_id NOT IN revoked_issuers) < ?)`,
    ).bind(JSON.stringify(revoked), accountId, actorId, operationId, targetEndpointId, expiresAt, ciphertext, accountId,
      maxRetainedOperations, maxPendingOperations, actorId, maxOperationsPerEndpoint, targetEndpointId, maxOperationsPerEndpoint),
  ]);
  return queued?.meta.changes === 1 ? json({ queued: true }, 201) : error(429, "account_inbox_full");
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
  const result = await db.prepare(
    `SELECT issuer_id, operation_id, target_id, expires_at, ciphertext FROM pending_operations
     WHERE account_id = ? AND target_id = ? AND expires_at > ? AND (issuer_id, operation_id) > (?, ?)
     ORDER BY issuer_id, operation_id LIMIT ?`,
  ).bind(accountId, actorId, now, afterIssuer, afterOperation, inboxPageSize + 1).all<PendingOperation>();
  const page = result.results.slice(0, inboxPageSize);
  guard();
  const lookups = await Promise.allSettled(page.map(async (row) => ({
    row, acknowledged: !!await control.head(acknowledgmentKey(accountId, row.issuer_id, row.operation_id)),
  })));
  const checked = lookups.map((lookup) => {
    if (lookup.status === "rejected") throw lookup.reason;
    return lookup.value;
  });
  const suppressed = checked.filter(({ acknowledged }) => acknowledged).map(({ row }) => [row.issuer_id, row.operation_id]);
  if (suppressed.length > 0) {
    guard();
    await db.prepare(`DELETE FROM pending_operations WHERE account_id = ? AND target_id = ?
      AND (issuer_id, operation_id) IN (SELECT value ->> 0, value ->> 1 FROM json_each(?))`)
      .bind(accountId, actorId, JSON.stringify(suppressed)).run();
  }
  const last = page.at(-1);
  return () => {
    const now = Date.now();
    const operations = checked.filter(({ row, acknowledged }) =>
      !acknowledged && row.expires_at > now && isIssuer(row.issuer_id),
    ).map(({ row }) => ({
      operationId: row.operation_id, issuerEndpointId: row.issuer_id, expiresAt: row.expires_at, ciphertext: row.ciphertext,
    }));
    return json({ operations, next: result.results.length > inboxPageSize && last
      ? last.issuer_id + "/" + last.operation_id : null });
  };
}

export async function acknowledgeOperation(
  inbox: Inbox, body: Record<string, unknown>, guard: () => void,
): Promise<Response> {
  const { operationId, issuerEndpointId } = body;
  if (!canonicalBase64(operationId, 16) || !endpointId(issuerEndpointId)) {
    return error(400, "invalid_pending_operation");
  }

  const { db, control, accountId, actorId } = inbox;
  const key = acknowledgmentKey(accountId, issuerEndpointId, operationId);
  const operation = await pendingOperation(db, accountId, issuerEndpointId, operationId);
  guard();
  const known = await control.head(key);
  if (known && known.customMetadata?.targetEndpointId !== actorId) return error(404, "pending_operation_unavailable");
  if (!known) {
    if (operation?.target_id !== actorId || operation.expires_at <= Date.now()) return error(404, "pending_operation_unavailable");
    // Record suppression first so a retry or database restore cannot expose an acknowledged operation.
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
  await db.prepare("DELETE FROM pending_operations WHERE account_id = ? AND issuer_id = ? AND operation_id = ? AND target_id = ?")
    .bind(accountId, issuerEndpointId, operationId, actorId).run();
  return json({ acknowledged: true });
}

export async function pruneExpiredOperations(db: D1Database, cutoff: number): Promise<void> {
  await db.prepare(
    `DELETE FROM pending_operations WHERE rowid IN (
      SELECT rowid FROM pending_operations WHERE expires_at <= ? ORDER BY expires_at LIMIT 500
    )`,
  ).bind(cutoff).run();
}
