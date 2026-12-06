const deletionPrefix = "relay-suppression/deletion/v1/";
const deletionKey = (accountId: string) => deletionPrefix + accountId;
const revocationKey = (accountId: string, endpointId: string) => "relay-suppression/revocation/v1/" + accountId + "/" + endpointId;
const removalKey = (accountId: string, endpointId: string) => "relay-suppression/routing-removal/v1/" + accountId + "/" + endpointId;

function markerTimestamp(record: R2Object, action: string): number {
  const metadata = record.customMetadata;
  const timestamp = Number(metadata?.timestamp);
  if (record.size !== 0 || metadata?.action !== action || metadata.epoch !== "1" ||
      !Number.isSafeInteger(timestamp) || timestamp <= 0) throw new Error("relay_suppression_evidence_invalid");
  return timestamp;
}

async function suppression(control: R2Bucket, key: string, action: string): Promise<number | null> {
  const record = await control.head(key);
  return record ? markerTimestamp(record, action) : null;
}

async function suppress(control: R2Bucket, key: string, action: string, timestamp: number): Promise<number> {
  let record: R2Object | null;
  try {
    record = await control.put(key, "", {
      onlyIf: { etagDoesNotMatch: "*" },
      customMetadata: { action, epoch: "1", timestamp: String(timestamp) },
    });
  } catch (cause) {
    // A lost write reply does not establish whether R2 committed the record.
    record = await control.head(key);
    if (!record) throw cause;
  }
  record ??= await control.head(key);
  if (!record) throw new Error("relay_suppression_write_unavailable");
  return markerTimestamp(record, action);
}

export function accountDeletion(control: R2Bucket, accountId: string) {
  return suppression(control, deletionKey(accountId), "delete");
}

export async function endpointRevocation(control: R2Bucket, accountId: string, endpointId: string) {
  const [removal, revoked] = await Promise.all([
    suppression(control, removalKey(accountId, endpointId), "routing-remove"),
    suppression(control, revocationKey(accountId, endpointId), "revoke"),
  ]);
  return removal ? "routing-remove" : revoked ? "revoke" : null;
}

export function recordEndpointRevocation(control: R2Bucket, accountId: string, endpointId: string, timestamp: number) {
  return suppress(control, revocationKey(accountId, endpointId), "revoke", timestamp);
}

export function recordRoutingRemoval(control: R2Bucket, accountId: string, endpointId: string, timestamp: number) {
  return suppress(control, removalKey(accountId, endpointId), "routing-remove", timestamp);
}

// Account deletion callers must acquire the publication fence in backup-publication.ts first.
export function commitAccountDeletion(control: R2Bucket, accountId: string, timestamp: number) {
  return suppress(control, deletionKey(accountId), "delete", timestamp);
}


const activeDeletionPrefix = "relay-active-deletion-queue/v1/";

export function activeDeletionKey(accountId: string, timestamp: number) {
  return activeDeletionPrefix + String(timestamp).padStart(16, "0") + "/" + accountId;
}

export async function queueActiveDeletion(control: R2Bucket, accountId: string, timestamp: number) {
  await suppress(control, activeDeletionKey(accountId, timestamp), "active-delete", timestamp);
}

export async function listActiveDeletions(control: R2Bucket, cursor?: string) {
  const page = await control.list({ prefix: activeDeletionPrefix, include: ["customMetadata"], limit: 8, cursor });
  const tasks = page.objects.map(object => {
    const timestamp = markerTimestamp(object, "active-delete");
    const expectedPrefix = activeDeletionPrefix + String(timestamp).padStart(16, "0") + "/";
    if (!object.key.startsWith(expectedPrefix)) throw new Error("relay_suppression_evidence_invalid");
    return { key: object.key, accountId: object.key.slice(expectedPrefix.length), timestamp };
  });
  return { tasks, cursor: page.truncated ? page.cursor : null };
}
