import type { Configuration } from "./config";
import { base64Url, canonicalBase64, fromBase64Url, utf8 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { uuid } from "./move-reservation";
import { destination, sendLog, text, type TelemetryBindings } from "./telemetry";

type SignalBindings = Env & TelemetryBindings & { RELAY_TELEMETRY_REFERENCE_KEY?: string };
type SecurityAction = "account_delete" | "automatic_close" | "endpoint_revocation";
const securityActions = new Set<SecurityAction>(["account_delete", "automatic_close", "endpoint_revocation"]);
const operationSignals = {
  auth_rate_limited: { outcome: "limited", severity: 13 },
  storage_unavailable: { outcome: "failure", severity: 17 },
  backup_write_deferred: { outcome: "deferred", severity: 13 },
} as const;
type OperationalSignal = keyof typeof operationSignals;

async function reference(
  key: CryptoKey, deploymentOrigin: string, kind: "account" | "endpoint", accountId: string, endpoint?: string,
): Promise<string> {
  const message = ["myterm-relay-telemetry-reference-v1", deploymentOrigin, kind, accountId, endpoint ?? ""].join("\0");
  const mac = await crypto.subtle.sign("HMAC", key, utf8(message));
  return base64Url(new Uint8Array(mac));
}

// Call only after committing suppression for a verified account or endpoint.
export async function reportSecurityAudit(
  env: SignalBindings, config: Configuration | null, startedAt: number, action: SecurityAction,
  accountId: string, endpoint?: string,
): Promise<void> {
  const target = destination(env, config);
  const secret = env.RELAY_TELEMETRY_REFERENCE_KEY;
  if (!target || !config || !canonicalBase64(secret, 32) || !securityActions.has(action) ||
      !uuid.test(accountId) || (action === "endpoint_revocation" && !endpointId(endpoint))) return;

  let fields: ReturnType<typeof text>[];
  try {
    const key = await crypto.subtle.importKey(
      "raw", fromBase64Url(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
    );
    fields = [
      text("event.action", action),
      text("event.outcome", "success"),
      text("account.ref", await reference(key, config.origin, "account", accountId)),
    ];
    if (action === "endpoint_revocation") {
      fields.push(text("endpoint.ref", await reference(key, config.origin, "endpoint", accountId, endpoint)));
    }
  } catch {
    console.error(JSON.stringify({ event: "relay_telemetry_reference_unavailable" }));
    return;
  }
  await sendLog(target, "relay.security", 9, startedAt, Date.now(), fields);
}

export async function reportOperationalSignal(
  env: SignalBindings, config: Configuration | null, startedAt: number, signal: OperationalSignal,
): Promise<void> {
  const target = destination(env, config);
  const budget = env.RELAY_CAPABILITIES_TELEMETRY_RATE;
  if (!target || !budget || !Object.hasOwn(operationSignals, signal)) return;
  try {
    if (!(await budget.limit({ key: "operation:" + signal })).success) return;
  } catch {
    console.error(JSON.stringify({ event: "relay_telemetry_budget_unavailable" }));
    return;
  }
  const { outcome, severity } = operationSignals[signal];
  await sendLog(target, "relay.operation", severity, startedAt, Date.now(), [
    text("event.action", signal), text("event.outcome", outcome),
  ]);
}
