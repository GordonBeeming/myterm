import { canonicalBase64, sha256, verifyEd25519 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { integer } from "./move-manifest";
import { verifyRecoveryManifest } from "./move-recovery-manifest";
import { signedStatement, statementMessage } from "./move-reservation";

const recoveryClockMarginMs = 60_000;

export function recoveryInboxGeneration(ticketDigest: string) {
  return sha256(statementMessage("relay-move-recovery-inbox-generation", ticketDigest));
}

type RecoveryScope = {
  account: string;
  authorityKey: string;
  previous: string;
  sourceAccountId: string;
  sourceOrigin: string;
  sourceSequence: number;
  ticketDigest: string;
};

type RecoveryEvidence = { stop: unknown; fence: unknown; consent: unknown; manifest: unknown };

export async function verifyRecoveryFence(input: { stop: unknown; fence: unknown }, scope: RecoveryScope, now: number) {
  const stop = signedStatement(input.stop, "relay-write-lease-stop");
  const fence = signedStatement(input.fence, "relay-write-fence");
  if (!stop || !fence) return undefined;

  const { account, authorityKey, previous: locationDigest, sourceAccountId: relayAccountId,
    sourceOrigin: relayOrigin, sourceSequence: locationSequence, ticketDigest } = scope;
  const { deadline, requestId, stoppedAt, ticketDigest: originalTicketDigest } = stop.fields;
  if (!integer(deadline) || !integer(stoppedAt, 1) || !endpointId(requestId) || !endpointId(originalTicketDigest) ||
      stop.text !== JSON.stringify({ account, deadline, locationDigest, locationSequence, relayAccountId,
        relayOrigin, requestId, stoppedAt, ticketDigest: originalTicketDigest }) ||
      !await verifyEd25519(authorityKey, stop.signature, stop.message)) return undefined;

  const { fencedAt } = fence.fields;
  const earliestFence = Math.max(deadline, stoppedAt) + recoveryClockMarginMs + 1;
  const stopDigest = await sha256(stop.message);
  if (!integer(now, 1) || !integer(fencedAt, earliestFence) || fencedAt > now ||
      fence.text !== JSON.stringify({ account, deadline, fencedAt, locationDigest, locationSequence,
        relayAccountId, relayOrigin, requestId, stopDigest, ticketDigest }) ||
      !await verifyEd25519(authorityKey, fence.signature, fence.message)) return undefined;
  return { deadline, fencedAt, fenceDigest: await sha256(fence.message), stop, fence };
}

// Scope comes from the authenticated genesis, predecessor and destination reservation.
// The returned consent actor must also be checked against the opened membership section.
export async function verifyRecoveryEvidence(input: RecoveryEvidence, scope: RecoveryScope, now: number) {
  const source = await verifyRecoveryFence(input, scope, now);
  const consent = signedStatement(input.consent, "relay-move-recovery-consent");
  if (!source || !consent) return undefined;
  const recovered = await verifyRecoveryManifest(input.manifest, scope);
  if (!recovered) return undefined;
  const { manifest, digest: manifestDigest } = recovered;
  const { digest: membershipHead, sequence: membershipSequence } = manifest.membershipCheckpoint;
  const { actor } = consent.fields;
  const { fenceDigest } = source;
  const { account, ticketDigest } = scope;
  if (!canonicalBase64(actor, 32) ||
      consent.text !== JSON.stringify({ acceptsPossibleLossOfNewerUpdates: true, account, actor, fenceDigest,
        manifestDigest, membershipHead, membershipSequence, ticketDigest }) ||
      !await verifyEd25519(actor, consent.signature, consent.message)) return undefined;

  const consentDigest = await sha256(consent.message);
  return { actor, binding: { consentDigest, fenceDigest, manifestDigest, ticketDigest }, manifest };
}
