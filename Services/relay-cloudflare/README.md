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

`npm test` bundles the Worker and runs the same isolated tests with Node's default reporter. They use workerd through Miniflare with a fresh D1 database, R2 bucket and Durable Object namespace. The virtual authenticator exercises WebAuthn registration and signed login. Test endpoints generate Ed25519 keys and use the same HTTP and WebSocket entry points as clients. The measurement runs a quiet socket pair for four signed liveness renewals, then forwards 240 acknowledged 512-byte ciphertext round trips. Its TAP diagnostic contains timings as JSON. Omit `MYTERM_RELAY_MEASURE_LONG` to measure a single renewal.

On macOS ARM64 with Node 24.14.0, Wrangler 4.168.0 and Miniflare 5.20261123.1-beta, the local socket pair was quiet for 120.01 seconds. It forwarded the 240 round trips in 100.13 ms with no mismatches. The median was 0.37 ms and the 95th percentile was 0.69 ms. These timings are local workerd results. Cloudflare billing, hibernation and network latency need deployed measurements.

`npm run dev` listens on `http://localhost:8787` and uses its own Wrangler state. The checked-in manifest targets local development. A developer testing operator setup can provide a local-only `RELAY_OPERATOR_BOOTSTRAP` secret in `.dev.vars`. The value must be 32 random bytes encoded as unpadded base64url. Keep that file outside source control. Open `http://localhost:8787/auth/operator` to create the operator passkey and issue invitations.

To test public registration locally, add an independently generated 32-byte unpadded base64url `RELAY_REGISTRATION_RATE_KEY` to `.dev.vars` and run `npm run dev -- --var RELAY_REGISTRATION:public`. Local requests share a single source bucket.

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

Create a protected JSON secrets file outside the repository with `RELAY_OPERATOR_BOOTSTRAP`. For public registration, also include `RELAY_REGISTRATION_RATE_KEY`. Generate each value independently from 32 random bytes encoded as unpadded base64url and load both through your deployment secret store. Enter the bootstrap value in the password field on `/auth/operator` during initial setup. For invitation-only registration, share the resulting invitation with the person creating a personal account.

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

## Authentication maintenance

The Worker removes expired passkey challenges, login sessions, native authorization codes and registration invitations from D1 once a minute, up to 500 of the oldest expired rows per table on each run. One table can clear up to 30,000 rows per hour versus roughly 7,200 public registration options requests per hour in one Cloudflare location. Traffic from multiple locations, unauthenticated login options and provider quotas can still leave a backlog. Expired credentials are rejected on use even when their rows are present. Cleanup preserves accounts, passkeys and the R2 invitation-consumption records.

Public registration options use initial thresholds of 20 requests per source and 120 across sources per Cloudflare location in a 60-second period. Requests over either threshold receive HTTP 429 with `registration_rate_limited` and `Retry-After: 60`. The Worker checks both limits before reading the request or querying D1. A missing limiter binding or invalid rate key returns HTTP 503 when requesting public registration options. Someone who already has an unexpired challenge can finish registration while options are limited. The Worker consumes that challenge once before verifying the passkey. The new limits apply only to public registration options. Login options remain available without signing in and still write short-lived rows.

The source key is derived from the Cloudflare-provided IPv4 address or IPv6 /64 prefix using the deployment secret. Keep the same Worker name and protected key when restoring into a replacement database. Rotating the key starts new per-source counters. Worker subrequests, local development and requests without a recognized edge IP share one source bucket. The relay sends opaque keys to the rate limiter and leaves IPs out of application logs and persistent stores. Cloudflare applies approximate limits per location. [Cloudflare Workers rate limiting](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/)

During an authorized deployment check, verify that Cloudflare accepts the generated numeric namespaces. Confirm source classification and throttling over the custom domain and over a tunnel Worker route if used. Include direct IPv4, multiple addresses in the same IPv6 /64, and Worker subrequests. Check that an issued challenge can finish under throttling.

Check the deployed Worker's **Settings → Trigger Events → View events** for scheduled outcomes. Use the real-time log stream to inspect the sanitized `relay_auth_cleanup` event, which reports the deleted-row counts and flags full batches. Persistent invocation logs are disabled in the manifest. In the isolated acceptance database, verify that scheduled runs drain expired rows and leave active credentials usable. [Cloudflare Cron Trigger history](https://developers.cloudflare.com/workers/configuration/cron-triggers/#view-past-events) [Cloudflare real-time logs](https://developers.cloudflare.com/workers/observability/logs/real-time-logs/)

## Native passkey sign-in

