# Per-owner budgets

Every request, socket and relayed byte the Hub serves is charged to an **owner**
(the signed-in user, or the client IP before sign-in). A **resource** is one
named limit ("http.user.write", "ws.user", "relay.bytes"). Each resource has a
built-in value in code, can differ by plan and by account through two database
tables, and has a mode: `off`, `observe` (count, never refuse) or `enforce`.

Code:

| Where | What |
|---|---|
| `src/lib/budget` | Registry, token bucket, concurrency gauge, stock and feature checks, accounts, thread-local scope, metrics |
| `src/hub/service/budgets/catalog.odin` | The Hub's declared resources and their built-in values; the refusal error |
| `src/hub/transport/http/budget_http.odin` | HTTP metering: scope per request, IP charge, owner charge in the auth helpers |
| `src/hub/transport/http/budget_routes.odin` | The only place a route leaves its default class |
| `src/hub/service/billing/entitlements.odin` | Quota rows are read with the entitlement cache (`budget_limit_lookup`) |
| `src/hub/repository/sqlite/migrations/budgets_001_quota_tables.sql` | `plan_quotas`, `account_quota_overrides`, Free plan rows |
| `src/hub/repository/sqlite/migrations/budgets_002_account_usage.sql` | `account_usage`, the storage triggers, Free and Hobbyist storage rows |
| `src/hub/service/budgets/storage.odin` | Storage check for artifacts, reconcile job, the account usage list |

## Adding a quota to a feature

Declare the resource once in `catalog_init` (keep a handle on `Catalog`), then
make one call where the feature spends it.

**A rate** ("exports per owner"):

```odin
// catalog.odin, in catalog_init
c.exports = budget.declare(&c.reg, {
	name = "export.start", kind = .Rate, unit = "request", scope = .Owner,
	rate = 0.2, burst = 5, mode = .Observe,
})

// in the handler, after require_auth (it has set the owner on the scope)
if d := budget.take(h.budgets.exports); !d.ok do return respond_error(budgets.refusal_error(d), req.request_id)
```

**A concurrency cap** ("running exports per owner"):

```odin
lease, d := budget.acquire(h.budgets.exports_running)
if !d.ok do return respond_error(budgets.refusal_error(d), req.request_id)
defer budget.release(&lease)
```

**A stock cap** ("saved reports per owner", counted in the database):

```odin
if d := budget.check_stock(svc.budgets.reports, budget.owner(user_id), repo.count(user_id) + 1); !d.ok do return {}, budgets.refusal_error(d)
```

**A feature switch**: `budget.feature_enabled(r, budget.owner(user_id))`.

Outside a request (a worker, a bridge frame) pass the principal explicitly:
`budget.take(r, budget.owner(user_id))`. Inside a request the scoped forms
charge the scope's owner, or the client IP when nobody is signed in.

That is the whole cost. The feature gets, under its resource name: per-plan and
per-account values (rows, no schema change), the mode switch, the refusal
shape, metrics and the top-owners view.

Rules:

- Names are lowercase `a-z0-9._`; a duplicate or invalid name panics at start.
- Ship new rates in `observe`; switch to `enforce` once the metrics show what
  normal traffic looks like.
- `-1` means unlimited, `0` means none.

## HTTP routes are metered by default

`router_add` gives every route a class: `read` for GET and HEAD, `write`
otherwise. The auth helpers (`require_auth`, `require_auth_any`,
`require_auth_or_bridge_token`, `require_instance_action_auth`,
`require_bridge_bearer`, `require_turn_finalization_auth`) charge the signed-in
owner's bucket for their actor kind (`http.user.read` / `http.user.write`,
`http.agent`, `http.bridge`) and take one `http.inflight` slot (`http.longpoll`
for a `long_poll` route). A request that
charged no owner is charged to `http.ip` when it ends; once an IP is in debt it
is refused before the handler runs.

To change a route's class, add it to `ROUTE_BUDGET_OVERRIDES`:

- `heavy`: also charged to `http.heavy` (search, file and VCS relay, uploads).
- `public`: no sign-in; charged to the IP only.
- `exempt`: charged to nothing; needs a `reason`.
- `long_poll` (`.Long_Poll`): blocks by design. Charged to its rate bucket
  like any request, but takes one `http.longpoll` slot instead of an
  `http.inflight` one, so waiting requests never fill the owner's in-flight
  cap. Needs a `reason`. Use it only for a route that waits on purpose (a
  long-poll, a slow probe), not for one that is merely slow.

