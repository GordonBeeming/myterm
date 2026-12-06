import { readBackupChunk, readBackupManifest } from "./backup-archive";
import {
  backupPublicationGeneration, holdRestoreAcceptance, publishedBackup, recoverPendingBackupDeletion,
  releaseRestoreAcceptance, soleInterveningDeletion,
} from "./backup-publication";
import { reconcileBackupChunk, RestoreEvidenceError, verifyRestoreArchive, type VerifiedChunk } from "./backup-verification";
import { sha256, utf8 } from "./crypto";
import { acceptPausedRestore, pausedRestoreGate, readyRestoreGate, restoreEvidenceDrained } from "./restore-interlock";
import { d1BackupTables, restoreD1Row, type D1BackupTable } from "./backup-source";
import { canonicalBase64 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { acknowledgmentKey } from "./inbox-acknowledgements";
import { restoredWriteLeaseEvidence, type WriteLeaseAdoptionPin } from "./account-write-leases";
import { accountDeletion } from "./account-suppression";
import { deleteSuppressedAccountRows } from "./deleted-account-cleanup";
import { expiredSourceForwarding } from "./source-move-write-fence";
import { restoredInboxCheckpointIsCurrent } from "./inbox-mutation-checkpoint";
import { readStateWitness, sameState, stateSnapshot, currentState } from "./state-write-witness";

type RestoreInput = Parameters<typeof verifyRestoreArchive>[0];
type RecoverySpec = Parameters<typeof verifyRestoreArchive>[2];
type RestoreStore = RestoreInput & { target: D1Database };
type Session = { generation: string; hour: number; phase: "staging" | "staged" | "verified"; evidence_generation: string | null; last_verified_account: string | null;
  verify_index: number | null; verify_digest: string | null };

function restoreUnavailable(): never {
  throw new RestoreEvidenceError("relay_restore_verification_failed");
}

function freshTargetRequired(): never {
  throw new RestoreEvidenceError("relay_restore_fresh_target_required");
}

async function checkPausedRestoreEvidence(control: R2Bucket, generation: string) {
  const paused = await pausedRestoreGate(control, generation);
  if (!paused) restoreUnavailable();
  try {
    await recoverPendingBackupDeletion(control);
  } catch {
    throw new RestoreEvidenceError("relay_restore_deletion_recovery_pending");
  }
  if (!await restoreEvidenceDrained(control)) throw new RestoreEvidenceError("relay_restore_live_evidence_pending");
  return paused;
}

async function session(db: D1Database) {
  return db.prepare("SELECT generation, hour, phase, evidence_generation, last_verified_account, verify_index, verify_digest FROM relay_restore_import WHERE singleton = 1").first<Session>();
}

export async function beginRestore(store: RestoreStore, generation: string, hour: number) {
  if (!await pausedRestoreGate(store.control, generation)) restoreUnavailable();
  const existing = await session(store.target);
  if (existing) {
    if (existing.generation !== generation || existing.hour !== hour) restoreUnavailable();
    return;
  }
  // Stamp the fresh target with a deliberately non-matching gate before materializing
  // rows. It remains offline even if the operator loses or replaces the R2 marker.
  const stagingStamp = await sha256(utf8("restore-in-progress:" + generation));
  const [created] = await store.target.batch([
    store.target.prepare(`INSERT INTO relay_restore_import (singleton, generation, hour, phase)
      SELECT 1, ?, ?, 'staging'
      WHERE NOT EXISTS (SELECT 1 FROM accounts)
      AND NOT EXISTS (SELECT 1 FROM relay_restore_control)
      AND NOT EXISTS (SELECT 1 FROM relay_restore_staged_chunks)
      ON CONFLICT DO NOTHING RETURNING singleton`).bind(generation, hour),
    store.target.prepare(`INSERT INTO relay_restore_control (singleton, generation)
      SELECT 1, ? WHERE EXISTS (SELECT 1 FROM relay_restore_import WHERE singleton = 1 AND generation = ?)
      ON CONFLICT DO NOTHING`).bind(stagingStamp, generation),
  ]);
  if (!created?.results.length) restoreUnavailable();
}

export async function stageNextRestoreChunk(store: RestoreStore, generation: string, hour: number,
  expected: RecoverySpec, clock: () => number): Promise<"checked" | "staged"> {
  await beginRestore(store, generation, hour);
  const active = await session(store.target);
  if (!active || active.generation !== generation || active.hour !== hour) restoreUnavailable();
  await checkPausedRestoreEvidence(store.control, generation);
  if (active.phase !== "staging") return "staged";

  const evidenceStamp = await backupPublicationGeneration(store.control);
  if (active.evidence_generation !== null && evidenceStamp !== active.evidence_generation) freshTargetRequired();
  const receipt = await publishedBackup(store.control, hour, clock());
  if (!receipt) restoreUnavailable();
  const manifest = await readBackupManifest(store, receipt, clock());
  if (manifest.deployment !== expected.deployment || manifest.schema !== expected.schema || manifest.protocol !== expected.protocol) {
    restoreUnavailable();
  }
  const position = active.evidence_generation === null ? manifest.head :
    active.verify_index === null || active.verify_digest === null ? null : { index: active.verify_index, digest: active.verify_digest };
  if (!position) {
    if (!await pausedRestoreGate(store.control, generation) ||
        await backupPublicationGeneration(store.control) !== evidenceStamp) restoreUnavailable();
    await store.target.prepare(`UPDATE relay_restore_import SET phase = 'staged', evidence_generation = ?
      WHERE singleton = 1 AND generation = ? AND phase = 'staging'`).bind(evidenceStamp, generation).run();
    return "staged";
  }

  // The target stores only authenticated ciphertext references while validating the archive.
  const decoded = await readBackupChunk(store, manifest, position, clock());
  const chunk = await reconcileBackupChunk(store.control, decoded.records, clock());
  if (!await pausedRestoreGate(store.control, generation)) restoreUnavailable();
  const advancement = store.target.prepare(`UPDATE relay_restore_import SET evidence_generation = ?, verify_index = ?, verify_digest = ?
    WHERE singleton = 1 AND generation = ? AND phase = 'staging'
      AND evidence_generation IS ? AND verify_index IS ? AND verify_digest IS ?`)
    .bind(evidenceStamp, decoded.previous?.index ?? null, decoded.previous?.digest ?? null, generation,
      active.evidence_generation, active.verify_index, active.verify_digest);
  if (chunk.rows.length === 0) {
    await advancement.run();
  } else {
    await store.target.batch([
      store.target.prepare(`INSERT INTO relay_restore_staged_chunks (position, chunk_index, chunk_digest, table_name, router_name)
        VALUES (?, ?, ?, ?, ?) ON CONFLICT(position) DO NOTHING`)
        .bind(position.index, position.index, position.digest, chunk.table, chunk.router?.name ?? null),
      advancement,
    ]);
  }
  return "checked";
}

const importOrder: readonly D1BackupTable[] = [
  "accounts", "passkeys", "login_sessions", "registration_invitations", "backup_move_partitions",
  "opaque_account_state", "pending_operations", "relay_inbox_mutation_checkpoint", "source_move_aborts",
  "source_move_fences", "destination_move_installations", "account_write_leases", "inbox_acknowledgements",
];
const priority = `CASE table_name ${importOrder.map((table, index) => `WHEN '${table}' THEN ${index}`).join(" ")} ELSE ${importOrder.length} END`;

async function confirmedAck(control: R2Bucket, row: Record<string, unknown>) {
  const { account_id, issuer_id, operation_id, target_id, expires_at } = row;
  if (typeof account_id !== "string" || !endpointId(issuer_id) || !canonicalBase64(operation_id, 16) || !endpointId(target_id)) {
    restoreUnavailable();
  }
  const marker = await control.head(acknowledgmentKey(account_id, issuer_id, operation_id));
  if (!marker || marker.size !== 0 || marker.customMetadata?.targetEndpointId !== target_id ||
      marker.customMetadata?.expiresAt !== String(expires_at)) {
    throw new RestoreEvidenceError("relay_restore_acknowledgement_evidence_missing");
  }
}

export async function applyNextRestoreChunk(store: RestoreStore, generation: string, hour: number, clock: () => number,
  writeRouter: (chunk: VerifiedChunk) => Promise<void>): Promise<"applied" | "done"> {
  const active = await session(store.target);
  if (!active || active.phase !== "staged" || active.generation !== generation || active.hour !== hour) restoreUnavailable();
  await checkPausedRestoreEvidence(store.control, generation);
  const row = await store.target.prepare(`SELECT position, chunk_index, chunk_digest, router_name, table_name
      FROM relay_restore_staged_chunks ORDER BY CASE WHEN router_name IS NULL THEN 0 ELSE 1 END,
        ${priority}, position LIMIT 1`)
    .first<{ position: number; chunk_index: number; chunk_digest: string; router_name: string | null; table_name: string }>();
  if (!row) return "done";
  if (await backupPublicationGeneration(store.control) !== active.evidence_generation) freshTargetRequired();
  const receipt = await publishedBackup(store.control, active.hour, clock());
  if (!receipt) restoreUnavailable();
  const manifest = await readBackupManifest(store, receipt, clock());
  const result = await readBackupChunk(store, manifest, { index: row.chunk_index, digest: row.chunk_digest }, clock());
  const chunk = await reconcileBackupChunk(store.control, result.records, clock());
  if (chunk.table !== row.table_name || (chunk.router?.name ?? null) !== row.router_name) restoreUnavailable();
  const remove = store.target.prepare("DELETE FROM relay_restore_staged_chunks WHERE position = ?").bind(row.position);
  if (chunk.router) {
    await writeRouter(chunk);
    await remove.run();
    return "applied";
  }
  const table = d1BackupTables.find(value => value === chunk.table);
  if (!table) restoreUnavailable();
  if (table === "inbox_acknowledgements") {
    // The target keeps the existing SQL lease and acknowledgement guards. Current
    // verified R2 evidence already prevents replay and is retained outside the restore.
    for (const record of chunk.rows) {
      if (typeof record.expires_at === "number" && record.expires_at <= clock()) continue;
      await confirmedAck(store.control, record);
    }
    await remove.run();
  } else {
    await store.target.batch([...chunk.rows.map(record => restoreD1Row(store.target, table, record)), remove]);
  }
  return "applied";
}

export async function verifyRestoredStateEvidence(store: RestoreStore, accountId: string) {
  const witness = await readStateWitness(store.control, accountId);
  if (witness === null || witness?.record.state === "pending") {
    throw new RestoreEvidenceError("relay_restore_state_evidence_unavailable");
  }
  if (witness && !sameState(witness.record.current, await stateSnapshot(await currentState(store.target, accountId)))) {
    throw new RestoreEvidenceError("relay_restore_newer_state_missing");
  }
}

export async function reconcileNextRestoredAccount(store: RestoreStore, generation: string, hour: number,
  reconcileLifecycle: (accountId: string) => Promise<void>,
  purgeRouter: (accountId: string) => Promise<void>,
  verifyLeasePin: (accountId: string, pin: WriteLeaseAdoptionPin) => Promise<boolean>,
  now = Date.now()): Promise<"checked" | "verified" | "draining"> {
  const active = await session(store.target);
  if (!active || active.generation !== generation || active.hour !== hour) restoreUnavailable();
  const paused = await checkPausedRestoreEvidence(store.control, generation);
  // Account lifecycle publications started before the pause carry a five-second
  // provider deadline. Start the final journal reconciliation after those drain.
  if (now < paused.pausedAt + 5_000) return "draining";
  const currentEvidence = await backupPublicationGeneration(store.control);
  if (active.phase === "verified" && currentEvidence === active.evidence_generation) return "verified";
  if (active.phase === "staging" || await store.target.prepare("SELECT 1 FROM relay_restore_staged_chunks LIMIT 1").first()) {
    if (active.evidence_generation !== null && currentEvidence !== active.evidence_generation) freshTargetRequired();
    restoreUnavailable();
  }
  if (currentEvidence !== active.evidence_generation) {
    await store.target.prepare(`UPDATE relay_restore_import SET phase = 'staged', evidence_generation = ?, last_verified_account = NULL
      WHERE generation = ?`).bind(currentEvidence, generation).run();
    return "checked";
  }
  const account = await store.target.prepare(`SELECT id, role FROM accounts WHERE id > ? ORDER BY id LIMIT 1`)
    .bind(active.last_verified_account ?? "").first<{ id: string; role: "personal" | "operator" }>();
  if (!account) {
    await store.target.prepare("UPDATE relay_restore_import SET phase = 'verified' WHERE generation = ?").bind(generation).run();
    return "verified";
  }
  if (await accountDeletion(store.control, account.id) !== null) {
    await purgeRouter(account.id);
    await deleteSuppressedAccountRows({ db: store.target, control: store.control }, account.id);
  } else if (account.role === "personal" && await expiredSourceForwarding(store.control, account.id, now)) {
    await reconcileLifecycle(account.id);
  } else {
    await verifyRestoredStateEvidence(store, account.id);
    const pin = await restoredWriteLeaseEvidence({ db: store.target, control: store.control }, account.id);
    if (pin === null || (pin !== false && !await verifyLeasePin(account.id, pin))) {
      throw new RestoreEvidenceError("relay_restore_newer_lease_missing");
    }
    if (!await restoredInboxCheckpointIsCurrent({ db: store.target, control: store.control, accountId: account.id })) {
      throw new RestoreEvidenceError("relay_restore_newer_inbox_missing");
    }
    if (account.role === "personal") {
      await reconcileLifecycle(account.id);
      if (await accountDeletion(store.control, account.id) !== null) {
        await purgeRouter(account.id);
        await deleteSuppressedAccountRows({ db: store.target, control: store.control }, account.id);
        const successor = await soleInterveningDeletion(store.control, currentEvidence, account.id);
        if (successor) {
          await store.target.prepare(`UPDATE relay_restore_import SET evidence_generation = ?, last_verified_account = ?
            WHERE generation = ? AND evidence_generation = ?`).bind(successor, account.id, generation, currentEvidence).run();
          return "checked";
        }
        // More than the account we just reconciled may have changed. The next
        // turn rewinds the cursor and rechecks every still-active account.
      }
    }
  }
  await store.target.prepare("UPDATE relay_restore_import SET last_verified_account = ? WHERE generation = ?")
    .bind(account.id, generation).run();
  return "checked";
}

export async function acceptRestoredRelay(store: RestoreStore, generation: string, hour: number, now: number) {
  const active = await session(store.target);
  if (!active || active.phase !== "verified" || active.generation !== generation || active.hour !== hour ||
      active.evidence_generation === null) restoreUnavailable();
  const gate = await readyRestoreGate({ db: store.target, control: store.control });
  if (gate?.generation === generation) {
    await releaseRestoreAcceptance(store.control, generation);
    return;
  }
  const paused = await checkPausedRestoreEvidence(store.control, generation);
  if (!await holdRestoreAcceptance(store.control, generation, active.evidence_generation, hour, now)) restoreUnavailable();
  const stamped = await store.target.prepare(`UPDATE relay_restore_control SET generation = ? WHERE singleton = 1
    AND EXISTS (SELECT 1 FROM relay_restore_import WHERE singleton = 1 AND generation = ? AND hour = ?
      AND phase = 'verified' AND evidence_generation = ?) RETURNING singleton`)
    .bind(generation, generation, hour, active.evidence_generation).first();
  if (!stamped) restoreUnavailable();
  if (!await acceptPausedRestore(store.control, generation, paused.etag) &&
      (await readyRestoreGate({ db: store.target, control: store.control }))?.generation !== generation) restoreUnavailable();
  await releaseRestoreAcceptance(store.control, generation);
}
