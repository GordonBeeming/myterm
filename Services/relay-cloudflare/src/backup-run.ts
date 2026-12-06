import { expiredSourceForwarding } from "./source-move-write-fence";
import { accountDeletion } from "./account-suppression";
import { appendBackupChunk, BackupChunkConflict, BackupIntegrityError, backupHour, discardBackupKey, pruneAbandonedBackupPage, readBackupChunk, readBackupManifest, stageBackupManifest,
  startBackup, type BackupArchiveStore, type BackupAttempt, type BackupPolicy, type BackupPosition } from "./backup-archive";
import { acceptBackupPublication, backupPublicationGeneration, publishedBackup } from "./backup-publication";
import { routerBackupTables, type RouterBackupTable, type routerBackupSourcePage } from "./backup-router-source";
import { acquireBackupWriteLease, backupWriteLeaseActive, releaseBackupWriteLease } from "./backup-quiescence";
import { backupAccountRouters, d1BackupCheckpointReady, d1BackupPage, d1BackupStamp, d1BackupTables } from "./backup-source";

export type BackupRouter = {
  backupSourceStamp(): Promise<string>;
  backupSourcePage(table: RouterBackupTable, after: string | number | null): Promise<string>;
};

type Sources = BackupArchiveStore & { quiesceOnRetry?: boolean; db: D1Database; control: R2Bucket; routerByName(name: string): BackupRouter };
type RouterRef = { name: string; accountId: string };
type Phase =
  | { kind: "database"; table: number; cursor: number | null }
  | { kind: "routers"; previous: string | null; router?: RouterRef; table: number; cursor: string | number | null; stamp?: string }
  | { kind: "freeze" }
  | { kind: "verify-roster"; previous: string | null }
  | { kind: "validate"; checkpointAt: number; previous: string | null }
  | { kind: "manifest"; checkpointAt: number }
  | { kind: "verify"; cursor: BackupPosition | null }
  | { kind: "publish" };
type Run = {
  attempt: BackupAttempt;
  sourceStamp: string | null;
  quiesced: boolean;
  databaseCheckpointValidated?: true;
  deletionGeneration: string;
  head: BackupPosition | null;
  phase: Phase;
};
type BackupStepResult = "continue" | "complete" | "retry-hour" | "exhausted";
const maxAttemptsPerHour = 3;
const attemptTally = "relay-backup-hourly-attempt-tally";
const progressKey = "relay-backup-run-v1";
const excludedRouter = "excluded";
const rosterPageSize = 8;

function saveRun(storage: DurableObjectStorage, run: Run) {
  storage.kv.put(progressKey, run);
}

function clearRun(storage: DurableObjectStorage) {
  storage.transactionSync(() => {
    storage.kv.delete(progressKey);
    storage.sql.exec("DELETE FROM relay_backup_router_validation");
  });
}

function recordRouter(storage: DurableObjectStorage, router: string, stamp: string) {
  storage.sql.exec("INSERT INTO relay_backup_router_validation VALUES (?, ?)", router, stamp);
}

async function abandon(sources: Sources, storage: DurableObjectStorage, run: Run, now: number): Promise<BackupStepResult> {
  if (run.quiesced) await releaseBackupWriteLease(sources.db, run.attempt.id);
  // A lost publication reply may occur after the manifest already became discoverable.
  const published = await publishedBackup(sources.control, run.attempt.hour, now);
  // A lost or interrupted CAS can still settle after the previous worker has stopped.
  // Keep the key of a potentially published candidate until ordinary expiry cleanup.
  if (run.phase.kind !== "publish" && published?.id !== run.attempt.id) {
    await discardBackupKey(sources, run.attempt);
    storage.sql.exec("INSERT OR IGNORE INTO relay_backup_orphans VALUES (?, ?, NULL)", run.attempt.id, run.attempt.hour);
  }
  clearRun(storage);
  return published ? "complete" : "retry-hour";
}