Routes classed `long_poll`:

| Route | Why |
|---|---|
| `POST /api/v1/agent-actions/events/next` | Event inbox long-poll: waits up to `wait_ms` (30 s) for the next event |
| `POST /api/v1/voice/providers/*/test` | Voice provider probe: waits on the bridge's connect and request timeouts, up to 60 s |

`http.longpoll` is a per-owner concurrency cap (built-in 64, `observe`),
configured like every resource (`plan_quotas`, `account_quota_overrides`,
`HEIMDALL_BUDGETS_JSON`). Its lease, like the `http.inflight` one, lives on the
request scope: it is released when the request ends, and a scope left open
(the thread unwound) is released when the thread's next request begins.

A new handler that authenticates by itself (not through one of the helpers
above) must call `budget_auth_attempted()` before it checks the credential and
`budget_charge_owner(auth, req)` after. `test_budget_route_table_every_route_is_metered`
(`src/hub/budget_http_test.odin`) dispatches every route without credentials
and fails on any route that ends unmetered. In production such a request
counts in `heimdall_budget_unmetered_total{route}`, which must stay at zero. App hosts and the preview origin are not counted
there: what they relay is charged to the owner's `http.tunnel` in `tunnel_relay`,
and their other answers (sign-in redirects, link refusals, unknown apps) have no
owner and are charged to the IP.

Upgrade and raw routes (sockets, preview tunnels) must name their resource in
`UPGRADE_ROUTE_BUDGETS`; the same test checks it.

## WebSockets

Every browser socket handler calls `ws_admit(kind, owner, client)`
(`src/hub/transport/http/budget_ws.odin`) once, after it has authenticated and
written its `101`, and holds the returned lease until the socket ends
(`defer budget.release(&lease)`). `ws_admit` takes the owner's `ws.connect`
(60 per minute, enforced) and one unit of the kind's resource:

| Kind | Resource | Built-in per owner | On full |
|---|---|---|---|
| `/api/v1/user-ws` | `ws.user` | 8 (Free 4), table 256 | close the same owner's oldest socket with `4409` |
| shell and agent terminal streams | `ws.pane` | off (the `max_concurrent_streams` entitlement still applies) | refuse |
| `/tool-activity/stream` | `ws.tool` | 4 (Free 2) | refuse |
| `/lsp/*/stream` | `ws.lsp` | 16 (Free 4) | refuse |
| `/streams/*/view` | `ws.stream_view` | 16 (Free 4) | refuse |
| `/voice/sessions/*` | `ws.voice` | off | refuse |
| WebSockets through `tunnel_relay` | `ws.tunnel` | 64 (Free 16), observe | refuse (HTTP, before the app's `101`) |

A refused socket gets a close frame: `1013` with the reason
`budget <resource> retry_ms=<n>` (`budget ws.user global retry_ms=<n>` when the
Hub-wide table is full), or, for a per-user cap on a Hub with plan limits, the
plan error frame and `4402`. Another owner's socket is never closed. Tunnelled
requests (app hosts, the preview origin, `/api/v1/preview/**`) also take
`http.tunnel` per request from the app or session owner; secret-link visitors
are charged to the owner too.

The user socket table is the `ws.user` resource's `global` value (default 256),
set at start: `HEIMDALL_BUDGETS_JSON='{"ws.user":{"global":512}}'`. A publish
visits only the owner's own sockets. A new socket kind adds a `Ws_Kind`, a
resource in `catalog_init` and an `UPGRADE_ROUTE_BUDGETS` entry.

## Quotas: built-in, plan, account

Resolution for one account and resource, first match wins:

1. `account_quota_overrides` row for the user.
2. `plan_quotas` row for the account's effective plan (only when plan limits
   are on: a Paddle-backed Hub or `HEIMDALL_BILLING_ENFORCE_PLAN_LIMITS`).
3. `plan_quotas` row with `plan_id = '*'` (the whole Hub).
4. The built-in value in `catalog.odin`, then `HEIMDALL_BUDGETS_JSON`.

A self-hosted Hub without plan limits uses steps 1, 3 and 4. Rows are read with
the billing entitlement cache, so a change made by SQL shows within 30 seconds
and a billing webhook applies at once. If the database cannot be read, the last
quota is kept. A row naming an unknown resource, or with an invalid value, is
ignored, logged once and counted in `heimdall_budget_unknown_quota_total`.

