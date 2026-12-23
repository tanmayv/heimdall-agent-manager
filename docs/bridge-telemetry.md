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

## Token usage per agent, chain and task

> Not telemetry: this is the usage shown on agents, chains and tickets. It
> rides on `agent_instance_status`, is not affected by the telemetry switch
> and goes only to your own Hub (see [`telemetry.md`](telemetry.md),
> *Connection data*). The `usage.*` rollups above are a separate,
> consent-gated copy of the same deltas.

### Recording

- The bridge keeps one cumulative ledger per instance and **run** (one process
  launch: the hub's `run_count` plus a random ledger `epoch`),
  `src/bridge/usage_ledger.odin`. A snapshot rides on
  `agent_instance_status.token_usage` at most once per 10 s per instance
  (`BRIDGE_EXT_TOKEN_PUSH_MIN_INTERVAL_MS`), sooner when the context moved by 5
  points of the window (`BRIDGE_EXT_TOKEN_PUSH_DELTA_PP`). At a stop or restart
  the run's figures are frozen as `token_usage_final`.
- The hub applies both members of one frame in **one transaction**,
  `agent_apply_token_frame_sqlite`
  (`src/hub/repository/sqlite/agent_token_frame_sqlite.odin`, called from
  `bridge_apply_token_usage_members` through `apply_bridge_token_usage`): the
  final's guarded totals `UPDATE`, the promotion of a stale uncounted snapshot,
  the snapshot `UPDATE`, the run's reading and the task bucket. A failure rolls
  all of them back. It takes the repository write gate (`tx_mutex`), then the
  connection mutex, then `BEGIN IMMEDIATE` (a `SAVEPOINT` inside an open unit
  of work), and never `state_mutex`.
- Storage (migration `task_token_usage_001.sql`):
  - `task_token_usage`: one row per `(task_id, attempt_no, role,
    agent_instance_id)` with the consumption channels, cost, cost flags,
    legacy figure, tool calls, `first_at` and `last_at`. `role` is `work` or
    `review` (the claim's kind), so work and review are never one number; the
    task total is derived as work + review. `chain_id` is the **instance's**
    chain, the key of the chain total. `task_id` is never empty (`CHECK`):
    usage on no task is not stored.
  - `agent_token_readings`: the last cumulative reading of each uncounted run
    `(agent_instance_id, run_count)`, its `tail_open` flag, the bucket of its
    last delta (`last_*`) and its per-channel reset excess (`reset_*`). The row
    is deleted in the transaction that counts the run.
  - `agent_instances.token_reset_excess_*`: reset excess of counted runs, per
    channel.
- Nothing is backfilled. The migration seeds a reading from each instance's
  stored, still uncounted snapshot, so a run in flight at the upgrade adds only
  its later increase to a task. Tasks that ran before the upgrade show 0; their
  usage stays in the chain total, inside *Chain (no task)*.

### Attribution rule

Each run's ledger is an odometer. For every frame
(`domain.task_token_delta`, `domain.task_token_select_bucket` in
`src/hub/domain/task_token_usage.odin`):

1. **Guards.** Buckets change only when the instance's lifetime figure
   changes:
   - a snapshot of run N counts only while run N is uncounted (`run_count` 0,
     no totals yet, or `run_count > token_totals_last_run`), the same test as
     the chain total's `snapshot_counted`;
   - a final counts only when the guarded totals `UPDATE` reported that it
     added the run. A late or replayed final of a counted run adds nothing,
     even when its reading row is gone;
   - a promoted stale snapshot adds nothing: it was attributed when it arrived.
2. **Delta.** The reading minus the stored reading of the same run; with no
   stored reading (a first reading of an uncounted run, or a final the hub
   never saw a snapshot of) the whole reading. An unchanged snapshot adds
   nothing to any bucket (its reading is still saved when its tail state or
   last bucket changed, e.g. a coordinator's idle frame closing the tail).
3. **Bucket**, chosen when the frame arrives:
   1. the instance holds a claim (`task_leases` by holder, any phase, so
      including `waiting`): `(task_id, attempt_no, role = claim kind)`.
      `agent_instances.current_task_id` is never used;
   2. no claim, but the run's tail is open (below): the run's last bucket;
   3. otherwise **no bucket**: the usage stays only in the instance's lifetime
      figure, so in *Chain (no task)*. The reading still advances.

   A final goes to its own run's last bucket, never to the claim held now; with
   no reading it goes to the claim held now, the run's only known claim.
4. Store the new reading, its tail state and the bucket it went to.

**Tail rule.** A claim-ending verb (`review post`, `lease handoff`, a
coordinator's `lease submit` or `lease block`, completion) deletes the claim while the agent is
still mid-turn; every model request after it (reading the tool result, a
comment, a chat reply) re-reads the context and is counted. After the claim is
gone, deltas of **the same run** keep going to the run's last bucket until:

- the instance is granted another claim (rule 1 takes over);
- the run ends (its final, when counted, is the last tail delta);
- for a **coordinator** only, a frame reports `activity_status: idle`: that
  frame's delta still goes to the task (it ends the turn that ran the verb);
  later deltas, and the consumption remainder of the run's final, go to no
  task. The coordinator is the chain's `coordinator_agent_instance_id`, else a
  member with role `coordinator` (`bridge_token_usage_attribution`).

Workers and reviewers are stopped when their responsibility ends, so their tail
is the rest of a short run.

### Chain (no task)

*Chain (no task)* (`no_task` on the wire, **Outside tickets** in the UI) is
derived, never stored and never spread over tasks
(`domain.task_chain_token_by_task`). Per instance of the chain:

```
no_task = lifetime - sum(task buckets of the instance) + reset_excess
```

summed over the chain's `kind = 'agent'` instances. It contains coordinator
time between tickets (and after its tail is cut), agents that held no claim,
and usage recorded before per-task tracking. Summed over the chain:

```
ticket rows + no_task = chain_total + reset_excess
```

so they equal the chain total of the endpoint without `include=tasks`, plus
`reconciliation.reset_excess` when it is present.

`reconciliation: {chain_total, attributed_total, reset_excess, unexplained}`
appears only when the two differ:

- `reset_excess > 0`: usage was counted on tickets but the lifetime figure lost
  it (ledger reset, below). The UI shows "… counted on tickets is missing from
  the chain total after a usage reset."
- `unexplained != 0`: the sum of negative per-instance `no_task` totals, or
  buckets of an instance that is no longer listed. By the guards it is always 0;
  anything else is a bug. The hub logs a warning and the UI shows the
  difference. Nothing is clamped.

### Edge cases

| Case | Behaviour |
|---|---|
| One run spans several claims (a worker reused for the next task, or work then review) | Each delta goes to the claim held when it arrives; one run feeds several buckets. |
| Waiting claim (submitted, blocked, in review) | Counts to that task and attempt. There is no separate waiting figure in the data, the API or the UI. |
| Rework after `request_changes` | The new grant has the next `attempt_no`, so usage lands in the new attempt. A handoff continuation keeps the attempt number. |
| Reviews | `role = review` on the attempt under review, one row per reviewer instance; per-reviewer and per-round figures come from the row key (`reviewers[].rounds`). |
| User review | No instance, no tokens. |
| Coordinator self-work | While it holds the claim: that task. After its submit or block deletes the claim: still that task until the frame that reports idle, then *Chain (no task)*. |
| Worker or reviewer without a claim | After a claim in the same run: the tail keeps it on that task. A run that never held a claim: *Chain (no task)*. |
| Usage before the upgrade, runs in flight at the upgrade | Not split, not backfilled: the seeded reading makes old tasks show 0; the old usage stays in *Chain (no task)*. |
| Legacy run (the bridge reports no consumption) | No snapshot deltas. Attributed once, when the totals guard counts the run, to the run's last task (even after a coordinator's idle cut), marked `partial`. A run that never held a task stays in *Chain (no task)*. |
| Late or replayed final | Applied only if the totals guard accepts it: delta against the run's reading, to the run's last bucket. Refused for a counted run, with or without a reading row. |
| Run ended without a final | Promotion counts the stored snapshot, adds nothing to buckets and closes the reading. |
| Runs that can no longer be counted | When run M is counted, open readings of runs 1..M-1 are closed; a run-0 reading is closed when a snapshot of a known run replaces it. What they attributed moves to the instance's reset excess and is reported. |
| Ledger reset inside an uncounted run (new `epoch` for the same `run_count`, or a counter decreased) | The new snapshot is the new reading and its whole value the delta. Earlier buckets are kept; the old reading is added to `reset_excess` and reported. |
| Bridge reconnect or restart mid-run | The ledger reloads with the same epoch, so readings continue. |
| Boundary lag at a grant | Before `lease next`, `lease claim`, `lease switch`, `lease submit`, `lease handoff` and `review post` the bridge pushes a pending snapshot unthrottled and waits up to 1 s for the hub's ack (`src/bridge/extension_token_flush.odin`); the hub acks a frame after applying it, so the usage lands on the previous claim. Best effort: on a timeout or no hub session the verb goes ahead, and a snapshot can then carry up to one push interval of earlier usage onto the new claim. A grant the hub makes on its own (a coordinator's `lease <task> --instance`) gets no flush. |
| Claim on a task of another chain | The row's `chain_id` is the instance's chain, so each chain's By task sum equals its chain total. The row carries `task_chain_id` ("A ticket of another chain; its usage was paid by this one."). The task endpoint reads by `task_id` and shows the task's full usage whichever chain paid. |
| Task cancelled or deleted | Rows remain. The chain row shows the task's current `state`; a deleted task's row has no title or state. |

### Reading

- `GET /api/v1/tasks/{task_id}/token-usage` (`task_token_usage_handler`, same
  read scope as the task): `total`, `work`, `review`, `reviewers` (per
  reviewing agent, with `rounds` per attempt) and `attempts` (per attempt:
  `work.holders` and `review.reviewers[].holders`). `work` and `review` are
  always present.
- `GET /api/v1/task-chains/{id}/token-usage?include=tasks` adds `by_task`:
  `tasks` (by total, descending), `work`, `review`, `no_task` and, when needed,
  `reconciliation`. Without the parameter the response is unchanged.
- Figures: `total_tokens` (consumption plus the legacy figure), `tool_calls`,
  `consumed`, `cost_usd`, `cost_source`, `priced_all`, `partial`,
  `cache_share` (cache read / total). Shapes:
  `src/contracts/task_token_usage.odin`, mirrored in
  `src/ui/api/taskTokenUsage.ts`.
- `ham-ctl task token-usage <task-id>` and
  `ham-ctl task-chain token-usage <chain-id> --by-task` print the hub JSON.
- Refresh: the UI reuses the coalesced `token_usage_changed` /
  `token_changed` instance event. The event names no task today, so the UI
  refreshes the viewed tickets of that chain, paced
  (`src/ui/api/taskTokenUsageRefresh.ts`).
