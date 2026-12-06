import { DurableObject } from "cloudflare:workers";
import { deleteRouterBackupValue, putRouterBackupValue, restoreRouterSourcePage, routerBackupSourcePage, routerBackupStamp,
  type RouterBackupTable } from "./backup-router-source";
import { backupMutationDeferred } from "./backup-quiescence";
import { backupPublicationGeneration, writeAccountDeletionForBackup } from "./backup-publication";
import { registerMoveBackupPartition } from "./backup-source";
import { claimLifecycleClosure, initializeLifecycle, lifecycleDeadline, purgeDeletedLifecycle, readLifecycle, reconcileLifecycleSettings,
  requireLifecycleForRestore, updateLifecycle, type AccountLifecycle, type LifecycleHead, type LifecycleTransition } from "./account-lifecycle";
import { approvalRendezvous, initializeApprovalRendezvous } from "./approval-rendezvous";
import { acknowledgeOperation, enqueueOperation, listOperations, readState, writeState } from "./account-storage";
import { accountDeletion, endpointRevocation, recordEndpointRevocation, recordRoutingRemoval } from "./account-suppression";
import { adoptWriteLeases, installWriteLease, offerWriteLease, writeLeaseGate,
  type WriteLeaseAdoptionPin, type WriteLeaseGate, type WriteLeaseScope } from "./account-write-leases";
import { sourceMovePasskeyOptions, sourceMovePasskeyProof } from "./accounts";
import { verifyCanonicalRoute, verifyRoutingRemovalPage, type RoutingRemovalPage, type VerifiedRoutingAuthorization } from "./canonical-routing";
import { configuration, lifecycleMode, moveForwardingLifetime, writeLeaseControlsAvailable } from "./config";
import { base64Url, canonicalBase64, fromBase64Url, randomToken, sha256, utf8 } from "./crypto";
import { finishActiveDeletion, purgeExpiredSourceRecords } from "./deleted-account-cleanup";
import { endpointId, validSigningKey, verifyProof } from "./endpoint-proof";
import { bearer, error, json, parseObject, RelayRequestError } from "./http";
import { activatedMoveKey, movedLocationReady, unsealMovedLocation, type ActivationScope, type VerifiedActivation } from "./move-activation";
import { vacantMoveStorage } from "./move-installation";
import {
  emptyPrivateMovePartition, hasMoveReservation, issueMoveReservation, moveReservationCleanupAt, privateMovePartition,
  purgeMoveReservationPartition, sourceMoveSigningKey, uuid, type MoveRequest,
} from "./move-reservation";
import {
  abortSourceFence, commitSourceFence, sourceFence, sourceFenceResponse, sourceMoveAborted, sourceMoveMatches,
  verifyDestinationPin, verifySourceAbort, verifySourceMove, type SourceFence, type SourceMoveBinding, type SourceMoveState,
} from "./move-source";
import {
  activatedReceipt, hasMovedSource, isForwardingPurpose, readActivationReceipt, readForwarding, reconcileSourceForwarding, scheduleForwardingCleanup, writeForwarding,
  writeRecoveryForwarding,
} from "./move-forwarding";
import { sourceMoveStorage } from "./move-source-storage";
import { sourceMoveManifest } from "./move-source-manifest";
import { verifyRecoveryInboxFrame } from "./recovery-inbox";
import { pausedRestoreGate, readyRestoreGate, restoreGenerationIsReady, withLiveRestoreEvidence } from "./restore-interlock";
import { completePendingLifecycleRegistration } from "./lifecycle-registration";
import { lifecycleBaselineComplete } from "./lifecycle-baseline";
import { reportOperationalSignal, reportSecurityAudit } from "./telemetry-signals";
import { verifiedCurrentState } from "./state-write-witness";
import { readRecoveryCommit, readVerifiedMoveActivation, stageMove, type StagePurpose } from "./move-stage";
import {
  abortSourceMoveWriteFence, persistSourceMoveWriteFence, sourceMoveBlocksWrites,
  sourceMoveWriteFenceMatches, sourceMoveWriteRequestAborted, expiredSourceForwarding, sourceMoveLifecycleEvidence, sourceMoveRetired,
} from "./source-move-write-fence";

const challengeLifetime = 60_000;
const proofInterval = 30_000;
const leaseDuration = 120_000;
const inactivity = 90 * 24 * 60 * 60 * 1000;
const optOutGrace = 30 * 24 * 60 * 60 * 1000;
const maxSockets = 64;
const maxOutstandingBytes = 256 * 1024;
const maxOutstandingFrames = 24;
const maxPayload = 64 * 1024;
const maxRouterRequests = 128;
const maxQueuedFrames = 64;
const maxQueuedControlsPerSocket = maxOutstandingFrames + 8;
const maxQueuedSuspensions = 4;
const maxStorageRequests = 8;
const storageRequestTimeout = 5_000;
const routingRemovalRetryDelay = 30_000;
const restoreAlarmRetryDelay = 30_000;
const accountDeletionChallenge = "personal-account-deletion-challenge-v1";
const pendingRoutingRemovalPage = "pending-routing-removal-page-v1";
const sourceMoveStepUp = "source-move-step-up-v1";
const writeLeaseAdoptionKey = "account-write-lease-adoption-v1";

type Endpoint = { id: string; signing_key: string; kind: "client" | "server"; relay_enabled: number; revision: number };
type State = { anchor: string | null; suspended: number; last_contact: number | null; grace_deadline: number | null };
type Socket = {
  endpointId: string;
  flowControl: boolean;
  authenticatedAt: number | null;
  openedAt: number;
  probe: string;
  previousProof?: { nonce: string; signature: string };
  nextProbe: number;
  pending: Array<{ token: string; size: number }>;
};

type Challenge = { endpoint_id: string; purpose: string; expires_at: number };
type ConnectTicket = { endpoint_id: string; expires_at: number };
type RoutingProjection = { location_digest: string; location_sequence: number; sequence: number; digest: string };
type AdmissionAttempt = { nonce: string; expiresAt: number; payloadDigest: string; signature: string; alreadyUsed: boolean };
export type EndpointPurpose = "genesis" | "admit" | "revoke" | "connect" | "relay-setting" | "state-read" | "state-write" |
  "inbox-enqueue" | "inbox-list" | "inbox-ack" | "canonical-route-check" | "canonical-route-admit" | "canonical-route-removals" |
  "move-source-storage" | "move-source-manifest" | "approval-applicant" | "approval-approver" | "move-forwarding-write" | "move-forwarding-read" |
  "write-lease-adoption-options" | "write-lease-adopt" | "write-lease-offer" | "write-lease-install";
export const purposes = new Set<EndpointPurpose>([
  "genesis", "admit", "revoke", "connect", "relay-setting", "state-read", "state-write",
  "inbox-enqueue", "inbox-list", "inbox-ack", "canonical-route-check", "canonical-route-admit", "canonical-route-removals",
  "move-source-storage", "move-source-manifest", "approval-applicant", "approval-approver", "move-forwarding-write", "move-forwarding-read",
  "write-lease-adoption-options", "write-lease-adopt", "write-lease-offer", "write-lease-install",
]);

function isWriteLeaseAction(purpose: EndpointPurpose): boolean {
  return purpose === "write-lease-adopt" || purpose === "write-lease-offer" || purpose === "write-lease-install";
}

type StorageResponse = { response: Promise<Response> };
type StorageGuard = () => void;

function idBytes(id: string): Uint8Array {
  return Uint8Array.from({ length: 32 }, (_, offset) => Number.parseInt(id.slice(offset * 2, offset * 2 + 2), 16));
}