async function createRun(sources: Sources, storage: DurableObjectStorage, policy: BackupPolicy, now: number, quiesce: boolean) {
  const deletionGeneration = await backupPublicationGeneration(sources.control);
  const attempt = await startBackup(sources, policy, now);
  storage.sql.exec("INSERT INTO relay_backup_expiry_schedule VALUES (?, ?, ?, NULL)", attempt.id, attempt.hour, attempt.expiresAt);
  const run: Run = { attempt, sourceStamp: quiesce ? null : await d1BackupStamp(sources.db),
    quiesced: quiesce, deletionGeneration, head: null, phase: quiesce
      ? { kind: "routers", previous: null, table: 0, cursor: null }
      : { kind: "database", table: 0, cursor: null } };
  saveRun(storage, run);
  return run;
}

async function accountIsExportable(sources: Sources, accountId: string, now: number) {
  return await accountDeletion(sources.control, accountId) === null && !await expiredSourceForwarding(sources.control, accountId, now);
}

export function initializeBackupRunStorage(storage: DurableObjectStorage) {
  storage.sql.exec("CREATE TABLE IF NOT EXISTS relay_backup_router_validation (name TEXT PRIMARY KEY, stamp TEXT NOT NULL) STRICT");
  storage.sql.exec("CREATE TABLE IF NOT EXISTS relay_backup_orphans (id TEXT PRIMARY KEY, hour INTEGER NOT NULL, cursor TEXT) STRICT");
  storage.sql.exec(`CREATE TABLE IF NOT EXISTS relay_backup_expiry_schedule (
    id TEXT PRIMARY KEY, hour INTEGER NOT NULL, expires_at INTEGER NOT NULL, cursor TEXT) STRICT`);
  storage.sql.exec("CREATE INDEX IF NOT EXISTS relay_backup_expiry_due ON relay_backup_expiry_schedule(expires_at, id)");
}

export async function stepBackupRun(sources: Sources, storage: DurableObjectStorage, policy: BackupPolicy, now: number):
  Promise<BackupStepResult> {
  const existing = storage.kv.get<Run>(progressKey);
  if (existing && (existing.attempt.hour !== policy.hour || existing.attempt.revision !== policy.revision ||
      existing.attempt.schema !== policy.schema || existing.attempt.protocol !== policy.protocol ||
      existing.attempt.deployment !== policy.deployment)) {
    await abandon(sources, storage, existing, now);
    return "continue";
  }
  if (!existing && await publishedBackup(sources.control, policy.hour, now)) return "complete";
  if (now >= policy.hour + backupHour) return existing ? abandon(sources, storage, existing, now) : "retry-hour";
  const tally = storage.kv.get<{ hour: number; count: number }>(attemptTally);
  const count = tally?.hour === policy.hour ? tally.count : 0;
  if (!existing) {
    if (count >= maxAttemptsPerHour) return "exhausted";
    storage.kv.put(attemptTally, { hour: policy.hour, count: count + 1 });
  }
  const run = existing ?? await createRun(sources, storage, policy, now, !!sources.quiesceOnRetry && count > 0);
  const phase = run.phase.kind;
  // Interrupted older runs can reach these phases without the D1 checkpoint proof.
  if (!run.databaseCheckpointValidated && (phase === "manifest" || phase === "verify" || phase === "publish" ||
      (run.quiesced && phase === "validate"))) return abandon(sources, storage, run, now);
  if (run.quiesced && run.sourceStamp !== null &&
      (phase === "database" || phase === "verify-roster") &&
      !await backupWriteLeaseActive(sources.db, run.attempt.id)) return abandon(sources, storage, run, now);
  try {
    return await advanceBackupRun(sources, storage, run, now);
  } catch (cause) {
    if (cause instanceof BackupChunkConflict || cause instanceof BackupIntegrityError) {
      return abandon(sources, storage, run, now);
    }
    throw cause;
  }
}

