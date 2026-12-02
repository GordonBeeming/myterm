import { base64Url, randomToken, sha256, utf8, verifyEd25519 } from "./crypto";
import { error, json } from "./http";
import { installedStorage } from "./move-installation";
import { signedStatement } from "./move-reservation";

const challengeKey = "destination-move-activation-challenge-v1";
export const activatedMoveKey = "destination-move-activation-v1";
const lifetime = 60_000;

export type ActivationScope = {
  account: string;
  authorityKey: string;
  commitDigest: string;
  destinationAccountId: string;
  destinationOrigin: string;
  directoryReceiptDigest: string;
  founderKey: string;
  inboxGeneration?: string;
  locationDigest: string;
  locationSequence: number;
  membershipHead: string;
  membershipSequence: number;
  recoveryMove?: true;
  signingKey: string;
  snapshotDigest: string;
  tombstones: string[];
};

export type VerifiedActivation = ActivationScope & {
  activation: { signature: string; statement: string };
  activationDigest: string;
  expiresAt: number;
};
type Challenge = { challenge: string; expiresAt: number; commitDigest: string; directoryReceiptDigest: string;
  inboxGeneration?: string; locationDigest: string; snapshotDigest: string };

export function activationOptions(storage: DurableObjectStorage, scope: ActivationScope, body: Record<string, unknown>) {
  if (Object.keys(body).length !== 1 || body.commitDigest !== scope.commitDigest) return error(400, "move_activation_request_invalid");
  const saved = storage.kv.get<Challenge>(challengeKey);
  if (saved && saved.commitDigest === scope.commitDigest && saved.snapshotDigest === scope.snapshotDigest &&
      saved.inboxGeneration === scope.inboxGeneration &&
      Date.now() < saved.expiresAt) return json(saved);
  const { commitDigest, directoryReceiptDigest, inboxGeneration, locationDigest, snapshotDigest } = scope;
  const pending = { challenge: randomToken(), commitDigest, directoryReceiptDigest, expiresAt: Date.now() + lifetime,
    ...(inboxGeneration ? { inboxGeneration } : {}), locationDigest, snapshotDigest };
  storage.kv.put(challengeKey, pending);
  return json(pending);
}

export async function verifyActivation(
  storage: DurableObjectStorage, scope: ActivationScope, body: Record<string, unknown>,
): Promise<VerifiedActivation | Response> {
  const proof = signedStatement(body.proof, scope.recoveryMove ? "relay-move-recovery-activation" : "relay-move-activation");
  const pending = storage.kv.get<Challenge>(challengeKey);
  if (Object.keys(body).length !== 1 || !proof || !pending || pending.commitDigest !== scope.commitDigest ||
      pending.snapshotDigest !== scope.snapshotDigest || pending.inboxGeneration !== scope.inboxGeneration) {
    return error(401, "move_activation_proof_invalid");
  }
  const { expiresAt } = (scope.recoveryMove ? proof.fields.activation as Record<string, unknown> | undefined : proof.fields) ?? {};
  const { account, authorityKey, commitDigest, destinationAccountId, destinationOrigin, directoryReceiptDigest,
    inboxGeneration, locationDigest, membershipHead, membershipSequence, snapshotDigest } = scope;
  const activation = { account, challenge: pending.challenge, commitDigest, destinationAccountId, destinationOrigin,
    directoryReceiptDigest, expiresAt, inboxGeneration: scope.recoveryMove ? undefined : inboxGeneration,
    locationDigest, membershipHead, membershipSequence, snapshotDigest };
  if (typeof expiresAt !== "number" || !Number.isSafeInteger(expiresAt) || Date.now() >= expiresAt || expiresAt > pending.expiresAt ||
      proof.text !== JSON.stringify(scope.recoveryMove ? { activation, inboxGeneration } : activation) ||
    !await verifyEd25519(authorityKey, proof.signature, proof.message)) return error(401, "move_activation_proof_invalid");
  return { ...scope, activation: { signature: proof.signature, statement: base64Url(utf8(proof.text)) },
    activationDigest: await sha256(proof.message), expiresAt };
}

export async function movedLocationReady(db: D1Database, scope: ActivationScope): Promise<boolean> {
  const row = await installedStorage(db, scope.destinationAccountId);
  return !!row && row.sealed === 0 && row.commit_digest === scope.commitDigest && row.snapshot_digest === scope.snapshotDigest;
}

export async function unsealMovedLocation(db: D1Database, proof: VerifiedActivation): Promise<boolean> {
  const { destinationAccountId, commitDigest, snapshotDigest, expiresAt } = proof;
  await db.prepare("UPDATE destination_move_installations SET sealed = 0 " +
      "WHERE account_id = ? AND commit_digest = ? AND snapshot_digest = ? AND sealed = 1 AND unixepoch('subsec') * 1000 < ?")
    .bind(destinationAccountId, commitDigest, snapshotDigest, expiresAt).run();
  return movedLocationReady(db, proof);
}
