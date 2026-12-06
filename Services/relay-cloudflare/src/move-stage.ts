import { putRouterBackupValue } from "./backup-router-source";
import { base64Url, canonicalBase64, fromBase64Url, sha256, utf8, verifyEd25519 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { error, json } from "./http";
import { activationOptions, verifyActivation, type ActivationScope, type VerifiedActivation } from "./move-activation";
import { importMoveTransferKey, openMoveSection, openRecoverySection, recoveryFrameSize } from "./move-hpke";
import { validateMoveSecuritySections, validateRecoverySecuritySections } from "./move-install-validation";
import { recoveryInboxGeneration, verifyRecoveryEvidence } from "./move-recovery-evidence";
import { installationOptions, installationSnapshotDigest, installedStorage, installMoveStorage,
  matchesSealedMoveStorage } from "./move-installation";
import {
  fetchMoveSigningKey, maxMoveCommitEncodedBytes, moveChunkPrefix, moveCommitKey, moveFeatures, movePreparedKey, moveStageKey,
  readMoveReservation, readMoveTransferKey,
  readRecoveryCancellation, removeMoveReservation,
  signedStatement, signPreparedMove, statementMessage, uuid, validOrigin,
} from "./move-reservation";
import { integer, manifestChunks, manifestSections, maximumChunkBytes, maxMoveManifestEncodedBytes, type Chunk, type Section } from "./move-manifest";
import { isRelayStorageSection, parseRelayStorageDigests, recoveryCurrentState, relayStorageDigests, relayStorageFrames,
  relayStorageSections, type RelayStorageDigests } from "./move-storage-section";

type Stage = {
  mode?: never;
  account: string;
  authorizationDigest: string;
  authorityKey: string;
  chunks: Chunk[];
  destinationAccountId: string;
  destinationOrigin: string;
  expiresAt: number;
  evidenceDigest: string;
  fenceDigest: string;
  inboxGeneration?: string;
  manifestDigest: string;
  membershipHead: string;
  membershipSequence: number;
  previous: string;
  rawPendingCount: number;
  relayStorageDigests: RelayStorageDigests;
  requestId: string;
  sections: Section[];
  signingKey: string;
  sourceAccountId: string;
  sourceOrigin: string;
  sourceSequence: number;
  stateRevision: number;
  ticketDigest: string;
};

type RecoveryStage = NonNullable<Awaited<ReturnType<typeof verifyStageScope>>> & {
  mode: "recovery";
  chunks: Chunk[];
  evidenceDigest: string;
  evidence: NonNullable<Awaited<ReturnType<typeof verifyRecoveryEvidence>>>;
};
type StagedMove = Stage | RecoveryStage;

type Prepared = NonNullable<Awaited<ReturnType<typeof signPreparedMove>>>;
type Committed = { digest: string; receipt: Prepared };
export type StagePurpose = "manifest" | "recovery-manifest" | "chunk" | "prepare" | "commit" | "install-options" | "install" |
  "activate-options" | "activate" | "abort";

async function verifyStageScope(
  storage: DurableObjectStorage, origin: string, accountId: string, body: Record<string, unknown>,
) {
  const ticket = signedStatement(readMoveReservation(storage), "relay-move-ticket");
  const genesis = signedStatement(body.genesis, "genesis");
  const location = signedStatement(body.location, "relay-location");
  if (!ticket || !genesis || !location) return undefined;
  const { account, destinationOrigin, destinationAccountId, expiresAt, previous, requestId, signingKey, sourceOrigin } = ticket.fields;
  const { authority, firstClient, nonce } = genesis.fields;
  if (!endpointId(account) || destinationOrigin !== origin || destinationAccountId !== accountId ||
      !integer(expiresAt, Date.now() + 1) || !endpointId(previous) || !endpointId(requestId) ||
      !canonicalBase64(signingKey, 32) || !validOrigin(sourceOrigin) ||
      !canonicalBase64(authority, 32) || !canonicalBase64(firstClient, 32) || authority === firstClient ||
      !canonicalBase64(nonce, 32) || genesis.text !== JSON.stringify({ authority, firstClient, nonce }) ||
      account !== await sha256(genesis.message) || !await verifyEd25519(firstClient, genesis.signature, genesis.message)) return undefined;

  const { relayAccountId: sourceAccountId, previous: prior, sequence } = location.fields;
  if (typeof sourceAccountId !== "string" || !uuid.test(sourceAccountId) ||
      !endpointId(prior) || !integer(sequence) || sequence >= Number.MAX_SAFE_INTEGER || ((sequence === 0) !== (prior === account)) ||
      location.text !== JSON.stringify({ account, previous: prior, relayAccountId: sourceAccountId, relayOrigin: sourceOrigin, sequence }) ||
      previous !== await sha256(location.message) || !await verifyEd25519(authority, location.signature, location.message)) return undefined;

  return { account, authorityKey: authority, destinationOrigin, destinationAccountId, expiresAt, previous, requestId,
    signingKey, sourceOrigin, sourceAccountId, sourceSequence: sequence, ticketDigest: await sha256(ticket.message) };
}

async function verifyMoveManifest(
  storage: DurableObjectStorage, origin: string, accountId: string, body: Record<string, unknown>,
): Promise<Stage | undefined> {
  if (Object.keys(body).length !== 5) return undefined;
  const scope = await verifyStageScope(storage, origin, accountId, body);
  const authorization = signedStatement(body.authorization, "relay-move-source-authorization");
  const fence = signedStatement(body.fence, "relay-move-source-fence");
  const manifest = signedStatement(body.manifest, "relay-move-source-manifest", maxMoveManifestEncodedBytes);
  if (!scope || !authorization || !fence || !manifest) return undefined;
  const { account, authorityKey, expiresAt, previous, requestId, sourceOrigin, sourceAccountId, ticketDigest } = scope;
  const { challenge, expiresAt: authorizationExpiry, grantDigest, inboxGeneration, issuerEndpointId, issuerKey, membershipHead, membershipSequence } =
    authorization.fields;
  if (!canonicalBase64(challenge, 32) || !integer(authorizationExpiry, Date.now() + 1) || authorizationExpiry > expiresAt ||
      !endpointId(grantDigest) || !endpointId(issuerEndpointId) || !canonicalBase64(issuerKey, 32) ||
      issuerEndpointId !== await sha256(fromBase64Url(issuerKey)) || !endpointId(membershipHead) || !integer(membershipSequence) ||
      (membershipSequence === 0 && membershipHead !== account) ||
      (inboxGeneration !== undefined && (!endpointId(inboxGeneration) || scope.sourceSequence === 0)) ||
      authorization.text !== JSON.stringify({ account, challenge, expiresAt: authorizationExpiry, grantDigest, inboxGeneration, issuerEndpointId,
        issuerKey, membershipHead, membershipSequence, previous, requestId, sourceAccountId, sourceOrigin, ticketDigest }) ||
      !await verifyEd25519(authorityKey, authorization.signature, authorization.message)) return undefined;

  const authorizationDigest = await sha256(authorization.message);
  const { pendingOperations, stateRevision } = fence.fields;
  if (!integer(pendingOperations) || pendingOperations > 512 || !integer(stateRevision) ||
      fence.text !== JSON.stringify({ account, authorizationDigest, pendingOperations, previous, requestId, sourceAccountId,
        sourceOrigin, stateRevision, ticketDigest })) return undefined;
  const fenceDigest = await sha256(fence.message);
  const chunks = manifestChunks(manifest.fields.chunks);
  const sections = chunks && await manifestSections(manifest.fields.sections, chunks, membershipHead);
  const relayStorageDigests = parseRelayStorageDigests(manifest.fields.relayStorageDigests);
  if (!sections || !chunks || !relayStorageDigests ||
      sections.find(section => section.kind === "currentState")?.records !== (stateRevision === 0 ? 0 : 1) ||
      sections.find(section => section.kind === "pendingOperations")?.records !== pendingOperations ||
      sections.find(section => section.kind === "membership")?.records !== membershipSequence + 1 ||
      manifest.text !== JSON.stringify({ account, authorizationDigest, chunks, fenceDigest, membershipHead, membershipSequence,
        previous, relayStorageDigests, requestId, sections, sourceAccountId, sourceOrigin, ticketDigest })) return undefined;
  const sourceKey = await fetchMoveSigningKey(sourceOrigin);
  if (!sourceKey || !await verifyEd25519(sourceKey, fence.signature, fence.message) ||
      !await verifyEd25519(sourceKey, manifest.signature, manifest.message) || Date.now() >= authorizationExpiry) return undefined;

  const evidenceDigest = await sha256(statementMessage("relay-move-stage-submission", JSON.stringify(body)));
  return { ...scope, authorizationDigest, chunks, evidenceDigest, fenceDigest, manifestDigest: await sha256(manifest.message),
    ...(typeof inboxGeneration === "string" ? { inboxGeneration } : {}),
    membershipHead, membershipSequence, rawPendingCount: pendingOperations, relayStorageDigests, sections, stateRevision };
}

async function acceptManifest(
  storage: DurableObjectStorage, origin: string, accountId: string, body: Record<string, unknown>, generationEnabled: boolean,
) {
  const existing = storage.kv.get<StagedMove>(moveStageKey);
  const manifest = signedStatement(body.manifest, "relay-move-source-manifest", maxMoveManifestEncodedBytes);
  if (existing && !existing.mode && existing.relayStorageDigests && manifest &&
      await sha256(manifest.message) === existing.manifestDigest) {
    // Accepted signed evidence remains required after the original step-up window closes.
    if (existing.evidenceDigest === await sha256(statementMessage("relay-move-stage-submission", JSON.stringify(body)))) {
      const prepared = storage.kv.get<Prepared>(movePreparedKey);
      if (prepared || Date.now() < existing.expiresAt) return json({ manifestDigest: existing.manifestDigest });
    }
    return error(409, "move_manifest_conflict");
  }
  if (existing) return error(409, "move_manifest_conflict");
  const stage = await verifyMoveManifest(storage, origin, accountId, body);
  if (!stage) return error(401, "move_manifest_invalid");
  if (stage.inboxGeneration && !generationEnabled) return error(409, "move_recovery_unavailable");
  putRouterBackupValue(storage, moveStageKey, stage);
  return json({ manifestDigest: stage.manifestDigest }, 201);
}

async function acceptRecoveryManifest(storage: DurableObjectStorage, origin: string, accountId: string, body: Record<string, unknown>) {
  if (Object.keys(body).length !== 7) return error(400, "move_manifest_invalid");
  const evidenceDigest = await sha256(statementMessage("relay-move-recovery-stage-submission", JSON.stringify(body)));
  const existing = storage.kv.get<StagedMove>(moveStageKey);
  if (existing) {
    if (existing.mode === "recovery" && existing.evidenceDigest === evidenceDigest &&
        (Date.now() < existing.expiresAt || storage.kv.get(movePreparedKey) !== undefined)) {
      return json({ manifestDigest: existing.evidence.binding.manifestDigest });
    }
    return error(409, "move_manifest_conflict");
  }
  const scope = await verifyStageScope(storage, origin, accountId, body);
  const chunks = manifestChunks(body.chunks, 4);
  const evidence = scope && await verifyRecoveryEvidence({
    consent: body.consent, fence: body.fence, manifest: body.manifest, stop: body.stop,
  }, scope, Date.now());
  if (!scope || !chunks || !evidence) return error(401, "move_manifest_invalid");
  let index = 0;
  for (const artifact of evidence.manifest.artifacts) {
    let remaining = recoveryFrameSize(artifact.byteCount);
    while (remaining > 0) {
      const size = Math.min(remaining, maximumChunkBytes);
      if (chunks[index++]?.size !== size) return error(400, "move_chunk_invalid");
      remaining -= size;
    }
  }
  if (index !== chunks.length) return error(400, "move_chunk_invalid");
  if (Date.now() >= scope.expiresAt) return error(409, "move_stage_expired");
  putRouterBackupValue<RecoveryStage>(storage, moveStageKey, { ...scope, mode: "recovery", chunks, evidenceDigest, evidence });
  return json({ manifestDigest: evidence.binding.manifestDigest }, 201);
}

function chunkKey(index: number): string {
  return moveChunkPrefix + index;
}

async function stageChunk(storage: DurableObjectStorage, stage: StagedMove, body: Record<string, unknown>) {
  const { index, bytes, ticketDigest } = body;
  if (Object.keys(body).length !== 3 || !integer(index) || ticketDigest !== stage.ticketDigest) {
    return error(400, "move_chunk_invalid");
  }
  const expected = stage.chunks[index];
  if (!expected || !canonicalBase64(bytes, expected.size)) return error(400, "move_chunk_invalid");
  const ciphertext = fromBase64Url(bytes);
  if (await sha256(ciphertext) !== expected.digest) return error(400, "move_chunk_invalid");
  if (storage.kv.get<Uint8Array>(chunkKey(index)) !== undefined) return json({ stored: true });
  if (Date.now() >= stage.expiresAt) return error(409, "move_stage_expired");
  if (stage.mode === "recovery" && stage.chunks.every((_, entry) => entry === index || storage.kv.get(chunkKey(entry)) !== undefined)) {
    if (!await validateRecoveryChunks(storage, stage, { index, bytes: ciphertext })) {
      return error(409, "move_stage_incomplete_or_invalid");
    }
    if (Date.now() >= stage.expiresAt) return error(409, "move_stage_expired");
  }
  putRouterBackupValue(storage, chunkKey(index), ciphertext);
  return json({ stored: true }, 201);
}

async function validateRecoveryChunks(
  storage: DurableObjectStorage, stage: RecoveryStage, lastChunk?: { index: number; bytes: Uint8Array<ArrayBuffer> },
) {
  const ticket = signedStatement(readMoveReservation(storage), "relay-move-ticket");
  const privateKey = readMoveTransferKey(storage);
  if (!ticket || !privateKey || await sha256(ticket.message) !== stage.ticketDigest) return undefined;
  const { transferKey, requiredFeatures } = ticket.fields;
  if (typeof transferKey !== "string" || !moveFeatures(requiredFeatures)) return undefined;
  const recipient = await importMoveTransferKey(privateKey, transferKey);
  const { actor, binding, manifest } = stage.evidence;
  const opened = new Map<string, { bytes: Uint8Array<ArrayBuffer> }>();
  let index = 0;
  for (const artifact of manifest.artifacts) {
    const frame = new Uint8Array(recoveryFrameSize(artifact.byteCount));
    for (let offset = 0; offset < frame.length; index++) {
      const chunk = stage.chunks[index];
      const bytes = index === lastChunk?.index ? lastChunk.bytes : storage.kv.get<Uint8Array<ArrayBuffer>>(chunkKey(index));
      if (!chunk || !bytes || bytes.byteLength !== chunk.size || await sha256(bytes) !== chunk.digest) return undefined;
      frame.set(bytes, offset);
      offset += bytes.byteLength;
    }
    const bytes = await openRecoverySection(recipient, binding, artifact, frame);
    if (!bytes) return undefined;
    opened.set(artifact.kind, { bytes });
  }
  const membership = manifest.membershipCheckpoint;
  const security = await validateRecoverySecuritySections(opened, { ...stage, membershipHead: membership.digest,
    membershipSequence: membership.sequence }, requiredFeatures, actor, manifest.artifacts);
  const currentState = recoveryCurrentState(opened.get("currentState")?.bytes);
  if (!security || currentState === undefined) return undefined;
  const relay = { currentState, pendingOperations: [], inboxAcknowledgements: [] };
  const storageDigests = await relayStorageDigests(relayStorageFrames(relay));
  const digests = manifest.artifacts.filter(artifact => !isRelayStorageSection(artifact.kind))
    .map(artifact => ({ kind: artifact.kind, plaintextDigest: artifact.digest }));
  for (const [kind, plaintextDigest] of Object.entries(storageDigests)) digests.push({ kind, plaintextDigest });
  digests.sort((a, b) => a.kind < b.kind ? -1 : a.kind > b.kind ? 1 : 0);
  return { relay, security, digests, snapshotDigest: await installationSnapshotDigest(digests) };
}

async function openStagedTransfer(storage: DurableObjectStorage, stage: Stage, sections: Section[]) {
  const privateKey = readMoveTransferKey(storage);
  const publicKey = signedStatement(readMoveReservation(storage), "relay-move-ticket")?.fields.transferKey;
  if (!privateKey || typeof publicKey !== "string") return undefined;
  const recipient = await importMoveTransferKey(privateKey, publicKey);
  const opened = new Map<string, { bytes: Uint8Array<ArrayBuffer>; records: number }>();
  for (const section of sections) {
    const chunks = stage.chunks.slice(section.firstChunk, section.lastChunk + 1);
    const frame = new Uint8Array(chunks.reduce((sum, chunk) => sum + chunk.size, 0));
    let offset = 0;
    for (const [index, chunk] of chunks.entries()) {
      const stored = storage.kv.get<Uint8Array<ArrayBuffer>>(chunkKey(section.firstChunk + index));
      if (!stored || stored.byteLength !== chunk.size || await sha256(stored) !== chunk.digest) return undefined;
      frame.set(stored, offset);
      offset += stored.length;
    }
    const bytes = await openMoveSection(recipient, stage, section.kind, frame);
    if (!bytes) return undefined;
    opened.set(section.kind, { bytes, records: section.records });
  }
  const currentState = opened.get("currentState");
  const pendingOperations = opened.get("pendingOperations");
  const inboxAcknowledgements = opened.get("inboxAcknowledgements");
  if (!currentState || !pendingOperations || !inboxAcknowledgements) return undefined;
  const relay = relayStorageSections({ currentState: currentState.bytes, pendingOperations: pendingOperations.bytes,
    inboxAcknowledgements: inboxAcknowledgements.bytes }, { currentState, pendingOperations, inboxAcknowledgements },
    stage.stateRevision, stage.rawPendingCount);
  if (relay) return { opened, relay };
}

async function prepareMove(storage: DurableObjectStorage, control: R2Bucket, stage: Stage, body: Record<string, unknown>) {
  if (Object.keys(body).length !== 1 || body.ticketDigest !== stage.ticketDigest) return error(400, "move_prepare_invalid");
  const prior = storage.kv.get<Prepared>(movePreparedKey);
  if (prior) return json(prior);
  if (Date.now() >= stage.expiresAt) return error(409, "move_stage_expired");
  // The authority can only move forward once it commits this receipt.
  const transfer = await validatedTransfer(storage, stage);
  if (!transfer) return error(409, "move_stage_incomplete_or_invalid");
  const { account, authorizationDigest, destinationAccountId, destinationOrigin, expiresAt, fenceDigest, manifestDigest,
    membershipHead, membershipSequence, previous, requestId, ticketDigest } = stage;
  const { directoryReceiptDigest } = transfer.security;
  const { snapshotDigest } = transfer;
  const text = JSON.stringify({ account, authorizationDigest, destinationAccountId, destinationOrigin, directoryReceiptDigest,
    expiresAt, fenceDigest, manifestDigest, membershipHead, membershipSequence, previous, requestId, snapshotDigest, ticketDigest });
  const signed = await signPreparedMove(control, destinationOrigin, stage.signingKey, text);
  if (!signed) return error(503, "move_prepared_signature_unavailable");
  if (Date.now() >= expiresAt) return error(409, "move_stage_expired");
  // A prepared transfer can already have committed at the authority when the response is lost.
  putRouterBackupValue(storage, movePreparedKey, signed);
  return json(signed, 201);
}

async function prepareRecoveryMove(storage: DurableObjectStorage, control: R2Bucket, stage: RecoveryStage, body: Record<string, unknown>) {
  if (Object.keys(body).length !== 1 || body.ticketDigest !== stage.ticketDigest) return error(400, "move_prepare_invalid");
  const prior = storage.kv.get<Prepared>(movePreparedKey);
  if (prior) return json(prior);
  if (Date.now() >= stage.expiresAt) return error(409, "move_stage_expired");
  const transfer = await validateRecoveryChunks(storage, stage);
  if (!transfer) return error(409, "move_stage_incomplete_or_invalid");
  const { account, destinationAccountId, destinationOrigin, expiresAt, previous, requestId, ticketDigest } = stage;
  const { consentDigest, fenceDigest, manifestDigest } = stage.evidence.binding;
  const { digest: membershipHead, sequence: membershipSequence } = stage.evidence.manifest.membershipCheckpoint;
  const { directoryReceiptDigest } = transfer.security;
  const { snapshotDigest } = transfer;
  const inboxGeneration = await recoveryInboxGeneration(ticketDigest);
  const text = JSON.stringify({ account, consentDigest, destinationAccountId, destinationOrigin, directoryReceiptDigest, expiresAt,
    fenceDigest, inboxGeneration, manifestDigest, membershipHead, membershipSequence, previous, requestId, snapshotDigest, ticketDigest });
  const signed = await signPreparedMove(control, destinationOrigin, stage.signingKey, text, "relay-move-recovery-prepared");
  if (!signed) return error(503, "move_prepared_signature_unavailable");
  if (Date.now() >= expiresAt) return error(409, "move_stage_expired");
  putRouterBackupValue(storage, movePreparedKey, signed);
  return json(signed, 201);
}

async function commitRecoveryStage(storage: DurableObjectStorage, stage: RecoveryStage, body: Record<string, unknown>) {
  const prepared = signedStatement(storage.kv.get(movePreparedKey), "relay-move-recovery-prepared");
  if (!prepared) return error(409, "move_stage_incomplete");
  const commit = signedStatement(body.commit, "relay-move-recovery-commit", maxMoveCommitEncodedBytes);
  const predecessor = signedStatement(body.sourceLocation, "relay-location");
  const successor = commit && signedStatement(commit.fields.location, "relay-location");
  if (Object.keys(body).length !== 2 || !commit || !predecessor || !successor) return error(401, "move_commit_invalid");
  const { account, authorityKey, destinationAccountId, destinationOrigin, previous, requestId, signingKey,
    sourceAccountId, sourceOrigin, sourceSequence, ticketDigest } = stage;
  const { previous: prior } = predecessor.fields;
  if (!endpointId(prior) || (sourceSequence === 0) !== (prior === account) ||
      predecessor.text !== JSON.stringify({ account, previous: prior, relayAccountId: sourceAccountId,
        relayOrigin: sourceOrigin, sequence: sourceSequence }) ||
      await sha256(predecessor.message) !== previous ||
      !await verifyEd25519(authorityKey, predecessor.signature, predecessor.message) ||
      successor.text !== JSON.stringify({ account, previous, relayAccountId: destinationAccountId,
        relayOrigin: destinationOrigin, sequence: sourceSequence + 1 }) ||
      !await verifyEd25519(authorityKey, successor.signature, successor.message) ||
      !await verifyEd25519(signingKey, prepared.signature, prepared.message)) return error(401, "move_commit_invalid");
  const { consentDigest, fenceDigest, manifestDigest } = stage.evidence.binding;
  const { digest: membershipHead, sequence: membershipSequence } = stage.evidence.manifest.membershipCheckpoint;
  const { directoryReceiptDigest, inboxGeneration, snapshotDigest } = prepared.fields;
  const preparedDigest = await sha256(prepared.message);
  const location = { signature: successor.signature, statement: base64Url(utf8(successor.text)) };
  if (prepared.fields.consentDigest !== consentDigest || prepared.fields.fenceDigest !== fenceDigest ||
      prepared.fields.manifestDigest !== manifestDigest || prepared.fields.ticketDigest !== ticketDigest ||
      !endpointId(directoryReceiptDigest) || !endpointId(inboxGeneration) || !endpointId(snapshotDigest) ||
      commit.text !== JSON.stringify({ account, consentDigest, directoryReceiptDigest, fenceDigest, inboxGeneration, location,
        manifestDigest, membershipHead, membershipSequence, preparedDigest, previous, requestId, snapshotDigest, ticketDigest }) ||
      !await verifyEd25519(authorityKey, commit.signature, commit.message)) return error(401, "move_commit_invalid");
  return persistMoveCommit(storage, commit);
}

async function abortStage(storage: DurableObjectStorage, stage: Stage, body: Record<string, unknown>) {
  if (storage.kv.get(moveCommitKey) !== undefined) return error(409, "move_stage_committed");
  const abort = signedStatement(body.abort, "relay-move-source-abort");
  const { account, previous, requestId, sourceAccountId, sourceOrigin, ticketDigest } = stage;
  if (Object.keys(body).length !== 1 || !abort ||
      abort.text !== JSON.stringify({ account, previous, requestId, sourceAccountId, sourceOrigin, ticketDigest }) ||
      !await verifyEd25519(stage.authorityKey, abort.signature, abort.message)) return error(401, "move_stage_abort_invalid");
  removeMoveReservation(storage);
  return json({ requestId, aborted: true });
}

async function abortRecoveryStage(storage: DurableObjectStorage, stage: StagedMove | undefined, body: Record<string, unknown>) {
  const { ticketDigest } = body;
  const resume = signedStatement(body.resume, "relay-write-lease-resume");
  const fence = signedStatement(body.fence, "relay-write-fence");
  if (Object.keys(body).length !== 3 || !endpointId(ticketDigest) || !resume || !fence) return error(401, "move_stage_abort_invalid");
  const proofDigest = await sha256(statementMessage("relay-move-recovery-cancellation",
    JSON.stringify({ fence: { text: fence.text, signature: fence.signature },
      resume: { text: resume.text, signature: resume.signature }, ticketDigest })));
  const cancelled = readRecoveryCancellation(storage);
  if (cancelled?.ticketDigest === ticketDigest && cancelled.proofDigest === proofDigest) {
    return json({ requestId: cancelled.requestId, aborted: true });
  }
  if (stage?.mode !== "recovery") return error(409, "move_manifest_unavailable");
  if (storage.kv.get(moveCommitKey) !== undefined) return error(409, "move_stage_committed");
  const { account, previous: locationDigest, requestId } = stage;
  const { operationId, resumedAt } = resume.fields;
  const { stopDigest, fencedAt } = fence.fields;
  if (ticketDigest !== stage.ticketDigest || await sha256(fence.message) !== stage.evidence.binding.fenceDigest ||
      !await verifyEd25519(stage.authorityKey, fence.signature, fence.message) ||
      !endpointId(stopDigest) || !integer(fencedAt, 1) ||
      !integer(resumedAt, fencedAt) || typeof operationId !== "string" || !/^[a-f0-9]{32}$/.test(operationId) ||
      resume.text !== JSON.stringify({ account, locationDigest, operationId, resumedAt, stopDigest }) ||
      !await verifyEd25519(stage.authorityKey, resume.signature, resume.message)) return error(401, "move_stage_abort_invalid");
  removeMoveReservation(storage, { requestId, proofDigest, ticketDigest });
  return json({ requestId, aborted: true });
}

async function commitStage(storage: DurableObjectStorage, stage: Stage, body: Record<string, unknown>) {
  const prepared = signedStatement(storage.kv.get(movePreparedKey), "relay-move-prepared");
  if (!prepared) return error(409, "move_stage_incomplete");
  const predecessor = signedStatement(body.sourceLocation, "relay-location");
  const commit = signedStatement(body.commit, "relay-move-commit", maxMoveCommitEncodedBytes);
  const successor = commit && signedStatement(commit.fields.location, "relay-location");
  if (Object.keys(body).length !== 2 || !predecessor || !commit || !successor) return error(401, "move_commit_invalid");
  const { account, authorityKey, destinationAccountId, destinationOrigin, fenceDigest, inboxGeneration, manifestDigest,
    membershipHead, membershipSequence, previous, requestId, signingKey, sourceAccountId, sourceOrigin, ticketDigest } = stage;
  const { previous: prior, sequence } = predecessor.fields;
  if (!endpointId(prior) || !integer(sequence) || sequence === Number.MAX_SAFE_INTEGER ||
      (sequence === 0) !== (prior === account) ||
      predecessor.text !== JSON.stringify({ account, previous: prior, relayAccountId: sourceAccountId,
        relayOrigin: sourceOrigin, sequence }) || await sha256(predecessor.message) !== previous ||
      !await verifyEd25519(authorityKey, predecessor.signature, predecessor.message) ||
      successor.text !== JSON.stringify({ account, previous, relayAccountId: destinationAccountId, relayOrigin: destinationOrigin,
        sequence: sequence + 1 }) || !await verifyEd25519(authorityKey, successor.signature, successor.message) ||
      !await verifyEd25519(signingKey, prepared.signature, prepared.message)) return error(401, "move_commit_invalid");
  const { directoryReceiptDigest, snapshotDigest } = prepared.fields;
  if (!endpointId(directoryReceiptDigest) || !endpointId(snapshotDigest)) return error(401, "move_commit_invalid");
  const preparedDigest = await sha256(prepared.message);
  const location = { signature: successor.signature, statement: base64Url(utf8(successor.text)) };
  if (commit.text !== JSON.stringify({ account, directoryReceiptDigest, fenceDigest, inboxGeneration, location, manifestDigest,
    membershipHead, membershipSequence, preparedDigest, previous, requestId, snapshotDigest, ticketDigest }) ||
      !await verifyEd25519(authorityKey, commit.signature, commit.message)) return error(401, "move_commit_invalid");

  return persistMoveCommit(storage, commit);
}

async function persistMoveCommit(storage: DurableObjectStorage, commit: NonNullable<ReturnType<typeof signedStatement>>) {
  const commitDigest = await sha256(commit.message);
  const stored = storage.kv.get<Committed>(moveCommitKey);
  if (stored) return stored.digest === commitDigest ? json({ commitDigest }) : error(409, "move_stage_committed");
  putRouterBackupValue<Committed>(storage, moveCommitKey, { digest: commitDigest,
    receipt: { statement: base64Url(utf8(commit.text)), signature: commit.signature } });
  return json({ commitDigest }, 201);
}

export async function readRecoveryCommit(
  storage: DurableObjectStorage, commitDigest: string, previous: string,
): Promise<Prepared | undefined> {
  const stage = storage.kv.get<StagedMove>(moveStageKey);
  const committed = storage.kv.get<Committed>(moveCommitKey);
  if (stage?.mode !== "recovery" || committed?.digest !== commitDigest) return undefined;
  const proof = signedStatement(committed.receipt, "relay-move-recovery-commit", maxMoveCommitEncodedBytes);
  if (!proof || proof.fields.previous !== previous || await sha256(proof.message) !== commitDigest ||
      !await verifyEd25519(stage.authorityKey, proof.signature, proof.message)) return undefined;
  return committed.receipt;
}

async function validatedTransfer(storage: DurableObjectStorage, stage: Stage) {
  if (!stage.relayStorageDigests) return undefined;
  const sections = await manifestSections(stage.sections, stage.chunks, stage.membershipHead);
  if (!sections) return undefined;
  const transfer = await openStagedTransfer(storage, stage, sections);
  const requiredFeatures = signedStatement(readMoveReservation(storage), "relay-move-ticket")?.fields.requiredFeatures;
  if (!transfer || !moveFeatures(requiredFeatures)) return undefined;
  const security = await validateMoveSecuritySections(transfer.opened, stage, requiredFeatures);
  if (!security) return undefined;
  const digests = [];
  for (const [kind, section] of transfer.opened) {
    const plaintextDigest = await sha256(section.bytes);
    if (isRelayStorageSection(kind) && plaintextDigest !== stage.relayStorageDigests[kind]) return undefined;
    digests.push({ kind, plaintextDigest });
  }
  return { digests, security, relay: transfer.relay, snapshotDigest: await installationSnapshotDigest(digests) };
}

async function validatedCommittedTransfer(storage: DurableObjectStorage, stage: StagedMove, committed: Committed) {
  const purpose = stage.mode === "recovery" ? "relay-move-recovery-commit" : "relay-move-commit";
  const commit = signedStatement(committed.receipt, purpose, maxMoveCommitEncodedBytes);
  if (!commit || await sha256(commit.message) !== committed.digest ||
      !await verifyEd25519(stage.authorityKey, commit.signature, commit.message)) return undefined;
  if (stage.mode === "recovery") {
    const { consentDigest, fenceDigest, manifestDigest, ticketDigest } = stage.evidence.binding;
    if (commit.fields.consentDigest !== consentDigest || commit.fields.fenceDigest !== fenceDigest ||
        commit.fields.manifestDigest !== manifestDigest || commit.fields.ticketDigest !== ticketDigest ||
        commit.fields.inboxGeneration !== await recoveryInboxGeneration(ticketDigest)) return undefined;
  }
  if (stage.mode !== "recovery" && commit.fields.inboxGeneration !== stage.inboxGeneration) return undefined;
  const transfer = await (stage.mode === "recovery" ? validateRecoveryChunks(storage, stage) : validatedTransfer(storage, stage));
  if (!transfer || commit.fields.directoryReceiptDigest !== transfer.security.directoryReceiptDigest ||
      commit.fields.snapshotDigest !== transfer.snapshotDigest) return undefined;
  return { commit, transfer };
}

async function installStage(
  storage: DurableObjectStorage, db: D1Database, control: R2Bucket, stage: StagedMove, body: Record<string, unknown>,
) {
  const committed = storage.kv.get<Committed>(moveCommitKey);
  if (!committed) return error(409, "move_stage_uncommitted");
  const verified = await validatedCommittedTransfer(storage, stage, committed);
  if (!verified) return error(409, "move_security_evidence_invalid");
  const proofScope = stage.mode === "recovery" ? recoveryProofScope(stage) : stage;
  return installMoveStorage(storage, db, control, proofScope, committed.digest, verified.transfer.digests, verified.transfer.relay, body);
}

function recoveryProofScope(stage: RecoveryStage) {
  const checkpoint = stage.evidence.manifest.membershipCheckpoint;
  return { ...stage, membershipHead: checkpoint.digest, membershipSequence: checkpoint.sequence };
}

function installStageOptions(storage: DurableObjectStorage, body: Record<string, unknown>) {
  const committed = storage.kv.get<Committed>(moveCommitKey);
  return committed ? installationOptions(storage, committed.digest, body) : error(409, "move_stage_uncommitted");
}

async function installedActivationScope(
  storage: DurableObjectStorage, db: D1Database, stage: StagedMove,
): Promise<ActivationScope | undefined> {
  const committed = storage.kv.get<Committed>(moveCommitKey);
  if (!committed) return undefined;
  const record = await installedStorage(db, stage.destinationAccountId);
  if (!record || record.commit_digest !== committed.digest) return undefined;
  const verified = await validatedCommittedTransfer(storage, stage, committed);
  if (!verified) return undefined;
  const recovery = stage.mode === "recovery";
  const stateRevision = recovery ? verified.transfer.relay.currentState?.revision ?? 0 : stage.stateRevision;
  if (verified.transfer.snapshotDigest !== record.snapshot_digest || record.state_revision !== stateRevision ||
      (recovery && record.pending_operations !== 0) ||
      (record.sealed === 1 && !await matchesSealedMoveStorage(db, stage.destinationAccountId, verified.transfer.relay))) return undefined;
  const { commit, transfer } = verified;
  const location = signedStatement(commit.fields.location, "relay-location");
  const sequence = stage.sourceSequence + 1;
  const { account, authorityKey, previous, destinationAccountId, destinationOrigin, membershipHead, membershipSequence } =
    stage.mode === "recovery" ? recoveryProofScope(stage) : stage;
  if (!location || location.text !== JSON.stringify({ account, previous, relayAccountId: destinationAccountId,
    relayOrigin: destinationOrigin, sequence }) || !await verifyEd25519(authorityKey, location.signature, location.message)) return undefined;
  const inboxGeneration = recovery ? await recoveryInboxGeneration(stage.ticketDigest) : stage.inboxGeneration;
  return { account, authorityKey, commitDigest: committed.digest, destinationAccountId, destinationOrigin,
    ...(inboxGeneration ? { inboxGeneration } : {}),
    ...(recovery ? { recoveryMove: true as const } : {}),
    locationDigest: await sha256(location.message), locationSequence: sequence, membershipHead, membershipSequence,
    signingKey: stage.signingKey, snapshotDigest: record.snapshot_digest, ...transfer.security };
}

export async function readVerifiedMoveActivation(
  storage: DurableObjectStorage, db: D1Database, body: Record<string, unknown>, recoveryEnabled: boolean,
): Promise<VerifiedActivation | Response> {
  const stage = storage.kv.get<StagedMove>(moveStageKey);
  const scope = stage && (!stage.mode || recoveryEnabled) && await installedActivationScope(storage, db, stage);
  return scope ? verifyActivation(storage, scope, body) : error(409, "move_installation_unavailable");
}

export async function stageMove(
  storage: DurableObjectStorage, db: D1Database, control: R2Bucket, origin: string, accountId: string,
  purpose: StagePurpose, body: Record<string, unknown>, recoveryStagingEnabled: boolean,
) {
  if (purpose === "manifest") return acceptManifest(storage, origin, accountId, body, recoveryStagingEnabled);
  if (purpose === "recovery-manifest") {
    return recoveryStagingEnabled ? acceptRecoveryManifest(storage, origin, accountId, body) : error(409, "move_recovery_unavailable");
  }
  const stage = storage.kv.get<StagedMove>(moveStageKey);
  if (purpose === "abort" && ("resume" in body || stage?.mode === "recovery")) return abortRecoveryStage(storage, stage, body);
  if (stage?.mode === "recovery") {
    if (purpose === "chunk" && recoveryStagingEnabled) return stageChunk(storage, stage, body);
    if (purpose === "prepare" && recoveryStagingEnabled) return prepareRecoveryMove(storage, control, stage, body);
    if (purpose === "commit" && recoveryStagingEnabled) return commitRecoveryStage(storage, stage, body);
    if (purpose === "install-options" && recoveryStagingEnabled) return installStageOptions(storage, body);
    if (purpose === "install" && recoveryStagingEnabled) return installStage(storage, db, control, stage, body);
    if (purpose === "activate-options" && recoveryStagingEnabled) return stageActivationOptions(storage, db, stage, body);
    return error(409, "move_recovery_unavailable");
  }
  if (!stage || (!stage.relayStorageDigests && purpose !== "abort")) return error(409, "move_manifest_unavailable");
  switch (purpose) {
    case "chunk": return stageChunk(storage, stage, body);
    case "prepare": return prepareMove(storage, control, stage, body);
    case "commit": return commitStage(storage, stage, body);
    case "install-options": return installStageOptions(storage, body);
    case "install": return installStage(storage, db, control, stage, body);
    case "activate-options": return stageActivationOptions(storage, db, stage, body);
    case "activate": return error(409, "move_activation_requires_account");
    case "abort": return abortStage(storage, stage, body);
  }
}

async function stageActivationOptions(
  storage: DurableObjectStorage, db: D1Database, stage: StagedMove, body: Record<string, unknown>,
) {
  const scope = await installedActivationScope(storage, db, stage);
  return scope ? activationOptions(storage, scope, body) : error(409, "move_installation_unavailable");
}
