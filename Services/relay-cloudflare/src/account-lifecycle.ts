import { accountDeletion, endpointRevocation } from "./account-suppression";
import { canonicalBase64 } from "./crypto";
import { endpointId, validSigningKey } from "./endpoint-proof";
import { uuid } from "./move-reservation";
import { sourceMoveFencesClosure, sourceMoveLifecycleEvidence } from "./source-move-write-fence";

const day = 24 * 60 * 60 * 1000;
const inactivity = 90 * day;
const optOutGrace = 30 * day;
const maxRecordBytes = 256 * 1024;
const prefix = "relay-lifecycle/v1/";

export type RelaySetting = { endpointId: string; enabled: boolean; revision: number; admissionKey?: string };
export type LifecycleMove = { role: "source" | "destination"; generation: string; forwardingExpiresAt: number | null };
export type AccountLifecycle = {
  registeredAt: number;
  anchor: string | null;
  lastContact: number | null;
  graceDeadline: number | null;
  suspended: boolean;
  settings: RelaySetting[];
  move: LifecycleMove | null;
  closureAt: number | null;
};
export type LifecycleHead = { accountId: string; state: AccountLifecycle; etag: string };

type Publication = {
  version: 1;
  accountId: string;
  revision: string;
  prior: AccountLifecycle | null;
  next: AccountLifecycle;
  validUntil: number | null;
  validFrom: number | null;
};

