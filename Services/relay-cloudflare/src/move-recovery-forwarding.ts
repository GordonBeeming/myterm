import { base64Url, canonicalBase64, sha256, utf8, verifyEd25519 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { integer } from "./move-manifest";
import { recoveryInboxGeneration, verifyRecoveryFence } from "./move-recovery-evidence";
import { maxMoveCommitEncodedBytes, moveFeatures, signedStatement, transferSuite, uuid, validOrigin } from "./move-reservation";

type Signed = { signature: string; statement: string };
export type RecoveryForwardingBundle = {
  ticket: Signed;
  sourceLocation: Signed;
  stop: Signed;
  fence: Signed;
  commit: Signed;
  activation: Signed;
  activationReceipt: Signed;
};
type Scope = { account: string; authorityKey: string; sourceAccountId: string; sourceOrigin: string;
  previous: string; sourceSequence: number };
const canonical = (proof: NonNullable<ReturnType<typeof signedStatement>>): Signed =>
  ({ signature: proof.signature, statement: base64Url(utf8(proof.text)) });

export async function verifyRecoveryForwarding(body: Record<string, unknown>, scope: Scope, now: number) {
  if (Object.keys(body).length !== 8) return undefined;
  const ticket = signedStatement(body.ticket, "relay-move-ticket");
  const sourceLocation = signedStatement(body.sourceLocation, "relay-location");
  const commit = signedStatement(body.commit, "relay-move-recovery-commit", maxMoveCommitEncodedBytes);
  const successor = commit && signedStatement(commit.fields.location, "relay-location");
  const activation = signedStatement(body.activation, "relay-move-recovery-activation");
  const receipt = signedStatement(body.activationReceipt, "relay-move-recovery-activated");
  if (!ticket || !sourceLocation || !commit || !successor || !activation || !receipt) return undefined;
  const { account, authorityKey, sourceAccountId, sourceOrigin, previous, sourceSequence } = scope;
  const { previous: prior } = sourceLocation.fields;
  if (!endpointId(prior) || sourceSequence >= Number.MAX_SAFE_INTEGER || (sourceSequence === 0) !== (prior === account) ||
      sourceLocation.text !== JSON.stringify({ account, previous: prior, relayAccountId: sourceAccountId,
        relayOrigin: sourceOrigin, sequence: sourceSequence }) ||
      await sha256(sourceLocation.message) !== previous ||
      !await verifyEd25519(authorityKey, sourceLocation.signature, sourceLocation.message)) return undefined;

  const { destinationAccountId, destinationOrigin, expiresAt: ticketExpiry, requestId, requiredFeatures, signingKey, transferKey } = ticket.fields;
  if (typeof destinationAccountId !== "string" || !uuid.test(destinationAccountId) || !validOrigin(destinationOrigin) ||
      (destinationAccountId === sourceAccountId && destinationOrigin === sourceOrigin) ||
      !integer(ticketExpiry, 1) || !endpointId(requestId) || !moveFeatures(requiredFeatures) ||
      !canonicalBase64(signingKey, 32) || !canonicalBase64(transferKey, 65) ||
      ticket.text !== JSON.stringify({ account, destinationAccountId, destinationOrigin, expiresAt: ticketExpiry,
        previous, requestId, requiredFeatures, signingKey, sourceOrigin, transferKey, transferSuite }) ||
      !await verifyEd25519(signingKey, ticket.signature, ticket.message)) return undefined;
  const ticketDigest = await sha256(ticket.message);
  const source = await verifyRecoveryFence({ stop: body.stop, fence: body.fence }, { ...scope, ticketDigest }, now);
  if (!source || ticketExpiry <= source.fencedAt) return undefined;
  const { deadline, fenceDigest, stop, fence } = source;

  const locationSequence = sourceSequence + 1;
  if (successor.text !== JSON.stringify({ account, previous, relayAccountId: destinationAccountId,
    relayOrigin: destinationOrigin, sequence: locationSequence }) || !await verifyEd25519(authorityKey, successor.signature, successor.message)) {
    return undefined;
  }
  const { consentDigest, directoryReceiptDigest, manifestDigest, membershipHead, membershipSequence, preparedDigest, snapshotDigest } = commit.fields;
  if (![consentDigest, directoryReceiptDigest, manifestDigest, membershipHead, preparedDigest, snapshotDigest].every(endpointId) ||
      !integer(membershipSequence) || (membershipSequence === 0) !== (membershipHead === account)) return undefined;
  const inboxGeneration = await recoveryInboxGeneration(ticketDigest);
  if (commit.text !== JSON.stringify({ account, consentDigest, directoryReceiptDigest, fenceDigest, inboxGeneration,
    location: canonical(successor), manifestDigest, membershipHead, membershipSequence, preparedDigest, previous, requestId,
    snapshotDigest, ticketDigest }) || !await verifyEd25519(authorityKey, commit.signature, commit.message)) return undefined;

  const commitDigest = await sha256(commit.message);
  const locationDigest = await sha256(successor.message);
  const { activatedAt } = receipt.fields;
  const approval = activation.fields.activation as Record<string, unknown> | undefined;
  const { challenge, expiresAt } = approval ?? {};
  if (!canonicalBase64(challenge, 32) || !integer(expiresAt, 1) || !integer(activatedAt, 1) || activatedAt >= expiresAt ||
      activation.text !== JSON.stringify({ activation: { account, challenge, commitDigest, destinationAccountId, destinationOrigin,
        directoryReceiptDigest, expiresAt, locationDigest, membershipHead, membershipSequence, snapshotDigest }, inboxGeneration }) ||
      !await verifyEd25519(authorityKey, activation.signature, activation.message)) return undefined;
  const activationDigest = await sha256(activation.message);
  if (receipt.text !== JSON.stringify({ account, activatedAt, activationDigest, commitDigest, destinationAccountId, destinationOrigin,
    directoryReceiptDigest, inboxGeneration, locationDigest, locationSequence, membershipHead, membershipSequence, snapshotDigest }) ||
    !await verifyEd25519(signingKey, receipt.signature, receipt.message)) return undefined;
  const bundle: RecoveryForwardingBundle = { ticket: canonical(ticket), sourceLocation: canonical(sourceLocation), stop: canonical(stop),
    fence: canonical(fence), commit: canonical(commit), activation: canonical(activation), activationReceipt: canonical(receipt) };
  return { account, previous, deadline, requestId, ticketDigest, commitDigest, bundle };
}
