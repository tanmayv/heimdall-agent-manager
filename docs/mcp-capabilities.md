# MCP capability foundation

`mcp:chains` alone gives three tools: `chains.list`, `chains.get` and
`events.wait`. Existing connections with only that scope do not gain messaging,
task, agent, instance, memory, project, issue, artifact or apps permissions through a
refresh, deployment or hosted-decryption opt-in. `chains.message` sends to a chain's
coordinator and has its own scope, `mcp:chains:message`. `chains.create` needs
`mcp:instances:control`, because it launches a coordinator; with `runner: external` the caller
coordinates and it needs `mcp:claims` and `mcp:tasks:write` instead. An external agent can
hold a task only through `work.start` ([Work records](#work-records)).

The catalog is filtered by the connection's signed permissions. Task read adds
`tasks.list` and `tasks.get`; task write adds `tasks.comment`, `tasks.create`,
`tasks.update`, `tasks.control`, `chains.configure` and `chains.update`. Agent read adds
`agents.list/get`; agent write adds `agents.create/update/archive`. Instance read
adds `instances.list/get/operations`, `bridges.list` and `providers.list`.
Instance control adds `instances.create/start/stop/reconfigure`, `chains.create`,
`fleet.apply` and `fleet.retry`; instance read adds `fleet.read` and `fleet.status`.
Chain messaging adds `chains.message`. Memory and project
read add `list/get`; their writes add `create/update/archive`. Issue read adds
`list/get`; issue write adds `create/update/delete/comment`. Artifact read adds
`artifacts.list/get/versions` and `artifacts.comments.list`; artifact write adds
`artifacts.create/update/delete` and `artifacts.comments.create/resolve`. Apps read
(`mcp:apps:read`) adds `apps.list`, `apps.get` and `apps.runs`; apps write
(`mcp:apps:write`) adds `apps.create`, `apps.update` and `apps.configure`
([Apps](#apps)). Neither implies the other. Skills read (`mcp:skills:read`)
adds `skills.list`, `skills.get` and `skills.usage`; skills write
(`mcp:skills:write`) adds `skills.install` ([Skills](#skills)).

The optional scopes are `mcp:<resource>:read` and `mcp:<resource>:write` for tasks,
agents, memories, projects, issues, artifacts, apps and skills. Runtime sessions use
`mcp:instances:read` and `mcp:instances:control`; runtime discovery belongs to the
read permission. Task placement configuration belongs to task write. Write does
not imply read. Approval authority and permission-mode escalation are excluded.

An OAuth authorization request names `mcp:chains` and any additional permissions
the connector requests. A request without a scope asks for every supported
permission, `mcp:chains` first; consent still decides what is granted.
OAuth request order is normalized, but unknown/duplicate scopes are rejected.
The consent page starts at "Read everything": every read permission the connector
requested and no write. The user can switch to read and write, or set Off, Read or
Write for each area ("Choose by area"), where Write also grants the area's read
permissions. Nothing is granted until the user allows it, and the page can select only
a subset of the request. A client that requests only the legacy scope cannot
receive broader rights: it must start a new authorization requesting them.
Settings → Devices → AI connections lists each connection's granted permissions
(the signed scope, returned as `scope` by `GET /api/v1/mcp/oauth/connections`).
To add permissions, disconnect there and reconnect the connector, then select
them on the consent page.

Each reconnect registers a new OAuth client and grant, and the old grant stays
live until it is revoked. Settings lists every live grant with its client name
and callback host (`redirect`), mode (hosted or device), `created_ms` and
`used_ms` (the last code or refresh exchange; 0 = never), and can revoke one
(`POST /disconnect {"grant"}`) or several at once (`{"grants":[...]}`, up to 64,
all or nothing). When the same user already has live grants whose client shares
the new one's redirect URI (one client family: claude.ai web, desktop and other
workspaces share it), the consent page lists them (`others` in
`GET /consent`) with an opt-in, off by default, to revoke them
(`revoke_others` in the consent body). The Hub revokes them only in the same
transaction as the new grant's first successful code exchange, re-checking the
match (same owner, same redirect, still live); a failed or abandoned reconnect
revokes nothing. Every revoked grant writes one row to `mcp_grant_revocations`
(`reason` user or superseded, `by_grant`, mode, client, redirect), identically
for hosted and device grants.

The signed order of the capabilities is append-only: `mcp:apps:read` and
`mcp:apps:write` come after `mcp:chains:message`, so every scope string signed
before them stays valid with exactly the rights it listed. Existing connections do
not gain the apps permissions; reconnect to request them. `mcp:skills:read` and
`mcp:skills:write` are appended after `mcp:topics:write` the same way.

Legacy consent uses version 1 and `heimdall-mcp-consent/v1`. Expanded consent uses
version 2 and a distinct `heimdall-mcp-consent/v2` signature domain, with the full
canonical selected scope string included in signed data and bound into the
grant, family and sealed credentials. Both browser and native device verifiers
check the same version/scope/domain rules. A version or permission change without
a new valid signature fails. OAuth requested permissions cap the signed subset.

Access/refresh responses report the actual selected scope. Refresh preserves it;
an explicit token-endpoint scope must match the existing credential after
canonicalization. Narrowing or broadening a family requires fresh consent rather
than silently changing that family's rights. Revocation and current-directory
checks remain in force. Device versus hosted decryption is an independent choice.

## Tools that cover several operations

These tools pick an operation by one argument. The operation names below are what the rest of
this document and the receipts use. Each call is authorized as its operation, so listing a tool
grants none of its others, and a client that still holds an earlier tool list can call the operation by its own name.

| Tool | Argument | Operations |
| --- | --- | --- |
| `instances.external` | `action` `attach`, `update`, `detach`, `get` | `instances.attach_external`, `instances.update_external`, `instances.detach_external`, `instances.get_external` |
| `instances.control` | `action` `start`, `stop` | `instances.start`, `instances.stop` |
| `artifacts.comment` | `action` `create`, `resolve` | `artifacts.comments.create`, `artifacts.comments.resolve` |
| `topics.update` | `action` `append`, `edit`, `pin` | `topics.append`, `topics.edit`, `topics.pin` |
| `records.archive` | `type` `agent`, `project`, `memory`; `id` | `agents.archive`, `projects.archive`, `memories.archive` |
| `records.delete` | `type` `issue`, `artifact`; `id` | `issues.delete`, `artifacts.delete` |
| `fleet.read` | `application_id` | `fleet.status` |

## Errors

A refused argument is JSON-RPC error `-32602` whose message names one offending
field of the tool and never repeats a value that was sent:

| Message | Meaning |
| --- | --- |
| `unknown_tool` | no such tool |
| `invalid_arguments: <field> is required` | the field is missing |
| `invalid_arguments: <field> is invalid` | wrong type, format, size or enum value |
| `invalid_arguments: <field> is not accepted` | this tool, action or combination does not take the field |
| `invalid_arguments: unknown field; see the tool's inputSchema` | the key is no field of any tool; it is not repeated |

A few messages name the alternatives instead, such as
`invalid_arguments: max_parallel or review_reserve is required` or
`invalid_arguments: at least one field to change is required`. When several fields
are wrong, any one of them is named.

Checks that need stored records return a tool result with `isError` and a fixed code.
Invalid or foreign cursors and some native rules use the same
`invalid_arguments: …` text there. A native rule without a field of its own returns
bare `invalid_arguments`. `brief_incomplete` means a published or to-be-published task lacks a
usable goal or acceptance. `memory_not_editable` means the memory is archived or
rejected. A conflict names its reason when the Hub has a code for it:

| Code | Meaning |
| --- | --- |
| `conflict: task_leased (title, reviewers)` | a worker holds the task; the listed arguments cannot change until the lease ends |
| `conflict: task_draft` | draft tasks take no comments |
| `conflict: chain_draft` | the chain is a draft: publish it first, or close it with cancel or archive |
| `conflict: chain_inactive` | the chain is not active |
| `conflict: already_published` | the task or chain is already published |
| `conflict: invalid_transition` | the chain cannot go to that status from its current one |
| `conflict: dependency_cycle` | `depends_on` would make the task wait for itself |
| `conflict: work_already_started`, `conflict: output_already_consumed` | dependent work already began |
| `conflict: task_terminal`, `conflict: task_not_terminal` | the task is done or cancelled, or is not |
| `conflict: task_not_blocked`, `conflict: task_held` | `answer` needs a blocked task that is not held |
| `conflict: workflow_task_managed` | use the workflow run's controls |
| `conflict` | any other native refusal; read again |

Two codes are followed by what to check, as fixed text per tool:

- `not_found: check <arguments> with <tools>` names the argument that has no record
  you own, or the candidates when a native rule does not say which, and the tools
  whose results hold valid values. A missing record and one of another owner get the same
  text. Example: `not_found: check reviewers with agents.list`.
- `revision_conflict: read <tool> again and review what changed, then send its
  revision as expected_revision` (`configuration_revision` for `chains.configure` and
  `chains.update`). The current revision is never in the error, so a stale edit
  cannot be repeated without a read.

A tool named there can need a permission the connection lacks. The `error_code` of
`instances.operations` stays a bare code.

`idempotency_conflict` (same
`request_id`, other arguments), `work_changed`, `chain_incomplete` and
`fleet_runtime_managed` stay separate codes. Native messages, titles and ids are
never forwarded.

### When a device cannot decrypt

A device-mode call that no bridge or browser answered says what happened, as
`<code>: <reason>; <next step>` in fixed words (REQ-NMU-5/6):

| Code | Meaning |
| --- | --- |
| `device_timeout` | a bridge (or a registered browser) was asked and did not answer before the job's signed deadline; retry |
| `bridge_refused:<reason>` | the bridge sent a signed refusal; `<reason>` is one of `vault_locked`, `epoch_floor`, `resource_address`, `not_verified`, `transform_failed`, `deadline_passed`, and the text says what to do |
| `no_eligible_device` | no unlocked bridge or browser of the owner could take the job |
| `owner_job_limit` | the owner already has the most device jobs open at once (8); retry in a few seconds |
| `hub_busy` | every device job slot on the hub is in use; retry in a few seconds |
| `decryption_unavailable: <hint>` | the cloud bridge's status, for example "your cloud bridge is starting; retry in a few seconds" or "your cloud bridge needs an update before it can do this" |

A bridge refusal reaches the hub as a small `mcp_transform_refused` frame with the
job's request id, generation, digest and deadline, the bridge's device id, one word
from the list above and the bridge's signature over those fields and the hub's own
copy of the job, under the domain `heimdall-mcp-worker-refused/v1` (never a result).
The hub takes it only from the live connection of the bridge the job was sent to and
only if that bridge's key in the job's device list signed it; any other word is
dropped. It ends the wait at once. Without a refusal (an older bridge, or one whose
identity cannot sign) the call ends as `device_timeout`. Bare `decryption_unavailable`
remains for a result that does not check out and for the rare cases where nothing
more is known (the bridge list or device list could not be read).

`bridges.list` needs a device only for each bridge's `label`. If that fails, it still
answers with the hub-public fields (`bridge_id`, `status`, `version`, `machine_os`,
`machine_arch`, `plan_disabled`, `enrollment_pending`, `eligible`, `created_at`,
`last_seen_at`), leaves out a sealed label with `label_sealed: true`, and adds a
`warning` that names the device error.

## Artifact content and task results

Artifact tools use native artifact records and stable `artifact://art_…` links.
`artifacts.create` accepts `name`, optional `description`, `content` and an exact
`content_type`: `text/plain`, `text/markdown` or `application/json`. Text must be
valid UTF-8 without NUL bytes; JSON creation additionally requires one complete
JSON value. Name is limited to 500 bytes, description to 20,000 bytes, and content
to 65,536 bytes. All three prose fields are sealed under the verified current
vault epoch. The native record's `size_bytes` describes stored bytes, including
encryption overhead; it is not a plaintext size promise.

The artifact content limit itself is **15 MB, meaning exactly 15 MiB =
15,728,640 bytes of decoded content** (raw file bytes or UTF-8 text, before
encryption) for every channel: `POST /api/v1/artifacts`, agent-action
`artifacts/create`, `ham-ctl artifact create` and web UI uploads. A vault-sealed
value is checked against the armored size of a 15 MiB plaintext, and HTTP
request framing (base64 inside JSON, multipart, metadata) is bounded separately,
so encryption or transport overhead never shrinks or stretches the 15 MiB. The
MCP 65,536-byte inline `content` window and 128 KiB stored read window are
narrower transport bounds of this connector, not a different artifact limit;
create larger text or other binary artifacts with `ham-ctl artifact create --file`.

### HTML bundles through `artifacts.create`

`artifacts.create` also accepts a static site as `entry` + `files` instead of
`content`/`content_type` (the two forms are exclusive):

```json
{"request_id":"site-1","name":"Report site","entry":"index.html",
 "files":{"index.html":{"text":"<!doctype html>..."},
          "styles.css":{"text":"body {...}"},
          "logo.png":{"base64":"iVBORw0KGgo...","type":"image/png"}}}
```

Each member has exactly one of `text` (UTF-8) or `base64` (standard alphabet,
padded, no whitespace) and an optional `type` that must match its extension. The
path grammar, extension allowlist, reserved manifest name, nested-archive and
file/directory rules are those of `docs/html-bundle-artifacts.md`, shared through
`src/lib/html_bundle`. Budget: at most 999 files and **15 MiB = 15,728,640 decoded
bytes** for the packed archive. Any rejection returns `invalid_bundle: <reason>`
and stores nothing.

Flow and trust boundary (the existing relay, explicitly authorized for this
connector): the tool input reaches the Hub in plaintext as for every MCP write;
the Hub validates and packs the existing manifest + stored-ZIP format
(deterministic bytes) and sends the archive as `content_base64` in the normal
signed `seal_resource` job to the approved unlocked device (browser worker or
bridge) or, with hosted consent, the hosted keyring. The sealer re-validates the
archive and seals the exact bytes with the current vault epoch; the Hub stores a
normal `kind: html-bundle`, `application/zip`, `vault:v2:` artifact, so every
authorized device lists, decrypts, previews and downloads it with the existing
viewer and vault keys after the uploader disconnects. The bundle receipt digest
(v2) binds `entry` plus the key-sorted `files`; text digests keep v1.

Complete download: `artifacts.get` with `include_content: true` on a
`kind: html-bundle` artifact returns `content_base64`, the exact stored archive
bytes as canonical standard base64 (never `content`). The Hub relays the stored
`vault:v2:` token in a normal `read` job; the decrypting device (browser worker or
bridge) or hosted keyring opens it, checks the ZIP signature and the 15 MiB budget,
and returns base64; the Hub checks the shape and that no complete `vault:v2:` token leaks
(readable text may mention the bare prefix).
Decode it to get the same `.zip` that ham-ctl or the UI viewer downloads. Text
artifacts keep `content` (64 KiB inline / 128 KiB stored); other binaries still
report `content_error: unsupported_content_type`; a bundle not stored as vault
ciphertext reports `content_not_encrypted`.

Transport bounds, bundles only (every other tool and job keeps its old bound):

| Hop | Bundle bound | Everything else |
| --- | --- | --- |
| MCP request body | 48 MiB, only `tools/call artifacts.create` with a `files` object. Pre-admission cost: a body over 512 KiB is first screened without parsing (it must contain `"tools/call"`, `"artifacts.create"` and `"files"`, else `-32602 request_too_large`); a body that passes is parsed in full (up to 48 MiB) before scope and `request_begin` admission, then method, tool name and `arguments.files` object are rechecked on the tree | 512 KiB |
| Hub bundle concurrency (`MCP_BUNDLE_MAX_CONCURRENT`) | 2 bundle operations Hub-wide (bundle `artifacts.create`, bundle `artifacts.get` download); a third gets the tool error `busy: html-bundle capacity is exhausted…`, retry with the same `request_id`. A create holds its slot from before packing through the hosted seal or device relay and the store; a download holds it from after the read through the relay and response build, so hosted seals are bounded too | not counted (text artifacts and other tools only use the 64-slot / 4-per-grant request registry) |
| Device job deadline (`vault.control_job_deadline_max_ms`, TS `mcpJobDeadlineMaxMs`) | Hub signs bundle jobs with up to 19 s (never past 24 s into the 30 s request, leaving time to write the response); devices accept up to 20 s for `seal_resource artifacts.create` / `read artifacts.get` | 4 s signed, 5 s accepted |
| Control job payload / reply (`vault.control_job_payload_max`, `control_reply_max`, `control_data_payload_max`) | `base64(15 MiB) + 1 MiB` = 22,020,096 B for `seal_resource artifacts.create` and `read artifacts.get` with one `content_base64` record | 4 MiB |
| Worker broker job / browser worker POST / bridge result frame | payload bound + 1 MiB | (same formula, 4 MiB + 1 MiB) |
| Hub -> bridge `mcp_transform` command (`mcp_bridge_command_max`) | payload bound + 2 MiB | 1 MiB |
| Bridge dispatcher (`BRIDGE_DISPATCH_MCP_LARGE_BYTES_LIMIT`) | one large-MCP lane: a single job up to payload bound + 2 MiB queued/running and a single result frame in the outbox, outside the 4 MiB owned / 8 MiB outbox budgets; a second concurrent large job is refused `busy` (`mcp_large`) | 1 MiB command, 4 MiB owned, 8 MiB outbox |
| Bridge `mcp_transform` handler | same lane limit, then `control_job_verify` per operation/tool | |
| WS chunk reassembly (both directions, `BRIDGE_WS_MAX_REASSEMBLY_BYTES`, `ws.CHUNK_MAX_*`) | 32 MiB message / 8192 chunks / 32 MiB buffered per connection (a ~24 MiB bundle job is ~4200 hub->bridge chunks of 6000 B) | per-command caps above apply after reassembly |

Relay deadlines: ordinary jobs keep the 4 s signed / 5 s accepted window. After the
bridges have failed, the Hub keeps that window open for a browser only while one of
the owner's devices holds a live browser worker registration (checked on every poll);
with none, the read fails at once instead of waiting out the window. Bundle
jobs (a `seal_resource` carrying `content_base64`, or a `read` returning one bundle
record) are signed with up to 19 s, bounded by the 24 s mark of the 30 s MCP request,
and the Hub waits for the bridge or the unlocked browser until that deadline. At
15 MiB that needs roughly 2 x 21 MiB of transfer plus validation and sealing inside
the window (about 20 Mbit/s each way); a slower Hub<->device link still times out
with `decryption_unavailable` (retry with the same `request_id`; smaller bundles
fit). The 64-slot broker (8 open jobs per owner) and request registry (8 in-flight
calls per token) bound this, and at
most 2 bundle operations run Hub-wide. Peak Hub memory per bundle request is a small multiple of
the ~21 MiB base64 (request body, parsed JSON, packed archive, job, reply; roughly
150 MiB), so the bundle bound caps it at about 300 MiB plus parse-only cost of
bodies that are refused after parsing.

Optional owned `project_id`, `chain_id`, `task_id`, `agent_id` and
`agent_instance_id` establish native associations. Native consistency checks
apply to task/chain and instance/agent/project combinations. When only a task is
provided, its chain is derived inside the same write transaction. These are
associations, not proof that an agent executed or completed a task.

`artifacts.list` returns metadata without content. It supports these association
filters and owner/filter-bound `created_at` + `artifact_id` keyset cursors, with
the usual default 50 / maximum 100 records and a 1 MiB page budget. A filter must
refer to an owned target. `artifacts.get` opens bounded content by default;
`include_content: false` reads metadata and revision only. Content is a string,
including for JSON documents; arbitrary nested business objects are not opened.

Native artifacts produced outside MCP use the same vault text format and can be
retrieved by an external client with artifact-read consent. After a task finishes,
call `artifacts.list` with its `task_id`, then `artifacts.get` with a returned
`artifact_id`. Preserve the returned `link` for the user. Task-read and
artifact-read permissions are independent; knowing a task or artifact ID grants
no access by itself.

Content reads copy at most 128 KiB of stored text out of SQLite and open at most
64 KiB of UTF-8 plaintext. Unsupported MIME types (including HTML and binary),
oversized stored content, and missing external blob content return metadata with
`content_error`: `unsupported_content_type`, `content_too_large`, or
`content_unavailable`. Legacy MIME parameters such as `charset=utf-8` are
recognized. Invalid UTF-8, NUL, oversized decrypted content, or a locked/unavailable
epoch fail the content transform closed; retry with `include_content: false` to
read metadata. Legacy names/descriptions above 48 KiB or excessive other metadata
return `result_too_large`. No blob path is followed or exposed. Metadata update
and deletion do not load stored content, even for a large native binary.

Older native uploads with empty MIME fields retain their explicit `markdown`,
`text`, or `json` kind declaration; MCP normalizes those to the corresponding
supported text MIME. It never infers content type from an encrypted name or
filesystem path. Agent uploads automatically inherit the authenticated instance's
current task, chain and actor bindings; caller-provided task/actor overrides do
not replace that native attribution.

`artifacts.update` has two modes that cannot be combined (REQ-ART-P5).

- **Rename**: `name` and/or `description` with `expected_revision`, preserving
  native metadata-update semantics. An explicitly empty description clears it
  through an encrypted empty string.
- **New version**: `content` + `base_version` (the `current_version` from
  `artifacts.get` or `artifacts.versions`) and an optional `change_summary`. It
  appends version `base_version + 1` through the native versioning service
  (REQ-ART-V2) and keeps every earlier version; a stale base answers
  `version_conflict: current_version is N; …`, naming only the number. The new
  version keeps the artifact's own text type (`text/plain`, `text/markdown`,
  `application/json`, checked and JSON-parsed on the plaintext before sealing,
  64 KiB). `html-bundle` artifacts are refused: edit them with
  `ham-ctl artifact patch`. `content` and `change_summary` are sealed; the
  result adds `version`. Targeted `artifacts.patch` is not offered over MCP yet.

Association changes and rollback are unavailable. The opaque `revision` binds
native metadata, associations, stored length and `current_version`. Rename and
delete require `expected_revision` from a read or preceding mutation;
same-timestamp metadata changes still conflict.

`artifacts.versions` lists version metadata newest first (`version_no`, size,
type, author, `rollback_of`, `created_at` and the opened `change_summary`), never
content; `next_cursor` is the next older version bound (default 20, max 100).

Comment threads (REQ-ART-C1..C4) are hub-blind like the REST API: bodies and the
anchor quote fields `text_quote` / `prefix` / `suffix` are sealed; ids, versions,
status, `anchor_kind`, the plaintext `anchor` structure (`line_start`,
`line_end`, `page_path`, `selector`, `bbox`, `timestamp_ms`, `viewport_width`)
and `mentions` routing ids stay plaintext.

| Tool | Scope | Sealed | Notes |
|---|---|---|---|
| `artifacts.comments.list` | artifact read | opens `text_quote`, `prefix`, `suffix`, comment `body` | `status` (`open`/`resolved`), `version` (thread's version), `limit` ≤ 100; records kind `artifact_thread` with nested `comments` |
| `artifacts.comments.create` | artifact write | `body`, `text_quote`, `prefix`, `suffix` (`seal_resource`) | no `thread_id`: opens a thread (`anchor_kind` required with any anchor field); with `thread_id`: a reply, no anchor fields. `mentions` (≤ 32): `inst_…`, `agt_…` or `instance:`/`agent:`/`user:<id>`; running mentioned instances get one wake after commit. Returns `thread_id`, `comment_id` |
| `artifacts.comments.resolve` | artifact write | nothing (no device job) | `resolved_in_version` (default current) or `reopen: true` |

Neither versions nor comment writes need `expected_revision`; comment writes do
not change the artifact `revision`.

`artifacts.delete` permanently deletes the native row. It is not an archive or
soft delete; existing links subsequently become unavailable. Legacy tombstones
are hidden. Every write requires a stable `request_id`. The native change and
metadata-only receipt commit together after final live-grant/account/epoch checks.
Identical retries return the original result even after deletion; changed payloads
conflict. Receipt replay does not re-seal content or recreate a deleted artifact.
The mutation result includes `resource_id`, `revision`, `state` and `link`.

This increment accepts no filesystem paths, filenames to read, remote fetch URLs,
base64/binary uploads other than `files` members of an HTML bundle, arbitrary metadata, origin fields or owner/actor overrides.
An artifact's text is returned as data; MCP neither executes nor renders it.

## Agent definitions and target discovery

Agent tools address durable `agent_id` values; instance tools address
`agent_instance_id`. Definition create/update/archive never creates, starts,
stops or moves a runtime session. Archive preserves historic references and
leaves existing sessions running under native rules.

Agent writes require stable `request_id` values; update/archive additionally
require `expected_revision` from `agents.get` or the list summary. Revisions
cover the full native definition and support rows, including same-timestamp
native edits. The native write and public metadata-only retry receipt share
one live-grant transaction. COMMIT consumes that transaction on either outcome.
Native template availability and all support-bridge ownership checks apply.

`name`, `slug` and `instructions` are current-epoch encrypted. Names/slugs are
bounded to 500 bytes; instructions to 64 KiB. An explicit empty instruction
string clears it through an encrypted empty value. Lists omit instructions;
encrypted slugs are labels, so use `agent_id` for identity and deduplication.
The transport envelope permits 512 KiB to cover worst-case JSON escaping;
individual tool field limits still apply.
get returns typed instructions and up to 100 support rows. Oversized legacy
instructions return `instructions_error` while metadata/revision remain readable.
Support replacements contain explicit owned bridge IDs, enablement, priority
0–100 and maximum instances 0–64 (zero keeps native unlimited semantics).

New definitions retain the native `yolo` default unless `ask` is selected.
An explicit definition update may tighten `yolo` to `ask`; weakening an existing
`ask` definition returns `permission_escalation_not_allowed`. Omitted mode stays
unchanged. Runtime moves remain a separate capability and preserve permission mode.

All lists default to 50 records, cap at 100, and return `records_kind`, `records`
and optional `next_cursor`. Agent state and instance agent/bridge/runtime-state
filters apply before stable owner/filter-bound keyset paging. Cursors are seek
positions, not authorization credentials; owner and resource checks still apply.

`providers.list` requires an owned `bridge_id` and optionally an owned
`agent_id`. It exposes exact provider-profile identities, effective observed or
fallback models, model provenance/status and configuration-eligibility flags.
Flags account for native profile validation, provider/model state and detection,
agent archival/support, and bridge status/enrollment/plan state. They are a
snapshot, not a capacity reservation: task/launch writes recheck current rules.
No alternate bridge/profile is silently substituted.

Profiles page with the ordinary `limit`/`cursor`. Each profile's models page
independently with `model_limit` (default 50, max 100). To continue, select the
returned `provider_profile` and pass its `models_next_cursor` as `model_cursor`;
model cursors bind owner, bridge, agent and profile. Do not combine model and
profile cursors. An unknown exact profile returns
`not_found: check provider_profile with providers.list`.

Public projections omit tokens/hashes, environment, executable arguments and
paths, transcripts, launch epochs and raw diagnostic errors. Provider labels and
model labels use typed decryption in both browser and native workers. Native
provider-view strings are copied before those views are freed.

## Runtime lifecycle and moves

`instances.create` requires a durable owned `agent_id`, an existing active owned
`chain_id`, and the full destination: `bridge_id`, `project_id` (explicitly empty
to clear), `provider`, `provider_profile` and `model`. It creates a worker member
in that chain, without replacing its coordinator. The new instance and its
conversation reuse the definition's sealed name as their label; ciphertext is
never corrupted by appending a plaintext counter. Creation inherits the native
agent permission mode. Runtime tools accept no permission override, environment,
credentials, shell commands, message text or force-stop flag.

All four writes require a stable `request_id` of at most 128 bytes and an opaque
`expected_revision`: use the definition's `revision` from `agents.get` for create,
and the runtime `revision` from `instances.get` for other actions. Runtime
revisions cover configuration, launch/run generation, effective permission mode,
runtime/startup state, user-stop flag and current task binding. Ordinary heartbeat
timestamps do not invalidate them. This revision differs from the native numeric
`configuration_revision`, which the move adapter supplies internally.

For these individual instance lifecycle tools, an active task lease or task binding returns `active_task_lease`. Explicitly hold
the task and wait for its native checkpoint/lease handoff before controlling its
runtime. Lifecycle writes do not silently release or transfer active task work.
The prepared lifecycle intent and lease check share a transaction. Both automatic
matching and the engine's final grant check exclude prepared/ambiguous intents and active
native moves, while counting their instance toward capacity. An indexed pending
intent lookup avoids scanning completed receipt history. No alternate machine,
profile or model is substituted when the requested target is unavailable.

The adapter commits a durable intent before sending any runtime command, and
never holds a database transaction across a network preflight or send. Create
preparation, conversation/membership and receipt commit atomically; rollback also
cancels its launch reservation. Delegated authorization, runtime revision and
lease checks run again at native acceptance, after remote move preflight. A
cancellation or revoked credential observed there prevents dispatch. Cancellation
after dispatch does not undo an accepted operation.

Responses contain only operation/resource IDs, opaque revision, safe phase/error
codes and status. Acceptance or a sent command is not proof of a ready runtime.
Poll `instances.operations` with `operation_tool` (one of the four write tools)
and the original `request_id`; this requires instance read permission. Reads and
identical write retries observe progress and never resend commands. Receipts bind
the owner, connection grant and tool; changed arguments with the same request ID
return `idempotency_conflict`, before checking an old revision. Revoked credentials
cannot replay receipts, and a new connection cannot read the old grant's history.

Create/start complete only after the expected native run is ready; stop completes
only after the corresponding run reports stopped. Native moves expose their real
`prepared`, `stopping`, `source_stopped`, `launching`, `ready`, `failed` and
`recovery_required` phases. Source stop acknowledgement or native offline-source
fencing must precede destination launch. Moves preserve instance/conversation/
chain identity and the existing permission override. Their native operation ID
and `operation_revision` are public, but command IDs, launch assertions, private
paths, labels and raw failure messages are omitted.

For a move in `recovery_required`, intentionally call `instances.reconfigure`
with a **new** `request_id`, the original destination, `retry_request_id` pointing
to the earlier move request, and `expected_operation_revision` from polling.
Also refresh the instance revision. Native retry continues the same move and
launch epoch; replaying this retry request cannot create another runtime. It does
not create a second move or silently change its destination.

Ambiguous create/start/stop failures are reported as `repair_required`; they are
excluded from new task grants and are not automatically resent. A process interruption or failed progress write can
leave `dispatch_unconfirmed`/`progress_unconfirmed`: the prepared intent remains
excluded from new task grants until native/operator recovery reconciles it.
Polling does not clear this guard or infer that a command was sent. A missing
runtime confirmation after three minutes also requires repair. This conservative
path favors avoiding duplicate launches over automatic crash recovery. The tools
do not claim exactly-once physical execution across process/network failures.

Repository integration uses synthetic bridge transports to verify lifecycle,
cross-provider moves, command ordering, recovery, lease isolation and revocation.
Physical cross-machine execution remains the separate acceptance task.

### Shared bridge Fleet policy

Home Fleet and the delegated Fleet tools use the same owner-scoped bridge policy
and durable Apply service. Defaults and overrides keyed by durable `agent_id`
apply across task chains on that bridge. Placement, staffing and review gates
remain chain/task controls. See [Fleet contracts](fleet-management.md) for REST,
CLI, states, errors and scope exclusions.

| Tool | Scope | Arguments |
| --- | --- | --- |
| `fleet.read` | `mcp:instances:read` | `bridge_id` |
| `fleet.apply` | `mcp:instances:control` | `bridge_id`, `request_id`, numeric `expected_revision`, `default_runtime`, complete `overrides` |
| `fleet.status` | `mcp:instances:read` | `bridge_id`, `application_id` |
| `fleet.retry` | `mcp:instances:control` | `bridge_id`, `application_id` |

Read returns one complete settings snapshot. Fleet's numeric settings revision
is distinct from opaque instance/task revisions. Runtime objects contain
`provider`, optional `provider_profile` and `model`; each override contains
`agent_id` and `runtime`. Empty `overrides` removes all overrides. Unknown fields
are rejected. Reuse the identical request ID and complete draft after an
ambiguous Apply response; changed arguments conflict. Retry continues the
original application/native keys and skips successful targets.

Explicit launch retry can use fresh command/message IDs while preserving native
operation/epoch, runtime generation, claim/worktree and review gates. Redelivery
of the same accepted command is byte-frozen. An acknowledged source stop is
never repeated by a destination launch retry.

Fleet Apply is explicitly authorized to restart eligible **active-task holders**
with `mcp:instances:control`; it preserves claim, context/worktree and review
gates. It does not require a task hold or another capability. It only targets
changed running task coordinators/workers/reviewers on the selected bridge;
stopped instances, bots/actions and plain conversations stay outside fan-out.
Read-only preview is a REST UI seam, not an additional MCP tool.

`settings_saved` and runtime `ready` are separate outcomes. A 202/accepted result
can still be restarting or partially failed; observe `fleet.status`. Live grant,
scope, owner/directory binding and cancellation checks fence every new native
acceptance, including after remote preflight and on recovery. A cancellation
after settings commit keeps that policy and prevents new target work. Already
accepted native work continues its existing lifecycle; revocation does not undo
the settings commit. Recovery stores public grant bindings, never raw tokens.

## Apps

Apps & Scripts ([apps-api.md](apps-api.md)) are readable with `mcp:apps:read` and
writable with `mcp:apps:write`. Every call goes through the apps service as the
owner, so `app_authorize` decides access exactly as for the owner's own HTTP calls:
another owner's app or run answers like a missing one. Grants (which machines may run
an app), secret values, volume deletion and app deletion stay owner-only in the
Heimdall UI; no MCP tool reaches them.

| Tool | Arguments | Returns |
| --- | --- | --- |
| `apps.list` | `project_id?` | `{apps, count}`: each app with slug, state, publish rule, newest version, `checked_at`/`check_error` and both environments (`prod`, `dev`) with status, `update_available`, `url`, newest run, role bindings and `granted_on` |
| `apps.get` | `app_id` | `{app}`: as in the list, plus up to 20 `versions` newest first (`versions_truncated` when there are more), and per environment `grants` (`bridge_id`, `granted_at`, `state`: `granted` or the code a bridge would refuse with now), `secrets`, `secrets_missing` and `package_known` |
| `apps.runs` | `app_id` + `env`, `limit?` (default 50, max 200); or `run_id` alone | `{app_id, env, env_id, runs, count}` newest first; or `{run}` with its `processes` and the bridge of each |
| `apps.create` | `request_id`, `project_id`, `name`, `description?`, `manifest_path`, `release: {kind: branch\|tag, ref}` | `{app_id, slug, revision, status, changed}` |
| `apps.update` | `request_id`, `app_id`, `expected_revision`, and at least one of `name`, `description`, `release` | `{app_id, slug, revision, status, changed, regrant_required?}` |
| `apps.configure` | `request_id`, `app_id`, `env` (`prod`\|`dev`), `action`: `bind` (`role`, `bridge_id`), `unbind` (`role`) or `check` | bind/unbind: `{app_id, env, env_id, action, role, bridge_id?, status, changed}`; check: also `found`, `version_id` (prod), `commit` or `reason` |
| `apps.control` | `request_id`, `app_id`, `env`, `action`: `start`/`restart` (`version?` prod, `commit?` dev), `stop`, `rollback` (prod, `version?`), `run_script` (`script`, `inputs?`, `version?`\|`commit?`) or `stop_run` (`run_id`) | `{app_id, env, env_id, action, status, changed, run?, note?}` |

Secret status is what `list_secrets` shows: `name`, `set`, `version`, the reference
source (`from`) and `changed_at`, never a value or ciphertext. `secrets_missing`
lists the names the environment's known package (its processes and scripts)
declares that have no value; it is empty when `package_known` is false. `apps.get`
asks each bound or granted bridge for its grant state, as the Apps page does.
Stored script inputs never hold a secret.

An app's name and description may be vault-sealed. They are opened like project
names, through the device or hosted read relay: only `app` records with `app_id`,
`name`, `description` (or `name_error`/`description_error` = `field_too_large` past
48 KiB) are relayed, and the Hub merges the opened text into the reply. A reply that
cannot be opened is `decryption_unavailable`; a sealed value is never returned.
`apps.runs`, and `apps.list` with no apps, relay nothing and need no decrypting party.

### App writes

`apps.create` records an app and its `prod` and `dev` environments in one of the
owner's projects. The manifest `.ninjy/apps/<slug>.json` must already be committed:
`manifest_path` names it and gives the slug, and the Hub learns its contents later
from a granted bridge. `release` is the prod publish rule, a branch or a tag pattern.
A new app runs nowhere until the owner grants machines in the UI.

`apps.update` changes `name`, `description` or `release`; omitted fields stay and the
manifest path cannot change. `expected_revision` is the `revision` of `apps.get`,
`apps.list` or the last write (a hash of the stored settings); a stale one returns
`revision_conflict: read apps.get again ...`. A new release rule takes effect with the
next check, and the owner must grant machines again because a grant names the rule:
the result then says `regrant_required: true`. The same rule again is a `noop`.

`name` (1-120 bytes) and `description` (at most 4000 bytes) are sealed before the apps
service sees them, as for projects: the Hub relays only those two fields to the
device or hosted party as a `seal_resource` job for `apps.create`/`apps.update`
(`vault.CONTROL_SEAL_APP`), checks that each sealed value is an envelope of the
grant's vault and epoch, and stores the ciphertext. Results carry ids and codes,
never the name or description.

`apps.configure` acts on one environment:

- `bind` places `role` on one of the owner's bridges (`bridge_id`), counting from the
  next start. Another owner's or a missing bridge returns
  `not_found: check bridge_id with bridges.list`. Once the environment's package is
  known, the role must be one the manifest declares for a process or script, else
  `role_unknown: ...`; before that any manifest identifier is accepted. Binding an
  unchanged role is a `noop`. Binding never grants.
- `unbind` removes the binding of `role`; a role that is not bound is a `noop`.
- `check` looks for a new version now through a bound or granted bridge, as the
  Apps page's Check does. No transaction stays open while the bridge is asked. A
  look that fails is a result, `found: false` with a `reason` code (`grant_missing`,
  `bridge_offline`, `rule_changed`, ...), never the bridge's message.

All three take a `request_id` (up to 128 bytes): the receipt is stored with the
change, and the same `request_id` with the same arguments returns the stored result
(`apps.create` adds `replayed: true`) without sealing again; changed arguments return
`idempotency_conflict`. A refusal of the apps service is a fixed code
(`app_exists`, `app_delete_pending`, `invalid_arguments`, `not_found: ...`), never its
message.

### App control

`apps.control` runs or stops one environment through the same service calls as the
Apps page, as the owner, with the AI connection recorded as the one that acted:

| `action` | Service call | Notes |
| --- | --- | --- |
| `start` | `run_app` | prod: the newest published version, or `version`; dev: the newest commit of the publish rule, or `commit`. Starting what already runs returns `status: noop` with that run |
| `restart` | `run_app` (replace) | runs anew; the old run stops in the same step |
| `stop` | `stop_app` | stops the app; scripts go on. Already stopped is `noop`; `run` is the newest app run |
| `rollback` | `rollback` | prod only: `version`, or the one before the version that ran last (`no_previous_version`) |
| `run_script` | `run_script` | `script` with `inputs`, a JSON object of plain values; the running app's version unless `version`/`commit` is given |
| `stop_run` | `stop_run` | one run of this app and environment (`run_id` from `apps.runs`); another one reads as missing; an ended run is `noop` |

`version` is a published version number and runs only in prod; `commit` is a full
commit id and runs only in dev. `run` is the run as `apps.runs` shows it. `note` is a
reason code (such as `bridge_offline`) when the newest version could not be looked up
and the newest known one is used instead.

**Plain inputs only.** MCP cannot seal a file or a secret for a script, so
`run_script` refuses, before anything is recorded, a script whose manifest declares a
`file` or `secret` input that is required or named in `inputs`:
`inputs_need_ui: this script takes a file or secret input; run it from the Heimdall
UI or ham-ctl`. Inputs that do not match the script's definitions return
`inputs_invalid: ...` without naming a value. Stored inputs therefore never hold a
secret.

**Missing secrets.** A start refused because the package declares secrets that have
no value returns
`secret_missing: set these secrets in the Heimdall UI (app Settings), then start again: API_KEY, DB_URL`:
the names of the caller's own app's missing secrets, never a value. Ask the owner to
set them; no MCP tool sets secret values. Other refusals pass through as their codes
(`already_running`, `app_archived`, `no_processes`, `no_machine`, `app_volume_in_use`,
`bridge_offline`, `vault_locked`, `not_found: check app_id, env, version and run_id
with apps.get and apps.runs`), never the service's message.

**Attribution (REQ-MCPAPP-6).** Runs started or stopped through MCP, and the
environment's desired state, record the actor `{kind: "mcp", id: <grant id>}` in
`started_by`, `stopped_by` and `desired_changed_by` (`App_Actor_Kind.Mcp`; the kind is
plain text in the existing columns, so no migration). The Apps page shows "by an AI
connection"; `apps.runs` and the HTTP API return the actor as stored. The same
principal without an AI connection (`Internal_User` with no grant) is still recorded
as `internal`.

**Idempotency.** A start may ask a bridge for the newest version, so the action runs
with no transaction open and its receipt is stored afterwards. One `apps.control` runs
at a time on the Hub; a call that arrives meanwhile returns `busy: ... retry with the
same request_id`. The same `request_id` with the same arguments returns the stored
result; changed arguments return `idempotency_conflict`. A refusal stores no receipt,
so retrying after fixing its cause (for example setting a secret) works with the same
`request_id`.

### Experiment and refusals

Every apps tool first checks the owner's `apps` experiment. When it is off the tool
returns the fixed code `apps_experiment_disabled`, without echoing any argument.
A missing or foreign record returns `not_found: check <arguments> with <tools>`
(`project_id` with `projects.list`, `app_id` with `apps.list`, `app_id, env and
run_id` with `apps.list and apps.runs`, `app_id and bridge_id` with `apps.list and
bridges.list` for `apps.configure`, or `app_id, env, version and run_id` with
`apps.get and apps.runs` for `apps.control`).

## Skills

The skill catalog tools are described with the catalog in
[reference/skills-catalog.md](reference/skills-catalog.md) "MCP". In short:
`skills.list`, `skills.get` and `skills.usage` need `mcp:skills:read`;
`skills.install` needs `mcp:skills:write`. Replies are built on the Hub as the
owner; only a skill's sealed title, description and body travel through the
read relay (as `skill` records keyed by slug) and are merged back fail-closed.
Usage and installs carry no sealed text, so they need no decrypting party.
Built-in and memory skills answer `skill_read_only` to `skills.install`.

## Memories, projects and issues

Resource writes require a stable `request_id` (up to 128 bytes); edits, archives,
issue deletion and issue comments also require `expected_revision` from the
resource's `get`. Revisions cover complete native records, project path
associations, and native issue comment/vote counts. Same-timestamp native edits
therefore conflict. Omitted fields remain unchanged; an empty description or
evidence is sealed as an explicit clear. Unsupported fields, arbitrary metadata,
owner/author overrides and noncanonical enum values are rejected.

The live grant, account/directory, native mutations and metadata-only receipt
share the same SQLite transaction. Plaintext prose is never stored in retry
receipts. Receipts are checked before encryption and current-record lookups:
an identical issue-delete or comment retry remains replayable after deletion.
A changed payload with the same key conflicts. Memory attention projection runs
only after the outer commit; failed commits discard it. Native issue-comment
parent updates are checked so a failure rolls back the child and receipt too.

Memory creation always uses native `pending` status and its default 24-hour
expiry unless an explicit expiry is supplied. There is no approval/rejection
tool or writable status field. Updating an owned pending/active memory follows
native policy and preserves that status; editing active knowledge requires the
explicit signed memory-write permission. System memories may be read and carry
`read_only: true`; every mutation of them is refused. Archives retain rows and
references, and archived/rejected memories retain native edit restrictions.

All four target dimensions are available as `agent_ids`, `project_ids`,
`bridge_ids` and `template_ids` (native template IDs use `tmpl_`). Each list has
at most 100 unique, validated available/owned IDs. An empty list means broad
applicability in that dimension; nonempty dimensions are ANDed. List filters
preserve the native global-or-matching semantics. Title/description/body/evidence
are encrypted under the verified current epoch, with a 64-KiB body limit and
20-KiB description/evidence limits. Lists omit bodies/evidence; get returns them.

Project names/descriptions are encrypted. Slugs, repository URLs, VCS kind and
paths retain their native operational representation; legacy encrypted slugs
are opened as typed labels. An omitted create slug follows the native default for
a sealed name: the last `default_path` segment in lower case with dashes (`project`
when nothing is left), then `-2`, `-3` and so on while you already use it. The name
never reaches it. Explicit empty `repo_url`/`vcs_kind` clears
them, while omission preserves them. `default_path` remains required and nonempty.
Optional `bridge_paths` contains up to 20 owned `{bridge_id, path}` deltas:
nonempty paths set an override, empty paths remove it. Changes remain unvalidated
until native runtime preflight; this API neither reads the filesystem nor runs
commands. Get exposes at most 100 associations and their validation flag/time,
omitting raw validation diagnostics. Project archive retains dependent records.

Issue status is exactly `new`, `fixed` or `obsolete`; native close/reopen times
apply. Scope is exactly `global`, `project`, `agent_id` or `bridge_id`, with a
matching owned target (global requires an empty target). Optional chain links
must also be owned. Changing scope requires a compatible explicit target;
no foreign reference or implicit owner fallback is accepted. Comments use the
delegated user's identity and cannot impersonate an agent. `issues.delete` is
explicitly destructive and follows native child deletion semantics.

Lists use stable owner/tool/filter-bound created-time-plus-ID cursors, default
50/max 100 records and a 1-MiB stored-text page budget. Issue lists provide a
512-byte UTF-8 description preview after decryption; `issues.get` returns the
full description. Comments are opt-in through `include_comments` and page
separately with `comment_limit`/`comment_cursor` and `comments_next_cursor`, bound
to the parent issue. Oversized legacy prose returns a typed `*_error` marker
instead of an unbounded decrypt job. New typed worker jobs bind exact resource
tools to signed rights, project path metadata and nested issue comment IDs,
authors and cursors; unknown private fields are never forwarded.

## Task tools

Task reads expose bounded, typed projections: title, description, goal,
acceptance, input references, assignment, bridge pin, dependencies, current review
verdicts with durable reviewer and instance references, and an opaque `revision`.
`tasks.get` adds native-policy `allowed_actions`, the latest attempt's metadata
and typed handoff summary, and separate block/hold reasons and numeric
`since_ms` values. A hold reports `checkpoint_requested` while a lease remains.
Arbitrary attempt facets and unapproved brief fields are not returned.

Existing-ticket tools require both `chain_id` and `task_id`; membership and owner
are checked before decryption or mutation, including retries. `tasks.list`
supports canonical `state` and durable `assignee_agent_id` filters before stable
keyset pagination (up to 100 tasks). Cursors bind the owner, chain and filters.
Create/update accept native priorities `p0`, `p1` and `p2`.

`depends_on` in `tasks.get` and `tasks.list` is the task's active dependencies on
other tasks, each ID once, whether set through MCP, the native API, a workflow or
hub recovery.
A prerequisite workflow run has no task ID and is not listed, but counts in the
`revision`. `tasks.update` with `depends_on` replaces the dependencies on tasks;
`[]` clears them.

`reviewers` takes owned durable agent IDs and the literal `user`, the connected
user's approval. As in the native API, listing `user` turns `requires_user_approval`
on, and removing it turns that off unless the same call sets it. Any other entry that
is not an owned `agt_…` ID returns `not_found: check reviewers with agents.list`. The approval itself stays outside MCP.

`chains.list` returns the most recently updated chains first, without status or
project filters. `limit` is 1–100 (default 50). Its `next_cursor` is an offset into
the current order, not a keyset cursor: a chain created or updated between two calls
can make a row repeat or go missing. Deduplicate by `chain_id` and restart without a
cursor for a fresh list. `invalid_arguments: cursor is invalid` means the offset is
not a number or is past the end.

### Result size (U5, REQ-NMU-7)

Large reads are paged or summarised by default, so one tool result fits a client's
limit (one unpaged `chains.get` once returned 347,084 characters):

- **Budget.** A list or page result (`chains.list`, `chains.get`, `tasks.list`,
  `tasks.get`, `messages.read`) stays under 96 KiB of text
  (`MCP_RESULT_BUDGET_BYTES`, `src/hub/service/mcp/result_budget.odin`).
  Single-record reads are bounded by their own field caps, stated in their tool
  text: for example `artifacts.get` (64 KiB of text, or an html-bundle download
  as `content_base64`) and `agents.get` (64 KiB of instructions).
- **Excerpts.** `chains.list` and `chains.get` cut every chain and task
  `description` to 480 bytes (never inside a UTF-8 sequence) and mark it
  `description_truncated: true` with `description_bytes`, the full size; the
  result then has `descriptions: "excerpt: …"`. `full_descriptions: true` returns
  full text.
- **`chains.get` pages its tasks** in the chain's task order: `task_limit`
  (1–100, default 20), `next_cursor` passed back as `task_cursor` (an offset,
  like `chains.list`), and `chain.task_count`, the total. Comments are left out
  unless `include_comments: true`, and then only those of this page's tasks, each
  with `task_id`. A task's brief, latest handoff, decisions and full comment
  history are in `tasks.get`.
- **Fitting a page.** If a `chains.list` or `chains.get` page is still over the
  budget (for example with `full_descriptions`), trailing rows (and a dropped
  task's comments) are left out, `next_cursor` points at the first of them and
  the result has `truncated: true` and a `hint`. The first row is never dropped,
  so `next_cursor` always moves past the incoming cursor. If that one row is
  still over the budget, it is shrunk instead: a `chains.get` page first leaves
  its comments out (`comments_truncated: true`, read them with `tasks.get`
  `include_comments`), then a full description becomes an excerpt that says where
  the full text is (`tasks.get` for a task, `chains.get` for a chain).
- **Last guard.** If one of those results is still over the budget (pages are
  sized to fit, so only pathological text such as control characters, which JSON
  escapes sixfold, gets here), it returns
  `{"truncated":true,"result_bytes":…,"budget_bytes":…,"hint":…,"partial":…}`:
  the size, the argument that narrows the read, and the first 48 KiB of the text,
  plus the reply's `next_cursor` and `comments_next_cursor` when it had them, so
  paging can go on past the cut.
- **`tasks.get` comments** and **`messages.read`** pages end before their limit
  once about 64 KiB of stored (sealed) bodies are on the page, with a cursor to
  read on. At least one message is always returned.

The Hub shapes the reply after it has verified the device's (or its own hosted)
answer: it is the text the Hub already relays, so no new party sees plaintext.

Task metadata is independent of comment volume. Comments are opt-in through
`include_comments`, with `comment_limit` (1–100, default 50), `comment_cursor`
and `comments_next_cursor`. Pages bind the owner/chain/task and contain at most
64 KiB of stored bodies. A body over 64 KiB stored returns metadata with
`body_error: "comment_too_large"` and `body_bytes` (its stored size), without
its body; paging can continue. The reply then also has a top-level
`comment_body_hints: [{"comment_id", "body_hint"}]` saying how to read each such
comment. It is added to the verified reply text as one field, without
re-encoding the page: the browser worker relays raw UTF-8 that the Hub's JSON
encoder would escape up to sixfold, so re-encoding could push a page that fits
over the result budget. MCP-written comments (`tasks.comment`, at most 20,000
characters) stay well under the limit.

**Reading a large comment in parts.** Until U5 the single-comment limit was
256 KiB and the page 1 MiB, so large handoff or test-output comments were
readable through MCP. They still are, in parts: call `tasks.get` with
`chain_id`, `task_id`, the row's `comment_id` and `body_offset: 0` (not with
`comment_limit` or `comment_cursor`). The reply has only that comment:
`{"comments":[{…, "body": <part>, "body_offset", "body_total_bytes",
"body_complete", "body_next_offset"}]}`. Pass `body_next_offset` as the next
`body_offset` until `body_complete` is `true`; the last part has no
`body_next_offset`. Offsets are byte offsets into the UTF-8 text, and a part is
at most 48 KiB both as text and once JSON-escaped (so text heavy in control
characters or non-ASCII comes in smaller parts), never splitting a character.
An offset that the previous part did not return (inside a character, past the
end) is refused with `invalid_arguments: body_offset is invalid`; the end itself
returns an empty, complete part. Comments are never edited, so offsets stay
valid between calls.

Comments up to 512 KiB stored (twice the old limit) can be read this way. A
larger one returns `comment_too_large` and a `comment_body_hints` entry to read
it in the app or with `ham-ctl`. The decrypting party is the same as for a page: the device
(or hosted decryption) opens the whole sealed body in one job, unchanged, and
the Hub cuts only the verified plaintext it already relays. No new party sees
plaintext and a client never receives partial ciphertext. Each part costs one
decryption of the whole comment, so a full read is quadratic in its size (about
ten jobs at the 512 KiB limit); the limit is set with that in mind.
Comment responses and reads preserve the delegated user, client and grant IDs,
timestamp, and `author_kind: "delegated_user"`; no agent/reviewer is impersonated.
Legacy chain snapshots keep their original
projection. Connections with task-write permission additionally receive
`configuration_revision` and public fleet placement metadata in `chains.get`.

Every new write requires a caller-chosen `request_id`. Reuse the same ID and
identical arguments after an ambiguous response. A different argument set with
the same ID returns `idempotency_conflict`. Receipts are scoped to owner, grant
and tool, and persist only argument digests and public operation metadata.
Mutation responses include resulting state, publish state, revision, applied
field names, `changed`, `checkpoint_requested`, `blocked` and status
`completed`, `accepted` (checkpoint pending), or `noop`. Recheck adds bounded
action/reason codes such as `lease_dispatched`, `state_changed`, `held`,
`lease_active`, `review_pending`, `fleet_capacity` and `native_blocker`.
Private native explanation text remains in the scoped task read; receipts never
store human prose. Identical retries return the original operation snapshot,
even when later native work changes the task; refresh with `tasks.get`. A repeated
create (`tasks`, `agents`, `memories`, `projects`, `issues`, `artifacts`) returns that
result with `replayed: true` added, and `changed` still describes the first call. A
first call has no `replayed` field. `instances.create` adds the same flag to the
operation's current status. Other tools replay unchanged; `chains.create` takes no
`request_id` and cannot be repeated safely.
Revoked or expired credentials cannot replay a receipt. Reconnecting creates a
new grant: it does not authorize replaying the old grant's receipts.

`tasks.update` and `tasks.control` require `expected_revision` from `tasks.get`.
`chains.configure` requires `expected_revision` from the chain's
`configuration_revision`. A task's revision covers its complete stored native
record and its own active dependencies, including same-timestamp native edits.
`configuration_revision` covers only chain configuration: the chain's title,
description, status, publish state, kind, coordinator and caps (`max_parallel`,
`review_reserve`), plus each fleet row's agent, bridge, provider, profile, model,
capacity, warm and idle settings, pause and bridge selections. Timestamps, work
and summary fields and task data are left out, so creating, updating or
controlling a task does not change it. One exception: an assignee or reviewer
without a fleet row in the chain gets one added on `tasks.create` or
`tasks.update`, and that new row changes `configuration_revision`. A conflict requires a fresh read and a
new intentional request ID; an identical successful retry is resolved before
checking its now-old revision.

Prose is sealed under the verified current epoch, including goals, acceptance
items, comments and control reasons. Device/browser jobs bind the exact tool
into their digest and independently check its signed capability. The native
outer transaction rechecks the live grant, account and directory on the same
SQLite connection used for the mutation and receipt. Nested engine effects run
after the outer commit. A failed receipt or audit-event write rolls back the
business mutation.
Outer rollback and failed commit also discard queued engine effects and release
their launch reservations; a nested savepoint release does not transfer cleanup
responsibility away from the outer transaction.

`chains.update` edits or closes an owned chain. It also takes the chain's
`configuration_revision` (chain configuration and fleet rows, described above),
so a concurrent title, description, status or fleet edit is a
`revision_conflict`. One call does one thing:

- `title` and/or `description`, sealed like other prose; an empty description
  clears it and is stored empty. Drafts can be edited.
- `action` `complete`, with the chain's current `work_revision` and a `summary`
  that is sealed. The native acceptance rules apply: `work_changed` means read
  again, `chain_incomplete` means an included work item is unresolved.
- `action` `cancel`, `archive` or `reopen`. Cancel stops leases and cancels open
  tasks, and a cancelled chain can only be archived. Archive stops leases. Reopen
  returns a completed or archived chain to active. A draft chain can be cancelled
  or archived: it takes that status, its open draft tasks are cancelled, and
  nothing is started or dispatched; it stays a draft and cannot be published
  (`conflict: chain_inactive`). Complete or reopen on a draft returns
  `conflict: chain_draft`, and any other transition `conflict: invalid_transition`; a
  chain already in that status returns `noop`.

Lease stops, the server reap and the member notice run only after the outer
commit, so a failed commit or receipt leaves none of them. Sealing in device mode
needs a browser or bridge that knows `chains.update`; an older one refuses the job
and the call returns `decryption_unavailable`.

`chains.create`, `chains.get` and `chains.list` report `publish_state` (`draft` or `published`),
since a draft chain's status is `active` until it is cancelled or archived. A device older than this field omits it.
Draft does not mean nothing runs (U6). A `chains.create` with runner `bridge`
launches its coordinator at once (or, with `pending_start`, once its cloud bridge is
up), and that coordinator plans the work while the chain is a draft. No task is
dispatched to a worker until the coordinator publishes the chain: a task cannot be
published before its chain (`conflict: chain_draft`), and publishing is what makes
the entry tasks ready. The `chains.create` result says this in `state_note`. When
the chain was created but the launch failed, `state_note` follows the `error`:
`coordinator_launch_not_dispatched` says the coordinator was not started and
nothing runs, `coordinator_launch_unconfirmed` says its start is not confirmed;
both say to check `coordinator_agent_instance_id` with `instances.get` before
starting it again, and never to re-create the chain.

To offload work, configure chain staffing with `chains.configure` action `fleet`,
an owned durable `agent_id` and explicit owned online `bridge_id`. The bridge
decides about the runtime fields `provider`, `model` and `provider_profile`:

- On a bridge with shared Fleet policy (after its first `fleet.apply`), omit them.
  Sending any of them returns `fleet_runtime_managed` and changes nothing. The
  shared runtime must be launchable there, else `provider_unavailable`. A fleet row
  for the agent is then enough for tasks on that bridge.
- On any other bridge, `provider` and `model` are required
  (`placement_configuration_required`) and must be supported
  (`provider_unavailable`).

An owner can have both kinds. A write for a bridge without shared policy then sets
only that bridge's own selection; the row's common runtime stays as stored, because
it would also reach managed bridges. Moving a row to another bridge keeps the
selection of an unmanaged bridge it leaves. Set shared runtime with `fleet.apply`;
precedence is bridge-agent override, bridge default, then legacy chain selection
only until that bridge's first Apply, then catalog fallback for missing legacy
values.
Then create the task with matching
`assignee_agent_id` and `bridge_id`. `tasks.create` requires `assignee_agent_id`
(`assignee_required` without it). A draft chain retains draft tasks; publishing
the chain through action `publish` validates the briefs of tasks that are not
cancelled and activates native dispatch. Creating on a live chain publishes immediately and can dispatch.
The native matcher retains its capacity, eligibility, review and lease rules.
Staffing-only configuration preserves existing legacy runtime selections.
For an unconfigured bridge, legacy explicit provider/profile/model selections
remain supported and an unconfigured target without a selection can return
`placement_configuration_required`. A configured bridge instead uses its shared
policy across chains. The same durable agent can receive bridge-pinned tasks on
multiple configured machines without copying one bridge's policy to another.
Disabled agent/bridge support is also respected. Offline, unsupported and foreign targets return
explicit errors (`bridge_offline`, `provider_unavailable`, `not_found`). An
archived agent returns `agent_archived`. No alternate target is silently chosen.

Task control supports `publish`, `cancel`, `reopen`, `answer`, `hold`, `release`
and `recheck`; hold/cancel/answer require an encrypted reason. Native restrictions
on leased edits and workflow-managed tasks remain authoritative. There is no
arbitrary state setter, messaging tool, review approval or general lease tool; an agent
outside Ninjy claims a task only through [`work.start`](#work-records).
Write does not imply task-read permission: clients that need revisions should
request both capabilities explicitly.

The repository/engine regression proves assignment to one of two synthetic
bridges, exclusive lease selection, retry handling and target errors. Actual
multi-machine execution and artifact retrieval remain the separate end-to-end
acceptance gate; synthetic lease matching is not evidence of remote execution.

Successful consent redirects and token responses use the sensitive HTTP writer
cleanup path. This closes the response-flag omission from audit A04; it does not
claim complete erasure of all request, allocator, TLS or JavaScript copies.

Deploy compatible Hub, UI and bridges together before using version 2 consent.
Older device workers reject the unknown version and fail closed; legacy version 1
connections remain supported. No production deployment is included in this change.
The separate audit's ingress buffering, registration lifecycle, loss-free epoch
lifecycle and verified recovery work remain outstanding. Do not enable broader
plaintext traffic without resolving the relevant rollout gates.

### Changing live task requirements

Use `tasks.get` before changing `goal` or `acceptance`. Send its opaque
`revision` as `expected_revision`, a nonempty `reason`, and a new
`request_id` to `tasks.update`. Goal, acceptance and reason are encrypted
by the approved device. Reuse identical arguments and the same request ID for
an ambiguous response; a conflict requires an intentional fresh read and edit.

A live edit preserves the worker lease and records a requirement revision.
Native workers receive a notice, refresh with `lease next`, read `TASK.md`,
and explicitly acknowledge that revision with `lease heartbeat --lease <id>
--acknowledge-requirements-revision <n>`. Submission binds that lease and
revision. Review binds the submitted revision, attempt and commit. A change
after submission blocks stale approval and schedules worker rework after
reviewers checkpoint. MCP cannot acknowledge another agent's lease or approve
a review.

Task detail reads expose `requirements_revision`, `requirements_submitted_revision`,
`requirements_submitted_head`, `requirements_checkpoint_required`,
`requirements_acknowledgements` and decrypted `requirements_history`.
History is bounded to recent changes; `requirements_history_truncated` indicates
older audit events remain in native task history. These fields require the
signed task-detail capability; legacy projections omit them.

Comments remain audit-only and do not wake agents. Requirement changes use the
native durable delivery path. An external MCP client must call `tasks.get` or
`events.wait` while its conversation is running to observe progress.

#### Choosing an amendment or a replacement

Use a requirement amendment for a clarification or acceptance change that keeps the same objective and deliverable. A coordinator records the reason and updates the native brief; a comment alone does not amend requirements or notify the worker.

In the UI choose **Change requirements**, edit goal/acceptance and supply a reason. Details show the revision, worker read status, post-submission checkpoint warning and **Requirement changes** history. Reload and reconcile if another edit wins.

For CLI access, read the numeric `requirements_revision` from `task show` and pass it as `--expected-requirements-revision` with `--reason` to `task update`. Repeated `--acceptance` values replace the list; retain every applicable item. The MCP concurrency value remains the opaque `revision`/`expected_revision` pair described above, not that numeric CLI field. Workers read refreshed `TASK.md` before acknowledging their own lease; stale submissions and verdicts cannot satisfy the current gate.

If the objective, deliverable or approach changes significantly enough to invalidate the original plan or review basis, record the decision on the original task: rationale, original/new scope, retained work and disposition. Create a self-contained replacement task linked to the original, retain required approvals, and record the replacement ID on the original. Checkpoint active work and explicitly rewire future dependencies. Preserve the original history; do not silently overwrite it into a new assignment. A provenance link does not require making the replacement depend on success of a superseded task.

## Searching earlier work

`recall.search` finds earlier work from a `query`. It needs `mcp:tasks:read`. Optional: `kinds`,
`project_id`, `chain_id` and `limit` (1-20, default 8). Without `kinds` it searches every kind the
grant may read:

| Kind | Permission | Opened in full with |
|---|---|---|
| `chain`, `task` (also hand-offs, decisions, dead ends, hiccups), `comment` | `mcp:tasks:read` | `chains.get`, `tasks.get` |
| `memory` | `mcp:memories:read` | `memories.get` |
| `message` | `mcp:messages:read` | `messages.read` |
| `topic` | `mcp:topics:open` | `topics.read` |

One of the owner's own bridges answers from its [recall index](recall.md#recall-over-mcp), the local
bridges first and the cloud bridge last. The bridge must advertise `mcp_recall_v1` and be online and
unlocked. If the own bridge does not answer in time, the request starts the cloud bridge if it is asleep and sends it a new
job. A cloud bridge too old to search answers at once with "your cloud bridge needs an update
before it can do this". The bridge checks the kinds against the signed consent again. An approved browser cannot
answer, and a connection with hosted decryption cannot search (a bridge serves only a
device-mode consent; the consent page says so next to the hosted choice). Refusals:

- `permission_denied`: `kinds` names something the grant may not read.
- `recall_unavailable`: no bridge can answer now. The text gives the reason and one next step:
  - "this connection uses hosted decryption; search needs device decryption: reconnect without 'Allow hosted decryption'";
  - "your bridge did not answer in time; retry" when a bridge was asked and stayed silent or got the search after its deadline;
  - "no unlocked Ninjy bridge that can search is online; use chains.list, tasks.list and tasks.get instead" only when no bridge was found;
  - the bridge's signed refusal or the job limit in plain words, or the cloud bridge's status.

`warnings` in a result can say that the index is incomplete (`index_warming`, `index_stale`,
`index_unavailable`, `vault_locked`): then an empty list proves nothing.

### Reading chats and topics

`messages.read` (`mcp:messages:read`) returns one conversation between the user and an agent, oldest
message first. With `message_id` the page is that message and those around it. `next_cursor` leads to
older messages. Messages between agents and tool activity are left out, and nothing is marked read.
A page can end before `limit` once about 64 KiB of stored message bodies are on it; `next_cursor`
reads on.

A message can carry more than its body. `messages.read` returns it:

| Field | When | Content |
|---|---|---|
| `questions` | grouped question (`chat send --questions-file`) | each question's `id`, `text`, `selection_mode` (`single` or `multiple`) and `options` (`id`, `label`) |
| `options` | quick-reply question (`chat send --options`) | the labels, as stored (they are never sealed) |
| `question_status` | either kind of question | `open`, `answered` (with `answer_message_id` and `answered_at`) or `stale` |
| `action_cards` | cards attached with `chat send --action` | `card_id`, `kind`, `status`, `title`, `needs_ninjy_app: true` and a fixed note |

`question_status` follows the chat's own read model. A question is answered once its answer is stored. It
is open while it is the latest visible message and any task linked to it still waits for the answer.
Otherwise it is stale. Cards of another owner, or cards that no longer exist, are left out. At most 8 cards
are listed per message.

Question text, option labels and card titles are sealed like the body and are opened the same way. The Hub
sends each one to the decrypting party as one more `inbox_message` record of the page, a "part" whose body
is that text. Then it puts the opened text back on its message and drops the parts. Bridges already in the
field open the parts, because the record shape does not change. Ids, modes and states are plain and are
added by the Hub.

### Answering a question

`messages.answer` answers an open question as the connected user. It needs `mcp:messages:read` and
`mcp:chains:message`, and no new permission: a connection gains nothing it did not list. Arguments:
`request_id`, `conversation_id`, `message_id`, and either `answers` (a grouped question: one entry per
question, `question_id` with `option_ids` or `custom_text`) or `option` (a quick-reply question: one of its
labels). `body` is optional. By default it is one line per answer with the chosen option ids, or the
label.

The answer takes the same path as the Ninjy app (`content.answer_questions`,
`content.answer_flat_question`): the same validation, the same stored answer (`multi_question_answer` with
its metadata), the same link to a task that waits for it, and the same notice to the agent. A stopped agent
is started as for a UI answer. The answer text and every `custom_text` are sealed, one `seal_message` job
each, with the `chains.message` capability that every deployed bridge already checks. Refusals:

- `question_stale`: a newer message replaced the question, or its task no longer waits for it.
- `question_answered`: the question already has an answer.
- `question_invalid: <reason>`: an answer does not fit the question (unknown option, two options for a
  `single` question, a question left out, or `option` sent for a grouped question).
- `not_a_question`, or `needs_ninjy_app` when the message only carries action cards.
- `idempotency_conflict`: `request_id` was used with other arguments.

A retry with the same `request_id` and arguments returns the stored answer with `replayed: true`. The answer's
idempotency key is derived from the connection and `request_id`, so a retry after an answer was stored
without its receipt also finds its own answer.

MCP gains no approval authority. `messages.answer` never accepts, rejects or discards an action card, and no
MCP tool posts a review verdict. A task that waits for the user's approval is decided in the Ninjy app.

`topics.read` (`mcp:topics:open`) returns a knowledge topic's question and answer as text. It is a
separate permission from `mcp:topics:read`, which returns sealed topics only: connections approved for
that never gain the text. Neither implies the other.

Both work like other reads: an approved device opens the text, or the Hub does for a connection with
hosted decryption. Both permissions are appended after `mcp:claims`, so existing connections do not gain
them; reconnect and tick them. Update bridges first. An older bridge or browser does not know the new
permissions and refuses every job of a connection that has them.

## Who does the work: `runner`

`runner` is `bridge` (a Ninjy agent launched on a bridge) or `external` (an agent outside Ninjy,
never launched).

- `chains.create` with `runner: external` opens a live chain that the calling agent coordinates.
  It takes `request_id`, `title`, `kind`, `label` and `conversation_url`, and optionally `description` and
  `project_id`. The coordinator is the owner's "External coordinator" (slug `external-coordinator`,
  created on first use). It is separate from "External agent" because one session per agent can be attached to a
  chain. Omitted or `bridge`, `chains.create` launches a coordinator as before.
- `tasks.create` with `runner: external` needs no `bridge_id`, and no `assignee_agent_id` either:
  the default is "External agent". The task waits for `work.start`. With `runner: bridge` an agent not yet
  in the chain is staffed on `bridge_id` when that bridge has Fleet settings, else the call answers
  `placement_configuration_required`.
- `tasks.update` with `runner` moves one task to the other kind of agent. Moving to `bridge` needs
  `assignee_agent_id` and `bridge_id`. A task an agent holds answers `conflict: task_leased`.
- The kind belongs to the agent's row in the chain. Naming an agent whose row is the other kind answers
  `conflict: runner_mismatch`, because changing the row would move its other tasks too;
  `chains.configure` action `fleet` does that on purpose.
- Results of the task tools carry `assignee_agent_id` and `runner`.

`instances.external` action `attach` with `member_role: coordinator` lets a new session take over a chain whose
external coordinator was detached. While the chain has a live coordinator it answers
`conflict: coordinator_present`.

A project can be named for both kinds of chain with `project_id`, and for a single record with
`work.start`. In a project that runs work in a sandbox, `work.start` answers `sandbox_required`.

## Work records

`work.start` and `work.finish` let an agent that Ninjy did not launch record its own work.
Both need `mcp:claims` and `mcp:tasks:write`, so a grant signed for only one of them gains
nothing. Neither launches an agent.

- `work.start` with `title` and `goal` opens a chain without a coordinator, with one task, under
  `project_id` if sent. With `chain_id` it adds the task to that live chain instead, and finishing it
  leaves the chain open. The
  task's agent is `agent_id`, or the owner's "External agent" (slug `external-agent`, created on
  first use), and it is paused in that chain, so the matcher never starts it. With `task_id` it
  takes an existing published, ready task that nobody holds. With `task_id` and `take_over: true` it
  also takes a task another external session holds, of any connection: that session's claim ends, it is
  detached with reason `takeover`, and `taken_over_agent_instance_id` names it. Either way the caller is attached as an
  external instance and holds the task's work claim.
- `tasks.comment` on a task this connection holds is stored as the external instance's comment
  (`author_kind: external_agent`).
- `work.finish` with `outcome: done` submits through the task's review gate. The submitted event
  carries `reported_by: external_agent`. A record that finishes `done`
  without a user review completes its own chain; after a later approval the user completes it.
  `handoff`, `stopped` and `failed` store the report as the attempt's handoff. `handoff` leaves a record
  open and ready for any external agent; the other two cancel it. An existing task is ready for its assigned agent again. The external instance is always detached.

If the task's goal or acceptance is edited while the agent works, `outcome: done` answers
`conflict: requirements_changed` with the new revision, and succeeds once the call carries it as
`requirements_revision`. `instances.detach_external` is refused while the instance holds a task.

Work an external agent finished has no worktree, so its merge state is `none`. Refusals:
`conflict: task_in_progress`, `task_in_review`, `task_draft`, `task_terminal`, `task_not_ready`,
`external_already_attached`, `output_contract`, `sandbox_required`, `work_not_held`. The title, goal, label, link and
report are sealed by the connected device or hosted keyring. A browser or bridge older than this
release cannot seal them and answers `decryption_unavailable`.
