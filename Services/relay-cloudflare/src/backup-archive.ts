import { canonicalBase64, fromBase64Url, sha256, utf8 } from "./crypto";

export const backupHour = 3_600_000;
const day = 24 * backupHour;
const root = "relay-backups/v1/";
const maxChunkBytes = 2 * 1024 * 1024;
const maxChunks = 50_000;
const maxEnvelopeOverhead = 28; // 12 byte nonce plus a 16 byte authentication tag.
const attemptIdPattern = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
const digestPattern = /^[a-f0-9]{64}$/;

export type BackupPolicy = {
  hour: number;
  revision: string;
  schema: number;
  protocol: number;
  deployment: string;
  retentionDays: number;
};
export type BackupAttempt = BackupPolicy & { id: string; expiresAt: number };
export type BackupPosition = { index: number; digest: string };
export type BackupManifest = BackupAttempt & { version: 1; checkpointAt: number; head: BackupPosition | null };
export type BackupArchiveStore = { exports: R2Bucket; keys: R2Bucket; wrappingKey: string; previousWrappingKey?: string };

export class BackupIntegrityError extends Error {
  constructor() { super("relay_backup_invalid"); }
}

export class BackupChunkConflict extends Error {
  constructor() { super("relay_backup_chunk_conflict"); }
}

const attemptPath = (attempt: Pick<BackupAttempt, "hour" | "id">) => root + attempt.hour + "/" + attempt.id + "/";
const manifestPath = (attempt: Pick<BackupAttempt, "hour" | "id">) => attemptPath(attempt) + "manifest";
const chunkPath = (attempt: BackupAttempt, index: number) => attemptPath(attempt) + "chunks/" + index;
const keyPath = (attempt: Pick<BackupAttempt, "hour" | "id">) => attemptPath(attempt) + "data-key";

function invalidBackup(): never {
  throw new BackupIntegrityError();
}

function validPosition(value: BackupPosition | null): boolean {
  return value === null || (Number.isInteger(value?.index) && value.index >= 0 && value.index < maxChunks &&
    typeof value.digest === "string" && digestPattern.test(value.digest));
}

function endTime(policy: BackupPolicy): number {
  if (!Number.isSafeInteger(policy.hour) || policy.hour < 0 || policy.hour % backupHour !== 0 ||
      !Number.isInteger(policy.retentionDays) || policy.retentionDays < 1 || policy.retentionDays > 30 ||
      !Number.isSafeInteger(policy.hour + 30 * day)) invalidBackup();
  return Math.min(policy.hour + policy.retentionDays * day - backupHour, policy.hour + 29 * day);
}

function validRevisionPolicy(policy: BackupPolicy): boolean {
  return typeof policy.revision === "string" && /^(local|[a-f0-9]{40})$/.test(policy.revision) &&
    Number.isSafeInteger(policy.schema) && policy.schema > 0 && Number.isSafeInteger(policy.protocol) &&
    policy.protocol > 0 && typeof policy.deployment === "string" && policy.deployment.length <= 512 &&
    URL.parse(policy.deployment)?.origin === policy.deployment;
}

async function wrappingKey(secret: string) {
  if (!canonicalBase64(secret, 32)) invalidBackup();
  const raw = fromBase64Url(secret);
  return { id: await sha256(raw), key: await importKey(raw) };
}

function importKey(raw: Uint8Array<ArrayBuffer>) {
  return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}

function associatedData(path: string, attempt: Pick<BackupAttempt, "id" | "expiresAt">) {
  return utf8(JSON.stringify(["MyTerm backup v1", path, attempt.id, attempt.expiresAt]));
}

async function seal(key: CryptoKey, path: string, attempt: Pick<BackupAttempt, "id" | "expiresAt">,
  plaintext: Uint8Array<ArrayBuffer>) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const cipher = new Uint8Array(await crypto.subtle.encrypt({
    name: "AES-GCM", iv, additionalData: associatedData(path, attempt),
  }, key, plaintext));
  const result = new Uint8Array(iv.length + cipher.length);
  result.set(iv);
  result.set(cipher, iv.length);
  return result;
}

async function unseal(key: CryptoKey, path: string, attempt: Pick<BackupAttempt, "id" | "expiresAt">,
  bytes: Uint8Array<ArrayBuffer>) {
  try {
    return new Uint8Array(await crypto.subtle.decrypt({
      name: "AES-GCM", iv: bytes.subarray(0, 12), additionalData: associatedData(path, attempt),
    }, key, bytes.subarray(12)));
  } catch {
    return invalidBackup();
  }
}

