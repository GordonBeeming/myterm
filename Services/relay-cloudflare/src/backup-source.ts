import { privateMovePartition, uuid } from "./move-reservation";

// Allowlist both tables and columns. Provider schema, activation tokens, one-time
// challenges, restore stamps, and control-bucket evidence are outside the archive.
const sources = {
  backup_move_partitions: { account: "account_id", columns: "account_id" },
  accounts: { account: "id", columns: "id, role, user_handle, created_at" },
  passkeys: { account: "account_id", columns: "id, account_id, hex(public_key) AS public_key, counter" },
  login_sessions: { account: "account_id", columns: "token_hash, account_id, expires_at" },
  registration_invitations: { account: "NULL", columns: "token_hash, expires_at" },
  opaque_account_state: { account: "account_id", columns: "account_id, revision, ciphertext" },
  pending_operations: { account: "account_id", columns: "account_id, issuer_id, operation_id, target_id, expires_at, ciphertext" },
  source_move_fences: { account: "account_id", columns: "account_id, request_id, ticket_digest, authorization_digest, finish_digest, " +
    "account_anchor, source_origin, source_signing_key, location_digest, authority_key, issuer_endpoint_id, " +
    "membership_sequence, membership_head, ticket_expiry, state_revision, pending_operations" },
  source_move_aborts: { account: "account_id", columns: "account_id, request_id, ticket_digest, expires_at" },
  destination_move_installations: { account: "account_id", columns: "account_id, commit_digest, snapshot_digest, install_nonce, " +
    "state_revision, pending_operations, sealed" },
  account_write_leases: { account: "account_id", columns: "account_id, anchor, authority_key, relay_origin, location_digest, " +
    "location_sequence, adoption_challenge, adopted_at, offer_challenge, offer_issued_at, renewal, offer_digest, expires_at" },
  inbox_acknowledgements: { account: "account_id", columns: "account_id, issuer_id, operation_id, target_id, expires_at" },
  relay_inbox_mutation_checkpoint: { account: "account_id", columns: "account_id, stamp" },
} as const;

export type D1BackupTable = keyof typeof sources;
type Column = string | number | null;
export type D1BackupRow = { cursor: number; accountId: string | null; row: Record<string, Column> };
export const d1BackupTables = Object.keys(sources) as D1BackupTable[];

const initialStamp = "0".repeat(64);

export async function d1BackupStamp(db: D1Database): Promise<string> {
  const row = await db.withSession("first-primary").prepare("SELECT stamp FROM relay_backup_source_stamp WHERE singleton = 1")
    .first<{ stamp: string }>();
  return row?.stamp ?? initialStamp;
}

export async function d1BackupCheckpointReady(db: D1Database, expectedStamp: string | null): Promise<boolean> {
  // Restore needs the independent lifecycle record. Receipt removal confirms it was written.
  const result = await db.withSession("first-primary").prepare(`
    SELECT COALESCE((SELECT stamp FROM relay_backup_source_stamp WHERE singleton = 1), ?) = ?
      AND NOT EXISTS (SELECT 1 FROM relay_pending_lifecycle_registration) AS ready
  `).bind(initialStamp, expectedStamp).first<number>("ready");
  return result === 1;
}

export async function d1BackupPage(db: D1Database, table: D1BackupTable, after: number | null): Promise<D1BackupRow[]> {
  if (!Object.hasOwn(sources, table) || (after !== null && !Number.isSafeInteger(after))) throw new Error("relay_backup_invalid_page");
  const { account, columns } = sources[table];
  // Directory rows have a larger relay payload limit than inbox rows.
  const limit = table === "opaque_account_state" ? 8 : 32;
  const where = after === null ? "" : " WHERE rowid > ?";
  const query = db.withSession("first-primary").prepare(
    `SELECT rowid AS cursor, ${account} AS backupAccount, ${columns} FROM ${table}${where} ORDER BY rowid LIMIT ${limit}`,
  );
  const page = await (after === null ? query : query.bind(after)).all<Record<string, Column>>();
  return page.results.map(({ cursor, backupAccount, ...row }) => {
    if (typeof cursor !== "number" || !Number.isSafeInteger(cursor) ||
        (backupAccount !== null && typeof backupAccount !== "string")) throw new Error("relay_backup_invalid_row");
    return { cursor, accountId: backupAccount, row };
  });
}

export async function registerMoveBackupPartition(db: D1Database, accountId: string) {
  if (!uuid.test(accountId)) throw new Error("relay_backup_invalid_router");
  await db.prepare("INSERT OR IGNORE INTO backup_move_partitions VALUES (?)").bind(accountId).run();
  return true;
}

export async function backupAccountRouters(db: D1Database, after: string | null, limit = 32) {
  if (!Number.isInteger(limit) || limit < 1 || limit > 32) throw new Error("relay_backup_invalid_page");
  const prefix = privateMovePartition("");
  const moveAfter = after?.startsWith(prefix) ? after.slice(prefix.length) : "";
  const includeMove = after === null || after < prefix || after.startsWith(prefix) ? 1 : 0;
  const rows = await db.withSession("first-primary").prepare(`
    WITH current_accounts AS (SELECT id AS name, id AS accountId FROM accounts
      WHERE role = 'personal' AND id > ? ORDER BY id LIMIT ?),
    reserved AS (SELECT ? || account_id AS name, account_id AS accountId FROM backup_move_partitions
      WHERE ? = 1 AND account_id > ? ORDER BY account_id LIMIT ?),
    installed AS (SELECT ? || account_id AS name, account_id AS accountId FROM destination_move_installations
      WHERE ? = 1 AND account_id > ? ORDER BY account_id LIMIT ?)
    SELECT name, accountId FROM current_accounts UNION SELECT name, accountId FROM reserved
      UNION SELECT name, accountId FROM installed ORDER BY name LIMIT ?
  `).bind(after ?? "", limit, prefix, includeMove, moveAfter, limit, prefix, includeMove, moveAfter, limit, limit)
    .all<{ name: string; accountId: string }>();
  return rows.results;
}

export function restoreD1Row(db: D1Database, table: D1BackupTable, row: Record<string, unknown>) {
  const fields = sources[table].columns.split(", ").map(column => column.split(" AS ").at(-1)!);
  if (Object.keys(row).length !== fields.length) throw new Error("relay_restore_invalid_row");
  const values = fields.map(name => {
    if (!Object.hasOwn(row, name)) throw new Error("relay_restore_invalid_row");
    const value = row[name];
    if (table === "passkeys" && name === "public_key") {
      if (typeof value !== "string" || !/^(?:[A-F0-9]{2})+$/.test(value)) throw new Error("relay_restore_invalid_row");
      return Uint8Array.from(value.match(/../g)!, byte => Number.parseInt(byte, 16)).buffer;
    }
    if (typeof value !== "string" && typeof value !== "number" && value !== null) throw new Error("relay_restore_invalid_row");
    return value;
  });
  return db.prepare(`INSERT INTO ${table} (${fields.join(", ")}) VALUES (${fields.map(() => "?").join(", ")})`)
    .bind(...values);
}
