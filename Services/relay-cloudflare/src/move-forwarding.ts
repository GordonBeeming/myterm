import { putRouterBackupValue } from "./backup-router-source";
import { base64Url, canonicalBase64, sha256, utf8, verifyEd25519 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { error, json } from "./http";
import type { VerifiedActivation } from "./move-activation";
import { witnessedLeaseEnded, type WitnessedWriteLease } from "./account-write-leases";
import { verifyRecoveryForwarding, type RecoveryForwardingBundle } from "./move-recovery-forwarding";
import { retireRecoveredSource, retireSourceMoveWriteFence } from "./source-move-write-fence";
import { integer } from "./move-manifest";
import { maxMoveCommitEncodedBytes, moveFeatures, signedStatement, signSourceMove, statementMessage, transferSuite, uuid,
  validOrigin } from "./move-reservation";
import { sourceFenceStatement, type SourceFence } from "./move-source";

const forwardingKey = "source-move-forwarding-v1";
const retirementKey = "source-recovery-retirement-v1";
const activationKey = "destination-move-activation-receipt-v1";
export const maxForwardingWriteBytes = 16 * 1024;

type Signed = { signature: string; statement: string };
type Parsed = NonNullable<ReturnType<typeof signedStatement>>;
type ActivationReceipt = { activation: Signed; activationReceipt: Signed };
type Bundle = ActivationReceipt & { commit: Signed; prepared: Signed; sourceLocation: Signed; ticket: Signed };
type StoredForwarding = { expiresAt: number; bundle?: Bundle | RecoveryForwardingBundle };

function canonical(statement: Parsed): Signed {
  return { signature: statement.signature, statement: base64Url(utf8(statement.text)) };
}

export function isForwardingPurpose(purpose: string): purpose is "move-forwarding-write" | "move-forwarding-read" {
  return purpose === "move-forwarding-write" || purpose === "move-forwarding-read";
}

export function hasMovedSource(storage: DurableObjectStorage): boolean {
  return storage.kv.get<StoredForwarding>(forwardingKey) !== undefined || storage.kv.get<string>(retirementKey) !== undefined;
}

export function readActivationReceipt(storage: DurableObjectStorage, commitDigest: string): ActivationReceipt | undefined {
  const saved = storage.kv.get<{ commitDigest: string; receipt: ActivationReceipt }>(activationKey);
  if (saved?.commitDigest === commitDigest) return saved.receipt;
}

export async function activatedReceipt(
  storage: DurableObjectStorage, control: R2Bucket, proof: VerifiedActivation,
): Promise<ActivationReceipt | undefined> {
  const saved = storage.kv.get<{ commitDigest: string; receipt: ActivationReceipt }>(activationKey);
  if (saved) return saved.commitDigest === proof.commitDigest ? saved.receipt : undefined;
  const now = Date.now();
  if (now >= proof.expiresAt) return undefined;
  const { account, activation, activationDigest, commitDigest, destinationAccountId, destinationOrigin,
    directoryReceiptDigest, inboxGeneration, locationDigest, locationSequence, membershipHead, membershipSequence,
    signingKey, snapshotDigest } = proof;
  const text = JSON.stringify({ account, activatedAt: now, activationDigest, commitDigest, destinationAccountId, destinationOrigin,
    directoryReceiptDigest, inboxGeneration, locationDigest, locationSequence, membershipHead, membershipSequence, snapshotDigest });
  const purpose = proof.recoveryMove ? "relay-move-recovery-activated" : "relay-move-activated";
  const activationReceipt = await signSourceMove(control, destinationOrigin, signingKey, purpose, text);
  const receipt = { activation, activationReceipt };
  putRouterBackupValue(storage, activationKey, { commitDigest, receipt });
  return receipt;
}

async function verifyForwardingBundle(
  accountId: string, fence: SourceFence, body: Record<string, unknown>, inboxGeneration?: string,
): Promise<Bundle | undefined> {
  if (Object.keys(body).length !== 7) return undefined;
  const ticket = signedStatement(body.ticket, "relay-move-ticket");
  const sourceLocation = signedStatement(body.sourceLocation, "relay-location");
  const prepared = signedStatement(body.prepared, "relay-move-prepared");
  const commit = signedStatement(body.commit, "relay-move-commit", maxMoveCommitEncodedBytes);
  const successor = commit && signedStatement(commit.fields.location, "relay-location");
  const activation = signedStatement(body.activation, "relay-move-activation");
  const receipt = signedStatement(body.activationReceipt, "relay-move-activated");
  if (!ticket || !sourceLocation || !prepared || !commit || !successor || !activation || !receipt) return undefined;
  const { account_anchor: account, authority_key: authority, source_origin: sourceOrigin,
    request_id: requestId, ticket_digest: ticketDigest, location_digest: previous,
    authorization_digest: authorizationDigest, membership_head: membershipHead,
    membership_sequence: membershipSequence, ticket_expiry: expiresAt } = fence;
  const { destinationAccountId, destinationOrigin, requiredFeatures, signingKey, transferKey } = ticket.fields;
  if (typeof destinationAccountId !== "string" || !uuid.test(destinationAccountId) || !validOrigin(destinationOrigin) ||
      (destinationOrigin === sourceOrigin && destinationAccountId === accountId) || !moveFeatures(requiredFeatures) ||
      !canonicalBase64(signingKey, 32) || !canonicalBase64(transferKey, 65) ||
      ticket.text !== JSON.stringify({ account, destinationAccountId, destinationOrigin, expiresAt, previous,
        requestId, requiredFeatures, signingKey, sourceOrigin, transferKey, transferSuite }) ||
      await sha256(ticket.message) !== ticketDigest ||
      !await verifyEd25519(signingKey, ticket.signature, ticket.message)) return undefined;

  const { previous: predecessor, sequence: sourceSequence } = sourceLocation.fields;
  if (!endpointId(predecessor) || !integer(sourceSequence) || sourceSequence >= Number.MAX_SAFE_INTEGER ||
      (sourceSequence === 0) !== (predecessor === account) ||
      sourceLocation.text !== JSON.stringify({ account, previous: predecessor, relayAccountId: accountId, relayOrigin: sourceOrigin,
        sequence: sourceSequence }) || await sha256(sourceLocation.message) !== previous ||
      !await verifyEd25519(authority, sourceLocation.signature, sourceLocation.message)) return undefined;
  const locationSequence = sourceSequence + 1;
  if (successor.text !== JSON.stringify({ account, previous, relayAccountId: destinationAccountId, relayOrigin: destinationOrigin,
    sequence: locationSequence }) || !await verifyEd25519(authority, successor.signature, successor.message)) return undefined;

  const fenceDigest = await sha256(statementMessage("relay-move-source-fence", sourceFenceStatement(accountId, fence)));
  const { directoryReceiptDigest, manifestDigest, snapshotDigest } = prepared.fields;
  if (!endpointId(directoryReceiptDigest) || !endpointId(manifestDigest) || !endpointId(snapshotDigest) ||
      prepared.text !== JSON.stringify({ account, authorizationDigest, destinationAccountId, destinationOrigin, directoryReceiptDigest,
        expiresAt, fenceDigest, manifestDigest, membershipHead, membershipSequence, previous, requestId, snapshotDigest, ticketDigest }) ||
    !await verifyEd25519(signingKey, prepared.signature, prepared.message)) return undefined;

  const preparedDigest = await sha256(prepared.message);
  if (commit.text !== JSON.stringify({ account, directoryReceiptDigest, fenceDigest, inboxGeneration, location: canonical(successor), manifestDigest,
    membershipHead, membershipSequence, preparedDigest, previous, requestId, snapshotDigest, ticketDigest }) ||
    !await verifyEd25519(authority, commit.signature, commit.message)) return undefined;
  const commitDigest = await sha256(commit.message);
  const locationDigest = await sha256(successor.message);
  const { challenge, expiresAt: activationExpiry } = activation.fields;
  if (!canonicalBase64(challenge, 32) || !integer(activationExpiry, 1) ||
      activation.text !== JSON.stringify({ account, challenge, commitDigest, destinationAccountId, destinationOrigin, directoryReceiptDigest,
        expiresAt: activationExpiry, inboxGeneration, locationDigest, membershipHead, membershipSequence, snapshotDigest }) ||
      !await verifyEd25519(authority, activation.signature, activation.message)) return undefined;

  const { activatedAt } = receipt.fields;
  const activationDigest = await sha256(activation.message);
  if (!integer(activatedAt, 1) || activatedAt >= activationExpiry ||
      receipt.text !== JSON.stringify({ account, activatedAt, activationDigest, commitDigest, destinationAccountId, destinationOrigin,
        directoryReceiptDigest, inboxGeneration, locationDigest, locationSequence, membershipHead, membershipSequence, snapshotDigest }) ||
      !await verifyEd25519(signingKey, receipt.signature, receipt.message)) return undefined;
  return { activation: canonical(activation), activationReceipt: canonical(receipt), commit: canonical(commit),
    prepared: canonical(prepared), sourceLocation: canonical(sourceLocation), ticket: canonical(ticket) };
}

export async function writeForwarding(
  storage: DurableObjectStorage, control: R2Bucket, accountId: string, fence: SourceFence, body: Record<string, unknown>,
  lifetime: number, inboxGeneration: string | undefined, requireFence: boolean, closeRouting: () => void,
): Promise<Response> {
  const bundle = await verifyForwardingBundle(accountId, fence, body, inboxGeneration);
  if (!bundle) return error(401, "move_forwarding_proof_invalid");
  const now = Date.now();
  const prior = storage.kv.get<StoredForwarding>(forwardingKey);
  if (prior) {
    if (scheduleForwardingCleanup(storage, now) === null || !prior.bundle) {
      return error(410, "move_forwarding_expired");
    }
    if (JSON.stringify(prior.bundle) !== JSON.stringify(bundle)) return error(409, "move_forwarding_committed");
  }
  const candidate = prior?.expiresAt ?? now + lifetime;
  if (!Number.isSafeInteger(candidate) || candidate <= now) return error(503, "move_forwarding_configuration_invalid");
  const digest = await sha256(utf8(JSON.stringify(bundle)));
  const pending = storage.kv.get<string>(retirementKey);
  if (pending && pending !== digest) return error(409, "move_forwarding_committed");
  putRouterBackupValue(storage, retirementKey, digest);
  closeRouting();
  const expiresAt = await retireSourceMoveWriteFence(control, accountId, fence, {
    expiresAt: candidate, priorExpiry: prior?.expiresAt, digest, requireFence,
  });
  if (expiresAt === undefined || (prior && prior.expiresAt !== expiresAt)) return error(409, "source_move_write_fence_conflict");
  if (expiresAt <= Date.now()) return error(410, "move_forwarding_expired");
  if (!prior) putRouterBackupValue<StoredForwarding>(storage, forwardingKey, { expiresAt, bundle });
  return json({ expiresAt, ...bundle }, prior ? 200 : 201);
}

export async function writeRecoveryForwarding(
  storage: DurableObjectStorage, db: D1Database, control: R2Bucket, lease: Exclude<WitnessedWriteLease, false>,
  body: Record<string, unknown>, lifetime: number, closeRouting: () => void,
): Promise<Response> {
  const now = Date.now();
  const verified = await verifyRecoveryForwarding(body, {
    account: lease.anchor, authorityKey: lease.authority_key, sourceAccountId: lease.account_id, sourceOrigin: lease.relay_origin,
    previous: lease.location_digest, sourceSequence: lease.location_sequence,
  }, now);
  if (!verified) return error(401, "move_forwarding_proof_invalid");
  if (!await witnessedLeaseEnded(db, lease, verified.deadline)) return error(409, "move_source_lease_not_exhausted");
  const prior = storage.kv.get<StoredForwarding>(forwardingKey);
  if (prior && (!prior.bundle || prior.expiresAt <= now)) return error(410, "move_forwarding_expired");
  if (prior && JSON.stringify(prior.bundle) !== JSON.stringify(verified.bundle)) return error(409, "move_forwarding_committed");
  const candidate = now + lifetime;
  if (!Number.isSafeInteger(candidate) || candidate <= now) return error(503, "move_forwarding_configuration_invalid");
  const pending = storage.kv.get<string>(retirementKey);
  if (pending && pending !== verified.commitDigest) return error(409, "move_forwarding_committed");
  // Once the ordered recovery is verified, stop local routing even if publishing the R2 witness fails.
  putRouterBackupValue(storage, retirementKey, verified.commitDigest);
  closeRouting();
  const expiresAt = await retireRecoveredSource(control, lease.account_id, verified, prior?.expiresAt ?? candidate);
  if (expiresAt === undefined || (prior && prior.expiresAt !== expiresAt)) return error(409, "source_move_write_fence_conflict");
  if (expiresAt <= Date.now()) return error(410, "move_forwarding_expired");
  if (!prior) putRouterBackupValue<StoredForwarding>(storage, forwardingKey, { expiresAt, bundle: verified.bundle });
  return json({ expiresAt, ...verified.bundle }, prior ? 200 : 201);
}

export function readForwarding(storage: DurableObjectStorage, body: Record<string, unknown>): Response {
  if (Object.keys(body).length !== 1) return error(400, "move_forwarding_request_invalid");
  const record = storage.kv.get<StoredForwarding>(forwardingKey);
  if (!record) return error(404, "move_forwarding_unavailable");
  if (scheduleForwardingCleanup(storage, Date.now()) === null || !record.bundle) {
    return error(410, "move_forwarding_expired");
  }
  return json({ expiresAt: record.expiresAt, ...record.bundle });
}

export function scheduleForwardingCleanup(storage: DurableObjectStorage, now: number): number | null {
  const record = storage.kv.get<StoredForwarding>(forwardingKey);
  if (!record?.bundle) return null;
  if (now < record.expiresAt) return record.expiresAt;
  // Retain the original expiry as a tombstone so retries cannot reopen the source.
  putRouterBackupValue<StoredForwarding>(storage, forwardingKey, { expiresAt: record.expiresAt });
  return null;
}

// Current independent retirement still fences a predecessor if its older archive
// did not contain a forwarding bundle. An exact replay may still retrieve the pinned expiry.
export function reconcileSourceForwarding(storage: DurableObjectStorage, identity: string, expiresAt: number | null) {
  const existing = storage.kv.get<StoredForwarding>(forwardingKey);
  const pending = storage.kv.get<string>(retirementKey);
  // A legacy retirement without an independent expiry still fences its source.
  // Retain any local proof for an exact authorized replay, but don't serve it.
  if (expiresAt !== null && ((existing && existing.expiresAt !== expiresAt) || (pending && pending !== identity))) return false;
  if (!pending) putRouterBackupValue(storage, retirementKey, identity);
  return true;
}