function validLifetime(attempt: Pick<BackupAttempt, "hour" | "id" | "expiresAt">, now: number) {
  if (!attemptIdPattern.test(attempt.id) || !Number.isSafeInteger(attempt.hour) || attempt.hour < 0 ||
      attempt.hour % backupHour !== 0 || !Number.isSafeInteger(attempt.expiresAt) ||
      attempt.expiresAt - attempt.hour < day - backupHour || attempt.expiresAt - attempt.hour > 29 * day ||
      attempt.expiresAt % backupHour !== 0 || !Number.isSafeInteger(now) ||
      now < attempt.hour || now >= attempt.expiresAt) invalidBackup();
}

async function readBytes(object: R2ObjectBody, maxPlaintext: number) {
  if (object.size < maxEnvelopeOverhead || object.size > maxPlaintext + maxEnvelopeOverhead) invalidBackup();
  return new Uint8Array(await object.arrayBuffer());
}

function decode(value: Uint8Array<ArrayBuffer>) {
  return new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(value);
}

function metadata(attempt: Pick<BackupAttempt, "id" | "expiresAt">) {
  return { id: attempt.id, expiresAt: String(attempt.expiresAt) };
}

async function dataKey(store: BackupArchiveStore, attempt: Pick<BackupAttempt, "hour" | "id" | "expiresAt">, now: number) {
  validLifetime(attempt, now);
  const path = keyPath(attempt);
  const object = await store.keys.get(path);
  if (object?.customMetadata?.id !== attempt.id || object.customMetadata.expiresAt !== String(attempt.expiresAt) ||
      object.size !== 32 + maxEnvelopeOverhead) invalidBackup();
  const current = await wrappingKey(store.wrappingKey);
  const historical = object.customMetadata.wrappingKeyId !== current.id && store.previousWrappingKey
    ? await wrappingKey(store.previousWrappingKey) : null;
  const wrapper = historical && historical.id === object.customMetadata.wrappingKeyId ? historical : current;
  if (wrapper.id !== object.customMetadata.wrappingKeyId) invalidBackup();
  const clear = await unseal(wrapper.key, path, attempt, await readBytes(object, 32));
  return importKey(clear);
}

export async function startBackup(store: BackupArchiveStore, policy: BackupPolicy, now: number): Promise<BackupAttempt> {
  if (!validRevisionPolicy(policy)) invalidBackup();
  const attempt = { ...policy, id: crypto.randomUUID(), expiresAt: endTime(policy) };
  validLifetime(attempt, now);
  const path = keyPath(attempt);
  const wrapper = await wrappingKey(store.wrappingKey);
  const record = await seal(wrapper.key, path, attempt, crypto.getRandomValues(new Uint8Array(32)));
  if (!await store.keys.put(path, record, {
    onlyIf: { etagDoesNotMatch: "*" }, customMetadata: { ...metadata(attempt), wrappingKeyId: wrapper.id },
  })) invalidBackup();
  return attempt;
}

export async function appendBackupChunk(store: BackupArchiveStore, attempt: BackupAttempt,
  previous: BackupPosition | null, records: unknown, now: number): Promise<BackupPosition> {
  if (!validPosition(previous)) invalidBackup();
  const index = (previous?.index ?? -1) + 1;
  const clear = utf8(JSON.stringify({ previous, records }));
  if (index >= maxChunks || clear.length > maxChunkBytes) invalidBackup();
  const key = await dataKey(store, attempt, now);
  const path = chunkPath(attempt, index);
  const sealed = await seal(key, path, attempt, clear);
  const digest = await sha256(sealed);
  if (await store.exports.put(path, sealed, {
    onlyIf: { etagDoesNotMatch: "*" }, customMetadata: metadata(attempt), sha256: digest,
  })) return { index, digest };

  // A worker can stop after R2 commits and before the checkpoint records the new position.
  const stored = await store.exports.get(path);
  if (!stored) invalidBackup();
  const bytes = await readBytes(stored, maxChunkBytes);
  if (decode(await unseal(key, path, attempt, bytes)) !== decode(clear)) throw new BackupChunkConflict();
  return { index, digest: await sha256(bytes) };
}

export async function stageBackupManifest(store: BackupArchiveStore, attempt: BackupAttempt,
  head: BackupPosition | null, checkpointAt: number, now: number) {
  if (!validPosition(head) || !validRevisionPolicy(attempt) || endTime(attempt) !== attempt.expiresAt ||
      !validCheckpointTime(attempt.hour, checkpointAt, now)) invalidBackup();
  const key = await dataKey(store, attempt, now);
  const path = manifestPath(attempt);
  const manifest: BackupManifest = { version: 1, ...attempt, checkpointAt, head };
  const sealed = await seal(key, path, attempt, utf8(JSON.stringify(manifest)));
  const digest = await sha256(sealed);
  if (await store.exports.put(path, sealed, {
    onlyIf: { etagDoesNotMatch: "*" }, customMetadata: metadata(attempt), sha256: digest,
  })) return manifest;
  const published = await readBackupManifest(store, attempt, now);
  if (JSON.stringify(manifest) !== JSON.stringify(published)) invalidBackup();
  return published;
}

