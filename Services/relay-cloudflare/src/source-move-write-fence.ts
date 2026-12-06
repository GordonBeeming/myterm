import { endpointId } from "./endpoint-proof";
import { RelayRequestError } from "./http";
import type { SourceFence, SourceMoveBinding } from "./move-source";

type FenceState = "fenced" | "aborted" | "retired";
type FenceMarker = {
  account: string;
  previous: string;
  requestId: string;
  ticketDigest: string;
  finishDigest: string | null;
  state: FenceState;
  revision: number;
  forwardingExpiresAt?: number;
  forwardingDigest?: string;
};

function key(accountId: string): string {
  return "relay-write-leases/source-fence/v1/" + accountId;
}

function abortKey(accountId: string, requestId: string): string {
  return "relay-write-leases/source-aborts/v1/" + accountId + "/" + requestId;
}

function fromFence(fence: SourceFence, revision: number): FenceMarker {
  return {
    account: fence.account_anchor,
    previous: fence.location_digest,
    requestId: fence.request_id,
    ticketDigest: fence.ticket_digest,
    finishDigest: fence.finish_digest,
    state: "fenced",
    revision,
  };
}

async function readMarker(control: R2Bucket, accountId: string) {
  const object = await control.get(key(accountId));
  if (!object) return undefined;
  if (object.size <= 640) {
    const content = await object.text();
    const marker = parseMarker(content);
    if (marker) return { marker, etag: object.etag };
  }
  throw new RelayRequestError(503, "source_move_write_fence_invalid");
}

function parseMarker(content: string): FenceMarker | undefined {
  try {
    const value: unknown = JSON.parse(content);
    if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
    const { account, previous, requestId, ticketDigest, finishDigest, state, revision, forwardingExpiresAt, forwardingDigest } = value as Record<string, unknown>;
    if (endpointId(account) && endpointId(previous) && endpointId(requestId) && endpointId(ticketDigest) &&
        (endpointId(finishDigest) || (state === "aborted" && finishDigest === null)) &&
        (state === "fenced" || state === "aborted" || state === "retired") &&
        typeof revision === "number" && Number.isSafeInteger(revision) && revision >= 1 &&
        (forwardingExpiresAt === undefined || (state === "retired" && typeof forwardingExpiresAt === "number" &&
          Number.isSafeInteger(forwardingExpiresAt) && forwardingExpiresAt > 0)) &&
        (forwardingDigest === undefined || (forwardingExpiresAt !== undefined && endpointId(forwardingDigest)))) {
      const marker: FenceMarker = { account, previous, requestId, ticketDigest, finishDigest, state, revision, forwardingExpiresAt, forwardingDigest };
      if (JSON.stringify(marker) === content) return marker;
    }
  } catch {
    return undefined;
  }
}

function sameFence(left: FenceMarker, right: FenceMarker): boolean {
  return left.account === right.account && left.previous === right.previous && left.requestId === right.requestId &&
    left.ticketDigest === right.ticketDigest && left.finishDigest === right.finishDigest;
}

async function storeMarker(control: R2Bucket, accountId: string, next: FenceMarker, etag?: string): Promise<boolean> {
  if (!Number.isSafeInteger(next.revision)) return false;
  const condition = etag === undefined ? { etagDoesNotMatch: "*" } : { etagMatches: etag };
  // The bytes change at each transition so R2's ETag fences stale writers.
  if (await control.put(key(accountId), JSON.stringify(next), { onlyIf: condition })) return true;
  const settled = await readMarker(control, accountId);
  return !!settled && settled.marker.state === next.state && sameFence(settled.marker, next);
}

// Consult the independent marker when a lease-aware relay is about to admit a write.
export async function sourceMoveBlocksWrites(control: R2Bucket, accountId: string, account: string, previous: string): Promise<boolean> {
  const saved = await readMarker(control, accountId);
  if (!saved) return false;
  return saved.marker.account !== account || saved.marker.previous !== previous || saved.marker.state !== "aborted";
}

export async function sourceMoveRetired(control: R2Bucket, accountId: string): Promise<boolean> {
  const saved = await readMarker(control, accountId);
  return saved?.marker.state === "retired";
}

export async function sourceMoveWriteRequestAborted(control: R2Bucket, accountId: string, requestId: string): Promise<boolean> {
  return (await control.head(abortKey(accountId, requestId))) !== null;
}

// Publish after the account's storage tail is drained and D1 has fenced the exact move.
export async function persistSourceMoveWriteFence(control: R2Bucket, accountId: string, fence: SourceFence): Promise<boolean> {
  const cancelled = () => sourceMoveWriteRequestAborted(control, accountId, fence.request_id);
  if (await cancelled()) return false;
  const saved = await readMarker(control, accountId);
  const next = fromFence(fence, (saved?.marker.revision ?? 0) + 1);
  if (saved?.marker.state === "fenced") return sameFence(saved.marker, next) && !await cancelled();
  if (saved && (saved.marker.state !== "aborted" || saved.marker.account !== next.account ||
      saved.marker.previous !== next.previous || saved.marker.requestId === next.requestId)) return false;
  return await storeMarker(control, accountId, next, saved?.etag) && !await cancelled();
}