`value_json` by kind:

| Kind | Value | Unlimited | None |
|---|---|---|---|
| rate | `{"rate": 50, "burst": 200}` | `{"rate": -1}` | `{"rate": 0}` |
| concurrency, stock | `{"max": 8}` | `{"max": -1}` | `{"max": 0}` |
| feature | `{"enabled": true}` | | `{"enabled": false}` |
| any | `{"mode": "enforce"}` (only in a `'*'` row) | | |

Quota rows apply to owner-scoped resources only. IP-scoped resources
(`http.ip`) take their values and mode from the built-in declaration and
`HEIMDALL_BUDGETS_JSON`; a `'*'` row naming them has no effect.

Operator examples:

```sql
-- Free plan: four event sockets, slower relay
INSERT OR REPLACE INTO plan_quotas VALUES ('free', 'ws.user', '{"max":4}');

-- One account gets more, by agreement
INSERT INTO account_quota_overrides (user_id, resource, value_json, reason, updated_by, updated_at)
VALUES ('usr_123', 'relay.bytes', '{"rate":67108864,"burst":134217728}', 'Agreed custom allowance', 'operator', '2026-12-03T00:00:00Z');

-- Whole Hub: start enforcing a resource, without a restart
INSERT OR REPLACE INTO plan_quotas VALUES ('*', 'http.user.write', '{"mode":"enforce"}');
```

### `HEIMDALL_BUDGETS_JSON`

Changes built-in values at start, for Hubs that do not want to edit the
database. Keys are resource names; values use the fields above (plus `global`
for a Hub-wide ceiling):

```sh
HEIMDALL_BUDGETS_JSON='{"http.ip":{"rate":20,"burst":120},"ws.user":{"max":12,"mode":"enforce"}}'
```

An unknown resource or invalid value stops the Hub at start (exit 2).

## Refusals

| Case | Status | `error.code` |
|---|---|---|
| A rate | `429` + `Retry-After` | `rate_limited` |
| A cap, with plan limits on | `402` | `plan_limit_reached` |
| A cap without plan limits, or a Hub-wide ceiling | `429` | `rate_limited` |

`error.details`: `limit` (the resource), `allowed`, `current`, `unit`,
`retry_after_ms`, and `plan_label` / `upgrade_path` when a plan can be upgraded.
`ham-ctl` and the bridge relay wait out a `429` (up to three times, at most
30 s per wait) before reporting it.

## Storage quotas

Two stock resources count stored bytes per user (stored size: most user text
arrives encrypted, so about 4/3 of the plaintext):

| Resource | Counts | Built-in | Free | Hobbyist | Mode |
|---|---|---|---|---|---|
| `storage.artifacts` | `artifacts.size_bytes` | 5 GiB | 1 GiB | 10 GiB | `observe`; enforce after reading the first reconcile totals |
| `storage.content` | chat and channel messages, task comments, memories, issues, issue comments, templates | 1 GiB | 250 MiB | 2 GiB | `observe` only: users cannot delete this data yet |

Bridge disks do not count: they are the user's machines.

- **Totals.** `account_usage` holds one row per user and resource. Triggers on
  every counted table change it in the same statement as the write, so any
  writer is counted. A missing row means "not yet counted": the first artifact
  write of a user counts the total once, and the reconcile job fills in the rest.
- **Check.** `content.create_artifact` (HTTP, agent actions, MCP and bot media
  all go through it) reads the total and stores the artifact under one hold of
  the database lock, so two uploads cannot both pass when only one fits. A save
  that does not grow an artifact is never refused.
- **At the limit** (enforce): a new artifact gets `402 plan_limit_reached` with
  `limit`, `allowed`, `current` and `unit: "byte"` (`429` on a Hub without plan
  limits). Nothing is ever deleted; reading, listing, downloading and deleting
  always work, and a user over quota after a downgrade keeps their data. Bot
  media that does not fit is not stored and the message is delivered with a
  note in its place. Voice-reply audio of an already delivered reply is counted
  but never refused.
- **Reconcile.** An hourly job (content daily) recomputes every user's total in
  batches of 200 under the database lock, corrects it, and counts each
  correction in `heimdall_usage_reconcile_drift_total{resource}`, which should
  stay at zero. Each run logs `ham-hub usage reconcile <resource>: users=…
  total_bytes=… max_user_bytes=…`: the numbers to read before enforcing.
