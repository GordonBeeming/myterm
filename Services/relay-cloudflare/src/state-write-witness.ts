import { sha256, utf8 } from "./crypto";
import { endpointId } from "./endpoint-proof";

export type CurrentState = { revision: number; ciphertext: string };
type Snapshot = { revision: number; digest: string | null };
export type StateWitness = { state: "committed"; current: Snapshot } | { state: "pending"; prior: Snapshot; next: Snapshot };

function key(accountId: string) {
  return "relay-write-leases/account-state/v1/" + accountId;
}

export function currentState(db: D1Database, accountId: string): Promise<CurrentState | null> {
  return db.prepare("SELECT revision, ciphertext FROM opaque_account_state WHERE account_id = ?")
    .bind(accountId).first<CurrentState>();
}

export async function stateSnapshot(row: CurrentState | null): Promise<Snapshot> {
  return row ? { revision: row.revision, digest: await sha256(utf8(row.ciphertext)) } : { revision: 0, digest: null };
}

export function sameState(left: Snapshot, right: Snapshot): boolean {
  return left.revision === right.revision && left.digest === right.digest;
}

function snapshot(value: unknown): Snapshot | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { revision, digest } = value as Record<string, unknown>;
  if (typeof revision === "number" && Number.isSafeInteger(revision) &&
      (revision === 0 ? digest === null : revision > 0 && endpointId(digest))) {
    return { revision, digest: digest as string | null };
  }
}

export async function readStateWitness(control: R2Bucket, accountId: string): Promise<{ record: StateWitness; etag: string } | null | undefined> {
  const saved = await control.get(key(accountId));
  if (!saved) return undefined;
  if (saved.size > 512) return null;
  try {
    const text = await saved.text();
    const value: unknown = JSON.parse(text);
    if (!value || typeof value !== "object") return null;
    const fields = value as Record<string, unknown>;
    let record: StateWitness | undefined;
    if (fields.state === "committed") {
      const current = snapshot(fields.current);
      if (current && current.revision > 0) record = { state: "committed", current };
    } else if (fields.state === "pending") {
      const prior = snapshot(fields.prior);
      const next = snapshot(fields.next);
      if (prior && next && next.revision === prior.revision + 1) record = { state: "pending", prior, next };
    }
    return record && JSON.stringify(record) === text ? { record, etag: saved.etag } : null;
  } catch {
    return null;
  }
}

export function putStateWitness(control: R2Bucket, accountId: string, record: StateWitness, etag?: string) {
  return control.put(key(accountId), JSON.stringify(record), {
    onlyIf: etag === undefined ? { etagDoesNotMatch: "*" } : { etagMatches: etag },
  });
}

export async function verifiedCurrentState(
  db: D1Database, control: R2Bucket, accountId: string,
): Promise<CurrentState | null | undefined> {
  const witness = await readStateWitness(control, accountId);
  if (witness === null || witness?.record.state === "pending") return undefined;
  const row = await currentState(db, accountId);
  if (witness && !sameState(witness.record.current, await stateSnapshot(row))) return undefined;
  return row;
}
