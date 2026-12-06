import { createHash } from "node:crypto";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, relative, resolve } from "node:path";
import { parseArgs } from "node:util";
import { moveForwardingLifetime, otlpEnvironment, otlpLogsEndpoint, relayIdentity } from "../src/config.ts";

async function main() {
  const { values } = parseArgs({
    options: {
      channel: { type: "string" },
      origin: { type: "string" },
      revision: { type: "string" },
      "account-id": { type: "string" },
      "database-id": { type: "string" },
      name: { type: "string" },
      registration: { type: "string" },
      "forwarding-days": { type: "string" },
      "otlp-logs-endpoint": { type: "string" },
      "otlp-environment": { type: "string" },
    },
  });
  const { channel, origin, revision, name, registration, "account-id": accountId, "database-id": databaseId } = values;
  if (channel !== "beta" && channel !== "live" && channel !== "self-hosted") {
    throw new Error("Select beta, live or self-hosted.");
  }
  if (!/^[a-f0-9]{32}$/.test(accountId ?? "")) throw new Error("A valid Cloudflare account ID is required.");
  if (!/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/.test(databaseId ?? "")) {
    throw new Error("A valid D1 database ID is required.");
  }

  const root = resolve(import.meta.dirname, "..");
  const local = JSON.parse(await readFile(resolve(root, "wrangler.jsonc"), "utf8"));
  if (local.d1_databases.some(({ database_id }) => database_id === databaseId)) {
    throw new Error("Supply a D1 database for this deployment.");
  }
  const mode = registration ?? (channel === "self-hosted" ? "invitation" : "public");
  const identity = relayIdentity(channel, origin ?? "", URL.parse(origin ?? "")?.hostname ?? "", mode, revision ?? "");
  if (!identity) throw new Error("Check the relay channel, HTTPS origin, registration mode and immutable revision.");

  const requestedEndpoint = values["otlp-logs-endpoint"];
  const requestedEnvironment = values["otlp-environment"];
  const endpoint = otlpLogsEndpoint(requestedEndpoint, channel, identity.rpId);
  if (requestedEndpoint !== undefined && (!endpoint || !otlpEnvironment(channel, requestedEnvironment))) {
    throw new Error("Check the HTTPS OTLP logs endpoint and deployment environment.");
  }
  if (requestedEnvironment !== undefined && !endpoint) throw new Error("The OTLP environment requires a logs endpoint.");

  const requestedDays = values["forwarding-days"];
  if (requestedDays !== undefined && !/^[1-9][0-9]*$/.test(requestedDays)) {
    throw new Error("Forwarding days must be a positive integer.");
  }
  const forwardingLifetime = moveForwardingLifetime(requestedDays === undefined
    ? local.vars.RELAY_MOVE_FORWARDING_SECONDS : String(Number(requestedDays) * 86_400));
  if (forwardingLifetime === undefined) throw new Error("Forwarding days exceed the supported duration.");

  const workerName = channel === "self-hosted" ? name : "myterm-relay-" + channel;
  const reservedNames = ["myterm-relay-local", "myterm-relay-dev", "myterm-relay-beta", "myterm-relay-live"];
  if (!workerName || !/^[a-z][a-z0-9-]{2,37}[a-z0-9]$/.test(workerName) ||
      (channel === "self-hosted" && reservedNames.includes(workerName)) ||
      (channel !== "self-hosted" && name !== undefined)) {
    throw new Error("Use a distinct Worker name for a self-hosted installation.");
  }

  const output = resolve(root, ".wrangler", "deploy", workerName + ".json");
  const directory = dirname(output);
  const resourcePath = (path) => relative(directory, resolve(root, path));
  // A logical deployment keeps its counters across revisions and database replacements.
  const workerDigest = createHash("sha256").update(workerName).digest("hex");
  const rateNamespace = BigInt("0x" + workerDigest.slice(0, 12)) * 2n + 10_000n;
  const manifest = {
    ...local,
    $schema: resourcePath(local.$schema),
    main: resourcePath(local.main),
    account_id: accountId,
    name: workerName,
    routes: [{ pattern: identity.rpId, custom_domain: true }],
    ratelimits: local.ratelimits.flatMap((binding, index) => {
      if (binding.name === "RELAY_CAPABILITIES_TELEMETRY_RATE") {
        return endpoint ? [{ ...binding, namespace_id: String(rateNamespace + (1n << 50n)) }] : [];
      }
      const login = binding.name.startsWith("LOGIN_");
      if (!login && mode !== "public") return [];
      // Separate the login namespace range without renumbering existing registration counters.
      const namespace = login ? rateNamespace + (1n << 49n) + BigInt(index - 2) : rateNamespace + BigInt(index);
      return [{ ...binding, namespace_id: String(namespace) }];
    }),
    vars: {
      RELAY_CHANNEL: identity.channel,
      RELAY_ORIGIN: identity.origin,
      RELAY_RP_ID: identity.rpId,
      RELAY_REGISTRATION: identity.registration,
      RELAY_REVISION: identity.revision,
      RELAY_MOVE_FORWARDING_SECONDS: String(forwardingLifetime / 1000),
      ...(endpoint ? { RELAY_OTLP_LOGS_ENDPOINT: endpoint } : {}),
      ...(requestedEnvironment ? { RELAY_OTLP_ENVIRONMENT: requestedEnvironment } : {}),
    },
    secrets: { required: [...local.secrets.required, ...(endpoint ? ["RELAY_OTLP_AUTHORIZATION"] : [])] },
    d1_databases: [{
      binding: "ACCOUNT_DB", database_name: workerName, database_id: databaseId,
      migrations_dir: resourcePath("migrations"),
    }],
    r2_buckets: [{ binding: "SECURITY_CONTROL", bucket_name: workerName + "-security-control" }],
  };
  await mkdir(directory, { recursive: true });
  await writeFile(output, JSON.stringify(manifest, null, 2) + "\n");
  console.log(relative(process.cwd(), output));
}

try {
  await main();
} catch (cause) {
  console.error(cause instanceof Error ? cause.message : "Could not prepare relay configuration.");
  process.exitCode = 1;
}
