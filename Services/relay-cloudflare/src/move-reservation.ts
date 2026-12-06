import { deleteRouterBackupValue, putRouterBackupValue } from "./backup-router-source";
import { base64Url, canonicalBase64, fromBase64Url, sha256, utf8 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { error, json, parseObject, readBody } from "./http";

const reservationLifetime = 10 * 60 * 1000;
export const transferSuite = "HPKE-P256-HKDF-SHA256-AES-256-GCM";
// A commit embeds a signed location, including an origin of up to 261 bytes.
export const maxMoveCommitEncodedBytes = 3 * 1024;
const reservationKey = "destination-move-reservation-v1";
const privatePartitionMarker = "destination-move-private-partition";
export const moveStageKey = "destination-move-stage-v1";
export const movePreparedKey = "destination-move-prepared-v1";
export const moveCommitKey = "destination-move-commit-v1";
export const moveChunkPrefix = "destination-move-chunk-v1/";
const recoveryCancellationKey = "destination-recovery-cancellation-v1";
const availableFeatures = new Set(["opaque-account-state-v1", "pending-operation-inbox-v1"]);
export const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;

type MoveRequest = {
  account: string;
  destinationAccountId: string;
  destinationOrigin: string;
  expiresAt: number;
  previous: string;
  requestId: string;
  requiredFeatures: string[];
  sourceOrigin: string;
};

type MoveTicket = { statement: string; signature: string };
type Reservation = { requestId: string; expiresAt: number; ticket: MoveTicket; transferPrivateKey: ArrayBuffer };
type SigningIdentity = { publicKey: string; privateKey: CryptoKey };
export type RecoveryCancellation = { requestId: string; proofDigest: string; ticketDigest: string };

export const privateMovePartition = (accountId: string) => "destination-move-reservation-v1/" + accountId;
export const statementMessage = (purpose: string, text: string) => utf8("myterm-account-v1:" + purpose + "\0" + text);

function record(value: unknown): Record<string, unknown> | undefined {
  return value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : undefined;
}

export function signedStatement(value: unknown, purpose: string, maxEncodedLength = 2048) {
  const envelope = record(value);
  if (!envelope || Object.keys(envelope).length !== 2 || !canonicalBase64(envelope.signature, 64) ||
      typeof envelope.statement !== "string" || envelope.statement.length > maxEncodedLength ||
      !/^[A-Za-z0-9_-]+$/.test(envelope.statement)) return undefined;
  try {
    const bytes = fromBase64Url(envelope.statement);
    if (!canonicalBase64(envelope.statement, bytes.length)) return undefined;
    const text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
    const fields = record(JSON.parse(text));
    if (fields) return { fields, text, signature: envelope.signature, message: statementMessage(purpose, text) };
  } catch {
    // Malformed signed fields have no authority.
    return undefined;
  }
}

async function verify(key: string, signature: string, message: Uint8Array<ArrayBuffer>): Promise<boolean> {
  try {
    const publicKey = await crypto.subtle.importKey("raw", fromBase64Url(key), "Ed25519", false, ["verify"]);
    return await crypto.subtle.verify("Ed25519", publicKey, fromBase64Url(signature), message);
  } catch {
    return false;
  }
}

export function validOrigin(value: unknown): value is string {
  if (typeof value !== "string" || value.length > 261) return false;
  const url = URL.parse(value);
  return !!url && url.origin === value && url.protocol === "https:" && !url.port &&
    /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/.test(url.hostname);
}

export function moveExpiryIsValid(expiresAt: number, now: number): boolean {
  return Number.isSafeInteger(expiresAt) && now < expiresAt && expiresAt <= now + reservationLifetime;
}

export function moveFeatures(value: unknown): value is string[] {
  if (!Array.isArray(value) || value.length === 0 || value.length > availableFeatures.size) return false;
  let previous = "";
  for (const feature of value) {
    if (typeof feature !== "string" || !availableFeatures.has(feature) || feature <= previous) return false;
    previous = feature;
  }
  return true;
}

export async function destinationMoveRequest(
  body: Record<string, unknown>, destinationOrigin: string, destinationAccountId: string,
): Promise<MoveRequest | undefined> {
  const { expiresAt, requestNonce, requiredFeatures } = body;
  if (Object.keys(body).length !== 5 || !validOrigin(destinationOrigin) || !uuid.test(destinationAccountId) ||
      typeof expiresAt !== "number" || !moveExpiryIsValid(expiresAt, Date.now()) ||
      !canonicalBase64(requestNonce, 32) || !moveFeatures(requiredFeatures)) return undefined;

  const genesis = signedStatement(body.genesis, "genesis");
  if (!genesis) return undefined;
  const { authority, firstClient, nonce } = genesis.fields;
  if (!canonicalBase64(authority, 32) || !canonicalBase64(firstClient, 32) || authority === firstClient ||
      !canonicalBase64(nonce, 32) || genesis.text !== JSON.stringify({ authority, firstClient, nonce }) ||
      !await verify(firstClient, genesis.signature, genesis.message)) return undefined;
  const account = await sha256(genesis.message);

  const source = signedStatement(body.sourceLocation, "relay-location");
  if (!source) return undefined;
  const { previous, relayAccountId, relayOrigin, sequence } = source.fields;
  if (source.fields.account !== account || !endpointId(previous) || !validOrigin(relayOrigin) ||
      typeof relayAccountId !== "string" || !uuid.test(relayAccountId) ||
      typeof sequence !== "number" || !Number.isSafeInteger(sequence) || sequence < 0 ||
      ((sequence === 0) !== (previous === account)) ||
      (relayOrigin === destinationOrigin && relayAccountId === destinationAccountId) ||
      source.text !== JSON.stringify({ account, previous, relayAccountId, relayOrigin, sequence }) ||
      !await verify(authority, source.signature, source.message)) return undefined;

  // A different expiry is a different request. Clearing old reservations cannot revive the old request ID.
  const binding = { account, destinationAccountId, destinationOrigin, expiresAt, previous: await sha256(source.message),
    requiredFeatures, sourceOrigin: relayOrigin };
  const requestId = await sha256(statementMessage("relay-move-request", JSON.stringify({
    account, destinationAccountId, destinationOrigin, expiresAt, previous: binding.previous,
    requestNonce, requiredFeatures, sourceOrigin: relayOrigin,
  })));
  return { ...binding, requestId };
}

const identityKey = async (origin: string) => "relay-move/deployment-signing/v1/" + await sha256(utf8(origin));

async function readIdentity(object: R2ObjectBody): Promise<SigningIdentity> {
  const publicKey = object.customMetadata?.publicKey;
  if (!canonicalBase64(publicKey, 32) || object.size > 128) throw new Error("invalid_relay_move_identity");
  const privateKey = await crypto.subtle.importKey("pkcs8", await object.arrayBuffer(), "Ed25519", false, ["sign"]);
  const proof = statementMessage("relay-move-identity", publicKey);
  const signature = base64Url(new Uint8Array(await crypto.subtle.sign("Ed25519", privateKey, proof)));
  if (!await verify(publicKey, signature, proof)) throw new Error("invalid_relay_move_identity");
  return { publicKey, privateKey };
}

export async function publishMoveIdentity(control: R2Bucket, origin: string): Promise<Response> {
  if (!validOrigin(origin)) return error(404, "relay_move_identity_unavailable");
  const object = await control.get(await identityKey(origin));
  if (!object) return error(404, "relay_move_identity_unavailable");
  const { publicKey } = await readIdentity(object);
  return json({ origin, signingKey: publicKey });
}

export async function fetchMoveSigningKey(origin: string): Promise<string | undefined> {
  if (!validOrigin(origin)) return undefined;
  try {
    const url = origin + "/v1/move-identity";
    const response = await fetch(url, { redirect: "manual", signal: AbortSignal.timeout(2_000) });
    if (response.status !== 200 || response.url !== url) return undefined;
    const body = parseObject(await readBody(response, 2048));
    if (Object.keys(body).length === 2 && body.origin === origin && canonicalBase64(body.signingKey, 32)) {
      return body.signingKey;
    }
  } catch {
    return undefined;
  }
}

export async function signPreparedMove(
  control: R2Bucket, origin: string, signingKey: string, text: string, purpose: "relay-move-prepared" | "relay-move-recovery-prepared" = "relay-move-prepared",
): Promise<MoveTicket | undefined> {
  const saved = await control.get(await identityKey(origin));
  if (!saved) return undefined;
  const identity = await readIdentity(saved);
  if (identity.publicKey !== signingKey) return undefined;
  return signMove(identity.privateKey, purpose, text);
}

async function signMove(key: CryptoKey, purpose: string, text: string): Promise<MoveTicket> {
  const signature = await crypto.subtle.sign("Ed25519", key, statementMessage(purpose, text));
  return { statement: base64Url(utf8(text)), signature: base64Url(new Uint8Array(signature)) };
}

async function moveIdentity(control: R2Bucket, origin: string): Promise<SigningIdentity> {
  const key = await identityKey(origin);
  const existing = await control.get(key);
  if (existing) return readIdentity(existing);
  const pair = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
  if (!("publicKey" in pair)) throw new Error("relay_move_identity_unavailable");
  const publicKey = base64Url(new Uint8Array(await exportBinaryKey("raw", pair.publicKey)));
  const privateBytes = await exportBinaryKey("pkcs8", pair.privateKey);
  const saved = await control.put(key, privateBytes, {
    onlyIf: { etagDoesNotMatch: "*" }, customMetadata: { publicKey },
  });
  if (saved) return { publicKey, privateKey: pair.privateKey };
  const committed = await control.get(key);
  if (!committed) throw new Error("relay_move_identity_unavailable");
  return readIdentity(committed);
}

export async function sourceMoveSigningKey(control: R2Bucket, origin: string): Promise<string> {
  if (!validOrigin(origin)) throw new Error("invalid_relay_move_origin");
  return (await moveIdentity(control, origin)).publicKey;
}

export async function signSourceMove(
  control: R2Bucket, origin: string, pinnedKey: string, purpose: "relay-move-source-fence" | "relay-move-source-manifest" |
    "relay-move-activated" | "relay-move-recovery-activated" | "relay-write-lease-adoption" | "relay-write-lease-offer", text: string,
): Promise<MoveTicket> {
  const object = await control.get(await identityKey(origin));
  if (!object) throw new Error("relay_move_identity_unavailable");
  const { publicKey, privateKey } = await readIdentity(object);
  if (publicKey !== pinnedKey) throw new Error("relay_move_identity_changed");
  return signMove(privateKey, purpose, text);
}

async function exportBinaryKey(format: "raw" | "pkcs8", key: CryptoKey): Promise<ArrayBuffer> {
  const bytes = await crypto.subtle.exportKey(format, key);
  if (!(bytes instanceof ArrayBuffer)) throw new Error("invalid_relay_move_key");
  return bytes;
}

export function hasMoveReservation(storage: DurableObjectStorage, now: number): boolean {
  const pending = storage.kv.get<Reservation>(reservationKey);
  return pending !== undefined && (now < pending.expiresAt || storage.kv.get(movePreparedKey) !== undefined ||
    storage.kv.get(moveCommitKey) !== undefined);
}

export function readMoveReservation(storage: DurableObjectStorage): MoveTicket | undefined {
  return storage.kv.get<Reservation>(reservationKey)?.ticket;
}

export function readMoveTransferKey(storage: DurableObjectStorage): ArrayBuffer | undefined {
  return storage.kv.get<Reservation>(reservationKey)?.transferPrivateKey;
}

export function readRecoveryCancellation(storage: DurableObjectStorage) {
  return storage.kv.get<RecoveryCancellation>(recoveryCancellationKey);
}

export function removeMoveReservation(storage: DurableObjectStorage, cancellation?: RecoveryCancellation): void {
  storage.transactionSync(() => {
    if (storage.kv.get(moveCommitKey) !== undefined) throw new Error("destination_move_committed");
    deleteRouterBackupValue(storage, reservationKey);
    deleteRouterBackupValue(storage, moveStageKey);
    deleteRouterBackupValue(storage, movePreparedKey);
    for (const [key] of storage.kv.list({ prefix: moveChunkPrefix })) deleteRouterBackupValue(storage, key);
    if (cancellation) putRouterBackupValue(storage, recoveryCancellationKey, cancellation);
  });
}

export function moveReservationCleanupAt(storage: DurableObjectStorage): number | undefined {
  const pending = storage.kv.get<Reservation>(reservationKey);
  if (!pending || storage.kv.get(movePreparedKey) !== undefined || storage.kv.get(moveCommitKey) !== undefined) return undefined;
  if (!Number.isSafeInteger(pending.expiresAt) || pending.expiresAt <= 0) throw new Error("invalid_move_reservation_expiry");
  return pending.expiresAt;
}

function clearExpiredMoveReservation(storage: DurableObjectStorage, now: number): void {
  const expiry = moveReservationCleanupAt(storage);
  if (expiry !== undefined && now >= expiry) removeMoveReservation(storage);
}

export async function purgeMoveReservationPartition(storage: DurableObjectStorage, now: number): Promise<boolean> {
  if (storage.kv.get(privatePartitionMarker) !== true) return false;
  const expiry = moveReservationCleanupAt(storage);
  if (expiry !== undefined) {
    if (now >= expiry) removeMoveReservation(storage);
    else await storage.setAlarm(expiry);
  }
  return true;
}

export async function issueMoveReservation(
  storage: DurableObjectStorage, control: R2Bucket, request: MoveRequest,
): Promise<Response> {
  const now = Date.now();
  if (!moveExpiryIsValid(request.expiresAt, now)) return error(400, "invalid_move_reservation");
  clearExpiredMoveReservation(storage, now);
  if (readRecoveryCancellation(storage)?.requestId === request.requestId) return error(409, "move_reservation_cancelled");
  const existing = storage.kv.get<Reservation>(reservationKey);
  if (existing) return existing.requestId === request.requestId ? json(existing.ticket) : error(409, "move_already_reserved");

  const identity = await moveIdentity(control, request.destinationOrigin);
  const transfer = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  if (!("publicKey" in transfer)) throw new Error("relay_move_transfer_key_unavailable");
  const transferKey = base64Url(new Uint8Array(await exportBinaryKey("raw", transfer.publicKey)));
  const transferPrivateKey = await exportBinaryKey("pkcs8", transfer.privateKey);
  const fields = {
    account: request.account, destinationAccountId: request.destinationAccountId, destinationOrigin: request.destinationOrigin,
    expiresAt: request.expiresAt, previous: request.previous, requestId: request.requestId, requiredFeatures: request.requiredFeatures,
    signingKey: identity.publicKey, sourceOrigin: request.sourceOrigin, transferKey, transferSuite,
  };
  const ticket = await signMove(identity.privateKey, "relay-move-ticket", JSON.stringify(fields));
  if (!moveExpiryIsValid(request.expiresAt, Date.now())) return error(400, "invalid_move_reservation");
  // Schedule deletion first, so a failed alarm write cannot leave an untracked private key.
  putRouterBackupValue(storage, privatePartitionMarker, true);
  await storage.setAlarm(request.expiresAt);
  if (!moveExpiryIsValid(request.expiresAt, Date.now())) return error(400, "invalid_move_reservation");
  putRouterBackupValue<Reservation>(storage, reservationKey, { requestId: request.requestId, expiresAt: request.expiresAt, ticket, transferPrivateKey });
  return json(ticket, 201);
}

export type { MoveRequest };

export function emptyPrivateMovePartition(storage: DurableObjectStorage) {
  return storage.kv.get(privatePartitionMarker) === true &&
    [reservationKey, moveStageKey, movePreparedKey, moveCommitKey, recoveryCancellationKey]
      .every(key => storage.kv.get(key) === undefined) &&
    Array.from(storage.kv.list({ prefix: moveChunkPrefix, limit: 1 })).length === 0;
}
