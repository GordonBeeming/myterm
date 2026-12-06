import { initializeLifecycle } from "./account-lifecycle";
import { readyRestoreGate } from "./restore-interlock";

export async function completePendingLifecycleRegistration(db: D1Database, control: R2Bucket, accountId: string) {
  const pending = await db.prepare(`SELECT p.registered_at, p.generation
      FROM relay_pending_lifecycle_registration p JOIN accounts a ON p.account_id = a.id
      WHERE p.account_id = ? AND a.role = 'personal' AND a.created_at = p.registered_at`)
    .bind(accountId).first<{ registered_at: number; generation: string | null }>();
  if (!pending) return null;
  const restore = await readyRestoreGate({ db, control });
  if (!restore || restore.generation !== pending.generation) throw new Error("relay_lifecycle_registration_unavailable");
  // This receipt can only come from a new registration's committed D1 transaction.
  // It is deliberately absent from recovery exports and import projections.
  const head = await initializeLifecycle(control, accountId, {
    registeredAt: pending.registered_at, anchor: null, lastContact: null, graceDeadline: null,
    suspended: false, settings: [], move: null, closureAt: null,
  });
  await db.prepare(`DELETE FROM relay_pending_lifecycle_registration WHERE account_id = ?
      AND registered_at = ? AND generation IS ?`).bind(accountId, pending.registered_at, pending.generation).run();
  return head;
}
