const deletionKey = (accountId: string) => "relay-suppression/deletion/v1/" + accountId;
const revocationKey = (accountId: string, endpointId: string) => "relay-suppression/revocation/v1/" + accountId + "/" + endpointId;
const removalKey = (accountId: string, endpointId: string) => "relay-suppression/routing-removal/v1/" + accountId + "/" + endpointId;

export class SuppressionWriteRejected extends Error {}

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
    if (!record) throw new SuppressionWriteRejected("relay_suppression_write_rejected", { cause });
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
