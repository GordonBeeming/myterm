# MyTerm Cloudflare relay

The Cloudflare Worker uses SQLite-backed Durable Objects to route ciphertext between approved endpoints. D1 holds passkeys, login sessions and invitation expiry. R2 holds the invitation consumption record. The [relay deployment contract](../../docs/planning/myterm-next/relay-deployment-contract.md) records the full release requirements.

## Verify locally

From this directory, use Node.js 24 or newer.

```sh
npm ci
npm run check
npm run migrate:local
npm run build
node --test --test-reporter tap test/*.test.mjs
MYTERM_RELAY_MEASURE_LONG=1 npm run measure
```

`npm test` bundles the Worker and runs the tests that don't wait, which is what CI runs. `npm run test:offline` runs the ones that do, from `test/*.offline.test.mjs`; run them after changing that part of the Worker. The `node --test` line above runs both. They use workerd through Miniflare with a fresh D1 database, R2 bucket and Durable Object namespace. The virtual authenticator exercises WebAuthn registration and signed login. Test endpoints generate Ed25519 keys and use the same HTTP and WebSocket entry points as clients. The measurement runs a quiet socket pair for four signed liveness renewals, then forwards 240 acknowledged 512-byte ciphertext round trips. Its TAP diagnostic contains timings as JSON. Omit `MYTERM_RELAY_MEASURE_LONG` to measure a single renewal.

On macOS ARM64 with Node 24.14.0, Wrangler 4.168.0 and Miniflare 5.20261123.1-beta, the local socket pair was quiet for 120.01 seconds. It forwarded the 240 round trips in 100.13 ms with no mismatches. The median was 0.37 ms and the 95th percentile was 0.69 ms. These timings are local workerd results. Cloudflare billing, hibernation and network latency need deployed measurements.

`npm run dev` listens on `http://localhost:8787` and uses its own Wrangler state. The checked-in manifest targets local development. A developer testing operator setup can provide a local-only `RELAY_OPERATOR_BOOTSTRAP` secret in `.dev.vars`. The value must be 32 random bytes encoded as unpadded base64url. Keep that file outside source control. Open `http://localhost:8787/auth/operator` to create the operator passkey and issue invitations.

For local sign-in, add an independently generated 32-byte unpadded base64url `RELAY_REGISTRATION_RATE_KEY` to `.dev.vars`. To test public registration as well, run `npm run dev -- --var RELAY_REGISTRATION:public`. Local requests share one source bucket per action.

## Prepare a Cloudflare deployment

Run development validation first, then beta and live. Use one Worker, D1 database and private security-control bucket per environment. The manifest uses a custom domain with an exact-hostname passkey RP ID and disables Workers.dev, preview URLs and automatic observability capture.

| Channel | Worker | Public origin | Registration |
| --- | --- | --- | --- |
| Self-hosted or isolated acceptance | Operator chooses a unique name | Operator's own HTTPS domain | Invitation by default |
| Beta | `myterm-relay-beta` | `https://myterm-relay-beta.gordonbeeming.dev` | Public |
| Live | `myterm-relay-live` | `https://myterm-relay.gordonbeeming.dev` | Public |

From this directory, sign in to the account that manages your Cloudflare zone. Use an authorized setup identity for the target deployment. Select an unused origin for an isolated acceptance environment.

```sh
npx wrangler whoami
npx wrangler d1 create "$relay_worker_name"
npx wrangler r2 bucket create "${relay_worker_name}-security-control"
```

Use the account ID and new D1 database ID from that account. Set the source revision to the commit being deployed.

```sh
npm run prepare-deployment -- \
  --channel self-hosted --name "$relay_worker_name" --origin "$relay_origin" \
  --revision "$relay_revision" --account-id "$relay_account_id" --database-id "$relay_database_id"
relay_manifest=".wrangler/deploy/${relay_worker_name}.json"
npx wrangler deploy --config "$relay_manifest" --dry-run
```

Use `--channel beta` or `--channel live` and omit `--name` for a hosted deployment. The manifest fixes the Worker name in those channels. It rejects the private Dev relay hostname. Confirm the configured D1 ID belongs to this deployment before applying migrations since a dry run cannot verify resource ownership.