export async function cleanupAbandonedBackups(bucket: R2Bucket, storage: DurableObjectStorage) {
  const next = storage.sql.exec<{ id: string; hour: number; cursor: string | null }>(
    "SELECT id, hour, cursor FROM relay_backup_orphans ORDER BY hour, id LIMIT 1",
  ).toArray()[0];
  if (!next) return;
  const cursor = await pruneAbandonedBackupPage(bucket, next, next.cursor ?? undefined);
  if (cursor === null) {
    storage.transactionSync(() => {
      storage.sql.exec("DELETE FROM relay_backup_orphans WHERE id = ?", next.id);
      storage.sql.exec("DELETE FROM relay_backup_expiry_schedule WHERE id = ?", next.id);
    });
  }
  else storage.sql.exec("UPDATE relay_backup_orphans SET cursor = ? WHERE id = ?", cursor, next.id);
}

async function advanceBackupRun(sources: Sources, storage: DurableObjectStorage, run: Run, now: number):
  Promise<BackupStepResult> {

  const phase = run.phase;
  switch (phase.kind) {
    case "freeze":
      // Router fetches dominate the schedule. Freeze only for D1 capture and its roster check.
      if (await acquireBackupWriteLease(sources.db, run.attempt.id) === null) return abandon(sources, storage, run, now);
      try {
        run.sourceStamp = await d1BackupStamp(sources.db);
      } catch (cause) {
        await releaseBackupWriteLease(sources.db, run.attempt.id);
        throw cause;
      }
      run.phase = { kind: "database", table: 0, cursor: null };
      break;
    case "database": {
      const table = d1BackupTables[phase.table];
      if (!table) {
        run.phase = run.quiesced
          ? { kind: "verify-roster", previous: null }
          : { kind: "routers", previous: null, table: 0, cursor: null };
        break;
      }
      const entries = await d1BackupPage(sources.db, table, phase.cursor);
      if (entries.length === 0) {
        run.phase = { ...phase, table: phase.table + 1, cursor: null };
        break;
      }
      const owners = [...new Set(entries.flatMap(({ accountId }) => accountId === null ? [] : [accountId]))];
      const status = await Promise.all(owners.map(id => accountIsExportable(sources, id, now)));
      const excluded = new Set(owners.filter((_, i) => !status[i]));
      const rows = entries.filter(({ accountId }) => accountId === null || !excluded.has(accountId)).map(entry => entry.row);
      if (rows.length) run.head = await appendBackupChunk(sources, run.attempt, run.head, { table, rows }, now);
      run.phase = { ...phase, cursor: entries.at(-1)!.cursor };
      break;
    }
    case "routers": {
      if (!phase.router) {
        const [router] = await backupAccountRouters(sources.db, phase.previous, 1);
        if (!router) {
          run.phase = run.quiesced && run.sourceStamp === null
            ? { kind: "freeze" } : { kind: "validate", checkpointAt: now, previous: null };
        } else if (await accountIsExportable(sources, router.accountId, now)) {
          run.phase = { ...phase, router };
        } else {
          storage.transactionSync(() => {
            recordRouter(storage, router.name, excludedRouter);
            run.phase = { ...phase, previous: router.name };
            saveRun(storage, run);
          });
          return "continue";
        }
        break;
      }
      const table = routerBackupTables[phase.table];
      if (!table) {
        if (!phase.stamp) throw new Error("relay_backup_router_stamp_unavailable");
        storage.transactionSync(() => {
          recordRouter(storage, phase.router!.name, phase.stamp!);
          run.phase = { kind: "routers", previous: phase.router!.name, table: 0, cursor: null };
          saveRun(storage, run);
        });
        return "continue";
      }
      const snapshot = await sources.routerByName(phase.router.name).backupSourcePage(table, phase.cursor);
      const page = JSON.parse(snapshot) as ReturnType<typeof routerBackupSourcePage>;
      if (phase.stamp && phase.stamp !== page.stamp) return abandon(sources, storage, run, now);
      if (page.rows.length > 0) {
        run.head = await appendBackupChunk(sources, run.attempt, run.head, {
          router: phase.router, table, rows: page.rows,
        }, now);
      }
      const last = page.rows.at(-1);
      run.phase = last
        ? { ...phase, cursor: last.cursor, stamp: page.stamp }
        : { ...phase, table: phase.table + 1, cursor: null, stamp: page.stamp };
      break;
    }
    case "verify-roster": {
      const current = await backupAccountRouters(sources.db, phase.previous, rosterPageSize);
      const captured = storage.sql.exec<{ name: string }>(
        "SELECT name FROM relay_backup_router_validation WHERE name > ? ORDER BY name LIMIT ?",
        phase.previous ?? "", rosterPageSize,
      ).toArray();
      if (current.length !== captured.length || current.some((router, index) => router.name !== captured[index]?.name)) {
        return abandon(sources, storage, run, now);
      }
      if (current.length === rosterPageSize) {
        run.phase = { kind: "verify-roster", previous: current.at(-1)!.name };
        break;
      }
      if (!await d1BackupCheckpointReady(sources.db, run.sourceStamp) ||
          !await backupWriteLeaseActive(sources.db, run.attempt.id)) return abandon(sources, storage, run, now);
      run.databaseCheckpointValidated = true;
      run.phase = { kind: "validate", checkpointAt: now, previous: null };
      saveRun(storage, run);
      await releaseBackupWriteLease(sources.db, run.attempt.id);
      return "continue";
    }
    case "validate": {
      // A restart after saving the frozen checkpoint may leave the lease in D1.
      if (run.quiesced && phase.previous === null) await releaseBackupWriteLease(sources.db, run.attempt.id);
      const next = storage.sql.exec<{ name: string; stamp: string }>(
        "SELECT name, stamp FROM relay_backup_router_validation WHERE name > ? ORDER BY name LIMIT 1", phase.previous ?? "",
      ).toArray()[0];
      if (next) {
        if (next.stamp !== excludedRouter && await sources.routerByName(next.name).backupSourceStamp() !== next.stamp) {
          return abandon(sources, storage, run, now);
        }
        run.phase = { ...phase, previous: next.name };
        break;
      }
      // Every captured router retained its stamp through the checkpoint. Fallback
      // already proved D1 at that instant and released its lease before these RPCs.
      // The publication generation also serializes deletion relative to the last CAS.
      if ((!run.quiesced && !await d1BackupCheckpointReady(sources.db, run.sourceStamp)) ||
          await backupPublicationGeneration(sources.control) !== run.deletionGeneration) return abandon(sources, storage, run, now);
      run.databaseCheckpointValidated = true;
      run.phase = { kind: "manifest", checkpointAt: phase.checkpointAt };
      break;
    }
    case "manifest":
      await stageBackupManifest(sources, run.attempt, run.head, phase.checkpointAt, now);
      run.phase = { kind: "verify", cursor: run.head };
      break;
    case "verify": {
      if (!phase.cursor) {
        run.phase = { kind: "publish" };
        break;
      }
      const manifest = await readBackupManifest(sources, run.attempt, now);
      const { previous } = await readBackupChunk(sources, manifest, phase.cursor, now);
      run.phase = { ...phase, cursor: previous };
      break;
    }
    case "publish":
      if (!await acceptBackupPublication(sources.control, run.deletionGeneration, run.attempt, now)) {
        return abandon(sources, storage, run, now);
      }
      clearRun(storage);
      return "complete";
  }
  saveRun(storage, run);
  return "continue";
}

export async function cleanupDueBackup(sources: Pick<BackupArchiveStore, "exports" | "keys">,
  storage: DurableObjectStorage, now: number) {
  const next = storage.sql.exec<{ id: string; hour: number; cursor: string | null }>(
    "SELECT id, hour, cursor FROM relay_backup_expiry_schedule WHERE expires_at <= ? ORDER BY expires_at, id LIMIT 1", now,
  ).toArray()[0];
  if (!next) return;
  // Key removal is first, and publication has the exact same absolute cutoff.
  await discardBackupKey(sources, next);
  const cursor = await pruneAbandonedBackupPage(sources.exports, next, next.cursor ?? undefined);
  if (cursor === null) storage.sql.exec("DELETE FROM relay_backup_expiry_schedule WHERE id = ?", next.id);
  else storage.sql.exec("UPDATE relay_backup_expiry_schedule SET cursor = ? WHERE id = ?", cursor, next.id);
}
