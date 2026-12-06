import { DurableObject } from "cloudflare:workers";
import { backupHour, pruneBackupPage, type BackupPolicy } from "./backup-archive";
import { recoverPendingBackupDeletion } from "./backup-publication";
import { cleanupAbandonedBackups, cleanupDueBackup, initializeBackupRunStorage, stepBackupRun } from "./backup-run";
import { purgeDeletedLifecycle } from "./account-lifecycle";
import { cleanupSuppressedAccounts } from "./deleted-account-cleanup";
import { privateMovePartition } from "./move-reservation";
import { canonicalBase64 } from "./crypto";
import { configuration, lifecycleMode } from "./config";
import { lifecycleBaselineComplete, markLifecycleBaselineComplete } from "./lifecycle-baseline";
import { readyRestoreGate } from "./restore-interlock";
import { reportBackup } from "./telemetry";

export const relaySchema = 16;
// Authentication challenges are transient and excluded from recovery archives.
export const relayArchiveSchema = 15;
export const relayProtocol = 1;
const jobKey = "relay-backup-scheduled-hour";
const completedHour = "relay-backup-last-finished-hour";
const keyCursor = "relay-backup-key-cleanup-cursor";
const lifecycleSweepFault = "relay-lifecycle-sweep-had-failures";
const lifecycleCursor = "relay-lifecycle-sweep-cursor";
const deletionCursor = "relay-account-deletion-cleanup-cursor";
const archiveCursor = "relay-backup-export-cleanup-cursor";
const maxStepsPerInvocation = 4;
const continuationDelay = 1000;
const retryDelay = 15_000;

type BackupBindings = { RELAY_BACKUP_WRAPPING_KEY?: string; RELAY_BACKUP_PREVIOUS_WRAPPING_KEY?: string; RELAY_BACKUP_RETENTION_DAYS?: string; RELAY_BACKUP_D1_QUIESCENCE?: string };

export function backupConfigured(env: Env & BackupBindings) {
  if (!env.BACKUP_JOB || !env.BACKUP_EXPORTS || !env.BACKUP_KEYS || env.RELAY_BACKUP_RETENTION_DAYS === undefined) return null;
  const days = Number(env.RELAY_BACKUP_RETENTION_DAYS);
  if (!Number.isInteger(days) || days < 1 || days > 30 || !canonicalBase64(env.RELAY_BACKUP_WRAPPING_KEY, 32)) return null;
  const previousWrappingKey = env.RELAY_BACKUP_PREVIOUS_WRAPPING_KEY;
  if (previousWrappingKey !== undefined && !canonicalBase64(previousWrappingKey, 32)) return null;
  return { days, wrappingKey: env.RELAY_BACKUP_WRAPPING_KEY, previousWrappingKey,
    quiesceOnRetry: env.RELAY_BACKUP_D1_QUIESCENCE === "1" };
}