Open `/auth/register` or `/auth/login` in an authentication session. Query parameters are `redirect_uri`, `state`, `code_challenge` and `code_challenge_method=S256`, using the MyTerm callback allowlist. Registration accepts a one-use invitation in the `bootstrap_token` fragment, or `invitation` as its alias. The callback includes an authorization `code` and the original `state`. After validating both, exchange with `POST /v1/passkeys/session` using `{code, codeVerifier, redirectUri}`. The response contains `{accountId, session, expiresAt}`. The code expires after 90 seconds and is redeemed atomically. `expiresAt` is milliseconds since the Unix epoch.

Passkey sign-in authorizes account access. Endpoint approval is separate. For the direct handoff, the candidate shares its signed `RelayAdmissionRequest` with the Mac. The Mac checks the candidate request against its relay and account, asks the person to approve, then submits the signed `admit` action. The Mac shares the signed `RelayAdmissionApproval` directly back to the candidate using a trusted channel such as in-person QR or AirDrop. The candidate pins the account anchor and server signing key from that response. Both handoff messages expire after five minutes and carry no private keys or relay session tokens.

## Endpoint relay interface

- `GET /v1/capabilities` reports protocol, schema, revision and features.
- `POST /v1/passkeys/{register,login}/{options,finish}` serves discoverable, user-verified passkeys. The finish payload contains `challenge` and the WebAuthn `credential`. Registration options accept an `invitation` in invitation mode.
- `POST /v1/operator/bootstrap/{options,finish}` requires the deployment bootstrap bearer token. Once the operator passkey exists, it signs in through regular passkey login. Its session can issue an invitation with `POST /v1/operator/invitations` and `lifetimeSeconds`.
- `POST /v1/accounts/<accountId>/endpoint-challenge` takes `endpointId` and `purpose` and returns one nonce. `POST /v1/accounts/<accountId>/actions/<purpose>` requires the endpoint ID in the JSON body and `MyTerm-Nonce` and `MyTerm-Signature` headers. The initial `genesis` requires a personal passkey session for that account and supplies an `anchor` and `signingKey`. For `admit`, supply `targetEndpointId`, `signingKey`, `kind` and `relayEnabled`. A server sends its own `relay-setting` with `revision` and `enabled`.
- The account's initial approving endpoint authorizes `admit` and `revoke`. For `revoke`, supply the approved Companion's `targetEndpointId`. Revocation closes its live sockets, clears pending challenges and tickets, and requires a new endpoint key for later pairing.
- `connect` returns a single-use bearer ticket for the WebSocket upgrade at `GET /v1/accounts/<accountId>/socket`. Read the `liveness` nonce, return `nonce` and `proof`, then wait for `ready` before sending ciphertext. Respond to later liveness challenges with a new signature over the nonce.
- An outbound binary body starts with 32 destination ID bytes followed by ciphertext up to 64 KiB. The relay delivers 32 source ID bytes, 16 receipt bytes and the unchanged ciphertext. The receiver releases frames in delivery order using `{"ack":"<base64url receipt>"}`. If the peer is missing or closes, the sender receives `{"unavailable":"<endpoint ID>"}`.
- Native clients connect with `?flow=1`, wait for `{"queued":"<endpoint ID>"}` before advancing to the next frame, and retry the same frame after `{"deferred":"<endpoint ID>"}`. The Worker defers delivery when the receiver has no space within its 24-frame and 256 KiB budget. Native clients reassemble large packets within their own bounded buffer before authenticating and processing the complete message.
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

## Release work still open

The relay admission projection holds public route keys. Native endpoints retain membership validation, private keys and traffic encryption. Canonical membership and deployment delegation still need to compose with the relay, and the accepted eight-digit approval ceremony needs its authenticated implementation.

Cloudflare recovery must preserve the current invitation-consumption prefix `registration-invitations/consumed/v1/` outside database restores. Registration writes the conditional marker before acknowledging success. If the marker is written and D1 registration subsequently fails, an operator must issue a new invitation. Lifecycle deadlines currently deny relay access. Durable deletion and revocation suppression, active-data cleanup and lifecycle restore reconciliation require [relay recovery and Grafana operations](https://github.com/GordonBeeming/myterm/issues/153).

Work still to implement includes encrypted inventory, pending-operation storage and account moves. Unauthenticated login challenge issuance can still outpace cleanup and is tracked in the [Cloudflare relay and account operations issue](https://github.com/GordonBeeming/myterm/issues/152). Native opt-out notice delivery and retry cancellation also remain. Hosted WebSocket hibernation, idle cost, load capacity and native session continuity need deployed validation.
