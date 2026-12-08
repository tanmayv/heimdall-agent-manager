# Bridge telemetry

> What is collected, the defaults and the switches are summarised in
> [`telemetry.md`](telemetry.md). This page has the wire contract and producers.

Telemetry is off by default, including for existing accounts. It is one
switch per account, shown as **Settings → Telemetry → Bridge telemetry**
(`GET`/`PUT /api/v1/me/telemetry-default`), that applies to
every bridge of that account; there is no per-bridge override. The Hub sends
the switch in `bridge_ready` and pushes `set_telemetry` to every connected
bridge when it changes. Switching off requires `confirm_delete` and deletes
the account's stored metrics. The old browser-local default is not imported
as consent.

The resource sampler runs off the liveness loop. A consenting bridge sends
at most one `bridge_telemetry_v1` frame for each completed 30-minute UTC
window on the authenticated runtime WebSocket. The Hub advertises support
in `bridge_ready`. The Bridge sends a closed window one minute after its
own boundary, and the Hub accepts it from one minute before its own
boundary to two minutes after it, so small clock differences between the
two do not drop windows. The Hub checks current consent and window
uniqueness in the same write as the rollups. The heartbeat does not carry the resource statistics. No
queries, messages, paths, or free-form labels enter the metric store.
Rollups expire after 90 days and are purged on opt-out or revoke. Uptime
uses Hub-observed connection transitions and does not require consent.

## Consumer contract

- `GET /api/v1/me/widgets/activity` returns UTC dates in the existing
  `ActivityWire` shape. `metric` can be `tasks_completed`, `active_chains`,
  `agent_instances`, or `bridges_connected`. `days` defaults to 371.
- `GET /api/v1/me/widgets/uptime` returns `UptimeWire` from Hub transitions.
  `days` defaults to 30 and accepts 1–90. Unknown dates have state `none`
  and do not count as downtime or uptime.
- `GET /api/v1/me/widgets/recall` returns
  `{ window_ms, grafana_dashboard_url, bridges: [{ bridge_id, telemetry_enabled, windows }] }`.
  `grafana_dashboard_url` is the *Heimdall / Recall* dashboard when the Hub has
  `--grafana-url`, otherwise empty.
  A window entry contains `{ window_start_ms, row }`, where `row` contains
  `metric`, `count`, `sum`, `min`, `max`, and histogram `buckets` when
  applicable. Filter with `bridge_id` and/or `days` (1–7, default 1).
  A bridge with telemetry off has no windows. `telemetry_enabled` is the
  account switch as it applies to that bridge (always false once revoked),
  not a per-bridge setting.