Create a protected JSON secrets file outside the repository with `RELAY_OPERATOR_BOOTSTRAP` and `RELAY_REGISTRATION_RATE_KEY`. Both registration modes need the rate key for sign-in. Generate each value independently from 32 random bytes encoded as unpadded base64url and load both through your deployment secret store. Enter the bootstrap value in the password field on `/auth/operator` during initial setup. For invitation-only registration, share the resulting invitation with the person creating a personal account.

```sh
npx wrangler d1 migrations apply ACCOUNT_DB --remote --config "$relay_manifest"
npx wrangler deploy --strict --config "$relay_manifest" --secrets-file "$relay_secrets_file"
curl --fail --silent "$relay_origin/v1/capabilities"
```

Check the returned channel, revision and schema before enrolling endpoints. Hosted promotion and the release gates are recorded in the [relay deployment contract](../../docs/planning/myterm-next/relay-deployment-contract.md). An existing custom domain that serves the Go relay needs its own cutover.

For a hostname with an existing proxied tunnel CNAME, Cloudflare can keep the DNS record and route traffic to the Worker by hostname. Confirm there is no existing Worker route for that hostname. Write the route configuration beside the generated manifest so its relative paths still resolve.

```sh
relay_host="${relay_origin#https://}"
route_manifest="${relay_manifest%.json}-tunnel-route.json"
jq --arg host "$relay_host" --arg zone "$relay_zone" \
  '.routes = [{pattern: ($host + "/*"), zone_name: $zone}]' \
  "$relay_manifest" > "$route_manifest"
npx wrangler deploy --strict --config "$route_manifest" --secrets-file "$relay_secrets_file"
```

Verify capabilities and WebSocket traffic through the public hostname. To restore the Go relay, remove the exact Worker route in Cloudflare. Retain the proxied CNAME and tunnel ingress for rollback.

### Upgrading an invitation-only relay

Generate a `RELAY_REGISTRATION_RATE_KEY` if the deployment has none and add it to the protected deployment secrets file. Keep the current operator bootstrap token and reuse any existing rate key. Regenerate the manifest with the existing Worker name, origin, and D1 database ID so it includes `LOGIN_SOURCE_RATE` and `LOGIN_EDGE_RATE`. If you use a tunnel Worker route, regenerate the route manifest from that file too.

Dry-run the new manifest, apply the D1 migrations, then deploy with the secrets file as shown above. Check the schema on `/v1/capabilities` and sign in with an existing operator passkey before issuing invitations.

## Authentication maintenance

The Worker removes expired passkey challenges, login sessions, native authorization codes and registration invitations from D1 once a minute, up to 500 of the oldest expired rows per table on each run. One table can clear up to 30,000 rows per hour versus roughly 7,200 public registration options requests per hour in one Cloudflare location. Traffic from multiple locations, unauthenticated login options and provider quotas can still leave a backlog. Expired credentials are rejected on use even when their rows are present. Cleanup preserves accounts, passkeys and the R2 invitation-consumption records.

Public registration options start with thresholds of 20 requests per source and 120 per Cloudflare location in 60 seconds. Sign-in options start with separate thresholds of 40 per source and 1,600 per location in both registration modes. These are approximate edge limits. The Worker checks the appropriate counters before reading the request body or querying D1. When either threshold is reached, the request gets HTTP 429 with `Retry-After: 60` and either `registration_rate_limited` or `login_rate_limited`. A missing binding or invalid rate key returns HTTP 503 for the affected options route. People who already hold an unexpired challenge can still finish their sign-in or registration. The Worker consumes a challenge once before verifying its passkey proof.

The higher sign-in ceiling makes it harder for a handful of sources to block sign-in for an entire Cloudflare location. It also allows more login challenges into D1 during a surge. Each location has its own counters, so traffic across several locations can outpace cleanup.

The source key is derived from the Cloudflare-provided IPv4 address or IPv6 /64 prefix using the deployment secret. Keep the same Worker name and protected key when restoring into a replacement database. Rotating the key starts new per-source counters. Worker subrequests, local development and requests without a recognized edge IP share one source bucket. The relay sends opaque keys to the rate limiter and leaves IPs out of application logs and persistent stores. Cloudflare applies approximate limits per location. [Cloudflare Workers rate limiting](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/)