export async function sourceMoveWriteFenceMatches(control: R2Bucket, accountId: string, fence: SourceFence): Promise<boolean> {
  const saved = await readMarker(control, accountId);
  return saved?.marker.state === "fenced" && sameFence(saved.marker, fromFence(fence, saved.marker.revision)) &&
    !await sourceMoveWriteRequestAborted(control, accountId, fence.request_id);
}

// The authority authorizes the exact attempt even if the source database has been restored.
export async function abortSourceMoveWriteFence(
  control: R2Bucket, accountId: string, account: string, binding: SourceMoveBinding,
): Promise<boolean> {
  const saved = await readMarker(control, accountId);
  const prior = saved?.marker;
  const { previous, requestId, ticketDigest } = binding;
  const sameAttempt = prior?.requestId === requestId && prior.ticketDigest === ticketDigest;
  if (prior && (prior.account !== account || prior.previous !== previous || prior.state === "retired" ||
      (prior.state === "fenced" && !sameAttempt))) return false;

  const cancelled = abortKey(accountId, requestId);
  const evidence = JSON.stringify({ account, previous, requestId, ticketDigest });
  // Preserve cancellation even when the in-flight fence object has yet to be published.
  if (!await control.put(cancelled, evidence, { onlyIf: { etagDoesNotMatch: "*" } })) {
    const existing = await control.get(cancelled);
    if (!existing || existing.size !== evidence.length || await existing.text() !== evidence) return false;
  }
  if (sameAttempt && prior?.state === "aborted") return true;
  const next: FenceMarker = { account, previous, requestId, ticketDigest,
    finishDigest: sameAttempt ? prior?.finishDigest ?? null : null, state: "aborted", revision: (prior?.revision ?? 0) + 1 };
  return storeMarker(control, accountId, next, saved?.etag);
}

// Call only after validating the exact ordered move and destination activation.
export async function retireSourceMoveWriteFence(
  control: R2Bucket, accountId: string, fence: SourceFence,
  { expiresAt, priorExpiry, digest, requireFence }: { expiresAt: number; priorExpiry?: number; digest: string; requireFence: boolean },
): Promise<number | undefined> {
  const saved = await readMarker(control, accountId);
  const next: FenceMarker = { ...fromFence(fence, (saved?.marker.revision ?? 0) + 1),
    state: "retired", forwardingExpiresAt: expiresAt, forwardingDigest: digest };
  if ((!saved && requireFence) || (saved && !sameFence(saved.marker, next))) return undefined;
  if (saved?.marker.state === "retired") {
    if (saved.marker.forwardingDigest !== undefined) {
      return saved.marker.forwardingDigest === digest ? saved.marker.forwardingExpiresAt : undefined;
    }
    // Older live retirement markers lack an expiry. Only an existing local
    // forwarding record can supply the original deadline.
    if (saved.marker.forwardingExpiresAt !== undefined || priorExpiry === undefined) return undefined;
    next.forwardingExpiresAt = priorExpiry;
  } else if (saved?.marker.state === "aborted" || await sourceMoveWriteRequestAborted(control, accountId, fence.request_id)) {
    return undefined;
  }
  if (!await storeMarker(control, accountId, next, saved?.etag)) return undefined;
  const settled = await readMarker(control, accountId);
  if (settled?.marker.state === "retired" && sameFence(settled.marker, next) && settled.marker.forwardingDigest === digest) {
    return settled.marker.forwardingExpiresAt;
  }
}

// A recovery commit retires the selected predecessor even if the source never performed a live freeze.
export async function retireRecoveredSource(
  control: R2Bucket, accountId: string, scope: SourceMoveBinding & { account: string; commitDigest: string }, expiresAt: number,
): Promise<number | undefined> {
  const saved = await readMarker(control, accountId);
  const { account, previous, requestId, ticketDigest, commitDigest } = scope;
  const next: FenceMarker = { account, previous, requestId, ticketDigest, finishDigest: commitDigest,
    state: "retired", revision: (saved?.marker.revision ?? 0) + 1, forwardingExpiresAt: expiresAt };
  if (saved?.marker.state === "retired") {
    return sameFence(saved.marker, next) ? saved.marker.forwardingExpiresAt : undefined;
  }
  if (saved && (saved.marker.account !== account || saved.marker.previous !== previous)) return undefined;
  if (!await storeMarker(control, accountId, next, saved?.etag)) return undefined;
  const settled = await readMarker(control, accountId);
  if (settled?.marker.state === "retired" && sameFence(settled.marker, next)) return settled.marker.forwardingExpiresAt;
}

export async function sourceMoveLifecycleEvidence(control: R2Bucket, accountId: string) {
  const saved = await readMarker(control, accountId);
  if (saved?.marker.state !== "retired" || !saved.marker.finishDigest) return null;
  return {
    anchor: saved.marker.account, generation: saved.marker.finishDigest,
    forwardingIdentity: saved.marker.forwardingDigest ?? saved.marker.finishDigest,
    forwardingExpiresAt: saved.marker.forwardingExpiresAt ?? null,
  };
}

export async function sourceMoveFencesClosure(control: R2Bucket, accountId: string) {
  const saved = await readMarker(control, accountId);
  return !!saved && saved.marker.state !== "aborted";
}

export async function expiredSourceForwarding(control: R2Bucket, accountId: string, now: number) {
  const evidence = await sourceMoveLifecycleEvidence(control, accountId);
  return evidence && evidence.forwardingExpiresAt !== null && now >= evidence.forwardingExpiresAt ? evidence : null;
}
