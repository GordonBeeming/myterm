import { Buffer } from "node:buffer";
import { canonicalBase64, fromBase64Url, sha256, verifyEd25519 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import type { RecoverySectionArtifact } from "./move-recovery-manifest";
import { signedStatement, statementMessage } from "./move-reservation";

type Section = { bytes: Uint8Array<ArrayBuffer>; records?: number };
type Scope = {
  account: string;
  authorityKey: string;
  membershipHead: string;
  membershipSequence: number;
  previous: string;
  sourceSequence: number;
};
type Allocation = { allocatedTo: string | null; credentialId: string; issueSequence: number; revoked: boolean };
type MemberDirectory = {
  allocations: Allocation[];
  firstClient: string;
  keys: Map<string, string>;
  active: Set<string>;
  removed: Set<string>;
};

export type VerifiedMoveSecurity = { directoryReceiptDigest: string; founderKey: string; tombstones: string[] };

function object(value: unknown): Record<string, unknown> | undefined {
  if (value !== null && typeof value === "object" && !Array.isArray(value)) return value as Record<string, unknown>;
}

function canonical(value: unknown, depth = 0): unknown {
  if (depth > 16) throw new Error("invalid_move_section");
  if (Array.isArray(value)) return value.map(item => canonical(item, depth + 1));
  const fields = object(value);
  if (!fields) return value;
  return Object.fromEntries(Object.keys(fields).sort().map(key => [key, canonical(fields[key], depth + 1)]));
}

function unwrap(section: Section | undefined) {
  if (!section) return undefined;
  try {
    const text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(section.bytes);
    const fields = object(JSON.parse(text));
    if (fields?.version === 1 && Array.isArray(fields.records) &&
        (section.records === undefined || fields.records.length === section.records) &&
        text === JSON.stringify(canonical(fields))) return { fields, records: fields.records };
  } catch {
    return undefined;
  }
}

function base64Data(value: unknown, encoding: "base64" | "base64url") {
  if (typeof value !== "string" || !value) return undefined;
  const bytes = Buffer.from(value, encoding);
  if (bytes.toString(encoding) === value) return new Uint8Array(bytes);
}

function decode(bytes: Uint8Array) {
  const text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
  const fields = object(JSON.parse(text));
  if (fields && text === JSON.stringify(canonical(fields))) return fields;
}

async function directory(section: Section | undefined, scope: Scope, members: MemberDirectory): Promise<string | undefined> {
  const decoded = unwrap(section);
  if (!decoded || Object.keys(decoded.fields).length !== 2 || decoded.records.length !== 1) return undefined;
  const fields = object(decoded.records[0]);
  const epoch = fields?.epoch;
  const ciphertext = base64Data(fields?.ciphertext, "base64url");
  if (!fields || Object.keys(fields).length !== 2 || typeof epoch !== "number" ||
      !Number.isSafeInteger(epoch) || epoch < 1 || !ciphertext) return undefined;
  try {
    const publication = decode(ciphertext);
    if (!publication || Object.keys(publication).length !== 2) return undefined;
    const receipt = signedStatement(publication.receipt, "directory-epoch-receipt");
    const snapshot = base64Data(publication.snapshot, "base64");
    const proposal = receipt && object(receipt.fields.proposal);
    if (!receipt || !snapshot || !proposal || !canonicalBase64(proposal.actor, 32)) return undefined;
    const { account, authorityKey, membershipHead, membershipSequence } = scope;
    const actor = proposal.actor;
    const authorEndpointId = await sha256(fromBase64Url(actor));
    if (members.active.size !== members.keys.size || !members.active.has(authorEndpointId)) return undefined;
    const recipients = [...members.keys.entries()].sort(([a], [b]) => a < b ? -1 : 1)
      .map(([endpointId, agreementKey]) => ({ agreementKey, endpointId }));
    const recipientsDigest = await sha256(statementMessage("directory-recipients", JSON.stringify(recipients)));
    const snapshotDigest = await sha256(snapshot);
    if (receipt.text !== JSON.stringify({ epoch, proposal: { account, actor, expectedEpoch: epoch - 1, membershipHead,
      membershipSequence, recipientsDigest, snapshotDigest } }) ||
      !await verifyEd25519(authorityKey, receipt.signature, receipt.message)) return undefined;
    const payload = decode(snapshot);
    const directoryBytes = base64Data(payload?.ciphertext, "base64");
    if (!payload || Object.keys(payload).length !== 3 || !directoryBytes || directoryBytes.length < 29 ||
        JSON.stringify(payload.header) !== JSON.stringify({ account, authorEndpointId, epoch, membershipHead, membershipSequence }) ||
        !Array.isArray(payload.envelopes) || payload.envelopes.length !== recipients.length) return undefined;
    for (const [index, recipient] of recipients.entries()) {
      const envelope = object(payload.envelopes[index]);
      const encapsulated = base64Data(envelope?.encapsulatedKey, "base64");
      if (!envelope || Object.keys(envelope).length !== 3 || envelope.endpointId !== recipient.endpointId ||
          base64Data(envelope.ciphertext, "base64")?.length !== 48 || encapsulated?.length !== 65 ||
          encapsulated[0] !== 4) return undefined;
      await crypto.subtle.importKey("raw", encapsulated, { name: "ECDH", namedCurve: "P-256" }, false, []);
    }
    return sha256(receipt.message);
  } catch {
    return undefined;
  }
}

async function membership(section: Section | undefined, scope: Scope): Promise<MemberDirectory | undefined> {
  const decoded = unwrap(section);
  if (!decoded || Object.keys(decoded.fields).length !== 2 || decoded.records.length !== scope.membershipSequence + 1) return undefined;
  const genesis = signedStatement(decoded.records[0], "genesis");
  const { account, authorityKey } = scope;
  if (!genesis) return undefined;
  const { firstClient, nonce } = genesis.fields;
  if (!canonicalBase64(firstClient, 32) || !canonicalBase64(nonce, 32) ||
      genesis.text !== JSON.stringify({ authority: authorityKey, firstClient, nonce }) ||
      await sha256(genesis.message) !== account || !await verifyEd25519(firstClient, genesis.signature, genesis.message)) return undefined;
  let previous = account;
  const allocations = new Map<string, Allocation & { singleUse: boolean }>();
  const active = new Set<string>([await sha256(fromBase64Url(firstClient))]);
  const removed = new Set<string>();
  const keys = new Map<string, string>();
  for (let sequence = 1; sequence < decoded.records.length; sequence++) {
    const event = signedStatement(decoded.records[sequence], "membership-event", 24_000);
    const change = event && object(event.fields.change);
    if (!event || !change || Object.keys(change).length !== 2 ||
        event.text !== JSON.stringify({ account, change: canonical(change), previous, sequence }) ||
        !await verifyEd25519(authorityKey, event.signature, event.message)) return undefined;
    const value = object(change.value);
    if (change.kind === "issue") {
      const credentialId = value?.id;
      const mode = value?.mode;
      if (!endpointId(credentialId) || allocations.has(credentialId) || (mode !== "single-use" && mode !== "reusable")) return undefined;
      allocations.set(credentialId, { allocatedTo: null, credentialId, issueSequence: sequence, revoked: false,
        singleUse: mode === "single-use" });
    } else if (change.kind === "admit") {
      const request = object(value?.request);
      const credentialId = request?.credential;
      const server = request?.server;
      const allocation = typeof credentialId === "string" && allocations.get(credentialId);
      if (!allocation || !canonicalBase64(server, 32)) return undefined;
      const serverId = await sha256(fromBase64Url(server));
      if (removed.has(serverId)) return undefined;
      active.add(serverId);
      if (allocation.singleUse) {
        if (allocation.allocatedTo !== null) return undefined;
        allocation.allocatedTo = serverId;
      }
    } else if (change.kind === "revoke-credential") {
      const allocation = typeof change.value === "string" && allocations.get(change.value);
      if (!allocation) return undefined;
      allocation.revoked = true;
    } else if (change.kind === "register-directory-key") {
      if (!value || Object.keys(value).length !== 2 || !canonicalBase64(value.endpoint, 32) ||
          !canonicalBase64(value.agreementKey, 65)) return undefined;
      try {
        const key = fromBase64Url(value.agreementKey);
        if (key[0] !== 4) return undefined;
        await crypto.subtle.importKey("raw", key, { name: "ECDH", namedCurve: "P-256" }, false, []);
        const id = await sha256(fromBase64Url(value.endpoint));
        if (!active.has(id)) return undefined;
        keys.set(id, value.agreementKey);
      } catch {
        return undefined;
      }
    } else if (change.kind === "remove-identity") {
      if (!canonicalBase64(change.value, 32)) return undefined;
      const id = await sha256(fromBase64Url(change.value));
      active.delete(id);
      keys.delete(id);
      removed.add(id);
    } else if (change.kind === "admit-client") {
      if (!canonicalBase64(value?.client, 32)) return undefined;
      const id = await sha256(fromBase64Url(value.client));
      if (removed.has(id)) return undefined;
      active.add(id);
    } else {
      return undefined;
    }
    previous = await sha256(event.message);
  }
  if (previous !== scope.membershipHead) return undefined;
  const records = [...allocations.values()].sort((a, b) => a.credentialId < b.credentialId ? -1 : 1)
    .map(({ allocatedTo, credentialId, issueSequence, revoked }) => ({ allocatedTo, credentialId, issueSequence, revoked }));
  return { allocations: records, firstClient, keys, active, removed };
}

async function routing(section: Section | undefined, scope: Scope): Promise<string[] | undefined> {
  const decoded = unwrap(section);
  if (!decoded || Object.keys(decoded.fields).length !== 4 ||
      JSON.stringify(decoded.fields.checkpoint) !== JSON.stringify({ locationDigest: scope.previous,
        locationSequence: scope.sourceSequence, membershipDigest: scope.membershipHead, membershipSequence: scope.membershipSequence }) ||
      !Array.isArray(decoded.fields.tombstones)) return undefined;
  let past = "";
  const forbidden = new Set<string>();
  for (const endpoint of decoded.fields.tombstones) {
    if (!endpointId(endpoint) || endpoint <= past) return undefined;
    forbidden.add(endpoint);
    past = endpoint;
  }
  past = "";
  for (const record of decoded.records) {
    const fields = object(record);
    if (!fields || Object.keys(fields).length !== 5) return undefined;
    const { endpointId: id, kind, relayEnabled, revision, signingKey } = fields;
    if (!endpointId(id) || id <= past || forbidden.has(id) || (kind !== "client" && kind !== "server") ||
        typeof relayEnabled !== "boolean" || typeof revision !== "number" || !Number.isSafeInteger(revision) || revision < 0 ||
        !canonicalBase64(signingKey, 32) || await sha256(fromBase64Url(signingKey)) !== id) return undefined;
    past = id;
  }
  return [...forbidden];
}

async function validateNativeSections(
  sections: Map<string, Section>, scope: Scope, requiredFeatures: unknown,
) {
  const configuration = unwrap(sections.get("relayConfiguration"));
  const allocations = unwrap(sections.get("enrollmentAllocations"));
  if (!configuration || Object.keys(configuration.fields).length !== 2 ||
      JSON.stringify(configuration.records) !== JSON.stringify([{ requiredFeatures }]) ||
      !allocations || Object.keys(allocations.fields).length !== 2) return undefined;
  const ledger = await membership(sections.get("membership"), scope);
  if (!ledger || JSON.stringify(allocations.records) !== JSON.stringify(ledger.allocations)) return undefined;
  const directoryReceiptDigest = await directory(sections.get("directory"), scope, ledger);
  if (directoryReceiptDigest) return { directoryReceiptDigest, ledger };
}

export async function validateMoveSecuritySections(
  sections: Map<string, Section>, scope: Scope, requiredFeatures: unknown,
): Promise<VerifiedMoveSecurity | undefined> {
  const verified = await validateNativeSections(sections, scope, requiredFeatures);
  if (!verified) return undefined;
  const { directoryReceiptDigest, ledger } = verified;
  const removed = await routing(sections.get("routingProjection"), scope);
  if (!removed || removed.some(id => ledger.active.has(id))) return undefined;
  return { directoryReceiptDigest, founderKey: ledger.firstClient, tombstones: [...new Set([...removed, ...ledger.removed])].sort() };
}

export async function validateRecoverySecuritySections(
  sections: Map<string, Section>, scope: Scope, requiredFeatures: string[], actor: string, artifacts: RecoverySectionArtifact[],
): Promise<VerifiedMoveSecurity | undefined> {
  const verified = await validateNativeSections(sections, scope, requiredFeatures);
  if (!verified) return undefined;
  const { directoryReceiptDigest, ledger } = verified;
  if (!ledger.active.has(await sha256(fromBase64Url(actor)))) return undefined;
  for (const { kind, provenanceDigest } of artifacts) {
    if (kind === "currentState") continue;
    const expected = kind === "directory" ? directoryReceiptDigest : scope.membershipHead;
    if (provenanceDigest !== expected) return undefined;
  }
  return { directoryReceiptDigest, founderKey: ledger.firstClient, tombstones: [...ledger.removed].sort() };
}