During an authorized deployment check, verify that Cloudflare accepts the generated numeric namespaces. Confirm source classification and throttling over the custom domain and over a tunnel Worker route if used. Include direct IPv4, multiple addresses in the same IPv6 /64, and Worker subrequests. Check that issued sign-in and registration challenges can finish under throttling.

Check the deployed Worker's **Settings → Trigger Events → View events** for scheduled outcomes. Use the real-time log stream to inspect the sanitized `relay_auth_cleanup` event, which reports the deleted-row counts and flags full batches. Persistent invocation logs are disabled in the manifest. In the isolated acceptance database, verify that scheduled runs drain expired rows and leave active credentials usable. [Cloudflare Cron Trigger history](https://developers.cloudflare.com/workers/configuration/cron-triggers/#view-past-events) [Cloudflare real-time logs](https://developers.cloudflare.com/workers/observability/logs/real-time-logs/)

## Application telemetry

Enable the Worker’s OTLP log exporter by adding `--otlp-logs-endpoint "$grafana_otlp_logs_endpoint"` when preparing the deployment manifest. Use the full HTTPS logs URL for the Grafana Cloud OTLP gateway. For a gateway base URL ending in `/otlp`, append `/v1/logs`. Keep that deployment’s write-only OTLP credential in the protected secrets configuration as `RELAY_OTLP_AUTHORIZATION`, with the HTTP header value in the form `Basic <encoded credential>`. Give QA and production separate credentials even when their gateway URLs match.

The Worker takes `deployment.environment.name` from deployment configuration. Hosted beta uses `staging`, hosted live uses `production`, and the invitation-only self-hosted QA relay uses `--otlp-environment test`. A self-hosted operator who enables export must choose `test`, `development`, `staging` or `production`. Self-hosted relays have no destination by default.

The exporter sends `relay.cleanup` for each scheduled cleanup invocation. A separate Cloudflare rate limit samples `relay.capabilities` at an approximate threshold of 10 observations per minute per location. Records contain the relay revision, elapsed time and a bounded outcome or status. Cloudflare observability stays disabled. Each export has a two-second timeout and one delivery attempt. Cleanup continues to report its own outcome if export fails.

Use the environment stream label in Grafana after checking the stack’s OTLP label mapping. For example, this selector finds the QA cleanup records on the default mapping.

```logql
{service_name="myterm-relay", deployment_environment_name="test"} |= "relay.cleanup"
```

Run `npm run build && node --test test/telemetry.test.mjs test/telemetry.offline.test.mjs test/deployment.test.mjs` for local Workerd verification against a synthetic collector. Hosted ingestion, access isolation, alert queries and email delivery still need provider acceptance.

## Native passkey sign-in

Open `/auth/register` or `/auth/login` in an authentication session. Query parameters are `redirect_uri`, `state`, `code_challenge` and `code_challenge_method=S256`, using the MyTerm callback allowlist. Registration accepts a one-use invitation in the `bootstrap_token` fragment, or `invitation` as its alias. The callback includes an authorization `code` and the original `state`. After validating both, exchange with `POST /v1/passkeys/session` using `{code, codeVerifier, redirectUri}`. The response contains `{accountId, session, expiresAt}`. The code expires after 90 seconds and is redeemed atomically. `expiresAt` is milliseconds since the Unix epoch.

If storage defers an invitation registration, retry the same passkey response. A verified attempt that already reserved its invitation can finish for up to 24 hours after verification. It keeps the original account identity even if the invitation expires while the relay is unavailable.

Passkey sign-in authorizes account access. Endpoint approval is separate. For the direct handoff, the candidate shares its signed `RelayAdmissionRequest` with the Mac. The Mac checks the candidate request against its relay and account, asks the person to approve, then submits the signed `admit` action. The Mac shares the signed `RelayAdmissionApproval` directly back to the candidate using a trusted channel such as in-person QR or AirDrop. The candidate pins the account anchor and server signing key from that response. Both handoff messages expire after five minutes and carry no private keys or relay session tokens.

