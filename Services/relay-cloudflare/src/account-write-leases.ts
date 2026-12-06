import { verifyRoutingScope } from "./canonical-routing";
import { canonicalBase64, randomToken, sha256, verifyEd25519 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { error, json } from "./http";
import { signedStatement, signSourceMove, sourceMoveSigningKey, statementMessage } from "./move-reservation";
import { readyRestoreGate, restoreGenerationPredicate, withLiveRestoreEvidence } from "./restore-interlock";

const leaseProtocol = 1;
const offerLifetime = 60_000;
const leaseLifetime = 600_000;
const clock = "unixepoch('subsec') * 1000";
const adoptionPurpose = "relay-write-lease-adoption";
const offerPurpose = "relay-write-lease-offer";

type Scope = Parameters<typeof verifyRoutingScope>[1];
type Store = { db: D1Database; control: R2Bucket };
export type WriteLeaseScope = Pick<Scope, "anchor" | "accountId" | "origin" | "location">;
export type WriteLeaseGate = Awaited<ReturnType<typeof writeLeaseGate>>;
export type WriteLeaseAdoptionPin = { challenge: string; locationDigest: string; locationSequence: number };
type Lease = {
  account_id: string;
  anchor: string;
  authority_key: string;
  relay_origin: string;
  location_digest: string;
  location_sequence: number;
  adoption_challenge: string;
  adopted_at: number;
  offer_challenge: string | null;
  offer_issued_at: number | null;
  renewal: number;
  offer_digest: string | null;
  expires_at: number | null;
};
export type WitnessedWriteLease = (Lease & { restoreGeneration: string | null }) | false;

export function witnessedWritePredicate(
  lease: WitnessedWriteLease | undefined, requireUnexpired = true, restoreGeneration?: string | null,
) {
  if (lease && restoreGeneration !== undefined && lease.restoreGeneration !== restoreGeneration) {
    return { sql: "0", bindings: [] };
  }
  const restore = restoreGenerationPredicate(restoreGeneration === undefined && lease ? lease.restoreGeneration : restoreGeneration);
  if (!lease) return restore;
  const deadline = requireUnexpired ? ` AND ${clock} < expires_at` : "";
  return {
    sql: `EXISTS (SELECT 1 FROM account_write_leases WHERE account_id = ? AND anchor = ? AND authority_key = ?
      AND adoption_challenge = ? AND adopted_at = ? AND relay_origin = ? AND location_digest = ?
      AND location_sequence = ? AND renewal = ? AND expires_at IS ? AND offer_digest IS ?${deadline})
      AND ${restore.sql}`,
    bindings: [lease.account_id, lease.anchor, lease.authority_key, lease.adoption_challenge, lease.adopted_at, lease.relay_origin,
      lease.location_digest, lease.location_sequence, lease.renewal, lease.expires_at, lease.offer_digest, ...restore.bindings],
  };
}

export async function canWriteUnderLease(db: D1Database, predicate: ReturnType<typeof witnessedWritePredicate>) {
  return (await db.prepare(`SELECT ${predicate.sql} AS allowed`).bind(...predicate.bindings).first("allowed")) === 1;
}

export async function witnessedLeaseEnded(db: D1Database, lease: Exclude<WitnessedWriteLease, false>, deadline: number): Promise<boolean> {
  if ((lease.expires_at ?? 0) > deadline) return false;
  const predicate = witnessedWritePredicate(lease, false);
  return (await db.prepare(`SELECT ${clock} > ? AND ${predicate.sql} AS ended`)
    .bind(deadline, ...predicate.bindings).first("ended")) === 1;
}

function leaseRow(db: D1Database, accountId: string) {
  return db.prepare("SELECT * FROM account_write_leases WHERE account_id = ?").bind(accountId).first<Lease>();
}

function adoptionText(row: Lease) {
  return JSON.stringify({
    account: row.anchor, adoptedAt: row.adopted_at, challenge: row.adoption_challenge, leaseProtocol,
    locationDigest: row.location_digest, locationSequence: row.location_sequence,
    relayAccountId: row.account_id, relayOrigin: row.relay_origin,
  });
}

const adoptionKey = (accountId: string) => "relay-write-leases/adopted/v1/" + accountId;
const installedKey = (accountId: string) => "relay-write-leases/installed/v1/" + accountId;

type InstalledLease = {
  account: string;
  adoptionDigest: string;
  expiresAt: number;
  locationDigest: string;
  locationSequence: number;
  offerDigest: string;
  relayAccountId: string;
  relayOrigin: string;
  renewal: number;
};

export async function usesWriteLeases({ db, control }: Store, accountId: string): Promise<boolean> {
  if (await db.prepare("SELECT 1 FROM account_write_leases WHERE account_id = ?").bind(accountId).first()) return true;
  return (await control.head(adoptionKey(accountId))) !== null || (await control.head(installedKey(accountId))) !== null;
}

async function adoptionDigest(row: Lease) {
  return sha256(statementMessage(adoptionPurpose, adoptionText(row)));
}

async function adoptedLocation(store: Store, scope: WriteLeaseScope) {
  const restore = await readyRestoreGate(store);
  if (!restore) return null;
  const { db, control } = store;
  const marker = await control.head(adoptionKey(scope.accountId));
  const row = await leaseRow(db, scope.accountId);
  if (!marker && !row) return await control.head(installedKey(scope.accountId)) ? null : false;
  if (!marker || marker.size !== 0 || !row || row.anchor !== scope.anchor || row.relay_origin !== scope.origin ||
      scope.location?.sequence !== row.location_sequence || scope.location.digest !== row.location_digest ||
      marker.customMetadata?.adoptionDigest !== await adoptionDigest(row) ||
      marker.customMetadata?.authority !== row.authority_key) return null;
  return { ...row, restoreGeneration: restore.generation };
}

async function installedLease(row: Lease): Promise<InstalledLease | undefined> {
  if (!Number.isSafeInteger(row.renewal) || row.renewal <= 0 || row.expires_at === null ||
      !Number.isSafeInteger(row.expires_at) || row.expires_at <= 0 || !endpointId(row.offer_digest)) return undefined;
  return {
    account: row.anchor, adoptionDigest: await adoptionDigest(row), expiresAt: row.expires_at,
    locationDigest: row.location_digest, locationSequence: row.location_sequence, offerDigest: row.offer_digest,
    relayAccountId: row.account_id, relayOrigin: row.relay_origin, renewal: row.renewal,
  };
}

async function installedWitness(control: R2Bucket, accountId: string) {
  const object = await control.get(installedKey(accountId));
  if (!object) return undefined;
  if (object.size > 1024) return null;
  try {
    const text = await object.text();
    const parsed: unknown = JSON.parse(text);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
    const { account, adoptionDigest, expiresAt, locationDigest, locationSequence, offerDigest, relayAccountId, relayOrigin, renewal } =
      parsed as Record<string, unknown>;
    if (!endpointId(account) || !endpointId(adoptionDigest) || !endpointId(locationDigest) ||
        !endpointId(offerDigest) || typeof expiresAt !== "number" || !Number.isSafeInteger(expiresAt) || expiresAt <= 0 ||
        typeof locationSequence !== "number" || !Number.isSafeInteger(locationSequence) || locationSequence < 0 ||
        relayAccountId !== accountId || typeof relayOrigin !== "string" ||
        typeof renewal !== "number" || !Number.isSafeInteger(renewal) || renewal <= 0) return null;
    const receipt: InstalledLease = {
      account, adoptionDigest, expiresAt, locationDigest, locationSequence, offerDigest, relayAccountId, relayOrigin, renewal,
    };
    return text === JSON.stringify(receipt) ? { receipt, etag: object.etag } : null;
  } catch {
    return null;
  }
}

async function installedRelation(row: Lease, saved: Awaited<ReturnType<typeof installedWitness>>) {
  if (saved === null) return "invalid";
  if (row.renewal === 0) return !saved && row.expires_at === null && row.offer_digest === null ? "current" : "invalid";
  const current = await installedLease(row);
  if (!current) return "invalid";
  if (!saved) return "ahead";
  const { receipt } = saved;
  if (receipt.account !== current.account || receipt.adoptionDigest !== current.adoptionDigest ||
      receipt.locationDigest !== current.locationDigest || receipt.locationSequence !== current.locationSequence ||
      receipt.relayAccountId !== current.relayAccountId || receipt.relayOrigin !== current.relayOrigin) return "invalid";
  if (current.renewal === receipt.renewal && current.expiresAt === receipt.expiresAt && current.offerDigest === receipt.offerDigest) {
    return "current";
  }
  return current.renewal > receipt.renewal && current.expiresAt >= receipt.expiresAt ? "ahead" : "invalid";
}

// The independent witness must agree with D1. Only an exact authorized install
// replay may finish publishing a newer row after an interrupted response.
export async function writeLeaseGate(store: Store, scope: WriteLeaseScope, allowInstallRepair = false) {
  const row = await adoptedLocation(store, scope);
  if (!row) return row;
  const relation = await installedRelation(row, await installedWitness(store.control, scope.accountId));
  return relation === "current" || (relation === "ahead" && allowInstallRepair) ? row : null;
}

async function publishInstalledLease(control: R2Bucket, row: Lease): Promise<boolean> {
  const saved = await installedWitness(control, row.account_id);
  const relation = await installedRelation(row, saved);
  if (relation !== "ahead") return relation === "current";
  const receipt = await installedLease(row);
  if (!receipt) return false;
  const onlyIf = saved ? { etagMatches: saved.etag } : { etagDoesNotMatch: "*" };
  if (await control.put(installedKey(row.account_id), JSON.stringify(receipt), { onlyIf })) return true;
  return await installedRelation(row, await installedWitness(control, row.account_id)) === "current";
}

// The router drains older writers and records the local adoption pin before publication.
export async function adoptWriteLeases(
  store: Store, scope: Scope, body: Record<string, unknown>,
  pin: (adoption: WriteLeaseAdoptionPin, alreadyPublished: boolean) => boolean,
): Promise<Response> {
  const { db, control } = store;
  const proofPurpose = "relay-write-lease-adoption-request";
  const verified = await verifyRoutingScope(body, scope);
  const proof = signedStatement(body.proof, proofPurpose);
  if (!verified || !proof || Object.keys(body).length !== 4) return error(401, "relay_write_lease_proof_invalid");
  const { authority, account, relayAccountId, relayOrigin, locationDigest, locationSequence } = verified;
  const { challenge, expiresAt } = proof.fields;
  if (!canonicalBase64(challenge, 32) || typeof expiresAt !== "number" || !Number.isSafeInteger(expiresAt) ||
      proof.text !== JSON.stringify({
        account, challenge, expiresAt, leaseProtocol, locationDigest, locationSequence, relayAccountId, relayOrigin,
      }) || !await verifyEd25519(authority, proof.signature, proof.message)) {
    return error(401, "relay_write_lease_proof_invalid");
  }
  const key = adoptionKey(relayAccountId);
  const existing = await control.head(key);
  if (!existing) {
    if (await control.head(installedKey(relayAccountId))) return error(409, "relay_write_lease_adoption_conflict");
    await db.prepare(`INSERT INTO account_write_leases(account_id, anchor, authority_key, relay_origin,
      location_digest, location_sequence, adoption_challenge, adopted_at)
      SELECT ?, ?, ?, ?, ?, ?, ?, CAST(${clock} AS INTEGER) WHERE ${clock} < ? AND ? <= ${clock} + ?
      AND NOT EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = ?)
      ON CONFLICT(account_id) DO NOTHING`).bind(
      relayAccountId, account, authority, relayOrigin, locationDigest, locationSequence, challenge,
      expiresAt, expiresAt, offerLifetime, relayAccountId,
    ).run();
  }
  const row = await leaseRow(db, relayAccountId);
  if (!row || row.adoption_challenge !== challenge || row.anchor !== account || row.authority_key !== authority ||
      row.relay_origin !== relayOrigin || row.location_digest !== locationDigest || row.location_sequence !== locationSequence ||
      row.adopted_at >= expiresAt) return error(409, "relay_write_lease_adoption_conflict");
  if (!pin({ challenge, locationDigest, locationSequence }, existing !== null)) {
    return error(409, "relay_write_lease_adoption_conflict");
  }
  const digest = await adoptionDigest(row);
  const recorded = await withLiveRestoreEvidence(store, undefined, `lease-adopt:${relayAccountId}:${digest}`, async () => {
    const marker = existing ?? await control.put(key, "", {
      onlyIf: { etagDoesNotMatch: "*" }, customMetadata: { adoptionDigest: digest, authority },
    }) ?? await control.head(key);
    return marker?.size === 0 && marker.customMetadata?.adoptionDigest === digest && marker.customMetadata?.authority === authority;
  });
  if (!recorded) return error(409, "relay_write_lease_adoption_conflict");
  const gate = await adoptedLocation(store, { ...scope, location: { digest: locationDigest, sequence: locationSequence } });
  if (!gate) return error(409, "relay_write_lease_adoption_conflict");
  const signingKey = await sourceMoveSigningKey(control, relayOrigin);
  const adoption = await signSourceMove(control, relayOrigin, signingKey, adoptionPurpose, adoptionText(row));
  return json({ adoption, signingKey });
}

function offerText(row: Lease) {
  const issuedAt = row.offer_issued_at;
  if (issuedAt === null || row.offer_challenge === null) return undefined;
  return JSON.stringify({
    account: row.anchor, challenge: row.offer_challenge, expiresAt: issuedAt + offerLifetime, issuedAt,
    leaseExpiresAt: issuedAt + leaseLifetime, locationDigest: row.location_digest, locationSequence: row.location_sequence,
    relayAccountId: row.account_id, relayOrigin: row.relay_origin,
  });
}

export async function offerWriteLease(store: Store, scope: Scope): Promise<Response> {
  const gate = await writeLeaseGate(store, scope);
  if (!gate) return error(409, "relay_write_lease_required");
  const predicate = witnessedWritePredicate(gate, false);
  const row = await store.db.prepare(`UPDATE account_write_leases
    SET offer_challenge = CASE WHEN offer_issued_at + ? > ${clock} THEN offer_challenge ELSE ? END,
        offer_issued_at = CASE WHEN offer_issued_at + ? > ${clock} THEN offer_issued_at ELSE CAST(${clock} AS INTEGER) END
    WHERE account_id = ? AND ${predicate.sql}
      AND NOT EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = ?)
    RETURNING *`).bind(offerLifetime, randomToken(), offerLifetime,
    gate.account_id, ...predicate.bindings, gate.account_id).first<Lease>();
  const text = row && offerText(row);
  if (!row || !text) return error(409, "relay_write_lease_required");
  const signingKey = await sourceMoveSigningKey(store.control, row.relay_origin);
  const offer = await signSourceMove(store.control, row.relay_origin, signingKey, offerPurpose, text);
  return json({ offer, signingKey, renewal: row.renewal, expiresAt: row.expires_at });
}

export async function installWriteLease(store: Store, scope: Scope, body: Record<string, unknown>): Promise<Response> {
  const gate = await adoptedLocation(store, scope);
  if (!gate) return error(409, "relay_write_lease_required");
  const relation = await installedRelation(gate, await installedWitness(store.control, gate.account_id));
  if (relation === "invalid") return error(409, "relay_write_lease_required");
  const proof = signedStatement(body.proof, "relay-write-lease");
  if (!proof || Object.keys(body).length !== 2) return error(401, "relay_write_lease_proof_invalid");
  const { expiresAt, offerDigest, renewal } = proof.fields;
  if (typeof expiresAt !== "number" || !Number.isSafeInteger(expiresAt) || expiresAt <= 0 ||
      typeof offerDigest !== "string" || !/^[0-9a-f]{64}$/.test(offerDigest) ||
      typeof renewal !== "number" || !Number.isSafeInteger(renewal) || renewal <= 0 ||
      proof.text !== JSON.stringify({
        account: gate.anchor, expiresAt, locationDigest: gate.location_digest, locationSequence: gate.location_sequence,
        offerDigest, relayAccountId: gate.account_id, relayOrigin: gate.relay_origin, renewal,
      }) || !await verifyEd25519(gate.authority_key, proof.signature, proof.message)) {
    return error(401, "relay_write_lease_proof_invalid");
  }
  const offer = offerText(gate);
  if (relation === "current" && offer && gate.offer_issued_at !== null && expiresAt === gate.offer_issued_at + leaseLifetime &&
      offerDigest === await sha256(statementMessage(offerPurpose, offer))) {
    const predicate = witnessedWritePredicate(gate, false);
    await store.db.prepare(`UPDATE account_write_leases SET renewal = ?, expires_at = ?, offer_digest = ?,
      offer_issued_at = NULL, offer_challenge = NULL WHERE account_id = ? AND ${predicate.sql}
      AND offer_challenge = ? AND offer_issued_at = ? AND renewal < ? AND (expires_at IS NULL OR expires_at <= ?)
      AND offer_issued_at + ? > ${clock}
      AND NOT EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = ?)`).bind(
      renewal, expiresAt, offerDigest, gate.account_id, ...predicate.bindings,
      gate.offer_challenge, gate.offer_issued_at, renewal, expiresAt, offerLifetime, gate.account_id,
    ).run();
  }
  const installed = await leaseRow(store.db, gate.account_id);
  if (installed?.renewal === renewal && installed.offer_digest === offerDigest && installed.expires_at === expiresAt) {
    const recorded = await withLiveRestoreEvidence(store, gate.restoreGeneration,
      `lease-install:${gate.account_id}:${offerDigest}:${renewal}`, () => publishInstalledLease(store.control, installed));
    if (!recorded) return error(503, "relay_write_lease_installation_unavailable");
    return json({ expiresAt, renewal });
  }
  return error(409, "relay_write_lease_conflict");
}

// This comparison runs while a restore target is paused. It cannot reuse the
// live admission gate, which deliberately refuses a paused target.
export async function restoredWriteLeaseEvidence(
  { db, control }: Store, accountId: string,
): Promise<WriteLeaseAdoptionPin | false | null> {
  const row = await leaseRow(db, accountId);
  const marker = await control.head(adoptionKey(accountId));
  const current = await installedWitness(control, accountId);
  if (!row || !marker) return !row && !marker && current === undefined ? false : null;
  if (marker.size !== 0 || marker.customMetadata?.adoptionDigest !== await adoptionDigest(row) ||
      marker.customMetadata?.authority !== row.authority_key || await installedRelation(row, current) !== "current") return null;
  return { challenge: row.adoption_challenge, locationDigest: row.location_digest, locationSequence: row.location_sequence };
}