function revision(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

function timestamp(value: unknown): value is number {
  return revision(value) && value > 0 && value <= Number.MAX_SAFE_INTEGER - inactivity;
}

function setting(value: unknown): value is RelaySetting {
  return !!value && typeof value === "object" && "endpointId" in value && endpointId(value.endpointId) &&
    "enabled" in value && typeof value.enabled === "boolean" && "revision" in value && revision(value.revision) &&
    (!("admissionKey" in value) || canonicalBase64(value.admissionKey, 32));
}

function move(value: unknown): value is LifecycleMove {
  return !!value && typeof value === "object" && "generation" in value && endpointId(value.generation) &&
    "role" in value && "forwardingExpiresAt" in value &&
    (value.role === "source" ? value.forwardingExpiresAt === null || timestamp(value.forwardingExpiresAt) :
      value.role === "destination" && value.forwardingExpiresAt === null);
}

function inactivityOrGraceDeadline(registeredAt: number, lastContact: number | null, graceDeadline: number | null): number {
  const inactivityDeadline = (lastContact ?? registeredAt) + inactivity;
  return Math.min(inactivityDeadline, graceDeadline ?? inactivityDeadline);
}

function lifecycle(value: unknown): value is AccountLifecycle {
  if (!value || typeof value !== "object" || !("registeredAt" in value) || !timestamp(value.registeredAt) ||
      !("anchor" in value) || !("lastContact" in value) || !("graceDeadline" in value) ||
      !("move" in value) || !("closureAt" in value) || !(value.closureAt === null || timestamp(value.closureAt)) ||
      !("suspended" in value) || typeof value.suspended !== "boolean" || !("settings" in value) ||
      !Array.isArray(value.settings) || !value.settings.every(setting) ||
      new Set(value.settings.map(entry => entry.endpointId)).size !== value.settings.length) return false;
  if (value.anchor === null) {
    return value.lastContact === null && value.graceDeadline === null && value.settings.length === 0 && value.move === null &&
      (value.closureAt === null || value.closureAt === value.registeredAt + inactivity);
  }
  return endpointId(value.anchor) && (timestamp(value.lastContact) ||
    (value.lastContact === null && move(value.move))) &&
    (value.graceDeadline === null || timestamp(value.graceDeadline)) && (value.move === null || move(value.move)) &&
    (value.closureAt === null || (value.move?.role !== "source" &&
      value.closureAt === inactivityOrGraceDeadline(value.registeredAt, value.lastContact, value.graceDeadline)));
}

function lifecycleKey(accountId: string): string {
  if (!uuid.test(accountId)) throw new Error("relay_lifecycle_account_invalid");
  return prefix + accountId;
}

function invalidEvidence(): never {
  throw new Error("relay_lifecycle_evidence_invalid");
}

function decodePublication(value: unknown, accountId: string): Publication {
  if (!value || typeof value !== "object" || !("version" in value) || value.version !== 1 ||
      !("accountId" in value) || value.accountId !== accountId || !("revision" in value) ||
      typeof value.revision !== "string" || !uuid.test(value.revision) ||
      !("prior" in value) || !(value.prior === null || lifecycle(value.prior)) || !("next" in value) || !lifecycle(value.next) ||
      !("validUntil" in value) || !(value.validUntil === null || timestamp(value.validUntil)) ||
      !("validFrom" in value) || !(value.validFrom === null || timestamp(value.validFrom))) invalidEvidence();
  if ((value.validUntil !== null || value.validFrom !== null) !== (value.prior !== null) ||
      (value.validUntil !== null && value.validFrom !== null && value.validFrom >= value.validUntil) ||
      (value.prior !== null && value.prior.registeredAt !== value.next.registeredAt)) invalidEvidence();
  return { version: 1, accountId, revision: value.revision, prior: value.prior, next: value.next,
    validUntil: value.validUntil, validFrom: value.validFrom };
}

function effectivePublication(record: R2Object, publication: Publication): { head: LifecycleHead; applied: boolean } {
  const uploadedAt = record.uploaded.getTime();
  if (!timestamp(uploadedAt)) invalidEvidence();
  const applied = (publication.validUntil === null || uploadedAt < publication.validUntil) &&
    (publication.validFrom === null || uploadedAt >= publication.validFrom);
  const state = applied ? publication.next : publication.prior;
  if (!state || state.registeredAt > uploadedAt || (state.lastContact !== null && state.lastContact > uploadedAt)) invalidEvidence();
  return { head: { accountId: publication.accountId, state, etag: record.etag }, applied };
}

async function readPublication(object: R2ObjectBody, accountId: string) {
  if (object.size > maxRecordBytes) invalidEvidence();
  const data = await object.json<unknown>().catch(() => invalidEvidence());
  return decodePublication(data, accountId);
}

export async function readLifecycle(control: R2Bucket, accountId: string): Promise<LifecycleHead | null> {
  const object = await control.get(lifecycleKey(accountId));
  return object ? effectivePublication(object, await readPublication(object, accountId)).head : null;
}

async function putLifecycle(
  control: R2Bucket, accountId: string, next: AccountLifecycle, prior: LifecycleHead | null,
  validUntil: number | null = null, validFrom: number | null = null, rejectedInitialETag?: string,
) {
  const key = lifecycleKey(accountId);
  if (prior !== null && prior.accountId !== accountId) invalidEvidence();
  const publication: Publication = {
    version: 1, accountId, revision: crypto.randomUUID(), next,
    prior: validUntil !== null || validFrom !== null ? prior?.state ?? null : null, validUntil, validFrom,
  };
  decodePublication(publication, accountId);
  const body = JSON.stringify(publication);
  if (new TextEncoder().encode(body).length > maxRecordBytes) throw new Error("relay_lifecycle_record_too_large");
  const previousETag = prior?.etag ?? rejectedInitialETag;
  const object = await control.put(key, body, {
    onlyIf: previousETag ? { etagMatches: previousETag } : { etagDoesNotMatch: "*" },
  });
  return object && effectivePublication(object, publication);
}

export async function initializeLifecycle(control: R2Bucket, accountId: string, baseline: AccountLifecycle): Promise<LifecycleHead> {
  const now = Date.now();
  if (baseline.registeredAt > now || (baseline.lastContact !== null && baseline.lastContact > now)) invalidEvidence();
  if (baseline.closureAt !== null || await accountDeletion(control, accountId) !== null) {
    throw new Error("relay_lifecycle_unavailable");
  }
  const key = lifecycleKey(accountId);
  const existing = await control.get(key);
  let saved: LifecycleHead | null;
  if (!existing) {
    saved = (await putLifecycle(control, accountId, baseline, null))?.head ?? await readLifecycle(control, accountId);
  } else {
    const publication = await readPublication(existing, accountId);
    const uploadedAt = existing.uploaded.getTime();
    // Only the exact initial publication can be retried if the provider clock
    // was behind the registration timestamp. Replacing it requires its ETag.
    if (publication.prior === null && timestamp(uploadedAt) && uploadedAt < baseline.registeredAt &&
        JSON.stringify(publication.next) === JSON.stringify(baseline)) {
      saved = (await putLifecycle(control, accountId, baseline, null, null, null, existing.etag))?.head ??
        await readLifecycle(control, accountId);
    } else {
      saved = effectivePublication(existing, publication).head;
    }
  }
  if (!saved || saved.state.closureAt !== null) throw new Error("relay_lifecycle_unavailable");
  if (await accountDeletion(control, accountId) !== null) {
    await control.delete(lifecycleKey(accountId));
    throw new Error("relay_lifecycle_unavailable");
  }
  if (saved.state.registeredAt !== baseline.registeredAt) invalidEvidence();
  return saved;
}

// The restore interlock must keep live mutations paused through projection.
export async function requireLifecycleForRestore(control: R2Bucket, accountId: string): Promise<LifecycleHead> {
  const head = await readLifecycle(control, accountId);
  if (!head || head.state.closureAt !== null || await accountDeletion(control, accountId) !== null) {
    throw new Error("relay_lifecycle_unavailable");
  }
  return head;
}

export function lifecycleDeadline(state: AccountLifecycle): number | null {
  if (state.move?.role === "source") return null;
  if (state.closureAt !== null) return state.closureAt;
  return inactivityOrGraceDeadline(state.registeredAt, state.lastContact, state.graceDeadline);
}

export type LifecycleTransition =
  | { kind: "contact"; reconnect: boolean; endpoint: { id: string; kind: "client" | "server"; relayEnabled: boolean } }
  | { kind: "setting"; setting: RelaySetting }
  | { kind: "admit-server"; setting: RelaySetting }
  | { kind: "remove-server"; endpointId: string }
  | { kind: "suspend"; suspended: boolean }
  | { kind: "activate"; anchor: string; move?: LifecycleMove }
  | { kind: "source-move"; move: LifecycleMove };

export type LifecycleUpdate = {
  status: "applied" | "unchanged" | "expired" | "conflict" | "denied";
  head: LifecycleHead;
};

async function enabledServersRemain(control: R2Bucket, accountId: string, settings: RelaySetting[]): Promise<boolean> {
  for (const entry of settings) {
    if (entry.enabled && !await endpointRevocation(control, accountId, entry.endpointId)) return true;
  }
  return false;
}

async function nextLifecycle(
  control: R2Bucket, accountId: string, state: AccountLifecycle, action: LifecycleTransition, now: number,
): Promise<AccountLifecycle | null> {
  if (action.kind === "suspend") {
    return state.suspended === action.suspended ? state : { ...state, suspended: action.suspended };
  }
  // A committed move has independent authority even if its journal update was delayed.
  if (action.kind === "source-move") {
    const committed = await sourceMoveLifecycleEvidence(control, accountId);
    if (!move(action.move) || action.move.role !== "source" || state.anchor === null ||
        committed?.anchor !== state.anchor || committed.generation !== action.move.generation ||
        committed.forwardingExpiresAt !== action.move.forwardingExpiresAt) return null;
    if (state.move?.role !== "source") return { ...state, move: action.move };
    return state.move.generation === action.move.generation &&
      state.move.forwardingExpiresAt === action.move.forwardingExpiresAt ? state : null;
  }
  if (state.suspended) return null;
  switch (action.kind) {
    case "activate":
      if (!endpointId(action.anchor) || (action.move !== undefined && (!move(action.move) || action.move.role !== "destination"))) {
        return null;
      }
      if (state.anchor !== null) {
        return state.anchor === action.anchor && state.move?.generation === action.move?.generation ? state : null;
      }
      return { ...state, anchor: action.anchor, lastContact: action.move ? null : now, move: action.move ?? null };
    case "contact": {
      const { endpoint } = action;
      if (state.anchor === null || now < (state.lastContact ?? state.registeredAt) || !endpoint || !endpointId(endpoint.id) ||
          (endpoint.kind !== "client" && endpoint.kind !== "server") || endpoint.relayEnabled !== true ||
          await endpointRevocation(control, accountId, endpoint.id) ||
          (endpoint.kind === "server" && !state.settings.some(entry => entry.endpointId === endpoint.id && entry.enabled))) {
        return null;
      }
      return { ...state, lastContact: now, graceDeadline: action.reconnect ? null : state.graceDeadline };
    }
    case "setting": {
      if (!setting(action.setting) || now < (state.lastContact ?? state.registeredAt) ||
          await endpointRevocation(control, accountId, action.setting.endpointId)) return null;
      const previous = state.settings.find(entry => entry.endpointId === action.setting.endpointId);
      if (!previous) return null;
      if (action.setting.revision <= previous.revision) return state;
      const { endpointId: id, enabled, revision: nextRevision } = action.setting;
      const replacement = { ...previous, endpointId: id, enabled, revision: nextRevision };
      const settings = state.settings.map(entry => entry === previous ? replacement : entry);
      const startsGrace = state.graceDeadline === null && previous.enabled && !action.setting.enabled &&
        !await enabledServersRemain(control, accountId, settings);
      return { ...state, lastContact: now, settings, graceDeadline: state.graceDeadline ?? (startsGrace ? now + optOutGrace : null) };
    }
    case "admit-server": {
      if (!setting(action.setting) || state.anchor === null ||
          (action.setting.admissionKey !== undefined && !await validSigningKey(action.setting.admissionKey, action.setting.endpointId)) ||
          await endpointRevocation(control, accountId, action.setting.endpointId)) return null;
      const previous = state.settings.find(entry => entry.endpointId === action.setting.endpointId);
      if (!previous) return { ...state, settings: state.settings.concat(action.setting) };
      if (!action.setting.admissionKey || previous.admissionKey) return state;
      const admissionKey = action.setting.admissionKey;
      return { ...state, settings: state.settings.map(entry => entry === previous ? { ...entry, admissionKey } : entry) };
    }
    case "remove-server": {
      if (!endpointId(action.endpointId) || !await endpointRevocation(control, accountId, action.endpointId)) return null;
      const settings = state.settings.filter(entry => entry.endpointId !== action.endpointId);
      return settings.length === state.settings.length ? state : { ...state, settings };
    }
  }
}

async function recheckLifecycle(control: R2Bucket, accountId: string, head: LifecycleHead): Promise<LifecycleHead> {
  if (head.accountId !== accountId) invalidEvidence();
  const current = await readLifecycle(control, accountId);
  if (!current) throw new Error("relay_lifecycle_unavailable");
  return current;
}

async function publishLifecycleUpdate(
  control: R2Bucket, accountId: string, head: LifecycleHead, next: AccountLifecycle,
  validUntil: number | null, validFrom: number | null,
): Promise<LifecycleUpdate> {
  const saved = await putLifecycle(control, accountId, next, head, validUntil, validFrom);
  if (!saved) return { status: "conflict", head: await recheckLifecycle(control, accountId, head) };
  return { status: saved.applied ? "applied" : "expired", head: saved.head };
}

// Only callers that already verified the endpoint and its proof may submit contact or setting transitions.
export async function updateLifecycle(
  control: R2Bucket, accountId: string, head: LifecycleHead, transition: LifecycleTransition,
  now: number, validUntil?: number,
): Promise<LifecycleUpdate> {
  if (head.accountId !== accountId || !timestamp(now) || (validUntil !== undefined && !timestamp(validUntil))) invalidEvidence();
  const state = head.state;
  const deadline = lifecycleDeadline(state);
  if (state.closureAt !== null || await accountDeletion(control, accountId) !== null) return { status: "denied", head };
  if (state.move?.role === "source" && transition.kind !== "source-move" && transition.kind !== "suspend") {
    return { status: "denied", head };
  }
  const cutoff = transition.kind === "source-move" ? Infinity : Math.min(deadline ?? Infinity, validUntil ?? Infinity);
  if (now >= cutoff) return { status: "expired", head };

  const next = await nextLifecycle(control, accountId, state, transition, now);
  if (!next) return { status: "denied", head };
  if (next === state) {
    const current = await recheckLifecycle(control, accountId, head);
    return { status: current.etag === head.etag ? "unchanged" : "conflict", head: current };
  }
  // A reply can be delayed and a request can reach R2 after an exclusive deadline.
  // Reads resolve the same publication using the provider clock, including after a lost reply.
  const recordsActivity = transition.kind === "contact" || transition.kind === "setting" || transition.kind === "activate";
  return publishLifecycleUpdate(control, accountId, head, next, Number.isFinite(cutoff) ? cutoff : null,
    recordsActivity ? now : null);
}

// The caller must own the account's lifecycle turn and check current restore/setup and move fences.
export async function claimLifecycleClosure(
  control: R2Bucket, accountId: string, head: LifecycleHead, now: number,
): Promise<LifecycleUpdate> {
  if (!timestamp(now)) invalidEvidence();
  const current = await recheckLifecycle(control, accountId, head);
  if (current.etag !== head.etag) return { status: "conflict", head: current };
  if (current.state.closureAt !== null) return { status: "unchanged", head: current };

  const due = lifecycleDeadline(current.state);
  if (due === null || now < due || await accountDeletion(control, accountId) !== null ||
      await sourceMoveFencesClosure(control, accountId)) return { status: "denied", head: current };

  // Persist the original deadline for retries. A fast relay clock cannot close an account
  // while the provider still reports that it is before the same absolute deadline.
  return publishLifecycleUpdate(control, accountId, current, { ...current.state, closureAt: due }, null, due);
}

export async function purgeDeletedLifecycle(control: R2Bucket, accountId: string): Promise<void> {
  const key = lifecycleKey(accountId);
  if (await accountDeletion(control, accountId) === null) throw new Error("relay_lifecycle_unavailable");
  await control.delete(key);
}

export type ArchivedLifecycleServer = { id: string; signing_key: string; relay_enabled: number; revision: number };

export async function reconcileLifecycleSettings(
  control: R2Bucket, accountId: string, current: LifecycleHead, archived: readonly ArchivedLifecycleServer[],
): Promise<{ settings: RelaySetting[]; suppressed: string[] }> {
  if (current.accountId !== accountId) invalidEvidence();
  const { settings } = current.state;
  const archivedById = new Map(archived.map(server => [server.id, server]));
  const settingsById = new Map(settings.map(entry => [entry.endpointId, entry]));
  if (archivedById.size !== archived.length) invalidEvidence();
  const suppressed: string[] = [];
  const reconciled: RelaySetting[] = [];
  for (const id of new Set([...archivedById.keys(), ...settingsById.keys()])) {
    if (!endpointId(id)) invalidEvidence();
    if (await endpointRevocation(control, accountId, id)) {
      suppressed.push(id);
      continue;
    }
    const authoritative = settingsById.get(id);
    const saved = archivedById.get(id);
    if (authoritative?.admissionKey && !saved && await validSigningKey(authoritative.admissionKey, id)) {
      reconciled.push(authoritative);
      continue;
    }
    if (!authoritative || !saved || !revision(saved.revision) || saved.revision > authoritative.revision ||
        (saved.relay_enabled !== 0 && saved.relay_enabled !== 1) ||
        (saved.revision === authoritative.revision && !!saved.relay_enabled !== authoritative.enabled) ||
        (authoritative.admissionKey !== undefined && authoritative.admissionKey !== saved.signing_key) ||
        !await validSigningKey(saved.signing_key, id)) throw new Error("relay_lifecycle_restore_mismatch");
    reconciled.push(authoritative);
  }
  if ((await requireLifecycleForRestore(control, accountId)).etag !== current.etag) {
    throw new Error("relay_lifecycle_restore_mismatch");
  }
  return { settings: reconciled, suppressed };
}