For canonical admission, the native approval rendezvous uses the `approval-applicant` and `approval-approver` actions. The applicant proves possession of its Ed25519 identity and presents a personal passkey session. The approver proves an approved endpoint identity. The eight-digit approval code stays with the participants. The Worker carries the PAKE exchange and encrypted TLS records. The ordering authority records the approval, and the new client submits an authority-signed routing grant bound to the current membership and relay location.

## Endpoint relay interface

- `GET /v1/capabilities` reports protocol, schema, revision and features.
- `POST /v1/passkeys/{register,login}/{options,finish}` serves discoverable, user-verified passkeys. The finish payload contains `challenge` and the WebAuthn `credential`. Registration options accept an `invitation` in invitation mode.
- `POST /v1/operator/bootstrap/{options,finish}` requires the deployment bootstrap bearer token. Once the operator passkey exists, it signs in through regular passkey login. Its session can issue an invitation with `POST /v1/operator/invitations` and `lifetimeSeconds`.
- `POST /v1/accounts/<accountId>/endpoint-challenge` takes `endpointId` and `purpose` and returns one nonce. `POST /v1/accounts/<accountId>/actions/<purpose>` requires the endpoint ID in the JSON body and `MyTerm-Nonce` and `MyTerm-Signature` headers. The initial `genesis` requires a personal passkey session for that account and supplies an `anchor` and `signingKey`. For `admit`, supply `targetEndpointId`, `signingKey`, `kind` and `relayEnabled`. A server sends its own `relay-setting` with `revision` and `enabled`.
- The account's initial approving endpoint authorizes `admit` and `revoke`. For `revoke`, supply the approved Companion's `targetEndpointId`. Revocation closes its live sockets, clears pending challenges and tickets, and requires a new endpoint key for later pairing.
- `connect` returns a single-use bearer ticket for the WebSocket upgrade at `GET /v1/accounts/<accountId>/socket`. Read the `liveness` nonce, return `nonce` and `proof`, then wait for `ready` before sending ciphertext. Respond to later liveness challenges with a new signature over the nonce.
- An outbound binary body starts with 32 destination ID bytes followed by ciphertext up to 64 KiB. The relay delivers 32 source ID bytes, 16 receipt bytes and the unchanged ciphertext. The receiver releases frames in delivery order using `{"ack":"<base64url receipt>"}`. If the peer is missing or closes, the sender receives `{"unavailable":"<endpoint ID>"}`.
- Native clients connect with `?flow=1`, wait for `{"queued":"<endpoint ID>"}` before advancing to the next frame, and retry the same frame after `{"deferred":"<endpoint ID>"}`. The Worker defers delivery when the receiver has no space within its 24-frame and 256 KiB budget. Native clients reassemble large packets within their own bounded buffer before authenticating and processing the complete message.
- When a native server opts out during an authenticated relay connection, it stops processing application frames and can submit its pending signed setting over that connection. The Worker applies the revision before returning a receipt and closing the socket. A notice recorded offline can be sent after an explicit, successful relay admission to the same location. A missing or mismatched receipt leaves the notice pending.
- `POST /v1/accounts/<accountId>/suspension` with `suspended` requires an operator session. The account router serializes suspension with socket delivery and closes the account sockets before returning success.

Endpoint IDs are the lowercase hex SHA-256 digest of a raw Ed25519 public key. Keys, nonces and signatures use unpadded base64url. Sign the following UTF-8 text with one LF between fields and zero trailing LF. The payload hash is lowercase hex SHA-256 over the exact HTTP JSON bytes, or over empty bytes for `liveness`.

```text
myterm-relay-endpoint-v1
<configured public origin>
<stable account anchor>
<actor endpoint ID>
<purpose>
<nonce>
<payload SHA-256>
```

## Account state and pending operations

The Worker uses the existing signed endpoint challenge and action routes for state and inbox access. Endpoints supply authenticated, encrypted payloads as canonical unpadded base64url. The Worker stores those bytes without a private-content key. Endpoints are responsible for validating decrypted state, membership evidence, operation authority and layout freshness before acting.

