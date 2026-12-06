import { canonicalBase64, fromBase64Url, sha256, verifyEd25519 } from "./crypto";
import { inboxGenerationMoveFeature } from "./config";
import { endpointId } from "./endpoint-proof";
import { parseObject, readBody } from "./http";
import { moveExpiryIsValid, moveFeatures, signedStatement, signSourceMove, transferSuite, uuid, validOrigin } from "./move-reservation";

export type SourceMoveBinding = { previous: string; requestId: string; ticketDigest: string };
export type SourceMoveState = SourceMoveBinding & { challenge: string; expiresAt: number };
export type SourceMoveScope = { account: string; founderKey: string; sourceAccountId: string; sourceOrigin: string; inboxGeneration?: string };

type SignedTicket = NonNullable<ReturnType<typeof signedStatement>>;

export type SourceMoveProof = {
  authorizationDigest: string;
  authorityKey: string;
  inboxGeneration?: string;
  locationSequence: number;
  membershipHead: string;
  membershipSequence: number;
  issuerEndpointId: string;
  expiresAt: number;
  ticketExpiry: number;
  ticket: SignedTicket;
  destinationOrigin: string;
  signingKey: string;
};

export type SourceFence = {
  request_id: string;
  ticket_digest: string;
  authorization_digest: string;
  finish_digest: string;
  account_anchor: string;
  source_origin: string;
  source_signing_key: string;
  location_digest: string;
  authority_key: string;
  issuer_endpoint_id: string;
  membership_sequence: number;
  membership_head: string;
  ticket_expiry: number;
  state_revision: number;
  pending_operations: number;
};

export function sourceMoveBinding(body: Record<string, unknown>): SourceMoveBinding | undefined {
  const { previous, requestId, ticketDigest } = body;
  if (Object.keys(body).length === 3 && endpointId(previous) && endpointId(requestId) && endpointId(ticketDigest)) {
    return { previous, requestId, ticketDigest };
  }
}

export function sourceMoveMatches(left: SourceMoveBinding, right: SourceMoveBinding): boolean {
  return left.previous === right.previous && left.requestId === right.requestId && left.ticketDigest === right.ticketDigest;
}

