import { endpointId } from "./endpoint-proof";

const key = "relay-restore-interlock/v1";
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
