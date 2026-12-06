import { canWriteUnderLease, type witnessedWritePredicate } from "./account-write-leases";
import { randomToken, sha256, utf8 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { error } from "./http";
import { readyRestoreGate, restoreGenerationIsReady, restoreGenerationPredicate } from "./restore-interlock";

type Store = { db: D1Database; control: R2Bucket; accountId: string };
type Pending = { state: "pending"; prior: string | null; next: string; intent: string };
type Checkpoint = { state: "committed"; stamp: string } | Pending;
type Saved = { checkpoint: Checkpoint; etag: string };
type Write = { pending: Pending; etag: string };

const key = (accountId: string) => "relay-write-leases/inbox-mutation/v1/" + accountId;

function stamp({ db, accountId }: Store) {
  return db.prepare("SELECT stamp FROM relay_inbox_mutation_checkpoint WHERE account_id = ?")
    .bind(accountId).first<string>("stamp");
}

async function read({ control, accountId }: Store): Promise<Saved | null | undefined> {
  const saved = await control.get(key(accountId));
  if (!saved) return undefined;
  if (saved.size > 512) return null;
  try {
    const body = await saved.text();
    const fields = JSON.parse(body);
    if (!fields || typeof fields !== "object") return null;
    let checkpoint: Checkpoint | undefined;
    if (fields.state === "committed" && endpointId(fields.stamp)) {
      checkpoint = { state: "committed", stamp: fields.stamp };
    } else if (fields.state === "pending" && (fields.prior === null || endpointId(fields.prior)) &&
        endpointId(fields.next) && fields.prior !== fields.next && endpointId(fields.intent)) {
      checkpoint = { state: "pending", prior: fields.prior, next: fields.next, intent: fields.intent };
    }
    return checkpoint && JSON.stringify(checkpoint) === body ? { checkpoint, etag: saved.etag } : null;
  } catch {
    return null;
  }
}

function put({ control, accountId }: Store, checkpoint: Checkpoint, etag?: string) {
  return control.put(key(accountId), JSON.stringify(checkpoint), {
    onlyIf: etag === undefined ? { etagDoesNotMatch: "*" } : { etagMatches: etag },
  });
}

export async function checkInboxCheckpoint(
  store: Store, guard: () => void, intent?: string, restoreGeneration?: string | null,
): Promise<Saved | null | undefined> {
  const saved = await read(store);
  if (saved === null) return null;
  const local = await stamp(store);
  if (!saved) return local === null ? undefined : null;
  const { checkpoint, etag } = saved;
  if (checkpoint.state === "committed") return local === checkpoint.stamp ? saved : null;
  if (local === checkpoint.prior) {
    if (intent === checkpoint.intent) return saved;
    // Settle an interrupted request with a no-op. Its original batch can still
    // win, but the shared prior stamp lets only one transaction take effect.
    const gate = await readyRestoreGate(store);
    if (!gate || (restoreGeneration !== undefined && gate.generation !== restoreGeneration)) return null;
    guard();
    await advanceInboxCheckpoint(store, { pending: checkpoint, etag }, gate.generation).run();
    if (await stamp(store) !== checkpoint.next) return null;
  } else if (local !== checkpoint.next) {
    return null;
  }
  guard();
  const committed: Checkpoint = { state: "committed", stamp: checkpoint.next };
  const resolved = await put(store, committed, etag);
  return resolved ? { checkpoint: committed, etag: resolved.etag } : null;
}

export function inboxMutationIntent(fields: (string | number)[]) {
  return sha256(utf8(JSON.stringify(fields)));
}

export async function reserveInboxCheckpoint(
  store: Store, saved: Saved | undefined, intent: string,
  predicate: ReturnType<typeof witnessedWritePredicate>, restoreGeneration: string | null | undefined, guard: () => void,
): Promise<Write | Response> {
  if (!await restoreGenerationIsReady(store, restoreGeneration)) return error(503, "relay_restore_unavailable");
  if (!await canWriteUnderLease(store.db, predicate)) return error(409, "relay_write_lease_required");
  guard();
  if (saved?.checkpoint.state === "pending") return { pending: saved.checkpoint, etag: saved.etag };
  const pending: Pending = { state: "pending", prior: saved?.checkpoint.stamp ?? null,
    next: await sha256(utf8(randomToken())), intent };
  guard();
  const reserved = await put(store, pending, saved?.etag);
  return reserved ? { pending, etag: reserved.etag } : error(503, "relay_inbox_checkpoint_unavailable");
}

export function inboxCheckpointPredicate(accountId: string, write?: Write) {
  return write ? {
    sql: "(SELECT stamp FROM relay_inbox_mutation_checkpoint WHERE account_id = ?) IS ?",
    bindings: [accountId, write.pending.prior],
  } : { sql: "1", bindings: [] };
}

export function advanceInboxCheckpoint({ db, accountId }: Store, write: Write, generation: string | null) {
  const prior = inboxCheckpointPredicate(accountId, write);
  const restore = restoreGenerationPredicate(generation);
  return db.prepare(`INSERT INTO relay_inbox_mutation_checkpoint (account_id, stamp)
    SELECT ?, ? WHERE ${prior.sql} AND ${restore.sql}
    ON CONFLICT (account_id) DO UPDATE SET stamp = excluded.stamp`)
    .bind(accountId, write.pending.next, ...prior.bindings, ...restore.bindings);
}

export async function publishInboxCheckpoint(store: Store, { pending, etag }: Write): Promise<boolean> {
  if (await stamp(store) !== pending.next) return false;
  return !!await put(store, { state: "committed", stamp: pending.next }, etag);
}

// Restore must prove the isolated D1 snapshot carries the same inbox authority as current R2.
export async function restoredInboxCheckpointIsCurrent(store: Store): Promise<boolean> {
  const current = await read(store);
  const mounted = await stamp(store);
  return current === undefined ? mounted === null :
    current?.checkpoint.state === "committed" && current.checkpoint.stamp === mounted;
}