function positiveInteger(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

async function verifiedAuthority(genesis: SignedTicket, account: string, founderKey: string) {
  const { authority, firstClient, nonce } = genesis.fields;
  if (canonicalBase64(authority, 32) && firstClient === founderKey && firstClient !== authority &&
      canonicalBase64(nonce, 32) && genesis.text === JSON.stringify({ authority, firstClient, nonce }) &&
      await sha256(genesis.message) === account && await verifyEd25519(founderKey, genesis.signature, genesis.message)) {
    return authority;
  }
}

export async function verifySourceMove(
  body: Record<string, unknown>, scope: SourceMoveScope, pending: SourceMoveState,
): Promise<SourceMoveProof | undefined> {
  const { account, founderKey, sourceAccountId, sourceOrigin, inboxGeneration } = scope;
  const { challenge, previous, requestId, ticketDigest } = pending;
  const { ticket, genesis, location, grant, authorization } = {
    ticket: signedStatement(body.ticket, "relay-move-ticket"),
    genesis: signedStatement(body.genesis, "genesis"),
    location: signedStatement(body.location, "relay-location"),
    grant: signedStatement(body.grant, "relay-move-export"),
    authorization: signedStatement(body.authorization, "relay-move-source-authorization"),
  };
  if (Object.keys(body).length !== 6 || body.credential === undefined || !ticket || !genesis || !location || !grant || !authorization) {
    return undefined;
  }
  const authority = await verifiedAuthority(genesis, account, founderKey);
  if (!authority) return undefined;

  const { previous: predecessor, sequence: locationSequence } = location.fields;
  if (!endpointId(predecessor) || !(locationSequence === 0 || positiveInteger(locationSequence)) ||
      (locationSequence === 0) !== (predecessor === account) ||
      location.text !== JSON.stringify({ account, previous: predecessor, relayAccountId: sourceAccountId,
        relayOrigin: sourceOrigin, sequence: locationSequence }) || await sha256(location.message) !== previous ||
      !await verifyEd25519(authority, location.signature, location.message)) return undefined;

  const { destinationAccountId, destinationOrigin, expiresAt: ticketExpiry, requiredFeatures, signingKey, transferKey } = ticket.fields;
  const now = Date.now();
  if (typeof destinationAccountId !== "string" || !uuid.test(destinationAccountId) ||
      !validOrigin(destinationOrigin) || (destinationOrigin === sourceOrigin && destinationAccountId === sourceAccountId) ||
      typeof ticketExpiry !== "number" || !moveExpiryIsValid(ticketExpiry, now) || !moveFeatures(requiredFeatures) ||
      !canonicalBase64(signingKey, 32) || !canonicalBase64(transferKey, 65) ||
      ticket.text !== JSON.stringify({ account, destinationAccountId, destinationOrigin, expiresAt: ticketExpiry, previous,
        requestId, requiredFeatures, signingKey, sourceOrigin, transferKey, transferSuite }) ||
      await sha256(ticket.message) !== ticketDigest) return undefined;

  const { issuerKey, issuerEndpointId, membershipHead, membershipSequence, expiresAt } = authorization.fields;
  const grantExpiry = grant.fields.expiresAt;
  if (!canonicalBase64(issuerKey, 32) || !endpointId(issuerEndpointId) || !endpointId(membershipHead) ||
      !(membershipSequence === 0 || positiveInteger(membershipSequence)) ||
      (membershipSequence === 0 && membershipHead !== account) ||
      !positiveInteger(expiresAt) || !positiveInteger(grantExpiry) ||
      now >= expiresAt || expiresAt > grantExpiry || grantExpiry > Math.min(ticketExpiry, pending.expiresAt) ||
      (inboxGeneration !== undefined && !endpointId(inboxGeneration)) || authorization.fields.inboxGeneration !== inboxGeneration ||
      await sha256(fromBase64Url(issuerKey)) !== issuerEndpointId) return undefined;
  if (grant.text !== JSON.stringify({ account, challenge, expiresAt: grantExpiry, issuerEndpointId, previous, requestId,
    sourceAccountId, sourceOrigin, ticketDigest }) || !await verifyEd25519(issuerKey, grant.signature, grant.message)) return undefined;
  const grantDigest = await sha256(grant.message);
  if (authorization.text !== JSON.stringify({ account, challenge, expiresAt, grantDigest, inboxGeneration, issuerEndpointId, issuerKey,
    membershipHead, membershipSequence, previous, requestId, sourceAccountId, sourceOrigin, ticketDigest }) ||
    !await verifyEd25519(authority, authorization.signature, authorization.message)) return undefined;
  return { authorizationDigest: await sha256(authorization.message), authorityKey: authority, expiresAt, ticketExpiry, inboxGeneration,
    destinationOrigin, issuerEndpointId, locationSequence, membershipHead, membershipSequence, signingKey, ticket };
}

export async function verifyDestinationPin(proof: SourceMoveProof): Promise<boolean> {
  try {
    const url = proof.destinationOrigin + "/v1/move-identity";
    const response = await fetch(url, { redirect: "manual", signal: AbortSignal.timeout(2_000) });
    if (response.status !== 200 || response.url !== url) return false;
    const identity = parseObject(await readBody(response, 2_048));
    const transferKey = proof.ticket.fields.transferKey;
    if (Object.keys(identity).length !== 2 || identity.origin !== proof.destinationOrigin ||
        identity.signingKey !== proof.signingKey || !canonicalBase64(transferKey, 65)) return false;
    if (proof.inboxGeneration) {
      const capabilityUrl = proof.destinationOrigin + "/v1/capabilities";
      const supported = await fetch(capabilityUrl, { redirect: "manual", signal: AbortSignal.timeout(2_000) });
      if (supported.status !== 200 || supported.url !== capabilityUrl) return false;
      const capabilities = parseObject(await readBody(supported, 2048));
      if (capabilities.protocol !== 1 || !Array.isArray(capabilities.features) ||
          !capabilities.features.includes(inboxGenerationMoveFeature)) return false;
    }
    // Importing the point verifies its encoding and curve membership before the source can freeze.
    await crypto.subtle.importKey("raw", fromBase64Url(transferKey), { name: "ECDH", namedCurve: "P-256" }, false, []);
    return verifyEd25519(proof.signingKey, proof.ticket.signature, proof.ticket.message);
  } catch {
    return false;
  }
}

export async function sourceFence(db: D1Database, accountId: string) {
  return db.prepare("SELECT * FROM source_move_fences WHERE account_id = ?").bind(accountId).first<SourceFence>();
}

export async function commitSourceFence(
  db: D1Database, scope: SourceMoveScope, pending: SourceMoveState, proof: SourceMoveProof,
  passkey: { id: string; before: number; after: number }, finishDigest: string, signingKey: string,
) {
  const { sourceAccountId, account, sourceOrigin } = scope;
  const { requestId, ticketDigest, previous } = pending;
  const [insert] = await db.batch([
    db.prepare(`INSERT INTO source_move_fences(account_id, request_id, ticket_digest, authorization_digest, finish_digest, account_anchor,
      source_origin, source_signing_key, location_digest, authority_key, issuer_endpoint_id, membership_sequence,
      membership_head, ticket_expiry, state_revision, pending_operations)
      SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
        COALESCE((SELECT revision FROM opaque_account_state WHERE account_id = ?), 0),
        (SELECT count(*) FROM pending_operations WHERE account_id = ?)
      FROM passkeys WHERE id = ? AND account_id = ? AND counter = ?
        AND unixepoch('subsec') * 1000 < ?
        AND NOT EXISTS(SELECT 1 FROM source_move_aborts WHERE account_id = ? AND request_id = ?)
      ON CONFLICT(account_id) DO NOTHING RETURNING 1 AS applied`)
      .bind(sourceAccountId, requestId, ticketDigest, proof.authorizationDigest, finishDigest, account, sourceOrigin, signingKey, previous,
        proof.authorityKey, proof.issuerEndpointId, proof.membershipSequence, proof.membershipHead,
        proof.ticketExpiry, sourceAccountId, sourceAccountId,
        passkey.id, sourceAccountId, passkey.before, proof.expiresAt, sourceAccountId, requestId),
    db.prepare(`UPDATE passkeys SET counter = ? WHERE id = ? AND account_id = ? AND counter = ?
      AND EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = ? AND authorization_digest = ?)`)
      .bind(passkey.after, passkey.id, sourceAccountId, passkey.before, sourceAccountId, proof.authorizationDigest),
  ]);
  if (insert?.results.length === 1) return sourceFence(db, sourceAccountId);
}

export async function abortSourceFence(db: D1Database, accountId: string, binding: SourceMoveBinding): Promise<void> {
  await db.batch([
    db.prepare(`INSERT INTO source_move_aborts(account_id, request_id, ticket_digest, expires_at) VALUES (?, ?, ?, ?)
      ON CONFLICT(account_id, request_id) DO NOTHING`)
      .bind(accountId, binding.requestId, binding.ticketDigest, Date.now() + 10 * 60 * 1000),
    db.prepare("DELETE FROM source_move_fences WHERE account_id = ? AND request_id = ? AND ticket_digest = ? AND location_digest = ?")
      .bind(accountId, binding.requestId, binding.ticketDigest, binding.previous),
  ]);
}

export async function sourceMoveAborted(db: D1Database, accountId: string, requestId: string): Promise<boolean> {
  return !!await db.prepare("SELECT 1 FROM source_move_aborts WHERE account_id = ? AND request_id = ?").bind(accountId, requestId).first();
}

export function sourceFenceStatement(sourceAccountId: string, fence: SourceFence): string {
  return JSON.stringify({
    account: fence.account_anchor, authorizationDigest: fence.authorization_digest, pendingOperations: fence.pending_operations,
    previous: fence.location_digest, requestId: fence.request_id, sourceAccountId, sourceOrigin: fence.source_origin,
    stateRevision: fence.state_revision, ticketDigest: fence.ticket_digest,
  });
}

export async function sourceFenceResponse(control: R2Bucket, sourceAccountId: string, fence: SourceFence) {
  const receipt = await signSourceMove(control, fence.source_origin, fence.source_signing_key, "relay-move-source-fence",
    sourceFenceStatement(sourceAccountId, fence));
  return { requestId: fence.request_id, ticketDigest: fence.ticket_digest, stateRevision: fence.state_revision,
    pendingOperations: fence.pending_operations, receipt };
}

export async function verifySourceAbort(
  body: Record<string, unknown>, scope: SourceMoveScope,
): Promise<SourceMoveBinding | undefined> {
  if (Object.keys(body).length !== 2) return undefined;
  const abort = signedStatement(body.abort, "relay-move-source-abort");
  const genesis = signedStatement(body.genesis, "genesis");
  if (!abort || !genesis) return undefined;
  const { account, founderKey, sourceAccountId, sourceOrigin } = scope;
  const { previous, requestId, ticketDigest } = abort.fields;
  const binding = sourceMoveBinding({ previous, requestId, ticketDigest });
  const authority = await verifiedAuthority(genesis, account, founderKey);
  if (!binding || !authority || abort.text !== JSON.stringify({ account, previous, requestId, sourceAccountId,
    sourceOrigin, ticketDigest }) || !await verifyEd25519(authority, abort.signature, abort.message)) return undefined;
  return binding;
}
