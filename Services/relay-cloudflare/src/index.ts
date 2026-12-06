import { pruneExpiredOperations } from "./account-storage";
import { backupMutationDeferred } from "./backup-quiescence";
import { backupConfigured, relayProtocol, relaySchema } from "./backup-job";
import { accountRequest, pruneExpiredAuthentication } from "./accounts";
import { configuration, inboxGenerationMoveFeature, lifecycleMode, writeLeaseControlsAvailable } from "./config";
import { error, json, RelayRequestError } from "./http";

import { accountRoute } from "./routes";
import { readyRestoreGate } from "./restore-interlock";
import { publishMoveIdentity } from "./move-reservation";
import { reportOperationalSignal } from "./telemetry-signals";
import { reportCapabilities, reportCleanup } from "./telemetry";
import { passkeyPage, passkeyScript, passkeyStyle, relayOperatorPage, relayOperatorScript, webAuthnScript }
  from "./passkey-page";
export { AccountRouter } from "./router";
export { RelayBackupJob } from "./backup-job";
export { RelayRestoreOperator } from "./restore-operator";


async function scheduledStorageCleanup(operation: Promise<void>) {
  try {
    await operation;
  } catch (cause) {
    if (!backupMutationDeferred(cause)) throw cause;
  }
}

export default {
  async scheduled(controller, env) {
    // Old triggers can still deliver events while their removal propagates.
    if ("RELAY_RESTORE_GENERATION" in env) return;
    const startedAt = Date.now();
    const config = configuration(env);
    const backup = backupConfigured(env);
    const maintenance = backup || lifecycleMode(env) ? env.BACKUP_JOB.getByName("hourly") : null;
    if (controller.cron === "0 * * * *") {
      if (backup) await maintenance?.kickoff(controller.scheduledTime);
      return;
    }
    if (!await readyRestoreGate({ db: env.ACCOUNT_DB, control: env.SECURITY_CONTROL })) {
      await reportCleanup(env, config, startedAt, "skipped");
      return;
    }
    const cutoff = Math.min(controller.scheduledTime, Date.now());
    const results = await Promise.allSettled([
      scheduledStorageCleanup(pruneExpiredAuthentication(env.ACCOUNT_DB, cutoff)),
      scheduledStorageCleanup(pruneExpiredOperations(env.ACCOUNT_DB, cutoff)),
      maintenance?.maintenance(),
    ]);
    const failed = results.some(result => result.status === "rejected");
    await reportCleanup(env, config, startedAt, failed ? "failure" : "success");
    if (failed) throw new Error("relay_cleanup_failed");
  },

  async fetch(request, env, ctx) {
    const startedAt = Date.now();
    const config = configuration(env);
    if (!config) return error(503, "relay_configuration_invalid");
    const url = new URL(request.url);
    const origin = request.headers.get("Origin");
    if (url.origin !== config.origin || (origin !== null && origin !== config.origin)) {
      return error(421, "relay_origin_mismatch");
    }
    const capabilities = request.method === "GET" && url.pathname === "/v1/capabilities";
    const restore = await readyRestoreGate({ db: env.ACCOUNT_DB, control: env.SECURITY_CONTROL });
    if (capabilities) ctx.waitUntil(reportCapabilities(env, config, startedAt, restore ? 200 : 503));
    if (!restore) {
      return error(503, "relay_restore_unavailable");
    }
    if (capabilities) {
      return json({ protocol: relayProtocol, schema: relaySchema, revision: config.revision, channel: config.channel,
        features: ["passkeys", "native-passkey-pkce-v1", "approved-endpoint-relay-v1", "frame-flow-control-v1",
          "opaque-account-state-v1", "pending-operation-inbox-v1", "canonical-relay-routes-v1", "live-source-account-move-v1",
          ...(writeLeaseControlsAvailable(env) ? [inboxGenerationMoveFeature] : [])] });
    }
    try {
      if (request.method === "GET") {
        if (url.pathname === "/v1/move-identity") return await publishMoveIdentity(env.SECURITY_CONTROL, config.origin);
        if (url.pathname === "/auth/login") return passkeyPage("login", url.searchParams);
        if (url.pathname === "/auth/register") return passkeyPage("register", url.searchParams);
        if (url.pathname === "/auth/passkey.js") return passkeyScript();
        if (url.pathname === "/auth/passkey.css") return passkeyStyle();
        if (url.pathname === "/auth/operator") return relayOperatorPage();
        if (url.pathname === "/auth/operator.js") return relayOperatorScript();
        if (url.pathname === "/auth/webauthn.js") return webAuthnScript();
      }
      const scoped = url.pathname.match(/^\/v1\/accounts\/([a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12})(\/[^?]+)$/);
      if (scoped?.[1] && scoped[2]) return await accountRoute(request, env, config, scoped[1], scoped[2], restore.generation);
      const response = await accountRequest(request, env, config, url.pathname);
      if (response.status === 429 &&
          (url.pathname === "/v1/passkeys/register/options" || url.pathname === "/v1/passkeys/login/options")) {
        ctx.waitUntil(reportOperationalSignal(env, config, startedAt, "auth_rate_limited"));
      }
      return response;
    } catch (cause) {
      if (cause instanceof RelayRequestError) return error(cause.status, cause.code);
      if (backupMutationDeferred(cause)) {
        ctx.waitUntil(reportOperationalSignal(env, config, startedAt, "backup_write_deferred"));
        return error(503, "relay_backup_write_deferred");
      }
      ctx.waitUntil(reportOperationalSignal(env, config, startedAt, "storage_unavailable"));
      console.error(JSON.stringify({ event: "relay_request_failed" }));
      return error(503, "relay_unavailable");
    }
  },
} satisfies ExportedHandler<Env>;
