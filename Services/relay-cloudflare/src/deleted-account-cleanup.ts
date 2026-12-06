import { accountDeletion, activeDeletionKey, listActiveDeletions } from "./account-suppression";
import { uuid } from "./move-reservation";
import { expiredSourceForwarding } from "./source-move-write-fence";

type CleanupScope = { db: D1Database; control: R2Bucket };
const activeControlPrefixes = ["relay-write-leases/adopted/v1/", "relay-write-leases/installed/v1/",
  "relay-write-leases/account-state/v1/", "relay-write-leases/inbox-mutation/v1/", "relay-write-leases/source-fence/v1/"];

const activeAccountTables = ["source_move_fences", "destination_move_installations", "account_write_leases",
  "inbox_acknowledgements", "backup_move_partitions"];

export async function deleteSuppressedAccountRows({ db, control }: CleanupScope, accountId: string): Promise<boolean> {
  if (!uuid.test(accountId)) throw new Error("relay_account_cleanup_invalid");
  const deletedAt = await accountDeletion(control, accountId);
  if (deletedAt === null) return false;

  await removeAccountRows(db, accountId, deletedAt);
  return true;
}

async function removeAccountRows(db: D1Database, accountId: string, deletedAt: number) {
  // Remove active dependencies then the account. The permit exists exclusively
  // within this transaction and cannot bypass protection for any other account.
  await db.batch([
    db.prepare("INSERT INTO relay_active_deletion_permit VALUES (?, ?)").bind(accountId, deletedAt),
    ...activeAccountTables.map(table => db.prepare(`DELETE FROM ${table} WHERE account_id = ?`).bind(accountId)),
    db.prepare("DELETE FROM accounts WHERE id = ?").bind(accountId),
    db.prepare("DELETE FROM relay_active_deletion_permit WHERE account_id = ?").bind(accountId),
  ]);
}

// A retired predecessor keeps current, independent retirement authority. Its active
// records become dispensable only at the original forwarding deadline.
export async function purgeExpiredSourceRecords(
  scope: CleanupScope, accountId: string, now: number, cleanupRouters: () => Promise<void>,
) {
  if (!uuid.test(accountId)) return false;
  const expiry = (await expiredSourceForwarding(scope.control, accountId, now))?.forwardingExpiresAt;
  if (expiry === undefined || expiry === null) return false;
  await scope.control.delete(activeControlPrefixes.filter(prefix => !prefix.endsWith("source-fence/v1/"))
    .map(prefix => prefix + accountId).concat("relay-lifecycle/v1/" + accountId));
  // Keep the account discoverable by both the live sweep and restore cursor
  // until the control records and both Durable Object partitions are gone.
  await cleanupRouters();
  await removeAccountRows(scope.db, accountId, expiry);
  return true;
}

export async function finishActiveDeletion(scope: CleanupScope, accountId: string, timestamp: number,
  cleanupRouters: (accountId: string) => Promise<void>) {
  if (!uuid.test(accountId) || await accountDeletion(scope.control, accountId) !== timestamp) {
    throw new Error("relay_active_deletion_evidence_invalid");
  }
  await cleanupRouters(accountId);
  if (!await deleteSuppressedAccountRows(scope, accountId)) throw new Error("relay_active_deletion_evidence_invalid");
  await scope.control.delete([...activeControlPrefixes.map(prefix => prefix + accountId), activeDeletionKey(accountId, timestamp)]);
}

export async function cleanupSuppressedAccounts(scope: CleanupScope, cursor: string | undefined,
  cleanupRouters: (accountId: string) => Promise<void>) {
  const page = await listActiveDeletions(scope.control, cursor);
  let failures = 0;
  for (const task of page.tasks) {
    try {
      await finishActiveDeletion(scope, task.accountId, task.timestamp, cleanupRouters);
    } catch {
      // Keep this ticket for a retry and continue with the rest of the page.
      failures++;
    }
  }
  return { cursor: page.cursor, failures };
}