- `GET /api/v1/me/widgets/token-usage` returns
  `{ window_ms, bridges: [{ bridge_id, telemetry_enabled, windows: [{ window_start_ms, rows: [{ metric, provider, sum, count }] }] }] }`
  for the caller's own unrevoked bridges. `rows` hold the `usage.*` rollups
  of that window (see *Usage producers*), one per metric and provider, and
  `windows` are oldest first. `days` is 1, 7 or 30 (default 1; anything else
  is a 400). `bridge_id` narrows the list to one bridge (404 when it is not
  the caller's). A bridge with telemetry off is listed with no windows.
  Retention is the same 90 days as every rollup.

The registry is in `src/contracts/bridge_telemetry.odin`. Recall latency
histograms use non-cumulative buckets with inclusive upper bounds of
1, 5, 20, 50, 100, 250, and 1,000 ms, plus overflow. Worker states are
0 (off), 1 (warming), 2 (ready), and 3 (unavailable). Do not use average
worker state as a status indicator.

The Home *Recall health* widget shows the latest window per bridge: status
(max 3 unavailable, else min 2 ready, else max >= 1 warming, else off), recall
p50/p95 with a 24-hour sparkline, semantic share (semantic / (recall + search)),
hints fired/cited, index docs/vectors and embedding-worker memory. p50/p95 use
`contracts.telemetry_histogram_quantile`, mirrored by `recallQuantile` in
`src/ui/components/home/widgetData.ts`, so the widget, `/metrics` and the
Grafana dashboard agree. The Hub exports the same latest-window figures on
`/metrics` (`tools/telemetry/hub/README.md`, *Bridge telemetry windows*).

## Recall producers (bridge)

`src/bridge/recall_telemetry.odin` holds fixed integer counters. Producers
record nothing while telemetry is off, and never record query text, result
content or identifiers.

| Metric | Source |
|---|---|
| `recall.latency_ms`, `recall.search_latency_ms` | each successful `agent.recall` / `agent.search` on the local endpoint, timed from request start |
| `recall.query_count` | sum of both histogram counts |
| `recall.semantic_count` | those queries that used the vector arm (share = semantic / query) |
| `recall.hint_fired_count` | message-time hints delivered to an agent |
| `recall.hint_cited_count` | distinct memory or topic IDs cited in an agent write that a delivered hint had shown |
| `recall.hint_duplicate_count` | user messages with relevant hits that were all shown before (or queued, including a hint that lost the race to one) in that conversation, so no new hint |
| `recall.hint_none_count` | user messages with no hint: too short to look up, or no relevant hit. Operational misses before any hit was found (expired in the queue, vault locked, deadline, busy) are not counted |
| `recall.hint_unsent_fenced_count` | user messages whose lookup found relevant hits, but the vault locked or the index was busy or rebuilt before the hint could be sent |
| `recall.hint_unsent_late_count` | user messages whose lookup found relevant hits, but by then the agent had answered, the message changed, or it was older than 30 seconds |
| `recall.hint_unsent_failed_count` | reserved hints that never reached the agent: the runtime refused the notice or dropped it before dispatch |
| `recall.task_attached_count`, `recall.task_empty_count`, `recall.task_unavailable_count` | TASK.md prior work per lease (first render only): items attached, nothing relevant, or the visible not-loaded line. Disabled or unscoped briefs are not counted |
| `recall.index_docs`, `recall.index_vectors` | row counts sampled with the resource sampler (skipped while the index is busy or locked) |
| `recall.worker_rss_bytes` | RSS of `ham-embedding` processes from the same `ps` run |
| `recall.worker_state` | 0 no model or no probed backend (the sampler never spawns a probe), 1 vectors not ready, 2 ready, 3 vault locked or model failed |

Counter rows are `count` samples of value 1. The window drains the counters at
each boundary into the closing window; counts from before the first window
are dropped. A query that races the drain can split across two windows, so
rows are clamped to stay valid. The query hook costs one bucket increment,
one sum add and one vDSO clock read (`recall_telemetry_tick_now`);
`main.test_recall_telemetry_overhead_microbenchmark` checks p95 < 1 us.

## Usage producers (bridge)

`src/bridge/usage_telemetry.odin` holds fixed per-provider counters, one slot
per catalog provider plus `other`. The only producer is
`bridge_ext_token_usage_apply_samples`. It records each
`Usage_Ledger_Delta` the ledger returns, so whatever the ledger does not count
adds nothing: a repeated content block, a primed (replayed) transcript, or a
resumed thread's baseline. Nothing is recorded while telemetry is off. Only
integers leave the bridge: no prompt, model text, model id or instance id.
`provider` is the catalog id from `contracts.provider_telemetry_name`
(aliases fold into it; anything else is `other`). The Hub rejects any other
label.

| Metric | Source (per provider) |
|---|---|
| `usage.input_tokens` | uncached input tokens of each counted delta |
| `usage.cache_read_tokens` | cache-read tokens |
| `usage.cache_write_tokens` | cache-write tokens (all TTL tiers) |
| `usage.output_tokens` | output tokens (reasoning included) |
| `usage.reasoning_tokens` | reasoning tokens, a subset of output |
| `usage.cost_usd_micros` | cost of the delta in USD micros: the provider-reported cost when there is one, else the estimate from `src/bridge/model_pricing.json` |
| `usage.unpriced_count` | deltas with tokens but neither a price nor a reported cost (`count` samples of value 1); a non-zero value means the cost is a lower bound |

A token or cost row is one sample per delta with a positive value: `sum` is
the total, `count` the number of deltas, and `min`/`max` the smallest and
largest delta. A provider with no usage in a window sends no rows, and a zero
metric sends no row. The window drains the counters at its boundary, like the
recall counters. A row with more than 1,000,000 deltas keeps its exact `sum`
and widens `min`/`max`.

A full window holds every resource row (instance gauges for every provider),
every recall row and every usage row for every provider: 97 rows, inside the
caps of 128 rows and 32 KiB (`main.test_usage_telemetry_full_window_fits_caps`).
The caps were 64 rows and 16 KiB before the usage metrics.

Deploy the Hub before bridges that send new metric names: a Hub that does not
know a name rejects the whole window (`contracts.telemetry_bridge_row_valid`).
Hubs built after RECALL-T5 skip unknown names instead and keep the rest.
A Hub older than the usage metrics also has the smaller caps and rejects a
window above 64 rows or 16 KiB, so upgrade it before its bridges.
