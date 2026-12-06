import { accountDeletion, endpointRevocation } from "./account-suppression";
import { readBackupChunk, readBackupManifest, type BackupArchiveStore, type BackupPosition } from "./backup-archive";
import { backupPublicationGeneration, publishedBackup } from "./backup-publication";
import { routerBackupTables } from "./backup-router-source";
import { d1BackupTables } from "./backup-source";
import { canonicalBase64 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { acknowledgmentKey } from "./inbox-acknowledgements";
import { privateMovePartition, uuid } from "./move-reservation";
import { expiredSourceForwarding } from "./source-move-write-fence";
import { readStateWitness, sameState, stateSnapshot } from "./state-write-witness";

type RestoreSource = BackupArchiveStore & { control: R2Bucket };
type RecoverySpec = { deployment: string; schema: number; protocol: number };
type RouterRef = { name: string; accountId: string };
export type VerifiedChunk = { table: string; router?: RouterRef; rows: Record<string, unknown>[] };

export class RestoreEvidenceError extends Error {
  constructor(readonly code: "relay_restore_verification_failed" | "relay_restore_newer_state_missing" |
    "relay_restore_state_evidence_unavailable" | "relay_restore_newer_lease_missing" | "relay_restore_newer_inbox_missing" |
    "relay_restore_acknowledgement_evidence_missing" | "relay_restore_fresh_target_required" | "relay_restore_deletion_recovery_pending" |
    "relay_restore_live_evidence_pending") {
    super(code);
  }
}

function fail(): never {
  throw new RestoreEvidenceError("relay_restore_verification_failed");
}

function structure(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) fail();
  return value as Record<string, unknown>;
}

function futureExpiry(value: unknown, now: number): boolean {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value <= 0) fail();
  return now < value;
}

function accountRef(value: unknown): string {
  if (typeof value !== "string" || !uuid.test(value)) fail();
  return value;
}

function opaqueId(value: unknown): string {
  if (!endpointId(value)) fail();
  return value;
}

async function reconcileDbRow(control: R2Bucket, table: string, row: Record<string, unknown>, now: number) {
  if (table === "registration_invitations") {
    return futureExpiry(row.expires_at, now) && await control.head("registration-invitations/consumed/v1/" + opaqueId(row.token_hash)) === null;
  }
  const accountId = accountRef(table === "accounts" ? row.id : row.account_id);
  if (await accountDeletion(control, accountId) !== null || await expiredSourceForwarding(control, accountId, now)) return false;
  if (table === "opaque_account_state") {
    const witness = await readStateWitness(control, accountId);
    if (witness === null || witness?.record.state === "pending") {
      throw new RestoreEvidenceError("relay_restore_state_evidence_unavailable");
    }
    if (witness) {
      if (typeof row.revision !== "number" || !Number.isSafeInteger(row.revision) || typeof row.ciphertext !== "string") fail();
      if (!sameState(witness.record.current, await stateSnapshot({ revision: row.revision, ciphertext: row.ciphertext }))) {
        throw new RestoreEvidenceError("relay_restore_newer_state_missing");
      }
    }
  }
  if (table === "login_sessions" || table === "source_move_aborts") return futureExpiry(row.expires_at, now);
  if (table !== "pending_operations") return true;
  if (!futureExpiry(row.expires_at, now)) return false;
  const issuer = opaqueId(row.issuer_id);
  const target = opaqueId(row.target_id);
  const operation = row.operation_id;
  if (!canonicalBase64(operation, 16)) fail();
  return await control.head(acknowledgmentKey(accountId, issuer, operation)) === null &&
    await endpointRevocation(control, accountId, issuer) === null &&
    await endpointRevocation(control, accountId, target) === null;
}

async function reconcileRouterRow(control: R2Bucket, router: RouterRef, table: string, record: Record<string, unknown>, now: number) {
  if (table === "endpoints") {
    const row = structure(record.row);
    const suppression = await endpointRevocation(control, router.accountId, opaqueId(row.id));
    // Keep the endpoint identity in the restored routing state with its relay access disabled.
    // The current suppression record prevents re-admission even if an old proof is replayed.
    if (suppression) return { ...record, row: { ...row, relay_enabled: 0 } };
  }
  if (table === "move_metadata" && record.cursor === "source-move-forwarding-v1") {
    const row = structure(record.row);
    if (!futureExpiry(row.expiresAt, now)) return { ...record, row: { expiresAt: row.expiresAt } };
  }
  return record;
}

export async function reconcileBackupChunk(control: R2Bucket, value: unknown, now: number): Promise<VerifiedChunk> {
  const item = structure(value);
  if (typeof item.table !== "string" || !Array.isArray(item.rows) || item.rows.length > 32) fail();
  const table = item.table;
  const rows: Record<string, unknown>[] = [];
  if (item.router === undefined) {
    if (!d1BackupTables.some(name => name === table)) fail();
    for (const value of item.rows) {
      const row = structure(value);
      if (await reconcileDbRow(control, table, row, now)) rows.push(row);
    }
    return { table, rows };
  }
  if (!routerBackupTables.some(name => name === table)) fail();
  const source = structure(item.router);
  const accountId = accountRef(source.accountId);
  if (source.name !== accountId && source.name !== privateMovePartition(accountId)) fail();
  const router = { name: source.name, accountId };
  if (await accountDeletion(control, accountId) === null && !await expiredSourceForwarding(control, accountId, now)) {
    for (const value of item.rows) rows.push(await reconcileRouterRow(control, router, table, structure(value), now));
  }
  return { table, router, rows };
}

// Consumers may stage these records only in an isolated target. Routes can be opened
// only after staging, applying the current lifecycle authority, and accepting a restore generation.
export async function verifyRestoreArchive(source: RestoreSource, hour: number, expected: RecoverySpec, clock: () => number,
  consume: (chunk: VerifiedChunk, position: BackupPosition) => void | Promise<void>) {
  const generation = await backupPublicationGeneration(source.control);
  const receipt = await publishedBackup(source.control, hour, clock());
  if (!receipt) fail();
  const manifest = await readBackupManifest(source, receipt, clock());
  if (manifest.deployment !== expected.deployment || manifest.schema !== expected.schema || manifest.protocol !== expected.protocol) fail();
  let position = manifest.head;
  let chunks = 0;
  let rows = 0;
  while (position) {
    const chunk = await readBackupChunk(source, manifest, position, clock());
    const verified = await reconcileBackupChunk(source.control, chunk.records, clock());
    if (verified.rows.length) await consume(verified, position);
    chunks++;
    rows += verified.rows.length;
    position = chunk.previous;
  }
  if (await backupPublicationGeneration(source.control) !== generation || clock() >= manifest.expiresAt) fail();
  return { version: manifest.version, revision: manifest.revision, schema: manifest.schema, protocol: manifest.protocol,
    chunks, rows, checkpointAt: manifest.checkpointAt, expiresAt: manifest.expiresAt };
}