function bytesId(data: Uint8Array): string {
  return Array.from(data, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

export class AccountRouter extends DurableObject<Env> {
  private readonly sql: SqlStorage;
  private tail: Promise<unknown> = Promise.resolve();
  private pendingRequests = 0;
  private pendingFrames = 0;
  private readonly pendingControls = new WeakMap<WebSocket, number>();
  private pendingSuspensions = 0;
  private storageTail: Promise<unknown> = Promise.resolve();
  private storagePending = 0;
  private suspensionGeneration = 0;
  private challengeKey?: CryptoKey;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    initializeApprovalRendezvous(this.sql);
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS account_state (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        anchor TEXT,
        suspended INTEGER NOT NULL DEFAULT 0,
        last_contact INTEGER,
        grace_deadline INTEGER
      ) STRICT;
      INSERT OR IGNORE INTO account_state(singleton) VALUES (1);
      CREATE TABLE IF NOT EXISTS account_approver (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        endpoint_id TEXT NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS endpoints (
        id TEXT PRIMARY KEY,
        signing_key TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('client', 'server')),
        relay_enabled INTEGER NOT NULL,
        revision INTEGER NOT NULL DEFAULT 0
      ) STRICT;
      CREATE TABLE IF NOT EXISTS endpoint_challenges (
        nonce TEXT PRIMARY KEY,
        endpoint_id TEXT NOT NULL,
        purpose TEXT NOT NULL,
        expires_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX IF NOT EXISTS endpoint_challenge_expiry ON endpoint_challenges(expires_at);
      CREATE INDEX IF NOT EXISTS endpoint_challenge_actor ON endpoint_challenges(endpoint_id);
      CREATE TABLE IF NOT EXISTS used_endpoint_challenges (
        nonce TEXT PRIMARY KEY,
        expires_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX IF NOT EXISTS used_endpoint_challenge_expiry ON used_endpoint_challenges(expires_at);
      CREATE TABLE IF NOT EXISTS connect_tickets (
        token_hash TEXT PRIMARY KEY,
        endpoint_id TEXT NOT NULL,
        expires_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX IF NOT EXISTS connect_ticket_expiry ON connect_tickets(expires_at);
      CREATE INDEX IF NOT EXISTS connect_ticket_actor ON connect_tickets(endpoint_id);
      CREATE TABLE IF NOT EXISTS canonical_routing_checkpoint (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        location_digest TEXT NOT NULL,
        location_sequence INTEGER NOT NULL,
        sequence INTEGER NOT NULL,
        digest TEXT NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS canonical_routing_tombstones (
        endpoint_id TEXT PRIMARY KEY
      ) STRICT;
      CREATE TABLE IF NOT EXISTS pending_endpoint_suppressions (
        endpoint_id TEXT PRIMARY KEY
      ) STRICT;
      CREATE TABLE IF NOT EXISTS canonical_admission_receipts (
        nonce TEXT PRIMARY KEY,
        payload_digest TEXT NOT NULL,
        signature TEXT NOT NULL,
        status INTEGER NOT NULL CHECK (status IN (200, 201)),
        expires_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX IF NOT EXISTS canonical_admission_receipt_expiry ON canonical_admission_receipts(expires_at);
    `);
  }

  async backupSourceStamp(): Promise<string> {
    return routerBackupStamp(this.ctx.storage);
  }

  async backupSourcePage(table: RouterBackupTable, after: string | number | null) {
    const name = this.ctx.id.name;
    if (table === "account_state" && name && uuid.test(name)) {
      if (lifecycleMode(this.env) !== "enforce") throw new RelayRequestError(503, "relay_lifecycle_unavailable");
      const lifecycle = await requireLifecycleForRestore(this.env.SECURITY_CONTROL, name);
      if (lifecycle.state.anchor !== this.state().anchor) {
        throw new RelayRequestError(503, "relay_lifecycle_backup_mismatch");
      }
    }
    return JSON.stringify(routerBackupSourcePage(this.ctx.storage, table, after));
  }

  async mountRestorePage(generation: string, table: RouterBackupTable, encoded: string): Promise<void> {
    const restoreEnv = this.env as Env & { RELAY_RESTORE_GENERATION?: string };
    if (restoreEnv.RELAY_RESTORE_GENERATION !== generation ||
        !await pausedRestoreGate(this.env.SECURITY_CONTROL, generation) || encoded.length > 2 * 1024 * 1024) {
      throw new RelayRequestError(503, "relay_restore_unavailable");
    }
    const rows: unknown = JSON.parse(encoded);
    if (!Array.isArray(rows) || rows.length > 32) throw new RelayRequestError(400, "relay_restore_row_invalid");
    restoreRouterSourcePage(this.ctx.storage, generation, table, rows);
  }

  async purgeAfterAccountDeletion(accountId: string): Promise<void> {
    if (!uuid.test(accountId) || (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId)) &&
        !this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(privateMovePartition(accountId))))) {
      throw new RelayRequestError(400, "relay_account_cleanup_invalid");
    }
    await this.serialize(async () => {
      if (await accountDeletion(this.env.SECURITY_CONTROL, accountId) === null) {
        throw new RelayRequestError(409, "relay_account_deletion_unavailable");
      }
      this.suspensionGeneration++;
      this.closeSockets(this.ctx.getWebSockets(), "account deleted");
      if (!await this.drainStorage()) {
        throw new RelayRequestError(503, "account_storage_busy");
      }
      await this.ctx.storage.deleteAll();
    });
  }

  accountDeletionOptions(accountId: string): Promise<Response> {
    return this.serializeRequest(async () => {
      if (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId)) ||
          await accountDeletion(this.env.SECURITY_CONTROL, accountId) !== null) {
        return error(403, "account_session_required");
      }
      await backupPublicationGeneration(this.env.SECURITY_CONTROL);
      const challenge = randomToken();
      this.ctx.storage.kv.put(accountDeletionChallenge, { challenge, expiresAt: Date.now() + challengeLifetime });
      return json({ publicKey: await sourceMovePasskeyOptions(this.env, challenge, challengeLifetime) });
    });
  }

  deleteWithPasskey(accountId: string, encoded: Uint8Array<ArrayBuffer>): Promise<Response> {
    return this.serializeRequest(async () => {
      if (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId))) return error(403, "account_session_required");
      const retired = await sourceMoveLifecycleEvidence(this.env.SECURITY_CONTROL, accountId);
      if (retired ? retired.forwardingExpiresAt === null || Date.now() < retired.forwardingExpiresAt :
          !!await sourceFence(this.env.ACCOUNT_DB, accountId)) return error(409, "account_move_in_progress");
      const body = parseObject(encoded);
      const pending = this.ctx.storage.kv.get<{ challenge: string; expiresAt: number }>(accountDeletionChallenge);
      if (!pending || Date.now() >= pending.expiresAt || body.challenge !== pending.challenge) {
        return error(401, "account_deletion_proof_required");
      }
      const anchor = this.state().anchor;
      const actor = endpointId(body.endpointId) ? this.endpoint(body.endpointId) : undefined;
      if (!anchor || !actor || (actor.kind === "client" && !actor.relay_enabled) ||
          !canonicalBase64(body.endpointSignature, 64) || await this.revokedEndpoint(accountId, actor.id) ||
          !await verifyProof(this.env.RELAY_ORIGIN, anchor, actor.id, "account-delete", pending.challenge,
            utf8(JSON.stringify({ accountId, challenge: pending.challenge })), actor.signing_key, body.endpointSignature)) {
        return error(401, "trusted_account_deletion_confirmation_required");
      }
      this.ctx.storage.kv.delete(accountDeletionChallenge);
      const proof = await sourceMovePasskeyProof(this.env, accountId, pending.challenge, body.credential);
      const now = Date.now();
      if (!proof || now >= pending.expiresAt) return error(401, "account_deletion_proof_required");
      const [, verified] = await this.env.ACCOUNT_DB.batch([
        this.env.ACCOUNT_DB.prepare("INSERT INTO relay_backup_deletion_step_up VALUES (?)").bind(accountId),
        this.env.ACCOUNT_DB.prepare(`UPDATE passkeys SET counter = ?
          WHERE id = ? AND account_id = ? AND counter = ? AND unixepoch('subsec') * 1000 < ? RETURNING id`)
          .bind(proof.newCounter, proof.passkey.credential_id, accountId, proof.passkey.counter, pending.expiresAt),
        this.env.ACCOUNT_DB.prepare("DELETE FROM relay_backup_deletion_step_up WHERE account_id = ?").bind(accountId),
      ]);
      if (!verified?.results.length || Date.now() >= pending.expiresAt) return error(401, "account_deletion_proof_required");
      const deletedAt = await writeAccountDeletionForBackup(this.env.SECURITY_CONTROL, accountId, now);
      this.ctx.waitUntil(reportSecurityAudit(this.env, configuration(this.env), now, "account_delete", accountId));
      this.queueDirectDeletionCleanup(accountId, deletedAt);
      this.suspensionGeneration++;
      this.closeSockets(this.ctx.getWebSockets(), "account deleted");
      return json({ deletedAt });
    });
  }

  private queueDirectDeletionCleanup(accountId: string, deletedAt: number) {
    const scope = { db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL };
    this.ctx.waitUntil(finishActiveDeletion(scope, accountId, deletedAt, async id => {
      await this.purgeAfterAccountDeletion(id);
      await this.env.ACCOUNT_ROUTER.getByName(privateMovePartition(id)).purgeAfterAccountDeletion(id);
      await purgeDeletedLifecycle(scope.control, id);
    }).catch(() => reportOperationalSignal(this.env, configuration(this.env), Date.now(), "storage_unavailable")));
  }

  private async lifecycleHead(accountId: string, recoverRegistration = false): Promise<LifecycleHead | null> {
    const mode = lifecycleMode(this.env);
    if (!mode) return null;
    const control = this.env.SECURITY_CONTROL;
    if (recoverRegistration) {
      const registered = await completePendingLifecycleRegistration(this.env.ACCOUNT_DB, control, accountId);
      if (registered) return registered;
    }
    const head = await readLifecycle(control, accountId);
    if (head) return head;
    if (!recoverRegistration) {
      const registered = await completePendingLifecycleRegistration(this.env.ACCOUNT_DB, control, accountId);
      if (registered) return registered;
    }
    const restore = await readyRestoreGate(this.leaseStore());
    if (mode !== "bootstrap" || restore?.generation !== null) {
      throw new RelayRequestError(503, "relay_lifecycle_unavailable");
    }
    const row = await this.env.ACCOUNT_DB.prepare("SELECT created_at FROM accounts WHERE id = ? AND role = 'personal'")
      .bind(accountId).first<{ created_at: number }>();
    if (!row) {
      throw new RelayRequestError(503, "relay_lifecycle_baseline_unavailable");
    }
    const current = this.state();
    const mounted = this.activationScope();
    const retired = await sourceMoveLifecycleEvidence(control, accountId);
    if ((hasMovedSource(this.ctx.storage) && !retired) || (retired && retired.anchor !== current.anchor)) {
      throw new RelayRequestError(503, "relay_lifecycle_baseline_unavailable");
    }
    const settings = this.sql.exec<Endpoint>("SELECT * FROM endpoints WHERE kind = 'server' ORDER BY id").toArray()
      .map(endpoint => ({ endpointId: endpoint.id, enabled: !!endpoint.relay_enabled, revision: endpoint.revision }));
    return initializeLifecycle(control, accountId, {
      registeredAt: row.created_at, anchor: current.anchor, lastContact: current.last_contact,
      graceDeadline: current.grace_deadline, suspended: !!current.suspended, settings, closureAt: null,
      move: retired ? { role: "source", generation: retired.generation, forwardingExpiresAt: retired.forwardingExpiresAt } :
        mounted ? { role: "destination", generation: mounted.commitDigest, forwardingExpiresAt: null } : null,
    });
  }

  private applyLifecycleProjection(current: AccountLifecycle) {
    const mounted = this.state();
    if (mounted.anchor !== current.anchor) return;
    this.ctx.storage.transactionSync(() => {
      this.sql.exec(`UPDATE account_state SET suspended = ?, last_contact = ?, grace_deadline = ? WHERE singleton = 1
        AND (suspended IS NOT ? OR last_contact IS NOT ? OR grace_deadline IS NOT ?)`,
      Number(current.suspended), current.lastContact, current.graceDeadline,
      Number(current.suspended), current.lastContact, current.graceDeadline);
      for (const setting of current.settings) {
        if (setting.admissionKey) {
          // A committed admission can outlive the request and the router snapshot that preceded it.
          this.sql.exec(`INSERT INTO endpoints (id, signing_key, kind, relay_enabled, revision)
            SELECT ?, ?, 'server', ?, ?
            WHERE NOT EXISTS (SELECT 1 FROM pending_endpoint_suppressions WHERE endpoint_id = ?)
            AND NOT EXISTS (SELECT 1 FROM canonical_routing_tombstones WHERE endpoint_id = ?)
            ON CONFLICT(id) DO UPDATE SET relay_enabled = excluded.relay_enabled, revision = excluded.revision
            WHERE endpoints.kind = 'server' AND endpoints.signing_key = excluded.signing_key
            AND endpoints.revision <= excluded.revision
            AND (endpoints.relay_enabled <> excluded.relay_enabled OR endpoints.revision <> excluded.revision)`,
          setting.endpointId, setting.admissionKey, Number(setting.enabled), setting.revision,
          setting.endpointId, setting.endpointId);
          continue;
        }
        this.sql.exec(`UPDATE endpoints SET relay_enabled = ?, revision = ? WHERE id = ? AND kind = 'server'
          AND revision <= ? AND (relay_enabled <> ? OR revision <> ?)
          AND NOT EXISTS (SELECT 1 FROM pending_endpoint_suppressions WHERE endpoint_id = ?)
          AND NOT EXISTS (SELECT 1 FROM canonical_routing_tombstones WHERE endpoint_id = ?)`,
        Number(setting.enabled), setting.revision, setting.endpointId, setting.revision,
        Number(setting.enabled), setting.revision, setting.endpointId, setting.endpointId);
      }
    });
  }

  private async transitionLifecycle(accountId: string, action: LifecycleTransition, now: number, validUntil?: number) {
    if (!lifecycleMode(this.env)) return null;
    if (!await readyRestoreGate(this.leaseStore())) throw new RelayRequestError(503, "relay_restore_unavailable");
    const head = await this.lifecycleHead(accountId);
    if (!head) return null;
    const result = await updateLifecycle(this.env.SECURITY_CONTROL, accountId, head, action, now, Math.min(validUntil ?? Infinity, now + 5_000));
    if (result.status !== "applied" && result.status !== "unchanged") {
      throw new RelayRequestError(409, "relay_lifecycle_transition_denied");
    }
    this.applyLifecycleProjection(result.head.state);
    return result.head.state;
  }

  private async liveLifecycle(accountId: string, allowDormant = false): Promise<boolean> {
    const head = await this.lifecycleHead(accountId);
    if (!head) return true;
    const deadline = lifecycleDeadline(head.state);
    if (head.state.closureAt !== null || (deadline !== null && Date.now() >= deadline)) return false;
    if (head.state.anchor !== this.state().anchor && !(allowDormant && this.state().anchor === null)) return false;
    this.applyLifecycleProjection(head.state);
    return true;
  }

  async restoredLeasePinMatches(accountId: string, generation: string, expected: WriteLeaseAdoptionPin): Promise<boolean> {
    const env = this.env as Env & { RELAY_RESTORE_GENERATION?: string };
    if (!uuid.test(accountId) || env.RELAY_RESTORE_GENERATION !== generation ||
        !this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId)) ||
        !await pausedRestoreGate(this.env.SECURITY_CONTROL, generation)) return false;
    const pin = this.ctx.storage.kv.get<WriteLeaseAdoptionPin>(writeLeaseAdoptionKey);
    return !!pin && pin.challenge === expected.challenge && pin.locationDigest === expected.locationDigest &&
      pin.locationSequence === expected.locationSequence;
  }

  async reconcileRestoredLifecycle(accountId: string, generation: string): Promise<void> {
    const env = this.env as Env & { RELAY_RESTORE_GENERATION?: string };
    if (!uuid.test(accountId) || env.RELAY_RESTORE_GENERATION !== generation ||
        !this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId)) ||
        !await pausedRestoreGate(this.env.SECURITY_CONTROL, generation)) {
      throw new RelayRequestError(503, "relay_restore_unavailable");
    }
    if (await this.purgeExpiredSource(accountId, Date.now())) return;
    const control = this.env.SECURITY_CONTROL;
    const seen = await readLifecycle(control, accountId);
    if (seen) {
      const shouldCloseAt = lifecycleDeadline(seen.state);
      if (shouldCloseAt !== null && Date.now() >= shouldCloseAt &&
          !await sourceMoveRetired(control, accountId) && !await sourceFence(this.env.ACCOUNT_DB, accountId)) {
        const claimed = await claimLifecycleClosure(control, accountId, seen, Date.now());
        if ((claimed.status === "applied" || claimed.status === "unchanged") && claimed.head.state.closureAt !== null) {
          await writeAccountDeletionForBackup(control, accountId, claimed.head.state.closureAt);
          return;
        }
      }
    }
    let head = await requireLifecycleForRestore(control, accountId);
    const retired = await sourceMoveLifecycleEvidence(control, accountId);
    if (retired && head.state.move?.role !== "source") {
      const result = await updateLifecycle(control, accountId, head, {
        kind: "source-move", move: { role: "source", generation: retired.generation, forwardingExpiresAt: retired.forwardingExpiresAt },
      }, Date.now());
      if (result.status !== "applied" && result.status !== "unchanged") {
        throw new RelayRequestError(503, "relay_lifecycle_restore_mismatch");
      }
      head = result.head;
    }
    const { state } = head;
    const deadline = lifecycleDeadline(state);
    if (state.anchor !== this.state().anchor || (deadline !== null && Date.now() >= deadline) ||
        (state.move?.role === "destination" && this.activationScope()?.commitDigest !== state.move.generation) ||
        (retired !== null) !== (state.move?.role === "source") ||
        (retired && (retired.anchor !== state.anchor || retired.generation !== state.move?.generation ||
          retired.forwardingExpiresAt !== state.move.forwardingExpiresAt ||
          !reconcileSourceForwarding(this.ctx.storage, retired.forwardingIdentity, retired.forwardingExpiresAt)))) {
      throw new RelayRequestError(503, "relay_lifecycle_restore_mismatch");
    }
    const archived = this.sql.exec<Endpoint>("SELECT * FROM endpoints WHERE kind = 'server' ORDER BY id").toArray();
    const { settings, suppressed } = await reconcileLifecycleSettings(this.env.SECURITY_CONTROL, accountId, head, archived);
    this.applyLifecycleProjection({ ...state, settings });
    for (const id of suppressed) this.applyEndpointRevocation(id, true);
    const next = deadline ?? retired?.forwardingExpiresAt;
    if (next) await this.ctx.storage.setAlarm(Math.min(next, Date.now() + 60_000));
    if (await this.env.ACCOUNT_DB.prepare("SELECT 1 FROM backup_move_partitions WHERE account_id = ?").bind(accountId).first()) {
      await this.movePartition(accountId).reconcileRestoredPrivateMove(accountId, generation);
    }
  }

  async reconcileRestoredPrivateMove(accountId: string, generation: string): Promise<void> {
    const env = this.env as Env & { RELAY_RESTORE_GENERATION?: string };
    if (!uuid.test(accountId) || env.RELAY_RESTORE_GENERATION !== generation ||
        !this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(privateMovePartition(accountId)))) {
      throw new RelayRequestError(503, "relay_restore_unavailable");
    }
    await this.serialize(async () => {
      if (!await pausedRestoreGate(this.env.SECURITY_CONTROL, generation)) {
        throw new RelayRequestError(503, "relay_restore_unavailable");
      }
      await this.purgePrivateMovePartition(accountId, Date.now());
    });
  }

  private async purgePrivateMovePartition(accountId: string, now: number): Promise<void> {
    if (await purgeMoveReservationPartition(this.ctx.storage, now) && emptyPrivateMovePartition(this.ctx.storage)) {
      await this.env.ACCOUNT_DB.prepare("DELETE FROM backup_move_partitions WHERE account_id = ?").bind(accountId).run();
    }
  }

  async maintainAccountLifecycle(accountId: string): Promise<void> {
    if (!uuid.test(accountId) || !this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId))) {
      throw new RelayRequestError(400, "relay_lifecycle_account_invalid");
    }
    await this.serialize(async () => {
      if (!await readyRestoreGate(this.leaseStore())) throw new RelayRequestError(503, "relay_restore_unavailable");
      const now = Date.now();
      if (lifecycleMode(this.env) === "enforce" && await this.purgeExpiredSource(accountId, now)) return;
      await this.closeAccountIfDue(accountId, now);
    });
  }

  private async purgeExpiredSource(accountId: string, now: number) {
    return purgeExpiredSourceRecords({ db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL }, accountId, now, async () => {
      this.suspensionGeneration++;
      this.closeSockets(this.ctx.getWebSockets(), "source forwarding expired");
      await this.env.ACCOUNT_ROUTER.getByName(privateMovePartition(accountId)).purgeExpiredSourcePartition(accountId);
      await this.ctx.storage.deleteAll();
    });
  }

  async purgeExpiredSourcePartition(accountId: string): Promise<void> {
    if (!uuid.test(accountId) || !this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(privateMovePartition(accountId))) ||
        !await expiredSourceForwarding(this.env.SECURITY_CONTROL, accountId, Date.now())) {
      throw new RelayRequestError(503, "relay_source_retirement_unavailable");
    }
    await this.serialize(() => this.ctx.storage.deleteAll());
  }

  private async closeAccountIfDue(accountId: string, now: number): Promise<boolean> {
    const mode = lifecycleMode(this.env);
    if (!mode) return false;
    if (await accountDeletion(this.env.SECURITY_CONTROL, accountId) !== null) return true;
    // A registration can commit its lifecycle head before deleting the D1 recovery receipt.
    const head = await this.lifecycleHead(accountId, true);
    if (!head) return false;
    this.applyLifecycleProjection(head.state);
    const deadline = lifecycleDeadline(head.state);
    if (mode !== "enforce" || deadline === null) return false;
    if (!await lifecycleBaselineComplete(this.env.SECURITY_CONTROL, this.env.RELAY_ORIGIN)) {
      throw new RelayRequestError(503, "relay_lifecycle_baseline_unavailable");
    }
    if (now < deadline) {
      await this.schedule(now, deadline);
      return false;
    }
    this.suspensionGeneration++;
    this.closeSockets(this.ctx.getWebSockets(), "relay access expired");
    if (hasMovedSource(this.ctx.storage) || await sourceMoveRetired(this.env.SECURITY_CONTROL, accountId) ||
        await sourceFence(this.env.ACCOUNT_DB, accountId)) return true;
    const claimed = await claimLifecycleClosure(this.env.SECURITY_CONTROL, accountId, head, now);
    if ((claimed.status === "applied" || claimed.status === "unchanged") && claimed.head.state.closureAt !== null) {
      const deletedAt = await writeAccountDeletionForBackup(this.env.SECURITY_CONTROL, accountId, claimed.head.state.closureAt);
      this.queueDirectDeletionCleanup(accountId, deletedAt);
      this.ctx.waitUntil(reportSecurityAudit(this.env, configuration(this.env), now, "automatic_close", accountId));
    } else {
      await this.ctx.storage.setAlarm(Date.now() + 10_000);
    }
    return true;
  }

  // Keep membership, proofs and delivery ordered even when their admission limits differ.
  private serialize<T>(work: () => Promise<T> | T): Promise<T> {
    const result = this.tail.then(work);
    this.tail = result.then(() => undefined, () => undefined);
    return result;
  }

  private serializeRequest<T>(work: () => Promise<T>): Promise<T | Response> {
    if (this.pendingRequests >= maxRouterRequests) return Promise.resolve(error(503, "account_busy"));
    this.pendingRequests++;
    return this.serialize(work).finally(() => { this.pendingRequests--; });
  }

  private queueStorage(
    endpoint: Endpoint, restoreGeneration: string | null, work: (guard: StorageGuard) => Promise<Response | (() => Response)>,
  ): Response | StorageResponse {
    if (this.storagePending >= maxStorageRequests) return error(503, "account_storage_busy");
    this.storagePending++;
    const generation = this.suspensionGeneration;
    const deadline = Date.now() + storageRequestTimeout;
    const guard = () => {
      if (Date.now() >= deadline) throw new RelayRequestError(503, "account_storage_timeout");
      const current = this.endpoint(endpoint.id);
      if (!current?.relay_enabled || current.revision !== endpoint.revision || this.endpointSuppressionPending(endpoint.id) ||
          generation !== this.suspensionGeneration || !this.usable(this.state(), Date.now())) {
        throw new RelayRequestError(401, "endpoint_unauthorized");
      }
    };
    const result = this.storageTail.then(async () => {
      try {
        if (!await restoreGenerationIsReady(this.leaseStore(), restoreGeneration)) {
          return error(503, "relay_restore_unavailable");
        }
        guard();
        const response = await work(guard);
        if (!await restoreGenerationIsReady(this.leaseStore(), restoreGeneration)) {
          return error(503, "relay_restore_unavailable");
        }
        guard();
        return typeof response === "function" ? response() : response;
      } catch (cause) {
        if (cause instanceof RelayRequestError) return error(cause.status, cause.code);
        if (backupMutationDeferred(cause)) {
          this.ctx.waitUntil(reportOperationalSignal(this.env, configuration(this.env), Date.now(), "backup_write_deferred"));
          return error(503, "relay_backup_write_deferred");
        }
        if (cause instanceof Error && cause.message.includes("relay_write_lease_required")) {
          return error(409, "relay_write_lease_required");
        }
        throw cause;
      }
    }).finally(() => { this.storagePending--; });
    this.storageTail = result.then(() => undefined, () => undefined);

    // D1 and R2 cannot cancel dispatched mutations. Keep their queue slots until they settle.
    this.ctx.waitUntil(this.storageTail);
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<Response>((resolve) => {
      timer = setTimeout(() => resolve(error(503, "account_storage_timeout")), storageRequestTimeout);
    });
    return { response: Promise.race([result, timeout]).finally(() => clearTimeout(timer)) };
  }

  private async drainStorage(): Promise<boolean> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<false>(resolve => { timer = setTimeout(() => resolve(false), storageRequestTimeout); });
    return Promise.race([this.storageTail.then(() => true), timeout]).finally(() => clearTimeout(timer));
  }

  private leaseStore() {
    return { db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL };
  }

  private leaseScope(anchor: string, origin: string, accountId: string): WriteLeaseScope {
    const projected = this.routingProjection();
    const local = this.ctx.storage.kv.get<WriteLeaseAdoptionPin>(writeLeaseAdoptionKey);
    const location = this.expectedRoutingLocation() ?? (projected ? {
      digest: projected.location_digest, sequence: projected.location_sequence,
    } : local && { digest: local.locationDigest, sequence: local.locationSequence });
    return { anchor, origin, accountId, location };
  }

  private async leaseGate(scope: WriteLeaseScope, allowInstallRepair = false): Promise<WriteLeaseGate> {
    const gate = await writeLeaseGate(this.leaseStore(), scope, allowInstallRepair);
    const local = this.ctx.storage.kv.get<WriteLeaseAdoptionPin>(writeLeaseAdoptionKey);
    if (gate === false && local === undefined) {
      // A moved location may install sealed storage before adoption, but once
      // lease enforcement is enabled it cannot acquire writable routing first.
      const activated = this.activationScope();
      return activated && (activated.inboxGeneration || writeLeaseControlsAvailable(this.env)) ? null : false;
    }
    if (!gate || !local || local.challenge !== gate.adoption_challenge ||
        local.locationDigest !== gate.location_digest || local.locationSequence !== gate.location_sequence) return null;
    return gate;
  }

  private async leaseMutationGate(scope: WriteLeaseScope, allowInstallRepair = false): Promise<WriteLeaseGate> {
    const lease = await this.leaseGate(scope, allowInstallRepair);
    if (lease && await sourceMoveBlocksWrites(this.env.SECURITY_CONTROL, scope.accountId, scope.anchor, lease.location_digest)) {
      return null;
    }
    return lease;
  }

  private async sourceExportAvailable(scope: WriteLeaseScope): Promise<boolean> {
    const lease = await this.leaseGate(scope);
    if (lease === false) return true;
    if (!lease) return false;
    const fence = await sourceFence(this.env.ACCOUNT_DB, scope.accountId);
    return !!fence && fence.account_anchor === scope.anchor && fence.location_digest === lease.location_digest &&
      await sourceMoveWriteFenceMatches(this.env.SECURITY_CONTROL, scope.accountId, fence);
  }

  private assertWriteLease(gate: WriteLeaseGate): void {
    if (gate === false) return;
    if (!gate || !this.sql.exec<{ valid: number }>(
      "SELECT COALESCE(unixepoch('subsec') * 1000 < ?, 0) AS valid", gate.expires_at,
    ).one().valid) throw new RelayRequestError(409, "relay_write_lease_required");
  }

  private lifecycleProofDeadline(proofExpiresAt: number, lease: WriteLeaseGate): number {
    return lease === false ? proofExpiresAt : Math.min(proofExpiresAt, lease?.expires_at ?? 0);
  }

  private state(): State {
    return this.sql.exec<State>(
      "SELECT anchor, suspended, last_contact, grace_deadline FROM account_state WHERE singleton = 1",
    ).one();
  }

  private endpoint(id: string): Endpoint | undefined {
    return this.sql.exec<Endpoint>("SELECT id, signing_key, kind, relay_enabled, revision FROM endpoints WHERE id = ?", id).toArray()[0];
  }

  private founderKey(): string | undefined {
    return this.sql.exec<{ signing_key: string }>(
      "SELECT signing_key FROM endpoints JOIN account_approver ON endpoints.id = account_approver.endpoint_id",
    ).toArray()[0]?.signing_key;
  }

  private routingTombstoned(id: string): boolean {
    return this.sql.exec("SELECT 1 FROM canonical_routing_tombstones WHERE endpoint_id = ?", id).toArray().length > 0;
  }

  private endpointSuppressionPending(id: string): boolean {
    return this.sql.exec("SELECT 1 FROM pending_endpoint_suppressions WHERE endpoint_id = ?", id).toArray().length > 0;
  }

  private routingProjection(): RoutingProjection | undefined {
    return this.sql.exec<RoutingProjection>(
      "SELECT location_digest, location_sequence, sequence, digest FROM canonical_routing_checkpoint WHERE singleton = 1",
    ).toArray()[0];
  }

  private usable(state: State, now: number): boolean {
    return !state.suspended &&
      (state.grace_deadline === null || now < state.grace_deadline) &&
      (state.last_contact === null || now < state.last_contact + inactivity);
  }

  private endpointPurposeUsable(state: State, purpose: EndpointPurpose, now: number): boolean {
    if (isWriteLeaseAction(purpose) && !writeLeaseControlsAvailable(this.env)) return false;
    if (purpose === "connect" && this.activationScope()?.inboxGeneration) return false;
    if (hasMovedSource(this.ctx.storage)) return isForwardingPurpose(purpose) && !!state.anchor && !state.suspended;
    return this.usable(state, now);
  }

  private endpointPurposeAllowed(endpoint: Endpoint, purpose: EndpointPurpose): boolean {
    if (endpoint.relay_enabled || purpose === "relay-setting") return true;
    if (purpose === "canonical-route-removals" && this.activationScope() && endpoint.signing_key === this.founderKey()) {
      return true;
    }
    if (isWriteLeaseAction(purpose) && this.activationScope() && endpoint.signing_key === this.founderKey()) return true;
    // Disabled servers retain their account membership. A disabled ordinary client was revoked;
    // a moved account's founder can be present before its first destination route approval.
    return isForwardingPurpose(purpose) && (endpoint.kind === "server" || endpoint.signing_key === this.founderKey());
  }

  private movePartition(accountId: string) {
    return this.env.ACCOUNT_ROUTER.getByName(privateMovePartition(accountId));
  }

  moveSourceOptions(accountId: string, binding: SourceMoveBinding): Promise<Response> {
    return this.serializeRequest(async () => {
      if (hasMovedSource(this.ctx.storage) || await sourceMoveRetired(this.env.SECURITY_CONTROL, accountId)) {
        return error(409, "move_source_committed");
      }
      const now = Date.now();
      const state = this.state();
      if (!state.anchor || !this.usable(state, now)) return error(409, "move_source_unavailable");
      const lease = await this.leaseMutationGate(this.leaseScope(state.anchor, this.env.RELAY_ORIGIN, accountId));
      if (lease === null || (lease && lease.location_digest !== binding.previous)) return error(409, "move_source_unavailable");
      if (await sourceFence(this.env.ACCOUNT_DB, accountId)) return error(409, "move_source_fenced");
      if (lease && await sourceMoveWriteRequestAborted(this.env.SECURITY_CONTROL, accountId, binding.requestId)) {
        return error(409, "move_source_aborted");
      }
      if (await sourceMoveAborted(this.env.ACCOUNT_DB, accountId, binding.requestId)) return error(409, "move_source_aborted");
      const current = this.ctx.storage.kv.get<SourceMoveState>(sourceMoveStepUp);
      const pending = current && now < current.expiresAt
        ? current : { ...binding, challenge: randomToken(), expiresAt: now + challengeLifetime };
      if (!sourceMoveMatches(binding, pending)) return error(409, "move_source_confirmation_pending");
      const publicKey = await sourceMovePasskeyOptions(this.env, pending.challenge, pending.expiresAt - now);
      if (pending !== current) this.ctx.storage.kv.put(sourceMoveStepUp, pending);
      return json({ publicKey, expiresAt: pending.expiresAt });
    });
  }

  moveSourceFinish(accountId: string, payload: Uint8Array<ArrayBuffer>): Promise<Response> {
    return this.serializeRequest(async () => {
      if (hasMovedSource(this.ctx.storage) || await sourceMoveRetired(this.env.SECURITY_CONTROL, accountId)) {
        return error(409, "move_source_committed");
      }
      const { anchor } = this.state();
      if (!anchor) return error(401, "move_source_authorization_invalid");
      const lease = await this.leaseGate(this.leaseScope(anchor, this.env.RELAY_ORIGIN, accountId));
      if (lease === null) return error(409, "move_source_unavailable");
      const body = parseObject(payload);
      const finishDigest = await sha256(payload);
      const existing = await sourceFence(this.env.ACCOUNT_DB, accountId);
      if (existing) {
        if (existing.finish_digest !== finishDigest || (lease && (existing.account_anchor !== anchor ||
            existing.location_digest !== lease.location_digest))) return error(409, "move_source_fenced");
        if (lease && !await persistSourceMoveWriteFence(this.env.SECURITY_CONTROL, accountId, existing)) {
          return error(409, "source_move_write_fence_conflict");
        }
        return json(await sourceFenceResponse(this.env.SECURITY_CONTROL, accountId, existing));
      }
      if (this.ctx.storage.kv.get<RoutingRemovalPage>(pendingRoutingRemovalPage)) {
        return error(409, "canonical_routing_projection_pending");
      }
      if (lease && await sourceMoveBlocksWrites(this.env.SECURITY_CONTROL, accountId, anchor, lease.location_digest)) {
        return error(409, "move_source_fenced");
      }
      const pending = this.ctx.storage.kv.get<SourceMoveState>(sourceMoveStepUp);
      const founderKey = this.founderKey();
      if (!pending || Date.now() >= pending.expiresAt || !founderKey || !this.usable(this.state(), Date.now())) {
        return error(401, "move_source_authorization_invalid");
      }
      if (lease && pending.previous !== lease.location_digest) return error(409, "move_source_unavailable");
      if (lease && await sourceMoveWriteRequestAborted(this.env.SECURITY_CONTROL, accountId, pending.requestId)) {
        return error(409, "move_source_aborted");
      }
      const scope = { account: anchor, founderKey, sourceAccountId: accountId, sourceOrigin: this.env.RELAY_ORIGIN,
        inboxGeneration: this.activationScope()?.inboxGeneration };
      const proof = await verifySourceMove(body, scope, pending);
      const checkpoint = this.routingProjection();
      if (!proof || this.routingTombstoned(proof.issuerEndpointId) ||
          (checkpoint ? (checkpoint.location_digest !== pending.previous || checkpoint.location_sequence !== proof.locationSequence ||
            checkpoint.sequence !== proof.membershipSequence || checkpoint.digest !== proof.membershipHead) :
            proof.membershipSequence !== 0)) {
        return error(401, "move_source_authorization_invalid");
      }
      const asserted = await sourceMovePasskeyProof(this.env, accountId, pending.challenge, body.credential);
      if (!asserted || !await verifyDestinationPin(proof)) return error(401, "move_source_authorization_invalid");
      const signingKey = await sourceMoveSigningKey(this.env.SECURITY_CONTROL, scope.sourceOrigin);

      // No new storage action can enter while this request holds the account's serialize turn.
      // The tail tracks the actual D1/R2 operation even after that request's HTTP deadline.
      if (!await this.drainStorage()) return error(503, "move_source_storage_busy");
      if (await verifiedCurrentState(this.env.ACCOUNT_DB, this.env.SECURITY_CONTROL, accountId) === undefined) {
        return error(409, "account_state_witness_conflict");
      }
      if (Date.now() >= proof.expiresAt) return error(401, "move_source_authorization_invalid");
      if (!checkpoint) {
        this.sql.exec("INSERT INTO canonical_routing_checkpoint VALUES (1, ?, ?, ?, ?)",
          pending.previous, proof.locationSequence, proof.membershipSequence, proof.membershipHead);
      }
      const saved = await commitSourceFence(this.env.ACCOUNT_DB, scope, pending, proof, {
        id: asserted.passkey.credential_id, before: asserted.passkey.counter, after: asserted.newCounter,
      }, finishDigest, signingKey);
      if (!saved) return error(409, "move_source_conflict");
      this.ctx.storage.kv.delete(sourceMoveStepUp);
      if (lease && !await persistSourceMoveWriteFence(this.env.SECURITY_CONTROL, accountId, saved)) {
        return error(409, "source_move_write_fence_conflict");
      }
      return json(await sourceFenceResponse(this.env.SECURITY_CONTROL, accountId, saved), 201);
    });
  }

  moveSourceAbort(accountId: string, payload: Uint8Array<ArrayBuffer>): Promise<Response> {
    return this.serializeRequest(async () => {
      if (hasMovedSource(this.ctx.storage) || await sourceMoveRetired(this.env.SECURITY_CONTROL, accountId)) {
        return error(409, "move_source_committed");
      }
      const { anchor } = this.state();
      const founderKey = this.founderKey();
      if (!anchor || !founderKey) return error(401, "move_source_abort_invalid");
      const binding = await verifySourceAbort(parseObject(payload), {
        account: anchor, founderKey, sourceAccountId: accountId, sourceOrigin: this.env.RELAY_ORIGIN,
      });
      if (!binding) return error(401, "move_source_abort_invalid");
      const lease = await this.leaseGate(this.leaseScope(anchor, this.env.RELAY_ORIGIN, accountId));
      if (lease === null) return error(409, "move_source_unavailable");
      const fence = await sourceFence(this.env.ACCOUNT_DB, accountId);
      if (fence && (binding.requestId !== fence.request_id || binding.ticketDigest !== fence.ticket_digest ||
          binding.previous !== fence.location_digest)) return error(409, "move_source_fence_conflict");
      if (lease && (binding.previous !== lease.location_digest ||
          !await abortSourceMoveWriteFence(this.env.SECURITY_CONTROL, accountId, anchor, binding))) {
        return error(409, "source_move_write_fence_conflict");
      }
      await abortSourceFence(this.env.ACCOUNT_DB, accountId, binding);
      const pending = this.ctx.storage.kv.get<SourceMoveState>(sourceMoveStepUp);
      if (pending && sourceMoveMatches(binding, pending)) this.ctx.storage.kv.delete(sourceMoveStepUp);
      const removal = this.ctx.storage.kv.get<RoutingRemovalPage>(pendingRoutingRemovalPage);
      if (removal && this.routingRemovalPageCanResume(removal, this.state())) await this.scheduleRoutingRemovalRetry();
      return json({ requestId: binding.requestId, aborted: true });
    });
  }

  reserveMove(request: MoveRequest): Promise<Response> {
    return this.serializeRequest(async () => {
      const { destinationAccountId: accountId, destinationOrigin } = request;
      if (destinationOrigin !== this.env.RELAY_ORIGIN || !this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId))) {
        return error(400, "invalid_move_reservation");
      }
      const state = this.state();
      if (!this.usable(state, Date.now()) || state.anchor !== null ||
          this.sql.exec("SELECT id FROM endpoints LIMIT 1").toArray().length > 0) {
        return error(409, "move_destination_unavailable");
      }
      // A restore can leave the router and account database at different points in time.
      if (!await vacantMoveStorage(this.env.ACCOUNT_DB, accountId)) return error(409, "move_destination_unavailable");
      return this.movePartition(accountId).issuePrivateMove(request);
    });
  }

  issuePrivateMove(request: MoveRequest): Promise<Response> {
    if (request.destinationOrigin !== this.env.RELAY_ORIGIN ||
        !this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(privateMovePartition(request.destinationAccountId)))) {
      return Promise.resolve(error(400, "invalid_move_reservation"));
    }
    return this.serializeRequest(async () => {
      await registerMoveBackupPartition(this.env.ACCOUNT_DB, request.destinationAccountId);
      return issueMoveReservation(this.ctx.storage, this.env.SECURITY_CONTROL, request);
    });
  }

  hasPrivateMove(accountId: string): boolean {
    if (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(privateMovePartition(accountId)))) {
      throw new RelayRequestError(400, "invalid_move_reservation");
    }
    return hasMoveReservation(this.ctx.storage, Date.now());
  }

  stageDestinationMove(accountId: string, purpose: StagePurpose, payload: Uint8Array<ArrayBuffer>): Promise<Response> {
    if (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId))) {
      return Promise.resolve(error(400, "invalid_move_reservation"));
    }
    return this.serializeRequest(async () => {
      const state = this.state();
      const activation = purpose === "activate" || purpose === "activate-options";
      if ((state.anchor !== null && (!activation || !this.activationScope())) ||
          (purpose !== "abort" && !this.usable(state, Date.now()))) {
        return error(409, "move_destination_unavailable");
      }
      if (purpose === "activate") {
        const proof = await this.movePartition(accountId).verifyPrivateMoveActivation(accountId, payload);
        if (proof instanceof Response) return proof;
        return this.mountMovedLocation(proof, accountId);
      }
      return this.movePartition(accountId).stagePrivateMove(accountId, purpose, payload);
    });
  }

  private activationScope(): ActivationScope | undefined {
    return this.ctx.storage.kv.get<ActivationScope>(activatedMoveKey);
  }

  recoveryContinuation(accountId: string, payload: Uint8Array<ArrayBuffer>): Promise<Response> {
    if (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(accountId))) {
      return Promise.resolve(error(400, "move_recovery_continuation_invalid"));
    }
    return this.serializeRequest(async () => {
      const body = parseObject(payload);
      const { previous } = body;
      if (Object.keys(body).length !== 1 || !endpointId(previous)) return error(400, "move_recovery_continuation_invalid");
      const scope = this.activationScope();
      if (!scope?.inboxGeneration || scope.destinationAccountId !== accountId ||
          !this.usable(this.state(), Date.now()) || !await movedLocationReady(this.env.ACCOUNT_DB, scope)) {
        return error(409, "move_recovery_continuation_unavailable");
      }
      const receipts = readActivationReceipt(this.ctx.storage, scope.commitDigest);
      const commit = receipts && await this.movePartition(accountId).privateRecoveryCommit(accountId, scope.commitDigest, previous);
      return receipts && commit ? json({ commit, ...receipts }) : error(409, "move_recovery_continuation_unavailable");
    });
  }

  privateRecoveryCommit(accountId: string, commitDigest: string, previous: string) {
    if (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(privateMovePartition(accountId)))) {
      return Promise.resolve(undefined);
    }
    return this.serializeRequest(() => readRecoveryCommit(this.ctx.storage, commitDigest, previous));
  }

  projectMovedRouting(accountId: string, payload: Uint8Array<ArrayBuffer>): Promise<Response> {
    return this.serializeRequest(async () => {
      const scope = this.activationScope();
      if (!scope || scope.destinationAccountId !== accountId || !this.usable(this.state(), Date.now()) ||
          hasMovedSource(this.ctx.storage) || await sourceMoveRetired(this.env.SECURITY_CONTROL, accountId) ||
          !await movedLocationReady(this.env.ACCOUNT_DB, scope)) {
        return error(409, "move_destination_unavailable");
      }
      return this.projectRoutingRemovals(parseObject(payload), scope.account, scope.destinationOrigin, accountId);
    });
  }

  private async activatedLocationAvailable(): Promise<boolean> {
    const prepared = this.activationScope();
    return !prepared || movedLocationReady(this.env.ACCOUNT_DB, prepared);
  }

  private expectedRoutingLocation() {
    const activated = this.activationScope();
    return activated && { digest: activated.locationDigest, sequence: activated.locationSequence };
  }

  private async mountMovedLocation(proof: VerifiedActivation, accountId: string): Promise<Response> {
    const { account, commitDigest, destinationAccountId, destinationOrigin, expiresAt, founderKey, inboxGeneration,
      locationDigest, locationSequence, membershipHead, membershipSequence, snapshotDigest, tombstones } = proof;
    const now = Date.now();
    if (destinationAccountId !== accountId || destinationOrigin !== this.env.RELAY_ORIGIN || expiresAt <= now) {
      return error(401, "move_activation_proof_invalid");
    }
    const mounted = this.activationScope();
    if (mounted) {
      if (mounted.commitDigest !== commitDigest || mounted.locationDigest !== locationDigest ||
          mounted.snapshotDigest !== snapshotDigest || mounted.inboxGeneration !== inboxGeneration) {
        return error(409, "move_destination_unavailable");
      }
    } else {
      const founder = await sha256(fromBase64Url(founderKey));
      const scope: ActivationScope = { ...proof };
      await this.transitionLifecycle(accountId, {
        kind: "activate", anchor: account, move: { role: "destination", generation: commitDigest, forwardingExpiresAt: null },
      }, now, expiresAt);
      await this.ctx.storage.setAlarm(now + inactivity);
      this.ctx.storage.transactionSync(() => {
        if (this.state().anchor !== null || this.sql.exec("SELECT 1 FROM endpoints LIMIT 1").toArray().length > 0) {
          throw new RelayRequestError(409, "move_destination_unavailable");
        }
        this.sql.exec("INSERT INTO endpoints(id, signing_key, kind, relay_enabled) VALUES (?, ?, 'client', 0)", founder, founderKey);
        this.sql.exec("INSERT INTO account_approver(singleton, endpoint_id) VALUES (1, ?)", founder);
        this.sql.exec("INSERT INTO canonical_routing_checkpoint VALUES (1, ?, ?, ?, ?)",
          locationDigest, locationSequence, membershipSequence, membershipHead);
        for (const id of tombstones) this.sql.exec("INSERT INTO canonical_routing_tombstones VALUES (?)", id);
        this.sql.exec("UPDATE account_state SET anchor = ?, last_contact = ? WHERE singleton = 1", account, now);
        // No client is reachable until D1 has unsealed the exact installed rows.
        putRouterBackupValue(this.ctx.storage, activatedMoveKey, scope);
      });
    }
    if (!await unsealMovedLocation(this.env.ACCOUNT_DB, proof)) return error(409, "move_installation_unavailable");
    const receipt = await activatedReceipt(this.ctx.storage, this.env.SECURITY_CONTROL, proof);
    return receipt ? json({ account, commitDigest, inboxGeneration, locationDigest, locationSequence, ...receipt })
      : error(503, "move_activation_receipt_unavailable");
  }

  verifyPrivateMoveActivation(accountId: string, payload: Uint8Array<ArrayBuffer>): Promise<VerifiedActivation | Response> {
    if (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(privateMovePartition(accountId)))) {
      return Promise.resolve(error(400, "invalid_move_reservation"));
    }
    return this.serializeRequest(() => readVerifiedMoveActivation(this.ctx.storage, this.env.ACCOUNT_DB, parseObject(payload),
      writeLeaseControlsAvailable(this.env)));
  }

  stagePrivateMove(accountId: string, purpose: StagePurpose, payload: Uint8Array<ArrayBuffer>): Promise<Response> {
    if (!this.ctx.id.equals(this.env.ACCOUNT_ROUTER.idFromName(privateMovePartition(accountId)))) {
      return Promise.resolve(error(400, "invalid_move_reservation"));
    }
    return this.serializeRequest(() =>
      stageMove(this.ctx.storage, this.env.ACCOUNT_DB, this.env.SECURITY_CONTROL, this.env.RELAY_ORIGIN, accountId,
        purpose, parseObject(payload), writeLeaseControlsAvailable(this.env)));
  }

  private async challengeTag(
    actor: string, purpose: EndpointPurpose, prefix: Uint8Array, restoreGeneration: string | null,
  ): Promise<Uint8Array> {
    if (!this.challengeKey) {
      let stored = await this.ctx.storage.get<Uint8Array<ArrayBuffer>>("endpoint-challenge-key");
      if (!stored) {
        stored = crypto.getRandomValues(new Uint8Array(32));
        await this.ctx.storage.put("endpoint-challenge-key", stored);
      }
      this.challengeKey = await crypto.subtle.importKey("raw", stored, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
    }
    const fields = ["myterm-relay-challenge-v1", this.env.RELAY_ORIGIN, actor, purpose, base64Url(prefix)];
    if (restoreGeneration !== null) fields.push(restoreGeneration);
    const binding = utf8(fields.join("\n"));
    return new Uint8Array(await crypto.subtle.sign("HMAC", this.challengeKey, binding)).subarray(0, 16);
  }

  private async signedChallengeExpiry(
    actor: string, purpose: EndpointPurpose, nonce: string, restoreGeneration: string | null,
  ): Promise<number | undefined> {
    const bytes = fromBase64Url(nonce);
    const expiry = Number(new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getBigUint64(0));
    if (!Number.isSafeInteger(expiry) || expiry <= Date.now()) return undefined;
    const tag = await this.challengeTag(actor, purpose, bytes.subarray(0, 16), restoreGeneration);
    let difference = 0;
    for (let index = 0; index < tag.length; index++) difference |= tag[index]! ^ bytes[index + 16]!;
    return difference === 0 ? expiry : undefined;
  }

  challenge(actor: string, purpose: EndpointPurpose, initialAccount: boolean, restoreGeneration: string | null): Promise<Response> {
    return this.serializeRequest(async () => {
      if (!await restoreGenerationIsReady(this.leaseStore(), restoreGeneration)) return error(503, "relay_restore_unavailable");
      const accountName = this.ctx.id.name;
      if (accountName && !await this.liveLifecycle(accountName, purpose === "genesis")) return error(401, "endpoint_unauthorized");
      const now = Date.now();
      const state = this.state();
      if (!this.endpointPurposeUsable(state, purpose, now) || this.routingTombstoned(actor) || !await this.activatedLocationAvailable() ||
          ((purpose === "admit" || purpose === "revoke") && this.activationScope())) return error(401, "endpoint_unauthorized");
      const existing = this.endpoint(actor);
      if (purpose === "genesis") {
        if (!initialAccount || state.anchor !== null) return error(409, "account_initialized");
      } else if (purpose === "approval-applicant") {
        if (!initialAccount || !state.anchor) return error(401, "endpoint_unauthorized");
      } else if (purpose === "canonical-route-check" || purpose === "canonical-route-admit") {
        if (!state.anchor) return error(401, "endpoint_unauthorized");
      } else if (!state.anchor || !existing || !this.endpointPurposeAllowed(existing, purpose)) {
        return error(401, "endpoint_unauthorized");
      }
      const accountId = this.ctx.id.name;
      if (!accountId || ((initialAccount || existing) &&
          (await accountDeletion(this.env.SECURITY_CONTROL, accountId) || await this.revokedEndpoint(accountId, actor)))) {
        return error(401, "endpoint_unauthorized");
      }
      const expiresAt = now + challengeLifetime;
      // Issuing a challenge does not reserve capacity under an endpoint's identity.
      const nonce = crypto.getRandomValues(new Uint8Array(32));
      new DataView(nonce.buffer).setBigUint64(0, BigInt(expiresAt));
      nonce.set(await this.challengeTag(actor, purpose, nonce.subarray(0, 16), restoreGeneration), 16);
      return json({ nonce: base64Url(nonce), expiresAt, ...(purpose === "approval-applicant" ? { anchor: state.anchor } : {}) });
    });
  }

  async act(
    origin: string, accountId: string, purpose: EndpointPurpose, nonce: string, signature: string,
    payload: Uint8Array<ArrayBuffer>, initialAccount: boolean, restoreGeneration: string | null,
  ): Promise<Response> {
    const decision = await this.serializeRequest(async () => {
      if (!await restoreGenerationIsReady(this.leaseStore(), restoreGeneration)) return error(503, "relay_restore_unavailable");
      const body = parseObject(payload);
      const actor = body.endpointId;
      if (!endpointId(actor)) return error(400, "invalid_endpoint_id");
      if (!await this.liveLifecycle(accountId, purpose === "genesis")) return error(401, "endpoint_unauthorized");
      const state = this.state();
      if (!this.endpointPurposeUsable(state, purpose, Date.now()) || this.routingTombstoned(actor) || !await this.activatedLocationAvailable() ||
          ((purpose === "admit" || purpose === "revoke") && this.activationScope())) return error(401, "endpoint_unauthorized");

      const reservation = restoreGeneration === null ? this.sql.exec<Challenge>(
        "SELECT endpoint_id, purpose, expires_at FROM endpoint_challenges WHERE nonce = ?", nonce,
      ).toArray()[0] : undefined;
      const expiresAt = reservation
        ? (reservation.endpoint_id === actor && reservation.purpose === purpose ? reservation.expires_at : undefined)
        : await this.signedChallengeExpiry(actor, purpose, nonce, restoreGeneration);
      const alreadyUsed = this.sql.exec("SELECT nonce FROM used_endpoint_challenges WHERE nonce = ?", nonce).toArray().length > 0;
      if (!expiresAt || expiresAt <= Date.now() || (alreadyUsed && purpose !== "canonical-route-admit")) {
        return error(401, "endpoint_proof_invalid");
      }

      const endpoint = this.endpoint(actor);
      const anchor = purpose === "genesis" ? body.anchor : state.anchor;
      const canonicalRouting = purpose === "canonical-route-check" || purpose === "canonical-route-admit";
      const candidate = purpose === "approval-applicant";
      const key = purpose === "genesis" || canonicalRouting || candidate ? body.signingKey : endpoint?.signing_key;
      if (purpose === "genesis" && (!initialAccount || state.anchor !== null || !await validSigningKey(key, actor))) {
        return error(409, "account_initialized_or_proof_invalid");
      }
      if (!endpointId(anchor) || !canonicalBase64(key, 32) ||
          (candidate && !initialAccount) || ((canonicalRouting || candidate) && !await validSigningKey(key, actor)) ||
          !await verifyProof(origin, anchor, actor, purpose, nonce, payload, key, signature)) {
        return error(401, "endpoint_proof_invalid");
      }
      if (await accountDeletion(this.env.SECURITY_CONTROL, accountId) ||
          await this.revokedEndpoint(accountId, actor)) return error(401, "endpoint_unauthorized");
      if (!isForwardingPurpose(purpose) && await sourceMoveRetired(this.env.SECURITY_CONTROL, accountId)) {
        return error(401, "endpoint_unauthorized");
      }
      const leaseScope = this.leaseScope(anchor, origin, accountId);

      let canonicalRoute: VerifiedRoutingAuthorization | undefined;
      if (canonicalRouting) {
        const founderKey = this.founderKey();
        canonicalRoute = founderKey ? await verifyCanonicalRoute(body, {
          anchor, founderKey, origin, accountId, actor, routeKey: key, nonce, location: this.expectedRoutingLocation(),
        }) : undefined;
        if (!canonicalRoute) return error(401, "endpoint_proof_invalid");
      }

      if (purpose === "canonical-route-admit") {
        if (await sourceFence(this.env.ACCOUNT_DB, accountId)) return error(409, "move_source_fenced");
        const lease = await this.leaseMutationGate(leaseScope);
        const payloadDigest = await sha256(payload);
        if (!canonicalRoute || expiresAt <= Date.now() || !this.usable(state, Date.now())) return error(401, "endpoint_proof_invalid");
        return this.admitCanonicalRoute(accountId, canonicalRoute, key, { nonce, expiresAt, payloadDigest, signature, alreadyUsed }, lease);
      }

      const now = Date.now();
      if (expiresAt <= now || !this.endpointPurposeUsable(state, purpose, now)) return error(401, "endpoint_proof_invalid");
      this.ctx.storage.transactionSync(() => {
        this.sql.exec("DELETE FROM endpoint_challenges WHERE expires_at <= ? OR nonce = ?", now, nonce);
        this.sql.exec("DELETE FROM used_endpoint_challenges WHERE expires_at <= ?", now);
        this.sql.exec("DELETE FROM canonical_admission_receipts WHERE expires_at <= ?", now);
        if (!reservation) this.sql.exec("INSERT INTO used_endpoint_challenges VALUES (?, ?)", nonce, expiresAt);
      });

      if (purpose === "canonical-route-check") return json(canonicalRoute);
      if (purpose === "approval-applicant") {
        const lease = await this.approvalWriteLease(leaseScope, body);
        return this.ctx.storage.transactionSync(() => {
          this.assertWriteLease(lease);
          return approvalRendezvous(this.sql, { role: "applicant", id: actor }, body, now);
        });
      }

      if (purpose === "genesis") {
        if (await this.movePartition(accountId).hasPrivateMove(accountId)) {
          return error(409, "move_destination_reserved");
        }
        if (!await vacantMoveStorage(this.env.ACCOUNT_DB, accountId)) return error(409, "move_destination_unavailable");
        if (await this.leaseGate(leaseScope) !== false) return error(409, "relay_write_lease_required");
        const lifecycle = await this.transitionLifecycle(accountId, { kind: "activate", anchor }, now, expiresAt);
        await this.ctx.storage.setAlarm(lifecycle ? lifecycleDeadline(lifecycle) ?? now + inactivity : now + inactivity);
        this.ctx.storage.transactionSync(() => {
          this.sql.exec("INSERT INTO endpoints(id, signing_key, kind, relay_enabled) VALUES (?, ?, 'client', 1)", actor, key);
          this.sql.exec("INSERT INTO account_approver(singleton, endpoint_id) VALUES (1, ?)", actor);
          this.sql.exec("UPDATE account_state SET anchor = ?, last_contact = ? WHERE singleton = 1", anchor, now);
        });
        return json({ anchor, endpointId: actor }, 201);
      }

      if (!endpoint || !this.endpointPurposeAllowed(endpoint, purpose)) {
        return error(401, "endpoint_unauthorized");
      }
      if (purpose === "admit" || purpose === "revoke") {
        const approver = this.sql.exec<{ endpoint_id: string }>(
          "SELECT endpoint_id FROM account_approver WHERE singleton = 1",
        ).toArray()[0];
        if (approver?.endpoint_id !== actor) return error(403, "endpoint_approval_required");
      }

      if ((purpose === "admit" || purpose === "state-write" || purpose === "inbox-enqueue" || purpose === "inbox-list") &&
          await sourceFence(this.env.ACCOUNT_DB, accountId)) return error(409, "move_source_fenced");

      if (purpose === "inbox-enqueue" || purpose === "inbox-list" || purpose === "inbox-ack") {
        const generation = this.activationScope()?.inboxGeneration;
        if (body.inboxGeneration !== generation) return error(409, "inbox_generation_mismatch");
        if (generation && purpose === "inbox-enqueue" &&
            !await verifyRecoveryInboxFrame(body, anchor, generation, actor, endpoint.signing_key)) {
          return error(400, "invalid_pending_operation");
        }
      }
      const inbox = { db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL, accountId, actorId: actor, restoreGeneration };
      switch (purpose) {
        case "approval-approver": {
          const lease = await this.approvalWriteLease(leaseScope, body);
          return this.ctx.storage.transactionSync(() => {
            this.assertWriteLease(lease);
            return approvalRendezvous(this.sql, { role: "approver", id: actor, kind: endpoint.kind }, body, now);
          });
        }
        case "admit":
          return this.admit(accountId, body, await this.leaseMutationGate(leaseScope), expiresAt);
        case "revoke":
          return this.revoke(accountId, actor, body, restoreGeneration);
        case "canonical-route-removals": {
          const { endpointId: _, ...submission } = body;
          return this.projectRoutingRemovals(submission, anchor, origin, accountId, restoreGeneration);
        }
        case "connect":
          return this.createTicket(endpoint.id, now, restoreGeneration);
        case "relay-setting": {
          const lease = body.enabled === true ? await this.leaseMutationGate(leaseScope) : false;
          if (lease && await sourceFence(this.env.ACCOUNT_DB, accountId)) return error(409, "move_source_fenced");
          return this.relaySetting(endpoint, body, state, now, expiresAt, undefined, lease);
        }
        case "state-read":
          return this.queueStorage(endpoint, restoreGeneration, () => readState(this.env.ACCOUNT_DB, this.env.SECURITY_CONTROL, accountId));
        case "write-lease-adoption-options": {
          if (Object.keys(body).length !== 1) return error(400, "invalid_write_lease_adoption_options");
          const signingKey = await sourceMoveSigningKey(this.env.SECURITY_CONTROL, origin);
          return json({ origin, signingKey });
        }
        case "write-lease-adopt":
        case "write-lease-offer":
        case "write-lease-install": {
          const founderKey = this.founderKey();
          if (!founderKey) return error(401, "endpoint_unauthorized");
          const bound = { ...leaseScope, founderKey };
          if (purpose === "write-lease-adopt") {
            if (!await this.drainStorage()) return error(503, "account_storage_busy");
            return adoptWriteLeases(this.leaseStore(), bound, body, (pin, alreadyPublished) => {
              const existing = this.ctx.storage.kv.get<WriteLeaseAdoptionPin>(writeLeaseAdoptionKey);
              if (existing) return existing.challenge === pin.challenge && existing.locationDigest === pin.locationDigest &&
                existing.locationSequence === pin.locationSequence;
              if (alreadyPublished) return false;
              putRouterBackupValue(this.ctx.storage, writeLeaseAdoptionKey, pin);
              return true;
            });
          }
          if (!await this.leaseMutationGate(bound, purpose === "write-lease-install")) return error(409, "relay_write_lease_required");
          if (purpose === "write-lease-install") return installWriteLease(this.leaseStore(), bound, body);
          if (Object.keys(body).length !== 1) return error(400, "invalid_write_lease_offer_request");
          return offerWriteLease(this.leaseStore(), bound);
        }
        case "move-forwarding-read": {
          if (lifecycleMode(this.env) === "enforce") {
            const retirement = await sourceMoveLifecycleEvidence(this.env.SECURITY_CONTROL, accountId);
            if (!retirement || retirement.forwardingExpiresAt === null) return error(503, "relay_forwarding_evidence_unavailable");
            if (Date.now() >= retirement.forwardingExpiresAt) return error(410, "move_forwarding_expired");
          }
          return readForwarding(this.ctx.storage, body);
        }
        case "move-forwarding-write": {
          const lease = await this.leaseGate(leaseScope);
          const lifetime = moveForwardingLifetime(this.env.RELAY_MOVE_FORWARDING_SECONDS);
          if (lifetime === undefined) return error(503, "move_forwarding_configuration_invalid");
          const closeRouting = () => {
            this.sql.exec("DELETE FROM connect_tickets");
            this.closeSockets(this.ctx.getWebSockets(), "account moved");
          };
          let response: Response;
          if ("stop" in body) {
            if (!lease) return error(409, "move_source_lease_not_exhausted");
            if (!await this.drainStorage()) return error(503, "account_storage_busy");
            response = await writeRecoveryForwarding(this.ctx.storage, this.env.ACCOUNT_DB, this.env.SECURITY_CONTROL, lease, body, lifetime, closeRouting);
          } else {
            const fence = await sourceFence(this.env.ACCOUNT_DB, accountId);
            if (!fence || fence.account_anchor !== anchor || fence.source_origin !== origin ||
                lease === null || (lease && lease.location_digest !== fence.location_digest)) return error(409, "move_source_not_frozen");
            response = await writeForwarding(this.ctx.storage, this.env.SECURITY_CONTROL, accountId, fence, body, lifetime,
              this.activationScope()?.inboxGeneration, !!lease, closeRouting);
          }
          if (response.ok) {
            if (lifecycleMode(this.env)) {
              const evidence = await sourceMoveLifecycleEvidence(this.env.SECURITY_CONTROL, accountId);
              if (!evidence) return error(503, "relay_lifecycle_move_unavailable");
              await this.transitionLifecycle(accountId, {
                kind: "source-move", move: { role: "source", generation: evidence.generation, forwardingExpiresAt: evidence.forwardingExpiresAt },
              }, Date.now());
            }
            const expiresAt = scheduleForwardingCleanup(this.ctx.storage, Date.now());
            if (expiresAt !== null) await this.ctx.storage.setAlarm(expiresAt);
          }
          return response;
        }
        case "move-source-storage":
          if (!await this.sourceExportAvailable(leaseScope)) return error(409, "move_source_storage_unavailable");
          return this.queueStorage(endpoint, restoreGeneration, (guard) => sourceMoveStorage(this.env.ACCOUNT_DB, this.env.SECURITY_CONTROL, accountId, actor, body, guard,
            (fence, after) => this.sourceRoutingPage(fence, after)));
        case "move-source-manifest":
          if (!await this.sourceExportAvailable(leaseScope)) return error(409, "move_source_storage_unavailable");
          return sourceMoveManifest(this.env.ACCOUNT_DB, this.env.SECURITY_CONTROL, { account: anchor, accountId, actor, origin }, body,
            fence => this.sourceRoutingCount(fence), () => this.usable(this.state(), Date.now()) && !!this.endpoint(actor)?.relay_enabled);
        case "state-write": {
          const lease = await this.leaseMutationGate(leaseScope);
          if (lease === null) return error(409, "relay_write_lease_required");
          return this.queueStorage(endpoint, restoreGeneration, (guard) =>
            writeState(this.env.ACCOUNT_DB, this.env.SECURITY_CONTROL, accountId, body, guard, lease, restoreGeneration));
        }
        case "inbox-enqueue": {
          const lease = await this.leaseMutationGate(leaseScope);
          if (lease === null) return error(409, "relay_write_lease_required");
          return this.queueStorage(endpoint, restoreGeneration, (guard) => enqueueOperation({ ...inbox, lease }, body, Date.now(), (id) => {
            const target = this.endpoint(id);
            return target?.kind === "server" && !!target.relay_enabled && !this.endpointSuppressionPending(id);
          }, (id) => {
            const issuer = this.endpoint(id);
            return issuer?.kind === "client" && !issuer.relay_enabled;
          }, guard));
        }
        case "inbox-list":
          if (endpoint.kind !== "server") return error(403, "enrolled_server_required");
          if (await this.leaseMutationGate(leaseScope) === null) return error(409, "relay_write_lease_required");
          return this.queueStorage(endpoint, restoreGeneration, (guard) =>
            listOperations(inbox, body, Date.now(),
              (id) => !!this.endpoint(id)?.relay_enabled && !this.endpointSuppressionPending(id), guard));
        case "inbox-ack": {
          if (endpoint.kind !== "server") return error(403, "enrolled_server_required");
          const lease = await this.leaseMutationGate(leaseScope);
          const fenced = await sourceFence(this.env.ACCOUNT_DB, accountId) !== null;
          if (fenced && lease === false) return error(409, "move_source_fenced");
          return this.queueStorage(endpoint, restoreGeneration, (guard) =>
            acknowledgeOperation({ ...inbox, lease: lease ?? undefined }, body, guard, lease !== null && !fenced));
        }
      }
    }).catch(cause => {
      if (cause instanceof RelayRequestError) return error(cause.status, cause.code);
      throw cause;
    });
    return decision instanceof Response ? decision : decision.response;
  }

  private sourceRoutingCheckpoint(fence: SourceFence) {
    const projection = this.routingProjection();
    if (projection && projection.location_digest === fence.location_digest &&
        projection.sequence === fence.membership_sequence && projection.digest === fence.membership_head) return projection;
  }

  private sourceRoutingCount(fence: SourceFence): number | undefined {
    if (!this.sourceRoutingCheckpoint(fence)) return undefined;
    return this.sql.exec<{ count: number }>(`SELECT COUNT(*) AS count FROM endpoints
      WHERE NOT EXISTS(SELECT 1 FROM canonical_routing_tombstones WHERE endpoint_id = endpoints.id)`).one().count;
  }

  private sourceRoutingPage(fence: SourceFence, after?: string): Response {
    if (after !== undefined && !endpointId(after)) return error(400, "invalid_source_move_storage_cursor");
    const projection = this.sourceRoutingCheckpoint(fence);
    if (!projection) return error(409, "source_move_routing_checkpoint_mismatch");
    const limit = 64;
    const entries = this.sql.exec<{ id: string; kind: "client" | "server" | null; relay_enabled: number | null;
      revision: number | null; signing_key: string | null; tombstone: number }>(
      `WITH identities AS (SELECT id FROM endpoints UNION SELECT endpoint_id AS id FROM canonical_routing_tombstones)
       SELECT i.id, e.kind, e.relay_enabled, e.revision, e.signing_key, (t.endpoint_id IS NOT NULL) AS tombstone
       FROM identities i LEFT JOIN endpoints e ON e.id = i.id
       LEFT JOIN canonical_routing_tombstones t ON t.endpoint_id = i.id
       WHERE i.id > ? ORDER BY i.id LIMIT ?`, after ?? "", limit + 1,
    ).toArray();
    const page = entries.slice(0, limit);
    const records = page.flatMap(entry => !entry.tombstone && entry.kind && entry.signing_key && entry.revision !== null
      ? [{ endpointId: entry.id, kind: entry.kind, relayEnabled: !!entry.relay_enabled, revision: entry.revision, signingKey: entry.signing_key }]
      : []);
    return json({ checkpoint: { locationDigest: projection.location_digest, locationSequence: projection.location_sequence,
      membershipDigest: projection.digest, membershipSequence: projection.sequence }, records,
      tombstones: page.filter(entry => entry.tombstone).map(entry => entry.id), version: 1,
      next: entries.length > limit ? page.at(-1)?.id ?? null : null });
  }

  private async approvalWriteLease(scope: WriteLeaseScope, body: Record<string, unknown>): Promise<WriteLeaseGate> {
    if (body.operation === "inspect" || body.operation === "receive") return false;
    const lease = await this.leaseMutationGate(scope);
    if (lease && await sourceFence(this.env.ACCOUNT_DB, scope.accountId)) throw new RelayRequestError(409, "move_source_fenced");
    return lease;
  }

  private async admit(accountId: string, body: Record<string, unknown>, lease: WriteLeaseGate, expiresAt: number): Promise<Response> {
    const id = body.targetEndpointId;
    const key = body.signingKey;
    const kind = body.kind;
    const enabled = body.relayEnabled;
    if (!endpointId(id) || !canonicalBase64(key, 32) || !await validSigningKey(key, id) ||
        (kind !== "client" && kind !== "server") || typeof enabled !== "boolean" || (kind === "client" && !enabled)) {
      return error(400, "invalid_admission");
    }
    if (this.routingTombstoned(id) || await this.revokedEndpoint(accountId, id)) return error(409, "endpoint_revoked");
    const existing = this.endpoint(id);
    if (existing) {
      if (existing.kind === "client" && !existing.relay_enabled) return error(409, "endpoint_revoked");
      if (existing.kind !== kind || existing.signing_key !== key) return error(409, "endpoint_already_admitted");
      return json({ endpointId: id });
    }
    this.assertWriteLease(lease);
    if (kind === "server" && await this.publishServerAdmission(accountId, id, key, enabled, lease, expiresAt)) {
      return json({ endpointId: id }, 201);
    }
    if (Date.now() >= expiresAt) return error(401, "endpoint_proof_invalid");
    this.ctx.storage.transactionSync(() => {
      this.assertWriteLease(lease);
      this.sql.exec(
        "INSERT INTO endpoints(id, signing_key, kind, relay_enabled) VALUES (?, ?, ?, ?)", id, key, kind, Number(enabled),
      );
    });
    return json({ endpointId: id }, 201);
  }

  private async publishServerAdmission(accountId: string, id: string, key: string, enabled: boolean,
    lease: WriteLeaseGate, expiresAt: number): Promise<boolean> {
    const lifecycle = await this.transitionLifecycle(accountId, {
      kind: "admit-server", setting: { endpointId: id, enabled, revision: 0, admissionKey: key },
    }, Date.now(), this.lifecycleProofDeadline(expiresAt, lease));
    if (!lifecycle) return false;
    const endpoint = this.endpoint(id);
    if (endpoint?.kind !== "server" || endpoint.signing_key !== key) {
      throw new RelayRequestError(503, "relay_lifecycle_unavailable");
    }
    return true;
  }

  private async projectRoutingRemovals(body: Record<string, unknown>, anchor: string, origin: string, accountId: string,
    generation?: string | null) {
    const founderKey = this.founderKey();
    const verified = founderKey && await verifyRoutingRemovalPage(body, {
      anchor, founderKey, origin, accountId, location: this.expectedRoutingLocation(),
    });
    if (!verified) return error(401, "endpoint_proof_invalid");

    const { page, locationDigest, locationSequence } = verified;
    const saved = this.routingProjection();
    if (saved && (saved.location_digest !== locationDigest || saved.location_sequence !== locationSequence)) {
      return error(409, "canonical_routing_location_mismatch");
    }
    const checkpoint = saved ? { sequence: saved.sequence, digest: saved.digest } : { sequence: 0, digest: anchor };
    if (!page || (page.through.sequence === checkpoint.sequence && page.through.digest === checkpoint.digest)) {
      if (!saved) {
        this.sql.exec("INSERT INTO canonical_routing_checkpoint VALUES (1, ?, ?, ?, ?)",
          locationDigest, locationSequence, checkpoint.sequence, checkpoint.digest);
      }
      return json({ checkpoint });
    }
    if (page.after.sequence !== checkpoint.sequence || page.after.digest !== checkpoint.digest) {
      return json({ error: "canonical_routing_checkpoint_mismatch", checkpoint }, 409);
    }

    const pending = this.ctx.storage.kv.get<RoutingRemovalPage>(pendingRoutingRemovalPage);
    if (pending && JSON.stringify(pending) !== JSON.stringify(page)) {
      return json({ error: "canonical_routing_projection_pending", checkpoint }, 409);
    }
    if (await sourceFence(this.env.ACCOUNT_DB, accountId)) return error(409, "move_source_fenced");
    if (page.removals.length > 0 && !pending) {
      await this.scheduleRoutingRemovalRetry();
      // An exact verified page must remain resumable even if its submitter removes itself.
      putRouterBackupValue(this.ctx.storage, pendingRoutingRemovalPage, page);
    }
    await this.applyRoutingRemovalPage(accountId, page, generation);
    return json({ checkpoint: page.through });
  }

  private async applyRoutingRemovalPage(accountId: string, page: RoutingRemovalPage, generation?: string | null): Promise<void> {
    for (const { endpointId } of page.removals) {
      await this.suppressEndpoint(accountId, endpointId, true, generation);
    }
    this.ctx.storage.transactionSync(() => {
      this.sql.exec(`INSERT INTO canonical_routing_checkpoint VALUES (1, ?, ?, ?, ?)
        ON CONFLICT(singleton) DO UPDATE SET sequence = excluded.sequence, digest = excluded.digest`,
        page.locationDigest, page.locationSequence, page.through.sequence, page.through.digest);
      deleteRouterBackupValue(this.ctx.storage, pendingRoutingRemovalPage);
    });
  }

  private routingRemovalPageCanResume(page: RoutingRemovalPage, state: State): boolean {
    if (state.anchor !== page.account || !this.usable(state, Date.now())) return false;
    const location = this.expectedRoutingLocation();
    if (location && (location.digest !== page.locationDigest || location.sequence !== page.locationSequence)) return false;
    const projection = this.routingProjection();
    return projection ? projection.location_digest === page.locationDigest && projection.location_sequence === page.locationSequence &&
      projection.sequence === page.after.sequence && projection.digest === page.after.digest :
      page.after.sequence === 0 && page.after.digest === page.account;
  }

  private scheduleRoutingRemovalRetry(): Promise<void> {
    const now = Date.now();
    return this.schedule(now, null, now + routingRemovalRetryDelay);
  }

  private async admitCanonicalRoute(accountId: string, route: VerifiedRoutingAuthorization, key: string,
    attempt: AdmissionAttempt, lease: WriteLeaseGate): Promise<Response> {
    const projection = this.routingProjection();
    if (!projection || projection.location_digest !== route.locationDigest ||
        projection.location_sequence !== route.locationSequence) return error(409, "canonical_routing_checkpoint_mismatch");

    const existing = this.endpoint(route.endpointId);
    const matchesEndpoint = existing?.kind === route.role && existing.signing_key === key;
    if (attempt.alreadyUsed) {
      const receipt = this.sql.exec<{ payload_digest: string; signature: string; status: number }>(
        "SELECT payload_digest, signature, status FROM canonical_admission_receipts WHERE nonce = ? AND expires_at > ?",
        attempt.nonce, Date.now(),
      ).toArray()[0];
      if (!matchesEndpoint || !receipt || receipt.payload_digest !== attempt.payloadDigest || receipt.signature !== attempt.signature) {
        return error(401, "endpoint_proof_invalid");
      }
      return json({ endpointId: route.endpointId }, receipt.status);
    }

    if (projection.sequence !== route.membershipSequence || projection.digest !== route.membershipHead) {
      return error(409, "canonical_routing_checkpoint_mismatch");
    }
    if (existing && !matchesEndpoint) return error(409, "endpoint_already_admitted");
    const status = existing ? 200 : 201;
    const now = Date.now();
    const needsWriteLease = !existing || route.role === "client";
    if (needsWriteLease) this.assertWriteLease(lease);
    const published = !existing && route.role === "server" &&
      await this.publishServerAdmission(accountId, route.endpointId, key, false, lease, attempt.expiresAt);
    if (!published && Date.now() >= attempt.expiresAt) return error(401, "endpoint_proof_invalid");
    this.ctx.storage.transactionSync(() => {
      if (!published && needsWriteLease) this.assertWriteLease(lease);
      if (!existing && !published) this.sql.exec("INSERT INTO endpoints(id, signing_key, kind, relay_enabled) VALUES (?, ?, ?, ?)",
        route.endpointId, key, route.role, Number(route.role === "client"));
      if (existing && route.role === "client" && this.activationScope()) {
        this.sql.exec("UPDATE endpoints SET relay_enabled = 1 WHERE id = ?", route.endpointId);
      }
      this.sql.exec("DELETE FROM endpoint_challenges WHERE expires_at <= ? OR nonce = ?", now, attempt.nonce);
      this.sql.exec("DELETE FROM used_endpoint_challenges WHERE expires_at <= ?", now);
      this.sql.exec("DELETE FROM canonical_admission_receipts WHERE expires_at <= ?", now);
      this.sql.exec("INSERT INTO used_endpoint_challenges VALUES (?, ?)", attempt.nonce, attempt.expiresAt);
      this.sql.exec("INSERT INTO canonical_admission_receipts VALUES (?, ?, ?, ?, ?)",
        attempt.nonce, attempt.payloadDigest, attempt.signature, status, attempt.expiresAt);
    });
    return json({ endpointId: route.endpointId }, status);
  }

  private async revoke(accountId: string, approver: string, body: Record<string, unknown>, generation: string | null): Promise<Response> {
    const id = body.targetEndpointId;
    if (!endpointId(id) || id === approver || this.endpoint(id)?.kind !== "client") {
      return error(400, "invalid_revocation");
    }
    await this.suppressEndpoint(accountId, id, false, generation);
    return json({ endpointId: id });
  }

  private async suppressEndpoint(accountId: string, id: string, canonical: boolean, generation?: string | null): Promise<void> {
    const wasPending = this.endpointSuppressionPending(id);
    const record = canonical ? recordRoutingRemoval : recordEndpointRevocation;
    this.sql.exec("INSERT OR IGNORE INTO pending_endpoint_suppressions VALUES (?)", id);
    try {
      // Hibernated sockets can outlive this request. Store the fence before R2 can change.
      await this.ctx.storage.sync();
      const startedAt = Date.now();
      const evidenceId = `${canonical ? "routing-removal" : "endpoint-revocation"}:${accountId}:${id}`;
      await withLiveRestoreEvidence(this.leaseStore(), generation, evidenceId,
        () => record(this.env.SECURITY_CONTROL, accountId, id, startedAt));
      if (!wasPending) this.ctx.waitUntil(reportSecurityAudit(this.env, configuration(this.env), startedAt, "endpoint_revocation", accountId, id));
      if (this.endpoint(id)?.kind === "server") {
        await this.transitionLifecycle(accountId, { kind: "remove-server", endpointId: id }, Date.now());
      }
      if (wasPending && !canonical) {
        const suppressed = await endpointRevocation(this.env.SECURITY_CONTROL, accountId, id);
        if (!suppressed) throw new Error("relay_suppression_evidence_unavailable");
        this.applyEndpointRevocation(id, suppressed === "routing-remove");
      } else {
        this.applyEndpointRevocation(id, canonical);
      }
    } catch (cause) {
      this.closeSockets(this.ctx.getWebSockets(id), "endpoint access denied");
      throw cause;
    }
  }

  private async revokedEndpoint(accountId: string, id: string): Promise<boolean> {
    const record = await endpointRevocation(this.env.SECURITY_CONTROL, accountId, id);
    // A negative HEAD cannot rule out a later commit from an outstanding PUT.
    if (!record) return this.endpointSuppressionPending(id);
    this.applyEndpointRevocation(id, record === "routing-remove");
    return true;
  }

  private applyEndpointRevocation(id: string, canonical = false): void {
    this.ctx.storage.transactionSync(() => {
      if (canonical) this.sql.exec("INSERT OR IGNORE INTO canonical_routing_tombstones VALUES (?)", id);
      this.sql.exec("UPDATE endpoints SET relay_enabled = 0 WHERE id = ?", id);
      this.sql.exec("DELETE FROM endpoint_challenges WHERE endpoint_id = ?", id);
      this.sql.exec("DELETE FROM connect_tickets WHERE endpoint_id = ?", id);
      this.sql.exec("DELETE FROM pending_endpoint_suppressions WHERE endpoint_id = ?", id);
    });
    this.closeSockets(this.ctx.getWebSockets(id), "endpoint access revoked");
  }

  private async createTicket(id: string, now: number, restoreGeneration: string | null): Promise<Response> {
    this.sql.exec("DELETE FROM connect_tickets WHERE expires_at <= ?", now);
    const ticket = randomToken();
    const expiresAt = now + challengeLifetime;
    const hash = await this.connectTicketHash(ticket, restoreGeneration);
    this.ctx.storage.transactionSync(() => {
      this.sql.exec("DELETE FROM connect_tickets WHERE endpoint_id = ?", id);
      this.sql.exec("INSERT INTO connect_tickets VALUES (?, ?, ?)", hash, id, expiresAt);
    });
    return json({ ticket, expiresAt });
  }

  private connectTicketHash(ticket: string, restoreGeneration: string | null) {
    return sha256(utf8(restoreGeneration === null ? ticket : restoreGeneration + "\0" + ticket));
  }

  private async relaySetting(
    endpoint: Endpoint, body: Record<string, unknown>, state: State, now: number, proofExpiresAt: number,
    receiptSocket?: WebSocket, lease: WriteLeaseGate = false,
  ): Promise<Response> {
    const revision = body.revision;
    const enabled = body.enabled;
    if (endpoint.kind !== "server" || typeof revision !== "number" || !Number.isSafeInteger(revision) ||
        revision < 1 || typeof enabled !== "boolean") return error(400, "invalid_setting");
    if (revision <= endpoint.revision) return json({ revision: endpoint.revision, enabled: !!endpoint.relay_enabled });

    const accountId = this.ctx.id.name;
    if (enabled) this.assertWriteLease(lease);
    let recorded: AccountLifecycle | null = null;
    try {
      recorded = accountId ? await this.transitionLifecycle(accountId, {
        kind: "setting", setting: { endpointId: endpoint.id, enabled, revision },
      }, now, enabled ? this.lifecycleProofDeadline(proofExpiresAt, lease) : proofExpiresAt) : null;
    } catch (cause) {
      if (!enabled) this.closeSockets(this.ctx.getWebSockets(endpoint.id), "relay setting unavailable");
      throw cause;
    }
    let graceDeadline = recorded ? recorded.graceDeadline : state.grace_deadline;
    if (recorded) {
      // The provider timestamp already proved the write committed before both deadlines.
      if (!enabled) this.sql.exec("DELETE FROM connect_tickets WHERE endpoint_id = ?", endpoint.id);
      try {
        await this.schedule(now, graceDeadline);
      } catch (cause) {
        if (!enabled) this.closeSockets(this.ctx.getWebSockets(endpoint.id), "relay access disabled");
        throw cause;
      }
    } else {
      if (!enabled && endpoint.relay_enabled && this.sql.exec(
        "SELECT 1 FROM endpoints WHERE kind = 'server' AND relay_enabled = 1 AND id <> ? LIMIT 1", endpoint.id,
      ).toArray().length === 0) graceDeadline = now + optOutGrace;
      await this.schedule(now, graceDeadline);
      const applied = this.ctx.storage.transactionSync(() => {
        const committedAt = Date.now();
        if (committedAt >= proofExpiresAt || !this.usable(this.state(), committedAt)) return false;
        if (enabled) this.assertWriteLease(lease);
        this.sql.exec("UPDATE endpoints SET relay_enabled = ?, revision = ? WHERE id = ?", Number(enabled), revision, endpoint.id);
        this.sql.exec(
          "UPDATE account_state SET last_contact = max(last_contact, ?), grace_deadline = ? WHERE singleton = 1",
          now, graceDeadline,
        );
        if (!enabled) this.sql.exec("DELETE FROM connect_tickets WHERE endpoint_id = ?", endpoint.id);
        return true;
      });
      if (!applied) return error(401, "endpoint_unauthorized");
    }
    if (!enabled) {
      try {
        if (receiptSocket?.readyState === WebSocket.OPEN) {
          receiptSocket.send(JSON.stringify({ relaySetting: { revision, enabled } }));
        }
      } finally {
        this.closeSockets(this.ctx.getWebSockets(endpoint.id), "relay access disabled");
      }
    }
    return json({ revision, enabled, graceDeadline });
  }

  suspend(suspended: boolean): Promise<Response> {
    if (this.pendingSuspensions >= maxQueuedSuspensions) return Promise.resolve(error(503, "account_busy"));
    this.pendingSuspensions++;
    return this.serialize(async () => {
      const accountId = this.ctx.id.name;
      if (suspended && lifecycleMode(this.env)) {
        this.suspensionGeneration++;
        this.closeSockets(this.ctx.getWebSockets(), "relay access suspended");
      }
      if (accountId) await this.transitionLifecycle(accountId, { kind: "suspend", suspended }, Date.now());
      if (suspended) {
        await this.ctx.storage.delete("endpoint-challenge-key");
        this.challengeKey = undefined;
      } else {
        const pending = this.ctx.storage.kv.get<RoutingRemovalPage>(pendingRoutingRemovalPage);
        if (pending && this.routingRemovalPageCanResume(pending, { ...this.state(), suspended: 0 })) {
          await this.scheduleRoutingRemovalRetry();
        }
      }
      this.ctx.storage.transactionSync(() => {
        this.sql.exec("UPDATE account_state SET suspended = ? WHERE singleton = 1", Number(suspended));
        if (suspended) {
          this.sql.exec("DELETE FROM endpoint_challenges");
          this.sql.exec("DELETE FROM connect_tickets");
        }
      });
      if (suspended) {
        this.suspensionGeneration++;
        this.closeSockets(this.ctx.getWebSockets(), "relay access suspended");
      }
      return json({ suspended });
    }).finally(() => { this.pendingSuspensions--; });
  }

  override fetch(request: Request): Promise<Response> {
    return this.serializeRequest(async () => {
      const ticket = bearer(request);
      if (!canonicalBase64(ticket, 32)) return error(401, "connect_ticket_invalid");
      const restore = await readyRestoreGate(this.leaseStore());
      if (!restore) return error(503, "relay_restore_unavailable");
      const accountName = this.ctx.id.name;
      if (accountName && !await this.liveLifecycle(accountName)) return error(401, "endpoint_unauthorized");
      const hash = await this.connectTicketHash(ticket, restore.generation);
      const now = Date.now();
      const state = this.state();
      if (hasMovedSource(this.ctx.storage) || this.activationScope()?.inboxGeneration ||
          !this.usable(state, now) || !await this.activatedLocationAvailable()) {
        return error(401, "endpoint_unauthorized");
      }
      const reservation = this.sql.exec<ConnectTicket>(
        "SELECT endpoint_id, expires_at FROM connect_tickets WHERE token_hash = ?", hash,
      ).toArray()[0];
      if (!reservation || reservation.expires_at <= now || !this.endpoint(reservation.endpoint_id)?.relay_enabled) {
        return error(401, "connect_ticket_invalid");
      }
      const accountId = new URL(request.url).pathname.split("/")[3];
      if (!accountId || await accountDeletion(this.env.SECURITY_CONTROL, accountId) ||
          await this.revokedEndpoint(accountId, reservation.endpoint_id) ||
          await sourceMoveRetired(this.env.SECURITY_CONTROL, accountId)) return error(401, "endpoint_unauthorized");
      const existing = this.ctx.getWebSockets(reservation.endpoint_id);
      if (this.ctx.getWebSockets().length >= maxSockets || existing.length >= 2) {
        return error(503, "simultaneous_connection_limit");
      }
      const pair = new WebSocketPair();
      const server = pair[1];
      const connection: Socket = {
        endpointId: reservation.endpoint_id, flowControl: new URL(request.url).searchParams.get("flow") === "1",
        authenticatedAt: null,
        openedAt: Math.max(now, ...existing.map(socket => (socket.deserializeAttachment() as Socket).openedAt + 1)),
        probe: randomToken(), nextProbe: now + proofInterval, pending: [],
      };
      await this.schedule(now, state.grace_deadline, connection.nextProbe);
      this.sql.exec("DELETE FROM connect_tickets WHERE token_hash = ?", hash);
      this.ctx.acceptWebSocket(server, [connection.endpointId]);
      server.serializeAttachment(connection);
      server.send(JSON.stringify({ challenge: "liveness", nonce: connection.probe }));
      return new Response(null, { status: 101, webSocket: pair[0] });
    });
  }

  override async webSocketMessage(webSocket: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if ((typeof message === "string" && message.length > 512) ||
        (typeof message !== "string" && message.byteLength > 32 + maxPayload)) {
      this.closeSockets([webSocket], "relay frame too large", 4400);
      return;
    }
    if (webSocket.readyState !== WebSocket.OPEN) return;
    const control = typeof message === "string";
    const queuedControls = this.pendingControls.get(webSocket) ?? 0;
    if (control && queuedControls >= maxQueuedControlsPerSocket) {
      this.closeSockets([webSocket], "relay control queue full", 4429);
      return;
    }
    if (!control && this.pendingFrames >= maxQueuedFrames) {
      const socket: Socket = webSocket.deserializeAttachment();
      if (socket.flowControl && socket.authenticatedAt !== null && message.byteLength > 32) {
        webSocket.send(JSON.stringify({ deferred: bytesId(new Uint8Array(message, 0, 32)) }));
      } else {
        this.closeSockets([webSocket], "relay frame queue full", 4429);
      }
      return;
    }
    if (control) this.pendingControls.set(webSocket, queuedControls + 1);
    else this.pendingFrames++;
    try {
      await this.serialize(async () => {
        if (webSocket.readyState !== WebSocket.OPEN) return;
        const socket: Socket = webSocket.deserializeAttachment();
        const endpoint = this.endpoint(socket.endpointId);
        const now = Date.now();
        const state = this.state();
        if (hasMovedSource(this.ctx.storage) || !endpoint?.relay_enabled || this.endpointSuppressionPending(socket.endpointId) ||
            !state.anchor || !this.usable(state, now) ||
            now - (socket.authenticatedAt ?? socket.openedAt) >= leaseDuration) {
          webSocket.close(4403, "relay access denied");
          return;
        }
        if (typeof message === "string") {
          await this.controlFrame(webSocket, socket, endpoint, message, state.anchor, now);
        } else {
          this.forwardFrame(webSocket, socket, endpoint, message, now);
        }
      });
    } catch {
      this.closeSockets([webSocket], "relay frame rejected", 4400);
    } finally {
      if (control) this.pendingControls.set(webSocket, (this.pendingControls.get(webSocket) ?? 1) - 1);
      else this.pendingFrames--;
    }
  }

  private async socketOptOut(socket: WebSocket, frame: Socket, endpoint: Endpoint, body: Record<string, unknown>,
      anchor: string) {
    const { nonce, proof, relaySetting } = body;
    if (Object.keys(body).length !== 3 || !frame.previousProof || nonce !== frame.previousProof.nonce ||
        !canonicalBase64(proof, 64) || frame.authenticatedAt === null || endpoint.kind !== "server" ||
        !relaySetting || typeof relaySetting !== "object" || Array.isArray(relaySetting)) {
      socket.close(4401, "relay setting proof rejected");
      return;
    }
    const { endpointId: target, revision, enabled } = relaySetting as Record<string, unknown>;
    if (Object.keys(relaySetting).length !== 3 || target !== endpoint.id || enabled !== false ||
        typeof revision !== "number" || !Number.isSafeInteger(revision) || revision <= endpoint.revision ||
        !await verifyProof(this.env.RELAY_ORIGIN, anchor, endpoint.id, "relay-setting", nonce,
          utf8(JSON.stringify({ endpointId: target, revision, enabled })), endpoint.signing_key, proof)) {
      socket.close(4401, "relay setting proof rejected");
      return;
    }
    if (socket.readyState !== WebSocket.OPEN) return;
    const now = Date.now();
    const state = this.state();
    if (!this.usable(state, now) || now - frame.authenticatedAt >= leaseDuration) {
      socket.close(4403, "relay access expired");
      return;
    }
    // The nonce authenticates only this connection and admits at most one setting action.
    delete frame.previousProof;
    socket.serializeAttachment(frame);
    const response = await this.relaySetting(endpoint, { revision, enabled }, state, now,
      frame.authenticatedAt + leaseDuration, socket);
    if (!response.ok) this.closeSockets([socket], "relay access expired");
  }

  private async controlFrame(socket: WebSocket, frame: Socket, endpoint: Endpoint, message: string, anchor: string, now: number) {
    const body = parseObject(utf8(message));
    if (Object.hasOwn(body, "relaySetting")) {
      await this.socketOptOut(socket, frame, endpoint, body, anchor);
      return;
    }
    if (canonicalBase64(body.ack, 16) && frame.pending[0]?.token === body.ack) {
      frame.pending.shift();
      socket.serializeAttachment(frame);
      return;
    }
    if (frame.previousProof && body.nonce === frame.previousProof.nonce && body.proof === frame.previousProof.signature) return;
    if (!frame.probe || body.nonce !== frame.probe || !canonicalBase64(body.proof, 64) ||
        !await verifyProof(this.env.RELAY_ORIGIN, anchor, endpoint.id, "liveness", frame.probe, utf8(""), endpoint.signing_key, body.proof)) {
      socket.close(4401, "liveness proof rejected");
      return;
    }
    if (socket.readyState !== WebSocket.OPEN) return;

    const accountId = this.ctx.id.name;
    if (!accountId || await accountDeletion(this.env.SECURITY_CONTROL, accountId) ||
        await this.revokedEndpoint(accountId, endpoint.id)) {
      this.closeSockets([socket], "relay access denied");
      return;
    }
    const first = frame.authenticatedAt === null;
    const state = this.state();
    const verifiedAt = Date.now();
    if (!this.usable(state, verifiedAt) || verifiedAt - (frame.authenticatedAt ?? frame.openedAt) >= leaseDuration) {
      socket.close(4403, "relay access expired");
      return;
    }
    const peers = first ? this.ctx.getWebSockets(endpoint.id).filter((candidate) => {
      if (candidate === socket || candidate.readyState !== WebSocket.OPEN) return false;
      return (candidate.deserializeAttachment() as Socket).authenticatedAt !== null;
    }) : [];
    if (peers.some(candidate => (candidate.deserializeAttachment() as Socket).openedAt > frame.openedAt)) {
      socket.close(4409, "relay connection replaced");
      return;
    }
    const lifecycle = await this.transitionLifecycle(accountId, {
      kind: "contact", reconnect: first,
      endpoint: { id: endpoint.id, kind: endpoint.kind, relayEnabled: !!endpoint.relay_enabled },
    }, verifiedAt,
      (frame.authenticatedAt ?? frame.openedAt) + leaseDuration);
    frame.authenticatedAt = lifecycle?.lastContact ?? verifiedAt;
    frame.previousProof = { nonce: frame.probe, signature: body.proof };
    frame.probe = "";
    this.sql.exec(
      "UPDATE account_state SET last_contact = max(last_contact, ?), grace_deadline = CASE WHEN ? THEN NULL ELSE grace_deadline END WHERE singleton = 1",
      verifiedAt, Number(first),
    );
    socket.serializeAttachment(frame);
    if (first) {
      this.closeSockets(peers, "relay connection replaced", 4409);
      socket.send(JSON.stringify({ ready: true }));
    }
    await this.schedule(now, lifecycle ? lifecycle.graceDeadline : first ? null : state.grace_deadline, frame.nextProbe);
  }

  private forwardFrame(socket: WebSocket, frame: Socket, sender: Endpoint, message: ArrayBuffer, now: number): void {
    if (frame.authenticatedAt === null || message.byteLength < 33 || message.byteLength > 32 + maxPayload) {
      socket.close(4400, "invalid relay frame");
      return;
    }
    const input = new Uint8Array(message);
    const destination = bytesId(input.subarray(0, 32));
    const peer = this.endpoint(destination);
    if (!peer?.relay_enabled || peer.kind === sender.kind || this.endpointSuppressionPending(destination)) {
      socket.send(JSON.stringify({ unavailable: destination }));
      return;
    }
    const deliverTo = this.ctx.getWebSockets(destination).find((candidate) => {
      if (candidate.readyState !== WebSocket.OPEN) return false;
      const attachment: Socket = candidate.deserializeAttachment();
      return attachment.authenticatedAt !== null && now - attachment.authenticatedAt < leaseDuration;
    });
    if (!deliverTo) {
      socket.send(JSON.stringify({ unavailable: destination }));
      return;
    }
    const receiver: Socket = deliverTo.deserializeAttachment();
    const bytes = message.byteLength + 16;
    const outstanding = receiver.pending.reduce((total, item) => total + item.size, 0);
    if (receiver.pending.length >= maxOutstandingFrames || bytes > maxOutstandingBytes - outstanding) {
      if (frame.flowControl) {
        socket.send(JSON.stringify({ deferred: destination }));
        return;
      }
      socket.close(4429, "relay receiver has no queue capacity");
      return;
    }

    const receipt = crypto.getRandomValues(new Uint8Array(16));
    const outbound = new Uint8Array(bytes);
    outbound.set(idBytes(sender.id), 0);
    outbound.set(receipt, 32);
    outbound.set(input.subarray(32), 48);
    receiver.pending.push({ token: base64Url(receipt), size: bytes });
    deliverTo.serializeAttachment(receiver);
    deliverTo.send(outbound);
    if (frame.flowControl) socket.send(JSON.stringify({ queued: destination }));
  }

  private closeSockets(sockets: WebSocket[], reason: string, code = 4403) {
    for (const socket of sockets) {
      if (socket.readyState === WebSocket.OPEN) socket.close(code, reason);
    }
  }

  override webSocketClose(socket: WebSocket, code: number) {
    if (socket.readyState === WebSocket.CLOSED || code === 1006) return;
    if (code === 1005) socket.close();
    else socket.close(code);
  }

  override webSocketError(socket: WebSocket) {
    this.closeSockets([socket], "relay socket failed", 1011);
  }

  private async schedule(now: number, graceDeadline: number | null, probe = Number.POSITIVE_INFINITY) {
    const time = Math.min(now + inactivity, graceDeadline ?? Number.POSITIVE_INFINITY, probe);
    const scheduled = await this.ctx.storage.getAlarm();
    if (scheduled === null || scheduled > time) await this.ctx.storage.setAlarm(time);
  }

  override async alarm(): Promise<void> {
    await this.serialize(async () => {
      const accountId = this.ctx.id.name;
      const privatePrefix = privateMovePartition("");
      const privateAccount = accountId?.startsWith(privatePrefix) ? accountId.slice(privatePrefix.length) : undefined;
      const privateAccountId = privateAccount && uuid.test(privateAccount) ? privateAccount : undefined;
      const page = this.ctx.storage.kv.get<RoutingRemovalPage>(pendingRoutingRemovalPage);
      const pending = page && this.routingRemovalPageCanResume(page, this.state()) ? page : undefined;
      if (!await readyRestoreGate(this.leaseStore())) {
        this.sql.exec("DELETE FROM connect_tickets");
        this.closeSockets(this.ctx.getWebSockets(), "relay restore paused");
        if (pending) await this.scheduleRoutingRemovalRetry();
        if (privateAccountId) {
          const expiry = moveReservationCleanupAt(this.ctx.storage);
          const now = Date.now();
          if (expiry !== undefined) await this.ctx.storage.setAlarm(expiry > now ? expiry : now + restoreAlarmRetryDelay);
          else if (emptyPrivateMovePartition(this.ctx.storage)) await this.ctx.storage.setAlarm(now + restoreAlarmRetryDelay);
        }
        return;
      }
      const now = Date.now();
      if (privateAccountId) {
        await this.purgePrivateMovePartition(privateAccountId, now);
        return;
      }
      const sockets = this.ctx.getWebSockets();
      if (accountId && uuid.test(accountId) && (pending || sockets.length > 0)) {
        const unavailable = await accountDeletion(this.env.SECURITY_CONTROL, accountId).catch(() => {
          console.error(JSON.stringify({ event: "relay_suppression_unavailable" }));
          return undefined;
        });
        if (unavailable !== null) {
          this.suspensionGeneration++;
          this.closeSockets(sockets, "relay access denied");
          if (pending && unavailable === undefined) await this.scheduleRoutingRemovalRetry();
          return;
        }
      }
      if (hasMovedSource(this.ctx.storage)) {
        if (accountId && uuid.test(accountId) && lifecycleMode(this.env) === "enforce" &&
            await this.purgeExpiredSource(accountId, now)) return;
        const forwardingExpiry = scheduleForwardingCleanup(this.ctx.storage, now);
        if (forwardingExpiry !== null) await this.ctx.storage.setAlarm(forwardingExpiry);
        return;
      }
      if (accountId && uuid.test(accountId) && lifecycleMode(this.env)) {
        try {
          if (await this.closeAccountIfDue(accountId, now)) return;
        } catch {
          this.closeSockets(sockets, "relay lifecycle unavailable");
          await this.ctx.storage.setAlarm(Date.now() + 10_000);
          return;
        }
      }
      let retryRoutingRemoval = false;
      if (pending && accountId && uuid.test(accountId)) {
        try {
          if (!await sourceMoveRetired(this.env.SECURITY_CONTROL, accountId) && !await sourceFence(this.env.ACCOUNT_DB, accountId)) {
            if (await this.activatedLocationAvailable()) await this.applyRoutingRemovalPage(accountId, pending);
            else retryRoutingRemoval = true;
          }
        } catch {
          retryRoutingRemoval = true;
          console.error(JSON.stringify({ event: "relay_routing_removal_retry_failed" }));
        }
      }
      const state = this.state();
      const deadline = Math.min(state.grace_deadline ?? Number.POSITIVE_INFINITY, (state.last_contact ?? now) + inactivity);
      if (now >= deadline) {
        this.closeSockets(this.ctx.getWebSockets(), "relay access expired");
        return;
      }
      let next = retryRoutingRemoval ? Math.min(deadline, Date.now() + routingRemovalRetryDelay) : deadline;
      for (const socket of sockets) {
        if (socket.readyState !== WebSocket.OPEN) continue;
        const frame: Socket = socket.deserializeAttachment();
        if (this.endpointSuppressionPending(frame.endpointId)) {
          socket.close(4403, "endpoint access denied");
          continue;
        }
        const expiry = (frame.authenticatedAt ?? frame.openedAt) + leaseDuration;
        if (now >= expiry) {
          socket.close(4401, "liveness proof expired");
          continue;
        }
        if (now >= frame.nextProbe) {
          // Keep an unanswered nonce until the lease ends so a response in flight stays valid.
          if (!frame.probe) frame.probe = randomToken();
          socket.send(JSON.stringify({ challenge: "liveness", nonce: frame.probe }));
          frame.nextProbe = now + proofInterval;
          socket.serializeAttachment(frame);
        }
        next = Math.min(next, frame.nextProbe, expiry);
      }
      await this.ctx.storage.setAlarm(next);
    });
  }
}
