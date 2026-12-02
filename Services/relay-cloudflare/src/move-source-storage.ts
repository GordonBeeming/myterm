import { inboxPageSize, maxOperationBytes, maxStateBytes, opaqueCiphertext } from "./account-storage";
import { usesWriteLeases } from "./account-write-leases";
import { canonicalBase64 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { error, json } from "./http";
import { acknowledgmentPrefix, listJournalledAcknowledgements, type Acknowledgement } from "./inbox-acknowledgements";
import { checkInboxCheckpoint } from "./inbox-mutation-checkpoint";
import { maxMoveTransferBytes } from "./move-manifest";
import { sourceFence, type SourceFence } from "./move-source";
import { relayStorageDigests, relayStorageFrames, relayStorageSections } from "./move-storage-section";
import { verifiedCurrentState } from "./state-write-witness";

const acknowledgmentPageSize = 64;

export async function sourceMoveStorage(
  db: D1Database, control: R2Bucket, accountId: string, actor: string,
  body: Record<string, unknown>, verifyCurrentActor: () => void,
  routing: (fence: SourceFence, after?: string) => Response,
): Promise<Response> {
  const { requestId, ticketDigest, section, after } = body;
  if (!endpointId(requestId) || !endpointId(ticketDigest) ||
      (section !== "currentState" && section !== "pendingOperations" && section !== "inboxAcknowledgements" && section !== "routingProjection") ||
      (after !== undefined && (typeof after !== "string" || after.length === 0 || after.length > 1024)) ||
      (section === "currentState" && after !== undefined) || Object.keys(body).length !== (after === undefined ? 4 : 5)) {
    return error(400, "invalid_source_move_storage_request");
  }
  const fence = await sourceFence(db, accountId);
  if (!fence || fence.issuer_endpoint_id !== actor || fence.request_id !== requestId ||
      fence.ticket_digest !== ticketDigest || fence.ticket_expiry <= Date.now()) {
    return error(409, "source_move_storage_unavailable");
  }
  if ((section === "pendingOperations" || section === "inboxAcknowledgements") &&
      await checkInboxCheckpoint({ db, control, accountId }, verifyCurrentActor) === null) {
    return error(503, "relay_inbox_checkpoint_unavailable");
  }
  const payload = section === "currentState" ? await sourceState(db, control, accountId, fence.state_revision)
    : section === "pendingOperations" ? await sourceInbox(db, accountId, after)
    : section === "inboxAcknowledgements" ? await sourceAcknowledgments(db, control, accountId, after)
    : routing(fence, after);
  verifyCurrentActor();
  const current = await sourceFence(db, accountId);
  if (current?.finish_digest !== fence.finish_digest || fence.ticket_expiry <= Date.now()) {
    return error(409, "source_move_storage_unavailable");
  }
  return payload;
}

async function sourceState(db: D1Database, control: R2Bucket, accountId: string, revision: number): Promise<Response> {
  const record = await readSourceState(db, control, accountId, revision);
  return record === undefined ? error(503, "source_move_storage_invalid") : json({ record, version: 1 });
}

async function readSourceState(db: D1Database, control: R2Bucket, accountId: string, revision: number) {
  const record = await verifiedCurrentState(db, control, accountId);
  if (record === undefined || (record?.revision ?? 0) !== revision || (record && !opaqueCiphertext(record.ciphertext, maxStateBytes))) {
    return undefined;
  }
  return record && { ciphertext: record.ciphertext, revision: record.revision };
}

type InboxRecord = { ciphertext: string; expiresAt: number; issuerEndpointId: string; operationId: string; targetEndpointId: string };
function validInboxRecord(value: Omit<InboxRecord, "ciphertext">): boolean {
  return Number.isSafeInteger(value.expiresAt) && value.expiresAt > 0 && endpointId(value.issuerEndpointId) &&
    endpointId(value.targetEndpointId) && canonicalBase64(value.operationId, 16);
}

async function sourceInbox(db: D1Database, accountId: string, after?: string): Promise<Response> {
  const [issuer = "", operation = "", extra] = after?.split("/") ?? [];
  if (after !== undefined && (!endpointId(issuer) || !canonicalBase64(operation, 16) || extra !== undefined)) {
    return error(400, "invalid_source_move_storage_cursor");
  }
  const page = await readSourceInbox(db, accountId, issuer, operation);
  return page ? json({ records: page.records, version: 1, next: page.next }) : error(503, "source_move_storage_invalid");
}

async function readSourceInbox(db: D1Database, accountId: string, issuer: string, operation: string) {
  const { results } = await db.prepare(`SELECT ciphertext, expires_at AS expiresAt, issuer_id AS issuerEndpointId,
    operation_id AS operationId, target_id AS targetEndpointId FROM pending_operations WHERE account_id = ?
    AND (issuer_id, operation_id) > (?, ?) ORDER BY issuer_id, operation_id LIMIT ?`)
    .bind(accountId, issuer, operation, inboxPageSize + 1).all<InboxRecord>();
  const records = results.slice(0, inboxPageSize).map(({ ciphertext, expiresAt, issuerEndpointId, operationId, targetEndpointId }) =>
    ({ ciphertext, expiresAt, issuerEndpointId, operationId, targetEndpointId }));
  if (records.some(record => !validInboxRecord(record) || !opaqueCiphertext(record.ciphertext, maxOperationBytes))) {
    return undefined;
  }
  const last = records.at(-1);
  return { records, next: results.length > inboxPageSize && last ? last.issuerEndpointId + "/" + last.operationId : null };
}

async function sourceAcknowledgments(db: D1Database, control: R2Bucket, accountId: string, after?: string): Promise<Response> {
  const leased = await usesWriteLeases({ db, control }, accountId);
  if (leased && after !== undefined && !inboxCursor(after)) return error(400, "invalid_source_move_storage_cursor");
  const page = leased ? await readLeasedSourceAcknowledgements(db, control, accountId, acknowledgmentPageSize, after)
    : await readSourceAcknowledgments(control, accountId, acknowledgmentPageSize, after);
  return page ? json({ records: page.records, version: 1, next: page.next }) : error(503, "source_move_storage_invalid");
}

function acknowledgmentRecord(object: R2Object, prefix: string): Acknowledgement | undefined {
  if (!object.key.startsWith(prefix) || object.size !== 0) return undefined;
  const [issuerEndpointId = "", operationId = "", extra] = object.key.slice(prefix.length).split("/");
  const record = { expiresAt: Number(object.customMetadata?.expiresAt), issuerEndpointId, operationId,
    targetEndpointId: object.customMetadata?.targetEndpointId ?? "" };
  if (extra === undefined && validInboxRecord(record) && String(record.expiresAt) === object.customMetadata?.expiresAt) {
    return record;
  }
}

async function readSourceAcknowledgments(control: R2Bucket, accountId: string, limit: number, after?: string) {
  const prefix = acknowledgmentPrefix(accountId);
  const page = await control.list({ prefix, cursor: after, limit, include: ["customMetadata"] });
  const records: Acknowledgement[] = [];
  for (const object of page.objects) {
    const record = acknowledgmentRecord(object, prefix);
    if (!record) return undefined;
    records.push(record);
  }
  // R2's opaque cursor preserves its ordering even when a page contains fewer than the requested entries.
  if (page.truncated && (!page.cursor || page.cursor === after)) return undefined;
  return { records, next: page.truncated ? page.cursor : null };
}

function inboxCursor(value: string) {
  const [issuer, operation, extra] = value.split("/");
  if (extra === undefined && endpointId(issuer) && canonicalBase64(operation, 16)) return [issuer, operation] as const;
}

const operationKey = (record: Acknowledgement) => record.issuerEndpointId + "/" + record.operationId;

async function readLeasedSourceAcknowledgements(db: D1Database, control: R2Bucket, accountId: string, limit: number, after?: string) {
  const prefix = acknowledgmentPrefix(accountId);
  const [issuer, operation] = after === undefined ? ["", ""] : inboxCursor(after) ?? ["", ""];
  if (after !== undefined && !issuer) return undefined;
  const [remote, local] = await Promise.all([
    control.list({ prefix, startAfter: after === undefined ? undefined : prefix + after, limit, include: ["customMetadata"] }),
    listJournalledAcknowledgements(db, accountId, issuer, operation, limit + 1),
  ]);
  const merged = new Map<string, Acknowledgement>();
  let lastRemote = after ?? "";
  for (const object of remote.objects) {
    const record = acknowledgmentRecord(object, prefix);
    if (!record) return undefined;
    const key = operationKey(record);
    if (key <= lastRemote) return undefined;
    merged.set(key, record);
    lastRemote = key;
  }
  if (remote.truncated && remote.objects.length === 0) return undefined;
  for (const record of local) {
    if (!validInboxRecord(record)) return undefined;
    const key = operationKey(record);
    // R2 pages can be shorter than requested. Avoid skipping historical
    // records whose keys have yet to be inspected.
    if (remote.truncated && key > lastRemote) break;
    const marker = merged.get(key);
    if (marker && (marker.expiresAt !== record.expiresAt || marker.targetEndpointId !== record.targetEndpointId)) return undefined;
    merged.set(key, record);
  }
  const entries = [...merged].sort(([first], [second]) => first < second ? -1 : first > second ? 1 : 0);
  const page = entries.slice(0, limit);
  return { records: page.map(([, record]) => record),
    next: remote.truncated || entries.length > limit ? page.at(-1)?.[0] ?? null : null };
}

export async function sourceRelayStorageDigests(db: D1Database, control: R2Bucket, accountId: string,
  fence: SourceFence, expectedAcknowledgements: number) {
  if (await checkInboxCheckpoint({ db, control, accountId }, () => {}) === null) return undefined;
  if (!Number.isSafeInteger(fence.pending_operations) || fence.pending_operations < 0 || fence.pending_operations > 512) return undefined;
  const currentState = await readSourceState(db, control, accountId, fence.state_revision);
  if (currentState === undefined) return undefined;
  const pendingOperations: InboxRecord[] = [];
  let cursor = "";
  for (let page = 0; page <= Math.ceil(fence.pending_operations / inboxPageSize); page++) {
    const [issuer = "", operation = ""] = cursor.split("/");
    const result = await readSourceInbox(db, accountId, issuer, operation);
    if (!result || (result.next && result.next <= cursor)) return undefined;
    pendingOperations.push(...result.records);
    if (pendingOperations.length > fence.pending_operations) return undefined;
    cursor = result.next ?? "";
    if (!cursor) break;
  }
  if (cursor || pendingOperations.length !== fence.pending_operations) return undefined;

  const inboxAcknowledgements = await allSourceAcknowledgements(db, control, accountId, expectedAcknowledgements);
  if (!inboxAcknowledgements) return undefined;
  const frames = relayStorageFrames({ currentState, pendingOperations, inboxAcknowledgements });
  if (Object.values(frames).reduce((total, bytes) => total + bytes.byteLength, 0) > maxMoveTransferBytes) return undefined;
  const counts = { currentState: { records: currentState ? 1 : 0 }, pendingOperations: { records: pendingOperations.length },
    inboxAcknowledgements: { records: expectedAcknowledgements } };
  if (!relayStorageSections(frames, counts, fence.state_revision, fence.pending_operations)) return undefined;
  return relayStorageDigests(frames);
}

async function allSourceAcknowledgements(db: D1Database, control: R2Bucket, accountId: string, expected: number) {
  const records: Acknowledgement[] = [];
  const leased = await usesWriteLeases({ db, control }, accountId);
  let after: string | undefined;
  // Bound a signing request independently of the number of markers retained in R2.
  for (let page = 0; page < 32; page++) {
    const limit = Math.min(1000, expected - records.length + 1);
    const entries = leased ? await readLeasedSourceAcknowledgements(db, control, accountId, limit, after)
      : await readSourceAcknowledgments(control, accountId, limit, after);
    if (!entries) return undefined;
    records.push(...entries.records);
    if (records.length > expected) return undefined;
    if (!entries.next) return records.length === expected ? records : undefined;
    after = entries.next;
  }
}
