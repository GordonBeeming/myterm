import { canonicalBase64, fromBase64Url } from "../src/crypto.ts";
import { bearer, error, json, parseObject, readJsonBody } from "../src/http.ts";

const restoreActions = new Set(["stage", "apply", "reconcile", "accept"]);
const diagnosticCodes = new Set([
  "relay_restore_newer_state_missing", "relay_restore_state_evidence_unavailable",
  "relay_restore_newer_inbox_missing", "relay_restore_newer_lease_missing",
  "relay_restore_acknowledgement_evidence_missing", "relay_lifecycle_restore_mismatch",
  "relay_restore_fresh_target_required", "relay_restore_deletion_recovery_pending", "relay_restore_live_evidence_pending",
]);

// This driver requires Cloudflare Access in front of its operator-only hostname.
// The relay itself still exposes no restore HTTP route.
export default {
  async fetch(request, env) {
    if (request.method !== "POST" || new URL(request.url).pathname !== "/recovery") return error(404, "route_not_found");
    const supplied = bearer(request);
    const token = env.RELAY_RESTORE_DRIVER_TOKEN;
    if (!canonicalBase64(token, 32) || !canonicalBase64(supplied, 32) ||
        !crypto.subtle.timingSafeEqual(fromBase64Url(supplied), fromBase64Url(token))) {
      return error(403, "relay_restore_operator_required");
    }
    try {
      const { action, generation, hour } = parseObject(await readJsonBody(request, 1024));
      if (action === "initialize") {
        await env.RELAY_RESTORE_OPERATOR.initializeFreshControl();
        return json({ result: "initialized" });
      }
      if (!restoreActions.has(action) || typeof generation !== "string" || !/^[0-9a-f]{64}$/.test(generation) ||
          !Number.isSafeInteger(hour) || hour < 0 || hour % 3_600_000 !== 0) return error(400, "relay_restore_request_invalid");
      const result = await env.RELAY_RESTORE_OPERATOR.step(generation, hour, action);
      return json({ result });
    } catch (cause) {
      const code = cause?.code ?? cause?.message;
      return error(409, diagnosticCodes.has(code) ? code : "relay_restore_step_failed");
    }
  },
};