- **Account.** `GET /api/v1/account/billing` returns `usage: [{resource, label,
  used, allowed, unit}]` (`allowed: -1` = unlimited); Settings → Account shows
  each row as "700 MB of 1 GB" with a bar and warns from 80%.

To enforce artifact storage on the whole Hub:

```sql
INSERT OR REPLACE INTO plan_quotas VALUES ('*', 'storage.artifacts', '{"mode":"enforce"}');
```

**Adding a counted table.** Add the three triggers (`account_usage_<table>_ai`,
`_ad`, `_au`) in a migration and a row to `USAGE_COUNTED_TABLES`
(`usage_repo_sqlite.odin`) with the same size expression. Never write a counted
table with `REPLACE` (its implicit delete fires no delete trigger), and a
migration that rebuilds a counted table must recreate its triggers.
`test_account_usage_every_counted_table_has_triggers` and
`test_account_usage_triggers_match_reconcile` fail otherwise.

## Metrics

On the private metrics listener:

| Metric | Meaning |
|---|---|
| `heimdall_budget_decisions_total{resource,plan,result}` | `ok`, `refused`, `would_refuse` (observe), `evicted`, `delayed` |
| `heimdall_budget_peak_usage_ratio{resource}` | Highest use/limit since the last scrape |
| `heimdall_budget_delay_seconds{resource}` | Time paced by `reserve` |
| `heimdall_budget_accounts{scope}` | Live accounts (owner, ip) |
| `heimdall_budget_unknown_quota_total` | Ignored quota rows |
| `heimdall_budget_unmetered_total{route}` | Requests that escaped metering; must be zero |
| `heimdall_usage_reconcile_drift_total{resource}` | Storage totals the reconcile job corrected; should be zero |

`GET /budgets/top` on the same listener returns, per resource, the ten
principals with the most refusals (then use) in the current window: who is
being limited, before switching a resource to `enforce`. The resource's `mode`
is the built-in default; each entry's `mode` is that account's **effective**
mode, after quota rows (a `'*'` row can enforce a resource declared in
`observe`).

Refusals are logged at most once a minute per principal and resource:
`budget_refused resource=… principal=… mode=… allowed=… current=…
retry_after_ms=… route=…`. `route` is the matched route pattern, present when
the charge is made while serving an HTTP request (or a socket's upgrade).

## Relay and tunnel traffic

- `relay.bytes` is keyed by the authorized owner. The Hub forwards payloads
  unchanged and meters each validated window return once. At teardown it counts
  accepted bytes whose credit never came back, for usage only. Initial windows
  debit the bucket without being counted as payload. In enforce mode, credit the owner
  cannot afford is held until the 25 ms release tick. Siblings take turns, and
  each bridge connection has its own sender for released credit. The wire
  protocol is unchanged. In observe mode, credit is returned immediately.
- `bridge.events` limits each Bridge to 60 events a minute (burst 32) on
  `POST /api/v1/bridge/events`, keyed by `bridge:<bridge_id>`. It ships in
  enforce: an over-limit item is rejected as `rate_limited` and the Bridge
  repeats it on a later pass.
- `bridge.frames` meters the authenticated bridge's text and binary messages
  before dispatch, including chunk envelopes before reassembly. App-stream
  payloads and tunnel data yield the Hub's bridge writer to waiting control
  traffic. No round-robin writer scheduler is installed.
- `tunnel.bytes` meters raw tunnel bytes for the owner, not their base64 or
  WebSocket envelopes. Downloads are observe-only even if enforcement is enabled
  for uploads. Previews and app gateways share a 32 MiB per-stream response queue
  cap. That cap is independent of byte-budget modes.
- Q3 deviation from Q0 §7.4: normal HTTP uploads are paced while forwarding the
  already buffered request to the bridge. The HTTP parser reads the body before
  routing and finding the owner, and retains its existing 80 MiB request bound
  (`MAX_HTTP_REQUEST_BYTES` in `src/hub/transport/http/server.odin`, checked
  between reads). Only upgraded WebSocket uploads apply TCP backpressure to
  the browser. Header-first HTTP ingress streaming and pacing are follow-up
  work. `tunnel.bytes`, `relay.bytes`, and `bridge.frames` ship in observe.