export class RelayBackupJob extends DurableObject<Env> {
  private running = false;
  private maintaining = false;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    initializeBackupRunStorage(ctx.storage);
  }

  async kickoff(scheduledAt: number) {
    const hour = Math.floor(Math.min(scheduledAt, Date.now()) / backupHour) * backupHour;
    if (!Number.isSafeInteger(hour) || hour < 0) throw new Error("relay_backup_schedule_invalid");
    if ((this.ctx.storage.kv.get<number>(completedHour) ?? -1) >= hour) return;
    const existing = this.ctx.storage.kv.get<number>(jobKey);
    if (existing !== undefined && existing >= hour) return;
    if (existing !== undefined) await reportBackup(this.env, configuration(this.env), existing, "failure");
    // Re-read after async reporting so a second delivery cannot overwrite a newer hour.
    const current = this.ctx.storage.kv.get<number>(jobKey);
    if ((this.ctx.storage.kv.get<number>(completedHour) ?? -1) >= hour || (current !== undefined && current >= hour)) return;
    this.ctx.storage.kv.put(jobKey, hour);
    await this.ctx.storage.setAlarm(Date.now() + continuationDelay);
  }

  async maintenance() {
    if (this.maintaining) return;
    const backup = backupConfigured(this.env);
    const lifecycle = lifecycleMode(this.env);
    if (!lifecycle && !backup) return;
    this.maintaining = true;
    try {
      const results = await Promise.allSettled([
        recoverPendingBackupDeletion(this.env.SECURITY_CONTROL),
        this.sweepDeletedAccounts(),
        lifecycle ? this.sweepLifecycleAccounts(lifecycle) : undefined,
        backup ? cleanupAbandonedBackups(this.env.BACKUP_EXPORTS, this.ctx.storage) : undefined,
        backup ? cleanupDueBackup({ exports: this.env.BACKUP_EXPORTS, keys: this.env.BACKUP_KEYS },
          this.ctx.storage, Date.now()) : undefined,
        backup ? this.pruneBucket(this.env.BACKUP_KEYS, keyCursor) : undefined,
        backup ? this.pruneBucket(this.env.BACKUP_EXPORTS, archiveCursor) : undefined,
      ]);
      if (results.some(result => result.status === "rejected")) throw new Error("relay_recovery_maintenance_failed");
    } finally {
      this.maintaining = false;
    }
  }

  private async sweepDeletedAccounts() {
    const deleted = await cleanupSuppressedAccounts({
      db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL,
    }, this.ctx.storage.kv.get<string>(deletionCursor), async accountId => {
      await this.env.ACCOUNT_ROUTER.getByName(accountId).purgeAfterAccountDeletion(accountId);
      await this.env.ACCOUNT_ROUTER.getByName(privateMovePartition(accountId)).purgeAfterAccountDeletion(accountId);
      await purgeDeletedLifecycle(this.env.SECURITY_CONTROL, accountId);
    });
    if (deleted.cursor === null) this.ctx.storage.kv.delete(deletionCursor);
    else this.ctx.storage.kv.put(deletionCursor, deleted.cursor);
    if (deleted.failures > 0) throw new Error("relay_active_deletion_cleanup_failed");
  }

  private async sweepLifecycleAccounts(mode: "bootstrap" | "enforce") {
    const cursor = this.ctx.storage.kv.get<string>(lifecycleCursor) ?? "";
    const accounts = await this.env.ACCOUNT_DB.prepare(
      "SELECT id FROM accounts WHERE role = 'personal' AND id > ? ORDER BY id LIMIT 8",
    ).bind(cursor).all<{ id: string }>();
    let failed = false;
    for (const { id } of accounts.results) {
      try {
        await this.env.ACCOUNT_ROUTER.getByName(id).maintainAccountLifecycle(id);
      } catch {
        failed = true;
        this.ctx.storage.kv.put(lifecycleSweepFault, true);
      }
      // Each failed account is eligible again next sweep, and never blocks later IDs.
      this.ctx.storage.kv.put(lifecycleCursor, id);
    }
    if (accounts.results.length < 8) {
      const incomplete = this.ctx.storage.kv.get<boolean>(lifecycleSweepFault) === true;
      this.ctx.storage.kv.delete(lifecycleCursor);
      this.ctx.storage.kv.delete(lifecycleSweepFault);
      if (mode === "bootstrap" && !incomplete) {
        const restore = await readyRestoreGate({ db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL });
        if (restore?.generation !== null) throw new Error("relay_lifecycle_baseline_unavailable");
        await markLifecycleBaselineComplete(this.env.SECURITY_CONTROL, this.env.RELAY_ORIGIN);
      }
    }
    if (failed) throw new Error("relay_lifecycle_account_sweep_failed");
  }

  private async pruneBucket(bucket: R2Bucket, cursorKey: string) {
    const page = await pruneBackupPage(bucket, Date.now(), this.ctx.storage.kv.get<string>(cursorKey));
    if (page.cursor === null) this.ctx.storage.kv.delete(cursorKey);
    else this.ctx.storage.kv.put(cursorKey, page.cursor);
  }

  override async alarm() {
    if ("RELAY_RESTORE_GENERATION" in this.env || this.running) return;
    const hour = this.ctx.storage.kv.get<number>(jobKey);
    if (hour === undefined) return;
    this.running = true;
    const config = configuration(this.env);
    try {
      await this.ctx.storage.setAlarm(Date.now() + retryDelay);
      const backup = backupConfigured(this.env);
      if (!config || !backup || lifecycleMode(this.env) !== "enforce" ||
          !await lifecycleBaselineComplete(this.env.SECURITY_CONTROL, this.env.RELAY_ORIGIN) || !await readyRestoreGate({ db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL })) {
        throw new Error("relay_backup_unavailable");
      }
      const policy: BackupPolicy = { hour, deployment: config.origin, revision: config.revision, schema: relayArchiveSchema,
        protocol: relayProtocol, retentionDays: backup.days };
      const sources = {
        db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL, exports: this.env.BACKUP_EXPORTS, keys: this.env.BACKUP_KEYS,
        wrappingKey: backup.wrappingKey, previousWrappingKey: backup.previousWrappingKey, quiesceOnRetry: backup.quiesceOnRetry, routerByName: (name: string) => this.env.ACCOUNT_ROUTER.getByName(name),
      };
      for (let step = 0; step < maxStepsPerInvocation; step++) {
        const result = await stepBackupRun(sources, this.ctx.storage, policy, Date.now());
        if (result === "complete") {
          await this.finishHour(hour);
          await reportBackup(this.env, config, hour, "success");
          return;
        }
        if (result === "exhausted") {
          await this.finishHour(hour);
          await reportBackup(this.env, config, hour, "failure");
          return;
        }
        if (result === "retry-hour") {
          if (Date.now() >= hour + backupHour) throw new Error("relay_backup_window_expired");
          return;
        }
      }
      await this.continueHour(hour, continuationDelay);
    } catch {
      if (Date.now() >= hour + backupHour) {
        await this.finishHour(hour);
        await reportBackup(this.env, config, hour, "failure");
      } else {
        await this.continueHour(hour, retryDelay);
      }
    } finally {
      this.running = false;
    }
  }

  private async finishHour(hour: number) {
    if (this.ctx.storage.kv.get<number>(jobKey) !== hour) return;
    this.ctx.storage.kv.delete(jobKey);
    this.ctx.storage.kv.put(completedHour, hour);
    await this.ctx.storage.deleteAlarm();
  }

  private async continueHour(hour: number, delay: number) {
    if (this.ctx.storage.kv.get<number>(jobKey) === hour) await this.ctx.storage.setAlarm(Date.now() + delay);
  }
}
