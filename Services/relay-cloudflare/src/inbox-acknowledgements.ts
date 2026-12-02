import { canWriteUnderLease, witnessedWritePredicate, type WitnessedWriteLease } from "./account-write-leases";
import { error, json } from "./http";
import { advanceInboxCheckpoint, checkInboxCheckpoint, inboxCheckpointPredicate, inboxMutationIntent, publishInboxCheckpoint, reserveInboxCheckpoint } from "./inbox-mutation-checkpoint";
import { restoreGenerationIsReady } from "./restore-interlock";

export const acknowledgmentPrefix = (accountId: string) => "pending-operations/acknowledged/v1/" + accountId + "/";
export function acknowledgmentKey(accountId: string, issuer: string, operation: string) {
  return acknowledgmentPrefix(accountId) + issuer + "/" + operation;
}

export type Acknowledgement = { expiresAt: number; issuerEndpointId: string; operationId: string; targetEndpointId: string };

const columns = "expires_at AS expiresAt, issuer_id AS issuerEndpointId, operation_id AS operationId, target_id AS targetEndpointId";

export function journalledAcknowledgement(db: D1Database, accountId: string, issuer: string, operation: string) {
  return db.prepare(`SELECT ${columns} FROM inbox_acknowledgements
    WHERE account_id = ? AND issuer_id = ? AND operation_id = ?`).bind(accountId, issuer, operation).first<Acknowledgement>();
}

export async function listJournalledAcknowledgements(db: D1Database, accountId: string, issuer: string, operation: string, limit: number) {
  return (await db.prepare(`SELECT ${columns} FROM inbox_acknowledgements
    WHERE account_id = ? AND (issuer_id, operation_id) > (?, ?) ORDER BY issuer_id, operation_id LIMIT ?`)
    .bind(accountId, issuer, operation, limit).all<Acknowledgement>()).results;
}

type Inbox = { db: D1Database; control: R2Bucket; accountId: string; actorId: string; lease?: WitnessedWriteLease;
  restoreGeneration?: string | null };

export async function acknowledgeLeasedOperation(
  { db, control, accountId, actorId, lease, restoreGeneration }: Inbox, issuer: string, operation: string,
  guard: () => void, allowNew: boolean,
): Promise<Response> {
  const key = acknowledgmentKey(accountId, issuer, operation);
  const store = { db, control, accountId };
  const intent = lease ? await inboxMutationIntent(["acknowledge", actorId, issuer, operation]) : undefined;
  const checkpoint = await checkInboxCheckpoint(store, guard, intent, restoreGeneration);
  if (checkpoint === null) return error(503, "relay_inbox_checkpoint_unavailable");
  let committed = await journalledAcknowledgement(db, accountId, issuer, operation);
  if (!committed) {
    const marker = await control.head(key);
    guard();
    if (marker) return marker.customMetadata?.targetEndpointId === actorId
      ? json({ acknowledged: true }) : error(404, "pending_operation_unavailable");
    if (!allowNew) return error(409, "relay_write_lease_required");
    const predicate = witnessedWritePredicate(lease, true, restoreGeneration);
    if (intent && checkpoint?.checkpoint.state !== "pending" && !await db.prepare(`SELECT 1 FROM pending_operations
      WHERE account_id = ? AND issuer_id = ? AND operation_id = ? AND target_id = ? AND expires_at > ?`)
      .bind(accountId, issuer, operation, actorId, Date.now()).first()) {
      return error(404, "pending_operation_unavailable");
    }
    const write = intent ? await reserveInboxCheckpoint(store, checkpoint, intent, predicate, restoreGeneration, guard) : undefined;
    if (write instanceof Response) return write;
    const prior = inboxCheckpointPredicate(accountId, write);
    guard();
    // The trigger removes the exact pending row in the same statement, and
    // aborts if the storage clock has passed the lease deadline.
    try {
      const insert = db.prepare(`INSERT INTO inbox_acknowledgements
        SELECT account_id, issuer_id, operation_id, target_id, expires_at FROM pending_operations
        WHERE account_id = ? AND issuer_id = ? AND operation_id = ? AND target_id = ?
          AND expires_at > unixepoch('subsec') * 1000 AND ${predicate.sql} AND ${prior.sql}
        ON CONFLICT(account_id, issuer_id, operation_id) DO NOTHING RETURNING ${columns}`)
        .bind(accountId, issuer, operation, actorId, ...predicate.bindings, ...prior.bindings);
      if (write && lease) {
        const [inserted] = await db.batch<Acknowledgement>([insert, advanceInboxCheckpoint(store, write, lease.restoreGeneration)]);
        if (!await publishInboxCheckpoint(store, write)) return error(503, "relay_inbox_checkpoint_unavailable");
        committed = inserted?.results[0] ?? null;
      } else {
        committed = await insert.first<Acknowledgement>();
      }
    } catch (cause) {
      if (cause instanceof Error && cause.message.includes("relay_write_lease_required")) {
        return error(409, "relay_write_lease_required");
      }
      throw cause;
    }
    committed ??= await journalledAcknowledgement(db, accountId, issuer, operation);
    if (!committed && lease && !await canWriteUnderLease(db, predicate)) return error(409, "relay_write_lease_required");
  }
  if (committed?.targetEndpointId !== actorId) return error(404, "pending_operation_unavailable");
  if (!await restoreGenerationIsReady({ db, control }, restoreGeneration)) return error(503, "relay_restore_unavailable");
  guard();
  const customMetadata = { targetEndpointId: committed.targetEndpointId, expiresAt: String(committed.expiresAt) };
  // Publication can safely finish after expiry. Authorization and the deletion
  // are already durable. A replay can only publish this exact tuple.
  const saved = await control.put(key, "", { onlyIf: { etagDoesNotMatch: "*" }, customMetadata });
  const published = saved ?? await control.head(key);
  return published?.size === 0 && published.customMetadata?.targetEndpointId === customMetadata.targetEndpointId &&
    published.customMetadata?.expiresAt === customMetadata.expiresAt
    ? json({ acknowledged: true }) : error(503, "pending_operation_ack_unavailable");
}
