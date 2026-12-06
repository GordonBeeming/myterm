const leaseDurationMs = 30_000;
const clockMs = "unixepoch('subsec') * 1000";

export async function acquireBackupWriteLease(db: D1Database, owner: string) {
  return await db.prepare(`INSERT INTO relay_backup_write_lease (singleton, owner, expires_at)
    VALUES (1, ?, ${clockMs} + ?) ON CONFLICT(singleton) DO UPDATE
      SET owner = excluded.owner, expires_at = excluded.expires_at
    WHERE relay_backup_write_lease.expires_at <= ${clockMs}
    RETURNING expires_at`).bind(owner, leaseDurationMs).first<number>("expires_at");
}

export async function backupWriteLeaseActive(db: D1Database, owner: string) {
  return !!await db.withSession("first-primary").prepare(`SELECT 1 FROM relay_backup_write_lease
    WHERE singleton = 1 AND owner = ? AND expires_at > ${clockMs}`).bind(owner).first();
}

export async function releaseBackupWriteLease(db: D1Database, owner: string) {
  await db.prepare("DELETE FROM relay_backup_write_lease WHERE singleton = 1 AND owner = ?").bind(owner).run();
}

export function backupMutationDeferred(cause: unknown): boolean {
  return cause instanceof Error && cause.message.includes("relay_backup_write_quiesced");
}
