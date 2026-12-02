import { maxOperationBytes, maxStateBytes, opaqueCiphertext } from "./account-storage";
import { canonicalBase64, sha256, utf8 } from "./crypto";
import { endpointId } from "./endpoint-proof";

type CurrentState = { ciphertext: string; revision: number };
type Acknowledgement = { expiresAt: number; issuerEndpointId: string; operationId: string; targetEndpointId: string };
type Operation = { ciphertext: string } & Acknowledgement;

export type RelayStorageSections = {
  currentState: CurrentState | null;
  pendingOperations: Operation[];
  inboxAcknowledgements: Acknowledgement[];
};

const relaySections = ["currentState", "inboxAcknowledgements", "pendingOperations"] as const;
export type RelayStorageDigests = Record<(typeof relaySections)[number], string>;

type Frames = { currentState: Uint8Array; pendingOperations: Uint8Array; inboxAcknowledgements: Uint8Array };
type Field = { records: number };
type Records = { currentState: Field; pendingOperations: Field; inboxAcknowledgements: Field };

function stateEnvelope(record: CurrentState | null): string {
  return JSON.stringify({ record, version: 1 });
}

function recordsEnvelope(records: Acknowledgement[]): string {
  return JSON.stringify({ records, version: 1 });
}

export function relayStorageFrames(sections: RelayStorageSections) {
  return {
    currentState: utf8(stateEnvelope(sections.currentState)),
    inboxAcknowledgements: utf8(recordsEnvelope(sections.inboxAcknowledgements)),
    pendingOperations: utf8(recordsEnvelope(sections.pendingOperations)),
  };
}

export async function relayStorageDigests(frames: { [K in keyof Frames]: Uint8Array<ArrayBuffer> }): Promise<RelayStorageDigests> {
  const [currentState, inboxAcknowledgements, pendingOperations] = await Promise.all([
    sha256(frames.currentState), sha256(frames.inboxAcknowledgements), sha256(frames.pendingOperations),
  ]);
  return { currentState, inboxAcknowledgements, pendingOperations };
}

export function parseRelayStorageDigests(value: unknown): RelayStorageDigests | undefined {
  const fields = object(value);
  if (!fields || Object.keys(fields).length !== relaySections.length) return undefined;
  const { currentState, inboxAcknowledgements, pendingOperations } = fields;
  if (endpointId(currentState) && endpointId(inboxAcknowledgements) && endpointId(pendingOperations)) {
    return { currentState, inboxAcknowledgements, pendingOperations };
  }
}

export function isRelayStorageSection(value: string): value is keyof RelayStorageDigests {
  return (relaySections as readonly string[]).includes(value);
}

function object(value: unknown): Record<string, unknown> | undefined {
  if (value !== null && typeof value === "object" && !Array.isArray(value)) return value as Record<string, unknown>;
}

function envelope(bytes: Uint8Array) {
  try {
    const text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
    const decoded = object(JSON.parse(text));
    if (decoded && decoded.version === 1) return { text, fields: decoded };
  } catch {
    return undefined;
  }
}

function integer(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

function stateFrame(frame: Uint8Array, revision: number, count: number): CurrentState | null | undefined {
  const decoded = envelope(frame);
  if (!decoded) return undefined;
  if (!revision && count === 0 && decoded.text === stateEnvelope(null)) return null;
  const entry = object(decoded.fields.record);
  if (!entry || count !== 1 || entry.revision !== revision || !integer(revision) || !opaqueCiphertext(entry.ciphertext, maxStateBytes)) {
    return undefined;
  }
  const record = { ciphertext: entry.ciphertext, revision };
  return decoded.text === stateEnvelope(record) ? record : undefined;
}

export function recoveryCurrentState(frame?: Uint8Array): CurrentState | null | undefined {
  if (!frame) return null;
  const decoded = envelope(frame);
  const revision = object(decoded?.fields.record)?.revision;
  if (!integer(revision)) return undefined;
  return stateFrame(frame, revision, 1);
}

function acknowledgement(entry: Record<string, unknown>): Acknowledgement | undefined {
  const { expiresAt, issuerEndpointId, operationId, targetEndpointId } = entry;
  if (integer(expiresAt) && endpointId(issuerEndpointId) && canonicalBase64(operationId, 16) && endpointId(targetEndpointId)) {
    return { expiresAt, issuerEndpointId, operationId, targetEndpointId };
  }
}

function operation(entry: Record<string, unknown>): Operation | undefined {
  const metadata = acknowledgement(entry);
  if (metadata && opaqueCiphertext(entry.ciphertext, maxOperationBytes)) return { ciphertext: entry.ciphertext, ...metadata };
}

function operationKey(record: Acknowledgement): string {
  return record.issuerEndpointId + "/" + record.operationId;
}

function recordFrame<T extends Acknowledgement>(
  frame: Uint8Array, count: number, parse: (value: Record<string, unknown>) => T | undefined,
): T[] | undefined {
  const decoded = envelope(frame);
  if (!decoded || !Array.isArray(decoded.fields.records) || decoded.fields.records.length !== count) return undefined;
  const records: T[] = [];
  let previous = "";
  for (const candidate of decoded.fields.records) {
    const fields = object(candidate);
    const parsed = fields && parse(fields);
    if (!parsed) return undefined;
    const key = operationKey(parsed);
    if (key <= previous) return undefined;
    records.push(parsed);
    previous = key;
  }
  return decoded.text === recordsEnvelope(records) ? records : undefined;
}

export function relayStorageSections(
  frames: Frames, counts: Records, stateRevision: number, rawPendingCount: number,
): RelayStorageSections | undefined {
  if (rawPendingCount !== counts.pendingOperations.records || rawPendingCount > 512) return undefined;
  const currentState = stateFrame(frames.currentState, stateRevision, counts.currentState.records);
  const pendingOperations = recordFrame(frames.pendingOperations, rawPendingCount, operation);
  const inboxAcknowledgements = recordFrame(frames.inboxAcknowledgements, counts.inboxAcknowledgements.records, acknowledgement);
  if (currentState === undefined || !pendingOperations || !inboxAcknowledgements) return undefined;
  const receipts = new Map(inboxAcknowledgements.map(record => [operationKey(record), record]));
  for (const pending of pendingOperations) {
    const receipt = receipts.get(operationKey(pending));
    if (receipt && (receipt.expiresAt !== pending.expiresAt || receipt.targetEndpointId !== pending.targetEndpointId)) return undefined;
  }
  return { currentState, pendingOperations, inboxAcknowledgements };
}