| Signed action | Fields besides `endpointId` | Relay behavior |
| --- | --- | --- |
| `state-read` | None | Reads the latest ciphertext and its relay revision. Returns 404 before the first write. |
| `state-write` | `expectedRevision`, `ciphertext` | Replaces the latest ciphertext if the revision matches. Use zero for the first write. An exact retry returns the existing revision. The ciphertext limit is 49,024 bytes before base64url encoding. |
| `inbox-enqueue` | `operationId`, `targetEndpointId`, `expiresAt`, `ciphertext` | Queues up to 8 KiB of ciphertext for an enrolled server with relay access enabled. Use a 16-byte unpadded base64url operation ID and an absolute millisecond deadline up to seven days ahead. An exact retry can confirm an existing row after the target opts out. |
| `inbox-list` | Optional `after` | Returns up to five live operations for the proving server. Follow `next` when present, including after an empty page. Start each new poll without a cursor to pick up operations inserted earlier in the sort order. |
| `inbox-ack` | `operationId`, `issuerEndpointId` | The target server acknowledges that exact operation. A legacy account writes the R2 suppression record before deleting the D1 row. An adopted account journals the acknowledgement and removes the row in one D1 transaction, then publishes the suppression record to R2. |

The inbox accepts up to 256 live operations per personal account, with a limit of 64 per issuer and 64 per target. Operations from permanently revoked clients stay in storage until expiry and are excluded from the live limits. The account can hold at most 512 rows in total, including retained evidence. Unexpired operations still count against the live limits when a server opts out. Enqueue clears expired rows for the account before applying the limits, and the minute cron removes up to 500 expired rows across the database each run.

