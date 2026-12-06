const sqlTables = {
  account_state: "singleton, anchor, suspended, last_contact, grace_deadline",
  account_approver: "singleton, endpoint_id",
  endpoints: "id, signing_key, kind, relay_enabled, revision",
  canonical_routing_checkpoint: "singleton, location_digest, location_sequence, sequence, digest",
  canonical_routing_tombstones: "endpoint_id",
  pending_endpoint_suppressions: "endpoint_id",
} as const;

const moveKeys = [
  "account-write-lease-adoption-v1",
  "destination-move-activation-receipt-v1",
  "destination-move-activation-v1",
  "destination-move-commit-v1",
  "destination-move-install-progress-v1",
  "destination-move-prepared-v1",
  "destination-move-private-partition",
  "destination-move-reservation-v1",
  "destination-move-stage-v1",
  "destination-recovery-cancellation-v1",
  "pending-routing-removal-page-v1",
  "source-move-forwarding-v1",
  "source-recovery-retirement-v1",
];
const moveChunkPrefix = "destination-move-chunk-v1/";
const kvStamp = "relay-backup-kv-stamp";
const emptyStamp = "0".repeat(64);
const sqlStampQuery = "SELECT stamp FROM relay_backup_router_stamp WHERE singleton = 1";

export type RouterBackupTable = keyof typeof sqlTables | "move_metadata" | "move_chunks";
export const routerBackupTables: RouterBackupTable[] = [
  ...Object.keys(sqlTables) as (keyof typeof sqlTables)[], "move_metadata", "move_chunks",
];

function initializeRouterStamp(storage: DurableObjectStorage) {
  const sql = storage.sql;
  if (sql.exec("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'relay_backup_router_stamp'").toArray().length) return;
  sql.exec("CREATE TABLE IF NOT EXISTS relay_backup_router_stamp (singleton INTEGER PRIMARY KEY, stamp TEXT NOT NULL) STRICT");
  for (const table of Object.keys(sqlTables)) {
    for (const event of ["INSERT", "UPDATE", "DELETE"]) {
      const changed = table === "account_state" && event === "UPDATE"
        ? " WHEN OLD.anchor IS NOT NEW.anchor OR OLD.suspended IS NOT NEW.suspended" : "";
      sql.exec(`CREATE TRIGGER IF NOT EXISTS relay_backup_router_${table}_${event.toLowerCase()} AFTER ${event} ON ${table}${changed}
        BEGIN
          INSERT INTO relay_backup_router_stamp VALUES (1, lower(hex(randomblob(32))))
          ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
        END`);
    }
  }
}

export function routerBackupStamp(storage: DurableObjectStorage): string {
  initializeRouterStamp(storage);
  const sqlStamp = storage.sql.exec<{ stamp: string }>(sqlStampQuery).toArray()[0]?.stamp ?? emptyStamp;
  return sqlStamp + ":" + (storage.kv.get<string>(kvStamp) ?? emptyStamp);
}

// Synchronous writes in one turn commit together, including when the caller is already
// inside transactionSync. Any mutation of allowlisted move data must use these functions.
export function putRouterBackupValue<T>(storage: DurableObjectStorage, key: string, value: T) {
  if (!moveKeys.includes(key) && !key.startsWith(moveChunkPrefix)) throw new Error("relay_backup_invalid_router_key");
  storage.kv.put(key, value);
  storage.kv.put(kvStamp, crypto.randomUUID());
}

export function deleteRouterBackupValue(storage: DurableObjectStorage, key: string) {
  if (!moveKeys.includes(key) && !key.startsWith(moveChunkPrefix)) throw new Error("relay_backup_invalid_router_key");
  if (storage.kv.delete(key)) storage.kv.put(kvStamp, crypto.randomUUID());
}

type Json = string | number | boolean | null | { [key: string]: Json } | Json[];
type BackupRouterRow = { cursor: string | number; row: Json };

function encodeBackupBytes(bytes: Uint8Array): string {
  let encoded = "";
  for (let offset = 0; offset < bytes.length; offset += 8_192) {
    encoded += String.fromCharCode(...bytes.subarray(offset, offset + 8_192));
  }
  return btoa(encoded);
}

function moveStorageRow(cursor: string, value: unknown): BackupRouterRow {
  const encoded = JSON.stringify(value, (_, item: unknown) => {
    if (item instanceof ArrayBuffer) return { backupBuffer: encodeBackupBytes(new Uint8Array(item)) };
    if (item instanceof Uint8Array) return { backupBytes: encodeBackupBytes(item) };
    return item;
  });
  return { cursor, row: JSON.parse(encoded) as Json };
}

