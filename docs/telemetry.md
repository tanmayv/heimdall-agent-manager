# What Heimdall collects

This page is the single source of truth for the data Heimdall itself collects about how you
use it. There are exactly two kinds, and **both are off until you turn them on**:

| | Product analytics | Bridge telemetry |
| --- | --- | --- |
| What | a handful of funnel events from the app (web and desktop) | resource, recall, token-usage and error counters from your bridges |
| Sent to | PostHog Cloud (US), through `web.ninjy.ai/ingest` | **your own Hub**, over the bridge's existing connection |
| Switch | **Settings → Telemetry → Product analytics** | **Settings → Telemetry → Bridge telemetry** |
| Scope of the switch | per user (and, on desktop, per install as well) | per account: every bridge of the account, no per-bridge override |
| Default | off | off |
| Stored | in PostHog | in your Hub's database: rollups 90 days, error events 7 days |

**Settings → Telemetry** ([`TelemetryPanel.tsx`](../src/ui/components/settings/TelemetryPanel.tsx))
is the only place either switch can be changed. Nothing is collected before you sign in, and
a switch whose state has not loaded yet counts as off.

Out of scope here: requests the software makes to third parties to do its job (web fonts,
update checks, model price lists, model downloads), and the Hub operator's own server metrics
(`/metrics`, DB telemetry, see [`SELF_HOSTING.md` §1.8](../SELF_HOSTING.md#18-hub-telemetry-prometheus--grafana-optional)),
which never leave the operator's machine.

## Product analytics (PostHog)

Implementation: [`src/ui/analytics/`](../src/ui/analytics). Operational detail (runtime key,
ingest proxy, adding an event): [`analytics.md`](analytics.md).

### The switch

| | |
| --- | --- |
| Stored as | the user's `product_analytics` flag in the Hub's per-user flag store: `PUT /api/v1/me/experiments/product_analytics` with `{"enabled": true\|false}`; no flag = off ([`consent.ts`](../src/ui/analytics/consent.ts) `userAnalyticsFlag`) |
| Desktop app | also needs this install's own flag for this user, `ninjy-analytics.consent.install.<user id>` in local storage (`installConsentKey`). Opting in on the web never makes a desktop install send. When the desktop app sees the Hub flag loaded and off, it clears the install flag ([`useAnalyticsConsent.ts`](../src/ui/analytics/useAnalyticsConsent.ts)). |
| Rule | analytics runs only for a signed-in user whose Hub flag is on, and on desktop whose install flag is on too (`analyticsConsented`) |

**While it is off** the app makes no request for `/posthog-config.json`, does not download
`posthog-js`, sends nothing to `/ingest` or any PostHog host, and keeps no PostHog id in
local storage, session storage or cookies.

**Turning it off**, signing out or switching account calls `stopAnalytics`
([`analytics.ts`](../src/ui/analytics/analytics.ts) `Analytics.stop`): posthog-js `reset()` and
`opt_out_capturing()`, queued calls are dropped, and `clearPosthogStorage` removes every
`ph_*`, `__ph_*` and `*_posthog` key and cookie. Events PostHog already received stay in
PostHog. posthog-js is started with `opt_out_capturing_by_default`, so a cleared consent record
reads as opted out.

**Where events go.** The **web app** reads `/posthog-config.json` from its own origin, so a web
UI that serves no PostHog key (self-hosted, dev) sends nothing even with the switch on. The
**desktop app** always reads `https://web.ninjy.ai/posthog-config.json` and sends to
`https://web.ninjy.ai/ingest`, whichever Hub it is connected to: a desktop user of a
self-hosted Hub who turns the switch on (on that install) sends to Ninjy's PostHog
([`runtimeConfig.ts`](../src/ui/analytics/runtimeConfig.ts) `ELECTRON_RUNTIME_CONFIG_URL`,
[`analytics.ts`](../src/ui/analytics/analytics.ts) `ELECTRON_DEFAULT_HOST`).

**Kept when off.** The app's own flags are not PostHog ids and stay in place: the
once-per-user markers `ninjy-analytics.once.<user id>.<event>`, the desktop install flags
`ninjy-analytics.consent.install.<user id>`, and the per-tab `ninjy-analytics.opened` marker
in session storage.

### Events

The app's own events are defined in `AnalyticsEventProps`
([`analytics.ts`](../src/ui/analytics/analytics.ts)) and fired from Hub answers in
[`milestones.ts`](../src/ui/analytics/milestones.ts) unless noted. posthog-js adds one event of
its own, `$identify`. There is no autocapture, pageview, page-leave, session recording, survey,
heatmap, dead-click, exception or web-experiment capture (`posthogInitOptions`).

| Event | Sent when | Properties | How often |
| --- | --- | --- | --- |
| `app_opened` | analytics starts for an opted-in user (`Analytics.init`) | none | once per tab session (session-storage marker `ninjy-analytics.opened`, kept by `stop`) |
| `app_login` | the opted-in user is identified (`Analytics.identify`) | none | once per user |
| `bridge_connected` | the cached `listBridges` rows first contain an online bridge | `bridge_count`, `online_count` | once per user |
| `provider_configured` | a `listBridgeProviders` answer first contains a launchable provider | `provider` (type slug, e.g. `claude`, else `other`), `provider_count` | once per user |
| `first_chain_created` | a `createTaskChain` mutation succeeds, or the user WebSocket reports a chain `created` ([`wsInvalidation.ts`](../src/ui/api/wsInvalidation.ts)) | `chain_kind` (type slug, from the mutation only) | once per user |
| `first_agent_started` | `createLaunchConversation`, `createAgentInstance` or `startAgentInstance` succeeds | `via` (that endpoint name), `provider` (type slug, when the request names one) | once per user |
| `$identify` (posthog-js) | `identify(<Hub user id>)` replaces the anonymous id (`Analytics.identify`) | `distinct_id`, `$anon_distinct_id` | when the identity changes |

"Once per user" is a local flag `ninjy-analytics.once.<user id>.<event>` (`Analytics.trackOnce`).
Such an event also sets the person property `<event>_at` (ISO timestamp) with `$set_once`.

**No other requests to PostHog.** `advanced_disable_flags` is set, so posthog-js loads
neither its remote config (`/array/<project key>/config`) nor feature flags (`/flags/`); the
only requests are event batches to `<ingest host>/e/`. The app uses neither feature.

### Properties on every event

| Property | Value | Source |
| --- | --- | --- |
| `platform` | `web` or `electron` | `detectPlatform` (desktop preload present) |
| `app_version` | `VITE_APP_VERSION`, else `package.json` `version` | [`vite.config.js`](../vite.config.js) |
| distinct id | your Hub user id, set by `identify`. The app sets no email, name or display name. | `Analytics.identify` |
| posthog-js page and device properties | library version, browser, OS, device type, screen and viewport size, language, timezone, `$current_url`, `$host` and `$pathname` | posthog-js 1.444 defaults |
| posthog-js session properties | `$session_entry_url`, `$session_entry_host` and `$session_entry_pathname` | posthog-js `SessionPropsManager` |
| person properties | the app's `<event>_at`, set once per person with `$set_once`; posthog-js adds `$current_url`, `$host` and `$pathname` to `$identify` the same way | `Analytics.trackOnce`, posthog-js |

**Not sent.** `save_campaign_params` and `save_referrer` are off, so posthog-js records no
campaign or ad click-id parameters (`utm_*`, `gclid`, `fbclid`, `msclkid` and the like), no
referrer (`$referrer`, `$referring_domain`, `$search_engine`, `ph_keyword`) and no stored
initial or entry versions of them (`$initial_*`, `$session_entry_referrer`,
`$session_entry_utm_*`, …). As a second guard, the `before_send` hook (`redactCapturedUrls`)
deletes any campaign, click-id or referrer property, in any of those forms, and every
`$initial_*` property, should posthog-js add one anyway (`isDroppedProperty`).

**URL redaction.** The same hook removes the query and hash from `$current_url` and
`$session_entry_url` (origin and path only), because the app routes in the hash and some
routes carry secrets.

`sanitizeProps` drops every event property that is not a number, a boolean or a string of at
most 64 characters, and type slugs must match `^[a-z0-9][a-z0-9_.-]{0,31}$`. No message,
task, chain, file, prompt or terminal content, title, name or email is ever sent.

The marketing site `www.ninjy.ai` has its own cookieless, in-memory PostHog setup (no person
profiles); it lives in another repository and is described in [`analytics.md`](analytics.md).

## Bridge telemetry (to your own Hub)

Bridge telemetry goes from your bridges to **the Hub they are enrolled with**, never to a third
party. On the hosted service that Hub is run by Ninjy; on a self-hosted Hub it is yours.
Implementation and wire contract: [`bridge-telemetry.md`](bridge-telemetry.md).

### The switch

| | |
| --- | --- |
| Stored as | the `telemetry_account_default` row of your account; no row = off ([`331_bridge_telemetry_rollup.sql`](../src/hub/repository/sqlite/migrations/331_bridge_telemetry_rollup.sql), [`360_bridge_telemetry_global.sql`](../src/hub/repository/sqlite/migrations/360_bridge_telemetry_global.sql)) |
| API | `GET` / `PUT /api/v1/me/telemetry-default` with `{"enabled": true}` or `{"enabled": false, "confirm_delete": true}` ([`bridge_telemetry.odin`](../src/hub/transport/http/bridge_telemetry.odin) `bridge_telemetry_default_handler`) |
| Applies to | every bridge of the account. `PATCH /api/v1/bridges/{id}` refuses a `telemetry_enabled` key. |
| Delivered to bridges | at every connect in `bridge_ready`, followed (when the switch is on) by a `set_telemetry` command ([`bridge_handlers.odin`](../src/hub/transport/http/bridge_handlers.odin)); and a `set_telemetry` to every connected, unrevoked bridge of the account on every `PUT`, whether or not the value changed |
| Bridge default | off at every start ([`heartbeat_stats.odin`](../src/bridge/heartbeat_stats.odin)). At every connect the bridge re-reads the switch from `bridge_ready`: it is on only when `bridge_ready` carries both `bridge_telemetry_v1` and `heartbeat_stats: true` (`bridge_hub_apply_ready_settings` in [`hub_runtime_client.odin`](../src/bridge/hub_runtime_client.odin)). Between a disconnect and the next `bridge_ready` it keeps the previous value, so counters and the error ring keep filling while it was on; that data still goes only to your Hub, which checks the switch again for the new connection. |
| Telegraf | started only by `set_telemetry` with `enabled: true` (`bridge_hub_cmd_set_telemetry`), stopped by `set_telemetry` off or a `bridge_ready` that turns the switch off |
| Hub default | a new connection accepts no telemetry, error or diagnostics frame until it has read the switch |

**While it is off** the bridge records nothing into its counters, sends none of the frames
below, and does not run the local Telegraf collector; the Hub drops any such frame that arrives
anyway.

**Turning it off** (the page asks for confirmation):

- the bridge discards its pending window, error events and diagnostics snapshot and stops
  Telegraf (`bridge_heartbeat_stats_set_enabled`, `bridge_hub_cmd_set_telemetry`);
- the Hub deletes every stored rollup of the account (`metric_rollup`, trigger
  `account_telemetry_opt_out` in migration 360);
- error events already stored are **not** part of that purge: they expire after 7 days, and
  you can delete them sooner with `DELETE /api/v1/bridges/{id}/events`. Revoking a bridge
  deletes its rollups and its error events.

### 1. Resource, recall and usage rollups (`bridge_telemetry_v1`)

One frame per completed 30-minute UTC window, at most 128 rows and 32 KiB
([`src/contracts/bridge_telemetry.odin`](../src/contracts/bridge_telemetry.odin)). Each row is
`metric`, optional `provider`, `count`, `sum`, `min`, `max`, and for histograms 8
non-cumulative `buckets`. Built in [`telemetry_window.odin`](../src/bridge/telemetry_window.odin).
`provider` is only ever a provider catalog id or `other` (`contracts.provider_telemetry_name`).

| Metric | Meaning | Producer |
| --- | --- | --- |
| `resource.rss_bytes` | bridge process memory | [`heartbeat_stats.odin`](../src/bridge/heartbeat_stats.odin): one process snapshot every 45 s (`ps -A` on Linux; in-process sysctl/libproc on macOS; a Toolhelp snapshot on Windows) |
| `resource.pty_host_rss_bytes` | PTY host process memory | same |
| `resource.cpu_seconds` | bridge CPU time | same |
| `resource.host_mem_total_bytes`, `resource.host_mem_avail_bytes` | host memory total and available (Linux only, from `/proc/meminfo`) | same |
| `resource.load1` | host 1-minute load average (Linux only, from `/proc/loadavg`) | same |
| `resource.disk_free_bytes` | free space on the bridge's scratch volume | same |
| `resource.instance_rss_bytes`, `resource.instance_cpu_seconds` (per provider) | memory and CPU of agent processes, summed per provider | same |
| `resource.zombie_children` | unreaped (zombie) children of the bridge process, counted without reaping (macOS libproc, Linux `/proc`; absent on Windows). Above 16 the bridge also logs a `zombie_children_high` event, at most once per 30 minutes. Hubs older than this metric skip the row; the Hub exports the window peak as `heimdall_bridge_telemetry_zombie_children` | [`zombie_children.odin`](../src/bridge/zombie_children.odin), same 45 s snapshot |
| `recall.latency_ms`, `recall.search_latency_ms` | histograms of recall and search latency | [`recall_telemetry.odin`](../src/bridge/recall_telemetry.odin) |
| `recall.query_count`, `recall.semantic_count` | queries, and those that used vector search | same |
| `recall.hint_fired_count`, `recall.hint_cited_count`, `recall.hint_duplicate_count`, `recall.hint_none_count`, `recall.hint_unsent_fenced_count`, `recall.hint_unsent_late_count`, `recall.hint_unsent_failed_count` | memory-hint outcomes | same |
| `recall.task_attached_count`, `recall.task_empty_count`, `recall.task_unavailable_count` | prior-work lookups for a task brief | same |
| `recall.index_docs`, `recall.index_vectors` | search index row counts | same |
| `recall.worker_rss_bytes`, `recall.worker_state` | embedding worker memory and state (0 to 3) | same |
| `usage.input_tokens`, `usage.cache_read_tokens`, `usage.cache_write_tokens`, `usage.output_tokens`, `usage.reasoning_tokens` (per provider) | token counts | [`usage_telemetry.odin`](../src/bridge/usage_telemetry.odin) |
| `usage.cost_usd_micros`, `usage.unpriced_count` (per provider) | cost in USD micros, and deltas with no known price | same |

No query text, result, prompt, model text, model id, instance id, path, hostname or label is
part of a row. The Hub stores rows in `metric_rollup` for 90 days
(`BRIDGE_TELEMETRY_RETENTION_MS`, [`telemetry_repo_sqlite.odin`](../src/hub/repository/sqlite/telemetry_repo_sqlite.odin))
and shows them in the Home widgets and on its `/metrics` listener.

### 2. Error events (`bridge_log`)

A warning or error the bridge hits, as a code and up to 4 typed fields
([`src/contracts/bridge_log.odin`](../src/contracts/bridge_log.odin), sent by
[`blog.odin`](../src/bridge/blog.odin)). Free text cannot be expressed: codes, field keys and
symbolic values are fixed enums.

| Field | Values |
| --- | --- |
| `seq`, `ts_ms`, `count` | sequence number, time, how many identical events were merged |
| `level` | `warn`, `error` |
| `code` | `BRIDGE_LOG_CODE_NAMES`, e.g. `hub_connect_failed`, `provider_missing`, `agent_exited_early`, `update_apply_failed` |
| `fields` keys | `stage`, `reason`, `provider`, `command_kind`, `hub_status`, `exit_code`, `errno`, `attempt`, `port`, `duration_ms`, `agents` |
| `fields` values | an integer, or a symbol from `BRIDGE_LOG_SYM_NAMES` (e.g. `dns`, `tls`, `download`, `verify`) |
| frame `seq_from`, `seq_to` | the range of entry sequence numbers in the frame |
| frame `dropped` | how many events the bridge's 256-entry ring dropped |

Events are queued only while the switch is on; the bridge always prints its own stderr line.
The Hub keeps at most 500 events per bridge for 7 days in `bridge_log_events`
([`bridge_log_service.odin`](../src/hub/service/bridge_log/bridge_log_service.odin)); you can read
them in **Settings → Bridges → Recent errors**.

### 3. Reliability diagnostics (`bridge_diagnostics`)

Integer counters and enum names about the bridge's own command queue and retries, sent every
heartbeat interval, only while the switch is on
([`bridge_diagnostics.odin`](../src/bridge/bridge_diagnostics.odin)). A Hub that does not
advertise `diagnostics_frame_v1` gets the older, larger form of the same families inside the
heartbeat instead, also only while the switch is on (`bridge_hub_heartbeat_shape`).

| Family | `bridge_diagnostics` frame | Heartbeat form (older Hubs) |
| --- | --- | --- |
| envelope | `schema`, `process_epoch` (random per bridge process), `sample_seq`, `collected_at_ms` | none |
| `command_dispatch` ([`hub_command_dispatch.odin`](../src/bridge/hub_command_dispatch.odin)) | `accepted`, `rejected`, `completed`, `deadline_expired` | `queued`, `active_workers`, `owned_bytes`, `outbox_bytes`, `queued_cost`, `accepted`, `rejected`, `completed`, `deadline_expired`, `stale_completions`, `response_backpressure`, `queue_high_water`, `max_queue_wait_ms`, `max_execution_ms`, `max_loop_delay_ms` |
| `dependency_breakers` ([`dependency_breaker.odin`](../src/bridge/dependency_breaker.odin)) | `open`, `opened` | `tracked`, `open`, `opened`, `rejected` |
| `http_retries` ([`retry_policy.odin`](../src/bridge/retry_policy.odin)) | `retry`, `recovered`, `gave_up`, `deferred` | the same |
| `operation_recovery` ([`retry_journal.odin`](../src/bridge/retry_journal.odin)) | `rows` of `operation`, `state`, `code`, `class` and `receipts` | `journal_failed`, `capacity_exhausted`, `capacity`, and `rows` of `operation`, `state`, `code`, `class`, `receipts`, `attempts`, `remaining` |

The Hub keeps only the latest snapshot in memory for its `/metrics` listener; it is not
written to the database.

### 4. Local Telegraf collector

While the switch is on, a bridge that can find Telegraf (`TELEGRAF_BIN`, `telegraf` on `PATH`, or
`nix-shell -p telegraf`) runs it as a child process
([`bridge_telemetry.odin`](../src/bridge/bridge_telemetry.odin),
[`telegraf.conf.template`](../tools/telemetry/telegraf.conf.template)). It reads the bridge's
per-process figures and host CPU and memory every 10 s and serves them on
`127.0.0.1:9273` only (`TELEMETRY_PORT` changes the port, not the address). **It sends nothing anywhere**; a Prometheus you run yourself may scrape
it. Its config file (mode 0600) holds the bridge id, your hostname and a scrape token.

## Connection data (not telemetry)

To work at all, a bridge must tell its Hub who and what it is. This is not controlled by the
switches above, is not used for analytics, and goes only to your own Hub:

- **`bridge_hello`** at every connect ([`hub_runtime_client.odin`](../src/bridge/hub_runtime_client.odin)
  `Bridge_Hello_Wire`): bridge `version`, `commit_sha`, `built_at`, `target` (OS and
  architecture), machine `hostname` (shown as the bridge's name unless you rename it), protocol
  version, public keys and identity/unseal metadata, supported features, and the ids of agents
  still running.
- **`bridge_heartbeat`** every 45 s by default (`bridge_hub_heartbeat_json`): vault lock state
  and search-index state (`task_chain_search_ready`, `_stale`, `_revision`), plus
  capabilities and features when the Hub has not negotiated their omission. It carries no
  resource figures and no per-instance status.
- **Post-connect heartbeat**: the one heartbeat sent right after each `bridge_ready`
  (`bridge_hub_send_connect_heartbeat`) also carries the status of each agent instance.
- **`agent_instance_status`**: sent when an agent instance's status changes, and when its
  token usage changes (at most once per 10 s per instance, sooner when the context moved by
  5 points of its context window, and right before a claim-changing `ham-ctl` verb when a
  change is pending). Its `token_usage` and
  `token_usage_final` members carry the run's cumulative token counts and cost. The Hub keeps
  them per agent instance and adds each increase to the task the instance holds a claim on,
  for the usage shown per agent, per chain and per ticket. This is how the product works, not
  telemetry: the switch above does not affect it, and it never leaves your Hub. How usage is
  counted and assigned to tasks: [`bridge-telemetry.md`, *Token usage per agent, chain and
  task*](bridge-telemetry.md#token-usage-per-agent-chain-and-task).
- **Uptime**: the Hub records when each bridge connects and disconnects
  (`bridge_uptime_transition`) for the uptime widget; this needs no consent because the Hub
  observes it itself.