Listing only returns operations from endpoints with relay access enabled. It suppresses acknowledged entries in both modes. Only the legacy list path can remove already-suppressed D1 rows. D1 restores must retain the independent R2 control bucket and use the [managed restore interlock](account-write-leases.md#managed-d1-restore). Adopted accounts compare their witnessed current state and inbox checkpoint with R2 even when the lease is unchanged. Restored account data still requires reconciliation before traffic resumes. Acknowledgment records currently have no automatic purge. Recovery and control-bucket retention are tracked in [relay recovery and Grafana operations](https://github.com/GordonBeeming/myterm/issues/153).

Storage actions can return HTTP 503 when the account storage queue is full or a request takes more than five seconds. A write already sent to storage can still commit after a timeout. Retry with a fresh signed nonce and the original action fields to check its result. Suspension, revocation and relay opt-out stop later writes from the affected endpoint and prevent it from receiving results it is no longer authorized to read.

## Account moves and forwarding

A normal move starts at an empty destination account with a personal passkey session. The destination issues a ticket binding its exact origin, account, signing key, transfer key and required features. The source requires a separate passkey assertion and an authority-approved export request. It drains in-flight storage work before issuing a signed fence. The approving endpoint can then read the frozen relay records and send a signed manifest and HPKE-sealed transfer to the destination. The source signs digests of the frozen state, pending operations and acknowledgments. The destination compares those digests with the corresponding opened sections. Private directory, current-state and inbox content remain encrypted for the endpoints inside the transfer.

The destination verifies the transfer before signing its prepared receipt. An approved endpoint explicitly authorizes the ordering authority to commit the new location. Before that commit, an ordered abort can release the source fence and discard destination staging. After the commit, resubmit the same signed evidence to finish installation and activation. The destination validates its transfer, restores inbox acknowledgment markers before making pending work available, and signs an activation receipt after it has opened the installed account. The mover can submit authority-signed routing removal pages using the destination passkey session. Returning endpoints receive routing grants for the updated membership checkpoint.

The old relay stores forwarding evidence when a source endpoint submits it through the signed `move-forwarding-write` action. Approved offline endpoints can request it through `move-forwarding-read` when they return. They verify the authority’s ordered location and the destination’s activation receipt before seeking a fresh routing grant. Forwarding is scoped to the old relay account and expires after 14 days by default. Set `--forwarding-days` in deployment preparation to change the interval for future moves. The independent R2 retirement record preserves the original deadline and keeps the old account closed across router restores. An exact replay can restore the signed forwarding evidence before that deadline.

The [account write lease design](account-write-leases.md) defines the expiry and recovery checks required when the old relay is unavailable.

## Release work still open

Keep the current `SECURITY_CONTROL` bucket when recovering the relay. It holds invitation consumption, account deletion, endpoint revocation and move retirement records. The relay checks these records when accepting credentials and routing requests so older stored state cannot revive access already suppressed in R2.

The recovery sections below describe account deletion, lifecycle closure, encrypted backups and the isolated importer. Provider copy retention, hosted restore drills and actual Worker-driven alerts are release acceptance gates.

Native layout and inventory reconciliation is tracked in [Apple cross-server session inventory and agent activity](https://github.com/GordonBeeming/myterm/issues/218) and [replicated layout convergence and deferred termination](https://github.com/GordonBeeming/myterm/issues/156). Unavailable-source recovery still requires an authority-backed write fence on the old relay and verified recovery evidence. Production trust, move and hosted acceptance are tracked in [account trust and channel security](https://github.com/GordonBeeming/myterm/issues/178), [cross-relay moves and credential continuity](https://github.com/GordonBeeming/myterm/issues/179), and [Cloudflare relay pre-cutover validation](https://github.com/GordonBeeming/myterm/issues/154).

## Hourly recovery exports

Run the local recovery acceptance cases from this directory.

```sh
npm run check
npm run build
node --test test/backup-*.test.mjs test/account-lifecycle.test.mjs
node --test --test-name-pattern='hourly trigger|production backup alarms|owner-scoped D1 backup lease|scheduled lifecycle|personal account deletion' test/relay.test.mjs test/relay.offline.test.mjs
```

The hourly Worker trigger starts a persisted job. The job reads D1 from its primary and captures the account and private move Durable Objects through internal bindings. It checks the data sources again after capture. If an account registration is still waiting for its lifecycle record, the job retries the backup and leaves the last published archive available. The current lifecycle journal stays in the separate security-control bucket. Its verified contact and opt-out clocks are applied during restore. Transient socket state and challenge secrets are excluded.

An operator can enable `--backup-d1-quiescence` for an active deployment after measuring the recovery window. The first attempt is optimistic. On fallback the job captures router pages while D1 writes continue, then acquires an owner-scoped D1 mutation lease for up to 30 seconds. It captures D1 and checks that its frozen router roster matches the captured routers. The job releases the lease as soon as the D1 checkpoint is verified. It then rechecks each router stamp before verifying ciphertext and publishing. The job advances at most four checkpoint steps per alarm and schedules the next alarm one second later. State-changing requests receive a retryable 503 while the lease holds. Authenticated WebSocket forwarding and lifecycle proof delivery continue. D1 enforces lease expiry using its own clock. The job allows three attempts per hour and sends a failure event if they are exhausted. Read recent successful archive publications to calculate the actual recovery point.

### Enable backups and lifecycle enforcement

1. Start on the development deployment with private security-control, export, and key buckets. Keep all three different and use deployment-specific names and credentials. The control and key buckets are outside every backup and restore target.
2. Prepare the deployment in `--lifecycle-mode bootstrap`. Call `RelayRestoreOperator.initializeFreshControl()` through the authenticated operator service binding on a fresh control bucket. The minute job builds the lifecycle baseline using the current D1 account registration time and account-router state. The 90-day clock starts with the last verified endpoint contact, or the original registration time for an account that never had contact. Bootstrap preserves that absolute date and does not invent a rollout grace period. It writes `relay-lifecycle-baseline/v1` only after a full bounded sweep. Check its exact origin and verify any pre-upgrade move reservations are drained or represented in the current move registry before continuing.
3. Change to `--lifecycle-mode enforce --backup-retention-days 30` after establishing the baseline. Add `RELAY_BACKUP_WRAPPING_KEY` to the deployment's protected secrets. It is 32 independently generated random bytes encoded as unpadded base64url. For a rotation, keep the previous value in `RELAY_BACKUP_PREVIOUS_WRAPPING_KEY` until the last key record wrapped with it expires. Complete one rotation before beginning another.
4. Set a day-29 R2 lifecycle rule for the export and key buckets as an independent backstop. The app uses the same explicit usability cutoff for discovery, decryption, and cleanup. A 30-day setting uses a 29-day cutoff. Shorter settings reserve one hour for early cleanup. Run the provider-copy retention checks before promoting the deployment.

The archive authenticates ciphertext chunks and its revisioned manifest. An independent control-bucket compare-and-swap publishes a fully verified attempt, ordered with account deletion. Abandoned attempts lose their usable keys and their prefixes are swept in bounded pages. Terminal streams, raw IPs, short-lived challenges, and reusable service secrets are outside the archive.

Each alarm processes one bounded page per step and at most four steps. A D1 page contains up to 32 account references and makes at most two R2 suppression reads per account. This leaves headroom below the documented 1,000 internal subrequests per Workers Free invocation, including the D1, R2 and router calls around each page. Cloudflare documents a default 30-second Durable Object CPU limit and a 15-minute alarm wall-time limit. The job discards the attempt if it cannot verify the D1 checkpoint before the lease expires. Check the deployment's limits and measure actual alarm cadence and CPU before activating fallback. [Workers limits](https://developers.cloudflare.com/workers/platform/limits/#subrequests) [Durable Object limits](https://developers.cloudflare.com/durable-objects/platform/limits/)

The production-cadence Workerd workload runs the hourly Worker trigger and real Durable Object alarms with sixteen registered accounts and recurring D1 mutations. It verifies that the archive publishes from the first bounded fallback and that writes resume. A separate test forwards ciphertext over authenticated client/server sockets while D1 returns `relay_backup_write_deferred`. Measure freeze length, rows, requests, ciphertext volume, RPO, RTO, and provider resource headroom under authorized Cloudflare load before enabling the option on a shared relay.

### Verify an archive before isolated restore

Use a Cloudflare token with read access to the deployment's three recovery buckets and the required wrapping key. Inject both through the operator's protected secret workflow. The command prints machine-readable status and aggregate record counts. It resolves the current publication registry and suppression records, verifies and decrypts the archive in memory, and leaves every bucket and database untouched.

```sh
npm run verify-backup -- \
  --account-id "$relay_account_id" --origin "$relay_origin" \
  --control-bucket "${relay_worker_name}-security-control" \
  --export-bucket "${relay_worker_name}-backup-exports" \
  --key-bucket "${relay_worker_name}-backup-keys" \
  --hour "$relay_export_hour_utc" --schema 15 --protocol 1
```

Read the current Worker’s `ACCOUNT_DB` binding ID from the Cloudflare dashboard or the deployed Worker settings. Choose a fresh D1 database and Worker name for the restore. Prepare that target with the same logical deployment identity, `--source-database-id` from the source binding, `--database-id` from the fresh database, `--restore-target-name`, and a new `--restore-generation`. The command rejects identical source and target IDs. The isolated manifest uses a fresh Durable Object namespace and has no public routes or cron triggers. Connect an authenticated operator driver with a private service binding to the `RelayRestoreOperator` entrypoint. The control, export, and key bucket names remain bound to the original deployment.

If the driver returns `relay_restore_fresh_target_required`, deletion evidence changed before the import completed. Leave the source paused and retire the partial target and its driver from the recovery workflow. Start with a fresh D1 database, Worker and Durable Object namespace, and a new restore generation. Replace the original bucket's pause marker with the new generation and bind the operator driver to the fresh target before restarting at `stage`. Keep the partial target's database and namespaces out of the new import.

Use `--restore-driver-name` during manifest preparation to generate the driver manifest alongside the relay manifest. Give that separate driver an operator-only Cloudflare Access hostname during authorized recovery setup. It calls the isolated restore Worker over a service binding and also checks `RELAY_RESTORE_DRIVER_TOKEN`. Inject that token and the Cloudflare Access service credentials into `npm run restore-backup` through the protected secret workflow.

```sh
npm run restore-backup -- \
  --origin "$relay_restore_driver_origin" --generation "$relay_restore_generation" \
  --hour "$relay_export_hour_utc" --phase stage --steps 500
```

Use the same exact generation and hour for `apply`, `reconcile` and `accept`. The initializer takes only `--origin` and `--phase initialize`. Run `accept` only after approving route promotion. For a separately authorized fresh bootstrap deployment, supply `--phase initialize` to its driver.

Place the exact paused generation in the original security-control bucket after authorizing the restoration window. The paused marker keeps the original relay closed as well as the isolated restore target. Drive `step(generation, hour, action)` through `stage`, `apply`, and `reconcile` until they return `staged`, `done`, and `verified`. If reconciliation returns `draining`, retry after existing lifecycle publications have reached their short provider deadline. Before `accept`, verify the target identity, expected move evidence, and absence of replay from suppressed or expired state. The `accept` phase stamps the verified D1 target and uses a conditional write on the security-control marker. The separate `script/accept-d1-restore.sql` command belongs to the legacy D1-only provider restore drill. Do not use it to open an isolated export restore. Route promotion is a separate operator step.

Deploy the relay version with restore evidence fencing on both the source and target before pausing. The authenticated driver completes any reserved deletion while paused. If it reports `relay_restore_deletion_recovery_pending`, keep the relay paused, restore access to the shared control bucket, and retry the same phase so it can finish that reservation. For `relay_restore_live_evidence_pending`, retry after in-flight writes settle. If a write remains ambiguous, keep the target isolated. When it is safe and authorized to end the recovery window, restore the last known trusted gate for the original source and retry the exact signed operation there before starting a new isolated restore. A timed-out write remains reserved until its exact outcome is confirmed. If the acceptance response was lost, retry `accept` on the same isolated target with its original generation and archive hour.

The isolated import preserves passkey bytes, unexpired credentials, durable encrypted state, and original absolute expiries. It stages ciphertext references, checks the current suppression and lifecycle data, and rebuilds the Durable Object projections. It refuses to open if an independent witness is newer than all available archived ciphertext. Resolve the missing evidence using a newer usable archive or current independently verified endpoint state. A source already retired stays fenced after an older restore, and forwarding needs the exact retained bundle and original expiry. If a legacy retirement has no independently verified expiry, its old route and forwarding stay inaccessible until exact independent evidence is recovered.

After `accept` returns `accepted`, deploy the companion `<restore-target-name>.promoted.json` manifest to the same Worker. It retains the accepted database, both Durable Object namespaces, and the original buckets. It restores the maintenance schedules and removes the import-only binding. Transfer the approved canonical route to the accepted Worker after the promotion deploy, verify application access and scheduled maintenance, then retire the old Worker and private driver.

### Request personal account deletion

An owning personal account session first posts JSON to `/v1/accounts/<account-id>/deletion/options`. It receives a WebAuthn challenge. The deletion confirmation uses both proofs. The approved client or enrolled server signs the same challenge with the existing `myterm-relay-endpoint-v1` envelope, purpose `account-delete`, and the SHA-256 digest of the UTF-8 JSON object `{ "accountId": "...", "challenge": "..." }` in that property order. The client posts `challenge`, the fresh WebAuthn `credential`, `endpointId`, and the base64url `endpointSignature` to `/deletion/finish` under the account path. The relay closes existing account sockets before returning the committed deletion receipt. The native deletion screen and client ceremony still need wiring to this relay surface.

### Provider gates, rollback, and alerts

Before activating lifecycle cleanup or backup retention on a shared relay, exercise deletion and retry while sockets are active, inspect the active D1/DO purge and the retained control records, restore old snapshots after deletion, revocation, move expiry and grace cancellation, and audit key/backup bucket lifecycle, Cloudflare D1 Time Travel, and Durable Object recovery history. Measure provider timestamps and the time until expired key records and abandoned objects are inaccessible. A lifecycle rule alone does not establish a hard provider residual-copy bound.

Use a separate Grafana destination and authorization per environment. With `--telemetry-account-audit`, provision a stable independent `RELAY_TELEMETRY_REFERENCE_KEY` for that deployment. Search `relay.security` by `account_ref` or `endpoint_ref` as structured metadata. These references are keyed, deployment-scoped pseudonyms. Keep the preceding reference key available to authorized operators through the retained log window if you rotate it. Alert on external capabilities probe failures, sustained server/platform errors, missing cleanup or telemetry, and two hours without a successful `relay.backup` event. Keep authentication throttling separate from ordinary rejected proofs. Exercise firing and resolved email delivery in development and record the measured log volume and retention. Cloudflare and Grafana provider checks require separately authorized environments and credentials.

Run schema/config verification and a real restore from a recent verified archive before promoting these migrations. Older application binaries cannot enforce the new independent lifecycle authority. Use the isolated restore or a forward fix if a code-only rollback would put an older binary in charge of account access or retention.
