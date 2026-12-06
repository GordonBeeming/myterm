import { WorkerEntrypoint } from "cloudflare:workers";
import { backupConfigured, relayArchiveSchema, relayProtocol } from "./backup-job";
import { routerBackupTables } from "./backup-router-source";
import { initializeBackupPublication } from "./backup-publication";
import { configuration, lifecycleMode } from "./config";
import { lifecycleBaselineComplete } from "./lifecycle-baseline";
import { privateMovePartition } from "./move-reservation";
import { readyRestoreGate } from "./restore-interlock";
import { acceptRestoredRelay, applyNextRestoreChunk, reconcileNextRestoredAccount, stageNextRestoreChunk } from "./restore-import";

// Bind this entrypoint only to an authenticated operator driver on an isolated Worker
// deployment. The relay's public fetch handler does not route requests to it.
export class RelayRestoreOperator extends WorkerEntrypoint<Env> {
  async initializeFreshControl(): Promise<void> {
    if (!configuration(this.env) || lifecycleMode(this.env) !== "bootstrap" ||
        (await readyRestoreGate({ db: this.env.ACCOUNT_DB, control: this.env.SECURITY_CONTROL }))?.generation !== null) {
      throw new Error("relay_restore_unavailable");
    }
    await initializeBackupPublication(this.env.SECURITY_CONTROL);
  }

  async step(generation: string, hour: number, action: "stage" | "apply" | "reconcile" | "accept"): Promise<string> {
    const env = this.env as Env & { RELAY_RESTORE_GENERATION?: string };
    const config = configuration(env);
    const backup = backupConfigured(env);
    if (env.RELAY_RESTORE_GENERATION !== generation || !config || !backup ||
        !await lifecycleBaselineComplete(env.SECURITY_CONTROL, config.origin)) throw new Error("relay_restore_unavailable");
    const resources = { target: env.ACCOUNT_DB, control: env.SECURITY_CONTROL, exports: env.BACKUP_EXPORTS,
      keys: env.BACKUP_KEYS, wrappingKey: backup.wrappingKey, previousWrappingKey: backup.previousWrappingKey };
    switch (action) {
      case "stage":
        return stageNextRestoreChunk(resources, generation, hour, { deployment: config.origin, schema: relayArchiveSchema,
          protocol: relayProtocol }, Date.now);
      case "apply":
        return applyNextRestoreChunk(resources, generation, hour, Date.now, async chunk => {
          const router = chunk.router;
          const table = routerBackupTables.find(name => name === chunk.table);
          if (!router || !table) throw new Error("relay_restore_invalid_router_page");
          await env.ACCOUNT_ROUTER.getByName(router.name).mountRestorePage(generation, table, JSON.stringify(chunk.rows));
        });
      case "reconcile":
        return reconcileNextRestoredAccount(resources, generation, hour,
          id => env.ACCOUNT_ROUTER.getByName(id).reconcileRestoredLifecycle(id, generation), async id => {
            await env.ACCOUNT_ROUTER.getByName(id).purgeAfterAccountDeletion(id);
            await env.ACCOUNT_ROUTER.getByName(privateMovePartition(id)).purgeAfterAccountDeletion(id);
          }, (id, pin) => env.ACCOUNT_ROUTER.getByName(id).restoredLeasePinMatches(id, generation, pin));
      case "accept":
        await acceptRestoredRelay(resources, generation, hour, Date.now());
        return "accepted";
    }
    throw new Error("relay_restore_unavailable");
  }
}