export function routerBackupSourcePage(storage: DurableObjectStorage, table: RouterBackupTable, after: string | number | null) {
  if (!routerBackupTables.includes(table)) throw new Error("relay_backup_invalid_router_page");
  return storage.transactionSync(() => {
    const stamp = routerBackupStamp(storage);
    let rows: BackupRouterRow[];
    if (table === "move_metadata") {
      if (after !== null && typeof after !== "string") throw new Error("relay_backup_invalid_router_page");
      rows = [];
      for (const key of moveKeys.filter(key => after === null || key > after).sort()) {
        const value = storage.kv.get(key);
        if (value !== undefined) rows.push(moveStorageRow(key, value));
        if (rows.length === 4) break;
      }
    } else if (table === "move_chunks") {
      if (after !== null && typeof after !== "string") throw new Error("relay_backup_invalid_router_page");
      const page = storage.kv.list({ prefix: moveChunkPrefix, startAfter: after ?? undefined, limit: 4 });
      rows = Array.from(page, ([key, value]) => moveStorageRow(key, value));
    } else {
      if (after !== null && (typeof after !== "number" || !Number.isSafeInteger(after))) {
        throw new Error("relay_backup_invalid_router_page");
      }
      const where = after === null ? "" : " WHERE rowid > ?";
      // The current non-restored lifecycle journal is authoritative for these clocks.
      const columns = table === "account_state"
        ? "singleton, anchor, suspended, NULL AS last_contact, NULL AS grace_deadline" : sqlTables[table];
      const args = after === null ? [] : [after];
      rows = storage.sql.exec<{ cursor: number; [key: string]: string | number | null }>(
        `SELECT rowid AS cursor, ${columns} FROM ${table}${where} ORDER BY rowid LIMIT 32`, ...args,
      ).toArray().map(({ cursor, ...row }) => ({ cursor, row }));
    }
    return { stamp, rows };
  });
}

const restoreRouterGeneration = "relay-restore-router-generation";

function restoreValue(value: unknown): unknown {
  if (!value || typeof value !== "object") return value;
  if (Array.isArray(value)) return value.map(restoreValue);
  const record = value as Record<string, unknown>;
  const binaryKey = Object.keys(record).length === 1 && (Object.hasOwn(record, "backupBuffer") ? "backupBuffer" :
    Object.hasOwn(record, "backupBytes") ? "backupBytes" : null);
  if (binaryKey) {
    const encoded = record[binaryKey];
    if (typeof encoded !== "string") throw new Error("relay_restore_invalid_router_binary");
    const bytes = Uint8Array.from(atob(encoded), byte => byte.charCodeAt(0));
    if (encodeBackupBytes(bytes) !== encoded) throw new Error("relay_restore_invalid_router_binary");
    return binaryKey === "backupBytes" ? bytes : bytes.buffer;
  }
  return Object.fromEntries(Object.entries(record).map(([key, value]) => [key, restoreValue(value)]));
}

export function restoreRouterSourcePage(storage: DurableObjectStorage, generation: string, table: RouterBackupTable,
  records: readonly Record<string, unknown>[]) {
  if (!routerBackupTables.includes(table)) throw new Error("relay_restore_invalid_router_page");
  storage.transactionSync(() => {
    const existing = storage.kv.get<string>(restoreRouterGeneration);
    if (existing !== generation) {
      if (existing !== undefined || storage.sql.exec("SELECT 1 FROM account_state WHERE anchor IS NOT NULL").toArray().length ||
          storage.sql.exec("SELECT 1 FROM endpoints LIMIT 1").toArray().length ||
          moveKeys.some(key => storage.kv.get(key) !== undefined)) throw new Error("relay_restore_router_not_vacant");
      storage.kv.put(restoreRouterGeneration, generation);
    }
    for (const record of records) {
      if (table === "move_metadata" || table === "move_chunks") {
        const key = record.cursor;
        if (typeof key !== "string" ||
            (table === "move_metadata" ? !moveKeys.includes(key) : !key.startsWith(moveChunkPrefix))) {
          throw new Error("relay_restore_invalid_router_key");
        }
        putRouterBackupValue(storage, key, restoreValue(record.row));
        continue;
      }
      const row = record.row;
      if (!row || typeof row !== "object" || Array.isArray(row)) throw new Error("relay_restore_invalid_router_row");
      const fields = sqlTables[table].split(", ");
      const values = fields.map(name => {
        const field = (row as Record<string, unknown>)[name];
        if (typeof field !== "string" && typeof field !== "number" && field !== null) {
          throw new Error("relay_restore_invalid_router_row");
        }
        return field;
      });
      storage.sql.exec(`INSERT OR REPLACE INTO ${table} (${sqlTables[table]}) VALUES (${fields.map(() => "?").join(", ")})`, ...values);
    }
  });
}