function validCheckpointTime(hour: number, checkpointAt: number, now: number) {
  return Number.isSafeInteger(checkpointAt) && checkpointAt >= hour && checkpointAt < hour + backupHour && checkpointAt <= now;
}

export async function readBackupManifest(store: BackupArchiveStore, envelope: Pick<BackupAttempt, "hour" | "id" | "expiresAt">,
  now: number): Promise<BackupManifest> {
  const path = manifestPath(envelope);
  const object = await store.exports.get(path);
  if (object?.customMetadata?.id !== envelope.id || object.customMetadata.expiresAt !== String(envelope.expiresAt)) {
    invalidBackup();
  }
  const key = await dataKey(store, envelope, now);
  const bytes = await readBytes(object, 2048);
  const manifest = JSON.parse(decode(await unseal(key, path, envelope, bytes))) as BackupManifest;
  if (manifest?.version !== 1 || manifest.id !== envelope.id || manifest.hour !== envelope.hour ||
      manifest.expiresAt !== envelope.expiresAt || !validRevisionPolicy(manifest) ||
      endTime(manifest) !== manifest.expiresAt || !validPosition(manifest.head) ||
      !validCheckpointTime(manifest.hour, manifest.checkpointAt, now)) invalidBackup();
  return manifest;
}

export async function readBackupChunk(store: BackupArchiveStore, manifest: BackupManifest, position: BackupPosition,
  now: number): Promise<{ previous: BackupPosition | null; records: unknown }> {
  if (!validPosition(position) || !manifest.head || position.index > manifest.head.index) invalidBackup();
  const path = chunkPath(manifest, position.index);
  const object = await store.exports.get(path);
  if (!object) invalidBackup();
  const bytes = await readBytes(object, maxChunkBytes);
  if (await sha256(bytes) !== position.digest) invalidBackup();
  const key = await dataKey(store, manifest, now);
  const chunk = JSON.parse(decode(await unseal(key, path, manifest, bytes))) as {
    previous: BackupPosition | null;
    records: unknown;
  };
  if (!chunk || !("records" in chunk) || !validPosition(chunk.previous) ||
      (chunk.previous?.index ?? -1) !== position.index - 1) invalidBackup();
  return chunk;
}

// Stream from newest to oldest. Apply only in an isolated restore; accept it only after
// the chain is exhausted and every absolute expiry and suppression check has passed.
export async function verifyBackup(store: BackupArchiveStore, published: Pick<BackupAttempt, "hour" | "id" | "expiresAt">, now: number,
  consume: (records: unknown) => void | Promise<void>) {
  const manifest = await readBackupManifest(store, published, now);
  let position = manifest.head;
  while (position) {
    const chunk = await readBackupChunk(store, manifest, position, now);
    await consume(chunk.records);
    position = chunk.previous;
  }
  return manifest;
}

export async function discardBackupKey(store: Pick<BackupArchiveStore, "keys">, attempt: Pick<BackupAttempt, "hour" | "id">) {
  await store.keys.delete(keyPath(attempt));
}

// Use this on the key bucket first. Keep the cursor between bounded cleanup invocations.
export async function pruneBackupPage(bucket: R2Bucket, now: number, cursor?: string) {
  const page = await bucket.list({ prefix: root, include: ["customMetadata"], limit: 200, cursor });
  const expired = page.objects.filter(object => {
    const hour = Number(object.key.slice(root.length).split("/", 1)[0]);
    const expiresAt = Number(object.customMetadata?.expiresAt);
    return Number.isSafeInteger(hour) && hour >= 0 && Number.isSafeInteger(expiresAt) &&
      now >= expiresAt;
  }).map(object => object.key);
  if (expired.length > 0) await bucket.delete(expired);
  return { deleted: expired.length, cursor: page.truncated ? page.cursor : null };
}

export async function pruneAbandonedBackupPage(bucket: R2Bucket, attempt: Pick<BackupAttempt, "hour" | "id">, cursor?: string) {
  if (!attemptIdPattern.test(attempt.id) || !Number.isSafeInteger(attempt.hour) || attempt.hour < 0 ||
      attempt.hour % backupHour !== 0) invalidBackup();
  const page = await bucket.list({ prefix: attemptPath(attempt), limit: 128, cursor });
  if (page.objects.length) await bucket.delete(page.objects.map(object => object.key));
  return page.truncated ? page.cursor : null;
}
