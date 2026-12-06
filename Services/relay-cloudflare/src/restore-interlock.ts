import { endpointId } from "./endpoint-proof";
import { sha256, utf8 } from "./crypto";
import { RelayRequestError } from "./http";

const key = "relay-restore-interlock/v1";
const evidencePrefix = "relay-restore-live-evidence/v1/";
type Store = { db: D1Database; control: R2Bucket };
type ReadyRestoreGate = { generation: string | null };

export function restoreGenerationPredicate(generation: string | null | undefined) {
  return generation === undefined
    ? { sql: "1", bindings: [] }
    : { sql: "(SELECT generation FROM relay_restore_control WHERE singleton = 1) IS ?", bindings: [generation] };
}

export async function restoreGenerationIsReady(store: Store, generation: string | null | undefined): Promise<boolean> {
  return generation === undefined || (await readyRestoreGate(store))?.generation === generation;
}

// R2 is outside D1's backup scope. A deleted marker cannot reopen a database
// already stamped with an accepted restore generation.
export async function readyRestoreGate({ db, control }: Store): Promise<ReadyRestoreGate | null> {
  try {
    const marker = await control.get(key);
    let expected: string | null = null;
    if (marker) {
      if (marker.size > 128) return null;
      const text = await marker.text();
      const record = JSON.parse(text) as { generation?: unknown; state?: unknown } | null;
      if (!record || record.state !== "ready" || !endpointId(record.generation) ||
          text !== JSON.stringify({ generation: record.generation, state: "ready" })) return null;
      expected = record.generation;
    }
    const row = await db.prepare("SELECT generation FROM relay_restore_control WHERE singleton = 1")
      .first<ReadyRestoreGate>();
    const generation = row?.generation ?? null;
    return generation === expected ? { generation } : null;
  } catch {
    return null;
  }
}

// The restore driver may write only against this exact operator-paused generation.
export async function pausedRestoreGate(control: R2Bucket, generation: string): Promise<{ etag: string; pausedAt: number } | null> {
  if (!endpointId(generation)) return null;
  const marker = await control.get(key);
  if (!marker || marker.size > 128 || await marker.text() !== JSON.stringify({ generation, state: "paused" })) return null;
  return { etag: marker.etag, pausedAt: marker.uploaded.getTime() };
}

export async function acceptPausedRestore(control: R2Bucket, generation: string, etag: string): Promise<boolean> {
  return !!await control.put(key, JSON.stringify({ generation, state: "ready" }), { onlyIf: { etagMatches: etag } });
}

export async function restoreEvidenceDrained(control: R2Bucket): Promise<boolean> {
  const pending = await control.list({ prefix: evidencePrefix, limit: 1 });
  return pending.objects.length === 0 && !pending.truncated;
}

// The caller supplies the stable identity of a conditional write whose exact retry converges on
// the same evidence. A successful exact operation can then clear a reservation after a lost reply.
export async function withLiveRestoreEvidence<T>(store: Store, generation: string | null | undefined,
  evidenceId: string, write: () => Promise<T>): Promise<T> {
  const prefix = evidencePrefix + await sha256(utf8(evidenceId)) + "/";
  const reservation = prefix + crypto.randomUUID();
  await store.control.put(reservation, "");
  const gate = await readyRestoreGate(store);
  if (!gate || (generation !== undefined && gate.generation !== generation)) {
    await store.control.delete(reservation);
    throw new RelayRequestError(503, "relay_restore_unavailable");
  }
  // A throw can leave the write in flight. Keep its reservation until an exact retry confirms
  // an outcome. The restore reads the paused marker before checking for these reservations.
  const value = await write();
  // Each invocation owns its reservation. An exact confirmed retry can also clear older
  // reservations for that same conditional write, including after a lost reply.
  const previous = await store.control.list({ prefix, limit: 128 });
  await store.control.delete([reservation, ...previous.objects.filter(object => object.key !== reservation).map(object => object.key)]);
  return value;
}
