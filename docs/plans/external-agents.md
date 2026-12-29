# External agents in task chains: low-level design

Status: design accepted for implementation, 2026-12-19. Phase 1 (external instances) is in
progress on `claude/project-thread-66z8iq`. Product plan and mock UI:
https://claude.ai/artifact/4hEt4caRvVB1L4diEWQnti.

An **external agent** is an agent that works a chain from outside Heimdall: a Claude cloud
session, or any MCP client. Heimdall tracks its role, claims, pushes and inbox, but never
launches, nudges or stops its process. External agents always work by pulling.

## 1. Goals and non-goals

Goals

1. An external agent is a first-class chain participant: coordinator, worker or reviewer.
2. Bridge agents keep working unchanged; one chain can mix both kinds.
3. Every task records its last pushed branch and head, from either kind of agent, and whether
   Heimdall verified it.
4. Takeover works for any agent, in every direction (bridge to cloud, cloud to bridge, bridge to
   bridge, cloud to cloud). The old bridge instance is always stopped. Work resumes from the last
   push; unpushed work is recorded as left behind.
5. The coordinator (bridge or external) can take over or reassign any worker or reviewer, and can
   assign the work to a bridge agent. Only the owner can take over the coordinator.
6. An external agent's chat is the agent's normal chat: full history, editable conversation link,
   take over, assign to another agent.

Non-goals: review approval through MCP; token and cost accounting for external sessions; any way
for Heimdall to push a notice into an external session.

## 2. Invariants

These are the properties the code and tests must keep. Each has an enforcement point.

| # | Invariant | Enforced by |
| --- | --- | --- |
| X1 | An external instance has `bridge_id = ''` and `runtime_status = 'external'`, for its whole life. | DB triggers `agent_instance_external_*` (section 4.3); `domain.agent_instance_is_external` |
| X2 | No bridge command is ever built for an external instance: no launch, wake, notify, stop or probe. | Agent service lifecycle refusals (`external_runtime`), `stop_instance_in_uow`, content notify, liveness short-circuit (section 6) |
| X3 | Each external instance has exactly one `agent_instance_external` row, written in the same transaction as the instance row. | `external_agent_create` savepoint; trigger X3 rejects an orphan side row |
| X4 | At most one attached external instance per (owner, agent, chain). | Partial unique index `agent_instance_external_one_attached` |
| X5 | Detach is final. A detached instance is never reattached; a new session attaches a new instance. | Trigger on `state` |
| X6 | Conversation links are https only, at most 2048 bytes, and every change is kept. | `domain.external_ref_validate`, CHECK constraints, `agent_instance_external_links` |
| X7 | Elapsed time never revokes a claim. "Quiet" is a display state only. | No timer reads `last_seen_at` for authority |
| X8 | Every write is owner-scoped and revision-checked. | Repository `WHERE owner_user_id=? AND revision=?`; service ownership check |
| X9 | Takeover is one unit of work: claims, role, review leases, stop effect and events commit together, or none do. | `takeover_in_uow` (phase 4) |

## 3. Identity model

```text
durable agent (agt_...)          the identity tasks are assigned to; owns the inbox
  ├── bridge instance (inst_...) bridge_id = brg_..., runtime_status in pty/acp lifecycle
  └── external instance (inst_...) bridge_id = '', runtime_status = 'external'
          └── agent_instance_external row: kind, label, conversation_url, connection, state
```

* The external instance reuses `agent_instances` so every existing reference (chain members,
  lease holders, reviewers, chat conversations, search) works unchanged.
* `runtime_transport` keeps its `('pty','acp')` CHECK and is meaningless for an external instance.
  Code must test `agent_instance_is_external`, never compare transport strings.
* `run_count` stays 0. Liveness code already treats run_count 0 as "never started"; the
  explicit `external_runtime` reason (section 6.2) makes the intent visible.

### 3.1 External kinds

| Kind | Meaning | Link |
| --- | --- | --- |
| `claude_cloud` | A Claude Code cloud session | The session's claude.ai URL |
| `mcp_client` | Any other MCP client | Whatever https page shows the conversation |

### 3.2 States

```text
            attach                     detach / takeover-away / connection revoked
 (none) ───────────► attached ─────────────────────────────────────────────► detached (final)
                        │  update link, touch last_seen (revision++ on link change only)
                        └────────────────────────────┘
```

Display state is derived, not stored: `active` (last_seen within 30 minutes), `quiet` (older),
`detached`.

## 4. Data model

### 4.1 `agent_instance_external`

| Column | Type | Notes |
| --- | --- | --- |
| `agent_instance_id` | TEXT PK | references `agent_instances`, cascade delete |
| `owner_user_id` | TEXT | must equal the instance's owner (trigger) |
| `agent_id`, `chain_id` | TEXT | copied from the instance; used by the X4 index |
| `external_kind` | TEXT | `claude_cloud` or `mcp_client` |
| `label` | TEXT | 1 to 200 bytes |
| `conversation_url` | TEXT | `https://` prefix, at most 2048 bytes |
| `mcp_connection_id` | TEXT | the MCP connection that attached it; '' for UI or bridge-made links |
| `state` | TEXT | `attached` or `detached` |
| `detached_reason` | TEXT | `user`, `takeover`, `connection_revoked`, `client` |
| `revision` | INTEGER | starts at 1; +1 on link or label change and on detach |
| `last_seen_at` | TEXT | RFC 3339; touched by any call from the attaching connection |
| `created_at`, `updated_at`, `detached_at` | TEXT | |

### 4.2 `agent_instance_external_links`

Append-only history: `link_id` (autoincrement), `agent_instance_id`, `owner_user_id`,
`conversation_url`, `label`, `changed_by` (`user`, `mcp:<connection>`, `system`), `changed_at`.
The first row is written by attach.

### 4.3 Triggers (migration `external_agents_001.sql`)

1. `agent_instance_external_insert_guard`: an insert into `agent_instances` with
   `runtime_status='external'` must have `bridge_id=''`.
2. `agent_instance_external_update_guard`: an update of a row whose `OLD.runtime_status='external'`
   cannot change `runtime_status` or `bridge_id`; an update of a non-external row cannot set
   `runtime_status='external'`.
3. `agent_instance_external_side_guard`: a side row is rejected unless its instance exists, is
   external, and has the same owner, agent and chain.
4. `agent_instance_external_detach_final`: `state` cannot go from `detached` back to `attached`.

Triggers are the last line of defence: services validate first and return typed errors; a trigger
abort means a bug and surfaces as `internal_error`.

### 4.4 Later phases (not in phase 1)

* `task_push_points` (phase 2): per task and attempt, `repo_id`, `remote_url`, `branch`,
  `head_sha` (full OID), counts, `reported_by`, `verification` (`verified_forge`,
  `verified_bridge`, `reported`, `mismatch`), `pr_id`, timestamps. Append-only.
* `task_chain_fleet.placement` (phase 2): `bridge` (default) or `external`.
* Task events (phase 2 to 4): `push_reported`, `push_verified`, `push_mismatch`,
  `claim_taken_over`, `takeover_left_behind`; lease release outcome `taken_over`.

## 5. Contracts and repository

### 5.1 Domain (`src/hub/domain/agent_external.odin`)

```odin
RUNTIME_STATUS_EXTERNAL :: "external"
External_Kind  :: enum { claude_cloud, mcp_client }
External_State :: enum { attached, detached }
Agent_Instance_External :: struct { agent_instance_id, owner_user_id, agent_id, chain_id,
    kind, label, conversation_url, mcp_connection_id, state, detached_reason,
    last_seen_at, created_at, updated_at, detached_at: string, revision: int }
agent_instance_is_external :: proc(inst: Agent_Instance) -> bool
external_ref_validate      :: proc(kind, label, url: string) -> Domain_Error
```

Error details carry a stable `code` for clients:

| Code | HTTP | When |
| --- | --- | --- |
| `external_runtime` | 409 | start, restart, stop, reconfigure, pane or launch on an external instance |
| `external_ref_invalid` | 422 | bad kind, empty or long label, non-https or long link |
| `external_already_attached` | 409 | X4 would be broken |
| `external_detached` | 409 | edit or claim on a detached instance |
| `revision_conflict` | 409 | stale `expected_revision` |

### 5.2 Repository (`iface.External_Agent_Repository`)

| Proc | Semantics |
| --- | --- |
| `create(inst, ext, changed_by)` | One savepoint: insert the instance row (external shape), the side row, the first link row. Unique violation maps to `external_already_attached`. |
| `get(owner, instance_id)` | Side row, owner-scoped. `Not_Found` for another owner's row. |
| `list_by_chain(owner, chain_id)` | Side rows for the chain, attached first. |
| `update_link(owner, instance_id, expected_revision, label, url, changed_by, now)` | Revision-checked update plus a link history row, one savepoint. |
| `list_links(owner, instance_id)` | History, newest first. |
| `touch(owner, instance_id, now)` | Sets `last_seen_at` on an attached row; no revision change. |
| `detach(owner, instance_id, expected_revision, reason, now)` | attached to detached, revision+1. A second detach returns `external_detached`. |

## 6. Service behaviour

### 6.1 Attach (agent service)

`attach_external_instance(auth, {agent_id, chain_id, kind, label, conversation_url, member_role,
mcp_connection_id})`

1. Owner from auth; agent owned and active; chain owned, not cancelled or archived.
2. `external_ref_validate`.
3. Build the instance: `bridge_id=''`, `runtime_status='external'`, `startup_status='external'`,
   `activity_status='unknown'`, `display_name=label`, `run_count=0`, new `inst_` and `chat_` ids.
4. `externals.create` (X3, X4).
5. Ensure the conversation (same helper bridge instances use), so the agent has an inbox.
6. Save the chain member with `member_role` (`worker` by default; `coordinator` only when the chain
   has none, or its external coordinator was detached).

### 6.2 Refusals and inert paths (X2)

| Path | Behaviour for an external instance |
| --- | --- |
| `start_instance`, `restart_instance`, `relaunch_instance`, `reconfigure_instance` | `external_runtime` before any lock-protected work |
| `stop_instance`, `stop_instance_confirmed` | `external_runtime`; detach is the external equivalent |
| `get_instance_pane` | `external_runtime` (the UI shows the chat instead) |
| `agent_liveness` | `{state = Unknown, reason = external_runtime}` without a probe |
| `taskv2.stop_instance_in_uow` | Records nothing and emits no stop effect; returns success (nothing to stop) |
| `content.notify_agent_message_checked` | Returns delivered-by-storage: the message is durable and the agent reads it on its next pull |
| Matcher placement, wakes, coordinator wake | Inert because `bridge_id=''` is never online; a regression test locks this in |

### 6.3 Pull, inbox and claims (phases 1b and 2)

Implemented in phase 1b (first slice):

- Scope `mcp:claims` is appended to `vault.CONTROL_SCOPE_CAPABILITIES` (append-only, so existing
  signed grants keep their meaning). The consent page lists it as "Work on chains as an external agent".
- `instances.attach_external`, `instances.update_external`, `instances.detach_external` and the
  read `instances.get_external`. Writes take a `request_id` and replay through `mcp_mutation_receipts`;
  an attach writes the instance, side row, inbox conversation and chain membership in one unit of work.
- **Sealing.** `label` and `conversation_url` are checked as plaintext at the MCP boundary, then sealed
  by the device or hosted keyring (`seal_resource`, `vault.CONTROL_SEAL_EXTERNAL`) before the Hub
  stores them, exactly like an app's name. The instance's `display_name` holds the sealed label, so
  every existing reader opens it like any sealed display name. The Hub accepts either a `vault:v2:`
  envelope or validated plaintext (UI and tests); the column checks allow both.
- `instances.get_external` returns only plain fields (kind, state, revision, ids, `last_seen_at`), so it
  needs no decrypting party; it is where a caller reads `expected_revision`, and a revision conflict
  also names the current revision.
- `mcp_connection_id` is the calling grant; the link history records `mcp:<grant>` as the editor.

Implemented in phase 1b (second slice), the inbox:

- `inbox.read(agent_instance_id, unread_only = true, limit <= 100, cursor)` lists the agent's
  conversation oldest first as `inbox_message` records (`vault.CONTROL_FIELDS_INBOX_MESSAGE`; only
  `body` is sealed). The device or hosted keyring opens the bodies like any read. The unread incoming
  messages it returned are marked read, and `last_seen_at` touched, only after the opened result
  passed `control_result_ok`; a failed read leaves them unread (at least once, never lost).
  `unread_only = false` pages the whole conversation, including what the agent sent;
  `next_cursor` is the last `created_at`.
- `inbox.send(request_id, agent_instance_id, body)` seals the body (`seal_message`, as
  `chains.message`) and stores it as an `agent_to_user` message from the external instance in its
  own conversation (`content.send_external_agent_message`, which takes the owner's auth, never an
  instance token, and checks the instance is the owner's, external and not detached). The receipt
  and the message commit together; a reused `request_id` replays before anything is sealed.
- Both refuse unless the instance is attached and its `mcp_connection_id` is the calling grant
  (`conflict: external_not_bound`, `conflict: external_detached`).

Implemented in phase 1b (third slice), the owner's view:

- REST, a person's session only (`src/contracts/external_agent.odin`):
  `GET /api/v1/agent-instances/{id}/external`, `PATCH` the same path with
  `{expected_revision, label, conversation_url}`, and `POST .../external/detach {expected_revision}`
  (reason `user`). Label and link are returned as stored; the browser opens them with its keyring and
  seals an edit before sending it, so an edit needs an unlocked device.
- UI: the runtime state `external` (RuntimeChip, tone info, label "External"); no composer runtime
  button and no start/stop menu for an external agent; `ExternalAgentPanel` above the composer shows
  the kind, the last check-in, "Open conversation" (https links only, new tab), "Edit link" and
  "Detach" (asks once). Debug ids `conversation-external-*` (docs/ui-debug-ids.md).

Still to come (claims):
`claims.next`, `claims.get`, `claims.heartbeat`,
`claims.report_push`, `claims.submit`, `claims.handoff`, `claims.block`.
Claims reuse `grant_in_uow`, `heartbeat_in_uow` and `release_in_uow` with an external holder; the
holder must be attached and bound to the calling connection.

### 6.4 Takeover (phases 4 and 5)

`agents.takeover(chain_id, from_instance_id, expected_holder_revision, mode = take_over | assign,
to = {agent_id?, bridge_id? | external_ref?}, scope = all | task(task_id) | coordinator)`

One unit of work:

1. Authority: owner, or the chain coordinator for a worker or reviewer. Only the owner can take
   the coordinator role.
2. Bridge holder: queue `taskv2_push_task_branch` for each held task (best effort, 30 s, after
   commit, before the stop is flushed).
3. Resume point per task: newest verified push point, else newest reported (flagged), else base.
4. `takeover_left_behind` events from the holder's last heartbeat and submit facts.
5. Release old claims with outcome `taken_over`; grant to the target with `resume_from`.
   Move pending review leases; move the coordinator member row if held.
6. Old bridge instance: `stop_instance_in_uow(reason = taken_over)`; the stop is recorded even if
   the bridge is offline and is flushed on reconnect. Worktrees are kept. Old external instance:
   `detach(reason = takeover)`.
7. Notices to both inboxes and the coordinator. The old holder's next call gets `lease_lost`.

Mode `assign` changes the task's assignee (or reviewer, or coordinator role) to the target agent
and posts a handoff note with the old conversation link and last push to the new agent's inbox.

## 7. Failure modes

| Failure | Result |
| --- | --- |
| Crash between instance insert and side row | Impossible: one savepoint (X3). |
| Two clients attach the same agent to the same chain | Second gets `external_already_attached` (X4). |
| Client edits the link with a stale revision | `revision_conflict`; client re-reads. |
| A bridge command builder receives an external instance by mistake | `bridge_id=''` makes send fail with `bridge_offline`; tests assert the explicit refusal comes first. |
| A save path tries to turn an external row into a bridge row | Trigger aborts; surfaces as an internal error with no partial write. |
| External session ends without detaching | Instance shows `quiet`; claims stay (X7); owner or coordinator takes over. |
| MCP connection revoked | Phase 1b: its attached instances are detached with reason `connection_revoked`; claims stay until takeover. |

## 8. Test plan

| Layer | Tests |
| --- | --- |
| Domain | `external_ref_validate` table test; `agent_instance_is_external` |
| SQLite | create, get, owner isolation, X4 unique, revision conflict, link history, detach final, triggers X1 and X3 reject bad rows, migration crash-repair probe |
| Agent service | attach happy path (instance, side row, conversation, member); refusals for start, restart, stop, reconfigure, pane; archived agent and foreign chain refused |
| Liveness | external instance answers `external_runtime` with no probe |
| taskv2 | `stop_instance_in_uow` emits no stop effect for an external instance |
| Content | notify for an external instance stores and returns success, no bridge command |
| MCP (1b) | scope gating, owner isolation, revision conflicts, connection binding |
| Takeover (4, 5) | the four directions, race on `expected_holder_revision`, offline bridge stop, left-behind events, coordinator authority |

## 9. Phases

1. **External instances** (this change, part a): domain, migration, repository, attach, link edit,
   detach, refusals and inert paths, tests. Part b: MCP tools for attach, link, detach and inbox,
   scope `mcp:claims`, UI badge, chat header actions.
2. Claims and push points.
3. Push verification (forge `push` webhook, GitHub branch head via `httpc`, bridge
   `taskv2_verify_remote_ref`) and PR tools.
4. Task, worker and reviewer takeover and reassign.
5. Coordinator takeover in both directions.

## 10. Running Ninjy entirely from cloud agents (status and plan, 2026-12-22)

The goal: a cloud agent (a Claude cloud session or any MCP client) does everything a person does in
Ninjy, over the `heimdall-control` MCP server, without a terminal. This section records what exists
on main, what PR 66 adds, and what is still missing. Tool names come from
`src/hub/transport/http/mcp_tools.json`; scopes from `vault.CONTROL_SCOPE_CAPABILITIES` and
`docs/mcp-capabilities.md`.

### 10.1 Status by capability

| Capability | On main today | PR 66 adds | Missing |
| --- | --- | --- | --- |
| Task chains | `chains.create/list/get/update/configure`, `events.wait` | an external agent can join a chain as worker or reviewer (`instances.attach_external`) | the external agent cannot take the coordinator role (phase 5) |
| Tasks | `tasks.create/update/control/list/get/comment` | | an external agent cannot claim, heartbeat, submit or hand off a task (claims, phase 2) |
| Memories | `memories.list/get/create/update/archive` (new memories are pending until a person approves them) | | |
| Agents and runtimes | `agents.*`, `instances.create/start/stop/reconfigure/operations`, `fleet.*`, `bridges.list`, `providers.list` | `instances.attach/update/detach/get_external` | |
| Projects | `projects.list/get/create/update/archive` | | |
| Knowledge | `topics.list/get/create/append/edit/pin` (scopes `mcp:topics:read/write`) | | none in the code; the tools are hidden from a connection whose grant lacks those scopes |
| Skills, apps, issues, artifacts | `skills.*`, `apps.*`, `issues.*`, `artifacts.*` | | |
| Automations | none: Actions (scheduled, event and webhook triggers) exist only in the UI, `ham-ctl automations` and `/api/v1/agent-actions/automations/*` | | `automations.list/get/create/update/runs` and webhook tools |
| Messages | `chains.message` sends to a chain's coordinator as the user | `inbox.read` / `inbox.send` for an attached external agent's own conversation | reading any other conversation, and messaging an agent other than the coordinator |
| Claims and push tracking | none | none | phase 2 (claims) and phase 3 (push verification, PR tools) are not started |
| Takeover | none | none | phases 4 and 5 |

### 10.2 Setup for a cloud agent

1. Keep at least one Bridge enrolled and online. The Hub never runs agents itself: `chains.create`,
   `instances.*` and every task worker launch on a Bridge.
2. Pick how sealed text is opened. In device mode (the default), an approved device must be unlocked
   and online while the cloud agent works: a browser tab or a Bridge serves as the decrypting party.
   Hosted mode lets the Hub's hosted keyring do it, and needs explicit consent on the consent page.
3. Add the Hub's MCP endpoint (`https://<hub>/api/v1/mcp`) as a custom connector in the cloud
   agent's client, sign in, and on the consent page tick every permission the agent needs. For full
   use: tasks, agents, instances (read and control), chain messaging, memories, projects, issues,
   artifacts, apps, topics, skills and `mcp:claims`.
4. A connection never gains permissions later. To add one (for example topics, which an older
   connection does not list), disconnect it in Settings → Devices → AI connections and connect again.
5. For an external worker (PR 66): call `instances.attach_external` with the agent, the chain and the
   session's conversation link, then poll `inbox.read` between steps and reply with `inbox.send`.

### 10.3 Limitations (by design)

- Cloud agents are never woken. They pull: `events.wait` holds a call for at most about 25 s, and
  `inbox.read` returns what is waiting.
- No approval authority over MCP: review verdicts on the user's behalf, required user gates,
  memory approval, permission-mode escalation, app grants and secret values, deletes of apps and
  volumes, Bridge enrollment and vault/device approval stay with a person in the UI.
- `chains.message` appears as the user, not as the cloud agent.
- A cloud agent's own code runs in its own sandbox. Heimdall sees its work only through what it
  reports, and from phase 3 through pushes it verifies; until then pushes are not tracked.
- Device mode needs an unlocked device online; with none, sealed reads and writes fail with
  `decryption_unavailable`.

### 10.4 Superseded

The build order that stood here assumed a Bridge stays online and that cloud agents add MCP-only
tools for claims. Section 11 replaces it.

## 11. Bridge-less agents: one runtime path for cloud and Bridge agents (plan, 2026-12-22)

Requirement (Tanmay, 2026-12-22): Ninjy must be usable with no agent running on a local machine,
coordinators included. Claude project threads and subagents each play a Ninjy role (coordinator,
worker, reviewer). Each runs a command in its own environment with a token, which polls its
messages and notifications. The design reuses the existing tooling and shares the Bridge agents'
path wherever it can.

### 11.1 What a Bridge agent uses today, and what replaces the Bridge

| Piece | Bridge agent today | Bridge-less agent |
| --- | --- | --- |
| Identity | `agent_instances` row with a `bridge_id` | the same row, external (`bridge_id=''`, `runtime_status='external'`, PR 66) |
| CLI | `./bin/ham-ctl` in agent mode, talking JSONL to the local Bridge | the same `ham-ctl` binary in **direct mode**, talking HTTPS to the Hub |
| Routing | `bridge_agent_route` (`src/bridge/agent_api.odin`): one pure table, method to Hub route | the same table, moved to a shared package (e.g. `src/lib/agentroute`) and used by both |
| Hub auth | bridge token + `X-Heimdall-Instance-Token` (`hit_...`) resolve to `Auth_Context{kind=.Instance_Token}` | a **seat credential** bound to the external instance resolves to the same `.Instance_Token` context with `bridge_id=''` |
| Hub handlers | `/api/v1/agent-actions/*` (chat, lease, task, memory, artifact, topic, automations, ...) | unchanged: the same handlers, the same ownership checks |
| Bridge-local ops | `.Local` routes (`lease.next` adds the git `vcs_base`, `task.branch.register_path`, `bridge.list`) | done by `ham-ctl` itself in the agent's own checkout |
| Vault | delegated keyring: the Bridge seals and opens for the agent | the user's **remote bridge** (Cloudflare chain, section 11.6) seals and opens, through the same device jobs MCP uses (C7: local bridge first, then remote, started on demand) |
| Wake notices | the Bridge types a one-line notice into the PTY | the same payload-free notice is queued as an event in the instance's existing event inbox; `ham-ctl events next --wait 30s` returns it |
| Bootstrap | the Bridge fetches the content-addressed manifest and writes AGENTS.md/CLAUDE.md, skills, memories | `ham-ctl bootstrap --dir <dir>` fetches the same manifest through an instance-authorized route and writes the same files |
| Work and review | `lease next/heartbeat/submit/handoff/block`, `review post` | the same commands, held by the external instance |
| Merge-back | the directory's Bridge merges the task branch | the forge (pull request merge) for Bridge-less chains; a Bridge if the chain has one |

### 11.2 How a thread joins

> **Parked (2026-12-24).** Join codes and seat credentials are parked: an agent joined with a code
> cannot send chat or submit work, because it holds no vault key. External agents use the Ninjy MCP
> connector, which seals and opens text for them. The UI no longer offers the Join code button
> (`JOIN_CODES_OFFERED` in `ExternalAgentPanel.tsx`); the merged hub and `ham-ctl join` code stays in
> place until this is picked up again.

1. The owner (UI) or the cloud coordinator (MCP or `ham-ctl`) creates a seat: an external instance
   of a durable agent in a chain, with a role. This is `instances.attach_external` from PR 66,
   extended to return a one-time **join code** (shown once, short-lived, hashed at rest).
2. In the thread's environment: install `ham-ctl` (release binary from GitHub), then
   `ham-ctl join --hub https://<hub> --code <join code>`. This exchanges the code for a seat credential
   (stored in the sandbox, refreshable, revoked on detach or takeover) and runs `ham-ctl bootstrap`.
3. The thread works with the commands Bridge agents already use: `ham-ctl chat read|send`,
   `ham-ctl lease next`, `ham-ctl task ...`, `ham-ctl review post`, `ham-ctl memory propose`, and
   waits with `ham-ctl events next --wait 30s` (or `ham-ctl watch`, a loop that prints one line per
   notice). Notices still carry no payload: on a notice it runs `chat read` or `lease next`.

A coordinator thread is the same with role `coordinator`: `chains.create` gains a Bridge-less
coordinator option that creates the coordinator seat instead of launching on a Bridge.

### 11.3 What changes in PR 66

Keep: the external instance model, the side table and link history, the refusal guards, attach,
link edit, detach, the REST routes and the chat UI. Keep `inbox.read`/`inbox.send` as the MCP-only
path for clients that cannot run a command.

Later change: `work.start` and `work.finish` give MCP-only clients a claim and a submit for their own
work ([mcp-work-recording.md](mcp-work-recording.md)).

Change, in later PRs (PR 66 can merge as is):
- Binding: today an external instance is bound to the MCP connection that attached it. Add the seat
  credential as a second binding, so an instance attached by the owner or a coordinator can be held
  by a thread that has no MCP connection.
- Drop the MCP-only `claims.*` tools from the earlier plan: claims use `ham-ctl lease` through
  direct mode, the same code Bridge agents run.

### 11.4 Build order

1. Merge PR 66.
2. Seat credentials and direct-mode auth: join code, seat credential, the Hub resolving it to an
   `.Instance_Token` context for external instances only, revocation on detach.
3. `ham-ctl` direct mode: share the route table and implement the `.Local` ops in `ham-ctl`. Seal and
   open go to the Hub as device jobs, served by the remote bridge once C7 lands.
4. Notices into the event inbox for external instances, and `ham-ctl watch`.
5. Bootstrap over direct mode (`ham-ctl join` runs it).
6. Leases for external holders: `lease next/claim/heartbeat/submit/handoff/block` and reviews,
   without stop or relaunch effects (Bridge-only side effects are skipped).
7. Bridge-less coordinator in `chains.create` and in solo mode.
8. Bridge-less merge-back and push verification through the forge (phase 3 of section 9).
9. MCP gaps for MCP-only clients: `automations.*`, conversation read and send.
10. Takeover between Bridge and Bridge-less holders (phases 4 and 5).

### 11.4.1 Built: steps 2 and 3 (2026-12-22)

- **Seats (Hub).** `POST /api/v1/agent-instances/{id}/external/join-code` (the owner's session)
  returns a one-time code `hjc_<seat_id>.<secret>` valid for 15 minutes.
  `POST /api/v1/external-seats/join {join_code}` (no other credential) exchanges it once for a seat
  token `hst_<seat_id>.<secret>`. Table `agent_instance_seats` (migration
  `external_agents_002_seats.sql`) stores SHA-256 digests only; one live seat per instance. A new
  code revokes the earlier seat, and a detach revokes it in the same savepoint.
- **Auth.** A `Bearer hst_...` resolves, in `resolve_bridge_instance_auth`, `resolve_auth_any` and
  `resolve_auth_or_bridge_token`, to the same `Instance_Token` context a Bridge relay produces, with
  `bridge_id = ''`, for an attached external instance only. It is refused on user APIs, with an
  instance assertion header, in the query or body, and for any other instance named in the body.
- **Shared route table.** `bridge_agent_route` moved to `src/lib/agentroute`; the Bridge keeps its
  names as aliases.
- **ham-ctl direct mode.** `ham-ctl join --hub <url> --code <code>` (or `HEIMDALL_JOIN_CODE`)
  writes the seat file (owner-only; `--seat-file`, `HEIMDALL_SEAT_FILE` or
  `~/.config/heimdall/seat.json`; or `HEIMDALL_HUB_URL` + `HEIMDALL_SEAT_TOKEN`). With a seat and no
  Bridge endpoint, agent commands go through the shared table straight to the Hub. A Bridge endpoint
  always wins.
- **UI.** The external agent strip has a "Join code" button that shows the command once.

Not yet (later steps): notices in the event inbox (the agent polls `chat read` and `lease next`),
bootstrap files, the lease git enrichment and TASK.md (lease verbs are relayed without them),
Bridge-local ops (topics, recall, search, shell, runs, vault, app seal answer `bridge_required`),
and opening sealed text (section 11.6). Holding leases as an external instance is step 6: the Hub
accepts the calls, but the lease engine's Bridge-side effects have not been reviewed for external
holders.

### 11.5 Limits

- The thread's environment must reach the Hub over HTTPS (its network allowlist must include the
  Hub host) and fetch `ham-ctl` from GitHub releases.
- Sealed text needs a party that can open it. Without a local device that is the user's remote
  bridge (section 11.6), so sealed chat and task text wait on C7 and C11. Hub hosted decryption works
  meanwhile with owner consent, but C8 plans to retire it.
- Threads are never woken: they poll with `events next --wait`, at most one long-poll per call.
- Running and testing code happens in the thread's own sandbox. Heimdall does not see it until a
  push, which phase 3 verifies.
- Human gates stay human: required approvals, memory approval, permission escalation, app secrets,
  deletes, vault and device approval.

### 11.6 The remote bridge (Cloudflare chain) and what this plan depends on

Chain `chain_18f24b0d15a4b5c8` ("Cloudflare short-lived bridges", active, read 2026-12-22) builds an
on-demand **remote bridge** per user: the unchanged `ham-bridge` in one Cloudflare Container, with a
Worker and one Durable Object per user, asleep and free when idle. Plan P-cloud3 (approved
2026-12-22) makes it usable with only a browser and no local bridge at any step. This plan uses it
for decryption instead of a separate path.

What it covers:
- The remote bridge is a vault device of kind `remote_bridge` with a standing epoch wrap and a split
  wrap key (Cloudflare half plus a hub-released half), so it unlocks at boot with no device online.
  The hub process and database never decrypt (REQ-CLD-11).
- The Hub starts and stops it through the Worker, with idle stop after 5 minutes (REQ-CLD-2, -4).
- It runs Claude agents and coordinators when no local bridge exists, logged in with a subscription
  token or an API key set up from the browser (REQ-CLD-3, -9, -10), plus a sealed Git token (C12).
- C7: MCP device jobs go to a local bridge first, then the remote bridge, started on demand.
  C8: hosted MCP grants migrate and hub hosted decryption is deprecated (needs user sign-off).

State on 2026-12-22: C0 spike, C11.1 to C11.3 and the P-cloud3 plan are done. C11.4 (wrap fetch
and hub half) is in progress with changes requested. C1, C2 and C12 are ready. C3 to C6, C9, C10 and
C11.5 are in backlog. C7 and C8 are deferred until after that milestone (user decision D2).

What the cloud agents work depends on:
- **Decryption:** C11 (unlock with no device), C1 and C2 (start on demand) and C7 (device jobs reach
  the remote bridge). Until C7, sealed text for cloud agents needs hosted decryption consent.
  `inbox.read` and `inbox.send` in PR 66 already run as device jobs, so they move to the remote
  bridge with C7 and need no change.
- **Two ways to run with no local machine:** agents launched on the remote bridge (the Cloudflare
  chain's own path, a full Bridge agent) and Claude threads holding external seats (this plan). They
  share the Hub routes, leases, inbox and decryption. A thread is the better fit when the work
  should happen in the thread's own sandbox. The remote bridge fits when Heimdall should run the
  agent.
- **Merge-back:** with a remote bridge online, its git and Git token (C12) can merge-back for
  Bridge-less chains, so step 8 can use it before forge verification exists.
- **Bridge-less coordinator (step 7):** the Cloudflare chain places coordinators on the remote
  bridge, so a thread coordinator is only needed when the user wants the coordinator to be a thread.

Order change: steps 2 to 6 do not wait on the Cloudflare chain. Sealed text through direct mode
waits on C7, or uses hosted consent until then. Nothing in this plan changes that chain.

## 12. Ninjy without a local agent: ordered fixes (plan, 2026-12-24)

Goal (user, 2026-12-24): Ninjy is usable with no local agent. Cloud threads (claude.ai, Claude
Code on the web, ChatGPT, any MCP client) track their work in Ninjy by default, Ninjy knows the
work was done by an external agent, and nothing needs a coordinator on a laptop.

### 12.1 What we start from

- **MCP is always on.** The Ninjy MCP server runs through the Cloudflare remote bridge, so a
  device-backed MCP call no longer needs a laptop. P-cloud4 M0 (an MCP call waits for the cloud
  bridge to wake, then sends a fresh signed job), M2 (cold start under 8 s) and RC1/RC1b/RC3
  (recall on the cloud bridge) are done, the branch is on main and v0.5.168 runs on the VPS.
- **C7** (MCP local first, then remote) is therefore met for the "is a device there" half: the
  remote bridge is the always-present device. What C7 still owes is the order (use an awake
  local bridge first) and a clear answer when the owner has no cloud bridge (not on the
  Hobbyist plan): MCP calls that need decryption fail with a named reason instead of hanging.
- **C8** (move hosted grants to the cloud bridge, then remove hub-side decryption) and **C10**
  (end-to-end with local-first fallback) are still backlog. Nothing below waits on them, but
  C8 removes the last reason an MCP client needs "hosted decryption" consent, so it should land
  before we tell users "MCP only" is the default.
- **RC2/RC4** (recall ready after a wake; semantic recall on the cloud bridge) are open. Until
  RC2, the first memory search after a cold start can come back thin; external agents see this
  as "no memories" rather than an error (edge case E9).
- **Decided 2026-12-24:** MCP gets `work.start` and `work.finish` (the open card in the MCP
  audit thread was answered "Add work.start and work.finish"). That thread is building both
  tools on PR 80's branch, together with the task page naming the external agent instead of the
  user. This plan depends on that work and does not repeat it (step F1 below).
- **PR 76** (open): join codes, seat tokens and `ham-ctl` direct mode, so a thread that can run
  commands joins as a real agent instance without a Bridge.

### 12.2 Two kinds of cloud agent, one record

| Client | Can run commands? | Joins with | Records work with |
| --- | --- | --- | --- |
| claude.ai chat, ChatGPT, Claude Desktop chat | No | MCP connection only | `work.start` / `work.finish`, `tasks.comment` |
| Claude Code (web/CLI), Codex cloud, any shell | Yes | `ham-ctl join` (seat, PR 76) or MCP | `ham-ctl lease ...` as a full worker, or `work.*` |

Both end in the same place: an `agent_instance` with `runtime_status='external'`, an
`agent_instance_external` row carrying the conversation link and client, and task events whose
actor is that instance. The task page, the chain graph and the fleet view read that record; they
never guess from the connection.

### 12.3 Ordered fixes

Each step is one small PR from main. Steps marked (dep) belong to other threads.

| # | Fix | Why | Depends on |
| --- | --- | --- | --- |
| F1 (dep) | `work.start` / `work.finish` MCP tools; task comments and events show the external agent, not the user | Gap 1 and 4 of the MCP audit; the base every later step reads | PR 80 thread |
| F2 | Land PR 76 (seats + direct mode) | A command-capable thread becomes a real instance with its own token | none |
| F3 | Revoking an MCP connection or a seat detaches its external instance (`connection_revoked`, already named in the domain, not wired) | Today a revoked connection leaves the instance attached, and the next attach answers `external_already_attached`; the user cannot rejoin | F1 |
| F4 | Re-attach by conversation link: `attach_external` / `work.start` with the same owner, agent and conversation URL returns the existing instance instead of a conflict; a different URL for the same agent and chain still conflicts unless `takeover=true` | Duplicate records across sessions; `request_id` dedupes only per connection | F1, F3 |
| F5 | `work.start` without an `agent_id` creates or reuses one durable "external" agent per owner and client (template `external`, no launch) | `attach_external` needs an existing durable agent, which a chat client cannot create cleanly | F1 |
| F6 | External lease holders: an external instance can `lease next/heartbeat/submit/handoff/block` over MCP (`tasks.control` verbs) and seats (already relayed by direct mode); gate and review rules unchanged | Gap 2: an outside agent cannot claim, submit or close a task today | F1, F2 |
| F7 | `tasks.create` / `chains.create` take `launch: none|bridge` (default `bridge` keeps today's behaviour); `none` publishes the task or chain with no coordinator and no Bridge selection, for external agents to claim | Over MCP, creating a chain always launches a coordinator on a Bridge | F6 |
| F8 | Activity state for external work: `active` (heartbeat or tool call within the window), `quiet` (no activity past the window), `finished` (only from `work.finish` or `lease submit`). Never show `done` from silence | A session that ends halfway must read "quiet", never "done" | F1 |
| F9 | Event inbox notices for external instances (section 11.4 step 4): chat messages to an external instance land in its inbox, readable by `chat read` and `events.wait`; MCP description says "poll, you will not be woken" | External agents work pull-only; today chat does not reach the NATS inbox | F2 |
| F10 | Bridge-less coordinator (11.4 step 7): a chain with `launch: none` names an external instance as its coordinator; `task-chain complete` works over MCP and seats | A chain must finish without a local coordinator | F6, F7 |
| F11 | Merge-back without a local Bridge (11.4 step 8): external work reports a pushed branch or PR (`work.finish links`, `lease submit --branch`); the hub records "pushed, not merged" and merge-back runs on the cloud bridge (C12 git tokens) or stays a PR for the user | Ninjy must know the work was pushed, and merge cannot need a laptop | F6, C12 (done) |
| F12 | Takeover both ways (11.4 step 10): an external instance takes over a Bridge agent's task (Bridge agent stopped, work resumes from the last pushed commit), and a coordinator or the user hands it back to a Bridge or cloud-bridge agent | User requirement from the original plan | F4, F6, F11 |
| F13 | MCP description pass: tool and server text tells agents to call `work.start` at the start of any tracked work and `work.finish` at the end, to poll for messages, and that they are recorded as external | Agents should use Ninjy for tracking by default | F1, F6, F9 |

F1 to F5 make the record right; F6 to F11 let cloud agents do the whole job; F12 and F13 finish
the user-facing story. F2, F3, F5 and F8 can run in parallel once F1 lands.

### 12.4 Edge cases

- **E1 Revoked or expired connection mid-task.** The instance detaches (F3); its work claim stays
  waiting with a `connection_revoked` note, so the user can reassign or the agent can rejoin
  with the same conversation link (F4). The claim is never silently dropped.
- **E2 Same conversation, many connections.** Claude.ai can open a new MCP session per chat turn.
  Identity is owner + agent + conversation URL (F4), not the connection; `request_id` stays
  the retry key inside one call.
- **E3 Same agent, two conversations.** Second `work.start` on the same task without `takeover`
  answers a conflict that names the current conversation link, so the user can open it.
- **E4 No conversation link.** Some clients cannot report their URL. `work.start` then records
  the client name and connection id; the task page shows "external (no link)" and F4's reuse
  falls back to connection id.
- **E5 Session ends halfway.** Shown as `quiet` after the window (F8); the claim stays; a
  heartbeat or tool call makes it `active` again; only `work.finish`/`submit` ends it.
- **E6 work.finish without work.start, or twice.** The first is answered with a clear error;
  the second with the same `request_id` returns the first result; with a new `request_id` it
  is refused as `already_finished`.
- **E7 External agent claims review.** Authors never review their own work, and an external
  instance has no review authority unless a fleet review role names its durable agent; the
  MCP server text already says "no review approval authority" and stays.
- **E8 Seat token used as a user.** Already refused (`a seat token cannot call user APIs`).
  A seat and an MCP connection for the same instance are two credentials; revoking either
  detaches (F3), and the UI shows both.
- **E9 Cold cloud bridge.** First device-backed call waits for wake (M0, done); recall may be
  thin until RC2. Calls that need decryption on an owner with no cloud bridge fail with a named
  reason (C7 remainder).
- **E10 Pushed but not merged.** F11 records it; dependents wait on merge-back, not on submit.
  A force-pushed or deleted branch after submit shows as a merge-back conflict, never as done.
- **E11 Takeover of a running Bridge agent.** The Bridge agent is stopped first, its claim is
  handed off, and the external instance starts from the last pushed commit; unpushed local work
  on the Bridge is reported as possibly lost, not hidden.
- **E12 Chain with no coordinator.** A `launch: none` chain with no external coordinator still
  shows in the UI; `task-chain complete` is allowed for the user and the named external
  coordinator only.

### 12.5 Limits that stay

- External agents cannot be woken; they poll (`chat read`, `lease next`, `events.wait` with a
  budget). Any "notify" is an inbox entry, not a nudge.
- MCP-only clients cannot run builds or tests themselves; their `work.finish` says what was and
  was not checked, and Ninjy shows that as reported, not verified.
- Merge-back is either the cloud bridge (C12) or a PR the user merges; the hub never merges on
  its own host.

### 12.6 Waking external agents (added 2026-12-24, not approved for building)

A test of a Claude scheduled task's API trigger showed that the Hub can start a cloud session with no
Bridge. Each wake starts a new session that cannot see the earlier thread, and the first action came
about 5 seconds after the call, with no connectors attached. The research write-up is the "wake"
artifact from the research thread. "External agents are never woken" (10.3, 11.5, 12.5) therefore
becomes "external agents are woken by starting a new session, never by typing into an old one".
These entries go after F6:

| # | Fix | Changes |
| --- | --- | --- |
| F6a | Runs for external agents: a wake is claimed by the first session that asks (first claim wins); a new session can take over a quiet run of the same agent; each run gets a key, and writes from an older run's key are refused; the run ends with a handoff note | F4: a session that claims a wake takes over the same external instance, chat and task claim without `takeover=true`. Builds on PR 80's `work.start` / `work.finish`. Accept the provider's session id (for example `CLAUDE_CODE_REMOTE_SESSION_ID`) as well as the conversation link |
| F6b | Wake service with the Claude API trigger: one pending wake per agent, queued within the provider's limits (about 30 starts an hour per task and 100 per account), never retrying an ambiguous call automatically | F9 queues the notice and calls this service; polling stays the fallback |
| F6c | Automations: Actions can target external agents (today `instance_plan` ends the run with `no_placement` because there is no Bridge), and message and task events become triggers | none |
| F6d | Later: MCP events for ChatGPT, MCP tools for Actions, and an optional wake from a Bridge (`claude -p ... --cloud <session>`, which would need an exception to X2) | none |

F13 then says: register a wake method if the client has one, otherwise poll. Before stopping, push,
leave a handoff note and check for more work. Whole chains with no Mac still need F6 and F10.
The seat token's route allowlist (PR 76, `seat_scope.odin`) stays closed to chain-wide writes until
F10 adds a check scoped to the seat's own chain.

### 12.7 Pull work: external agents fetch and finish tasks on a schedule (requirements, 2026-12-24)

Tanmay's choice (2026-12-24): pull now, Hub-started wakes later (12.6 stays future). A provider-side
scheduled run (a Claude scheduled task, a Codex cron, any MCP client on a timer) asks Ninjy what work
needs an external agent, takes one item, does it and submits it. One way to take and finish a task:
PR 80's `work.start` / `work.finish` over MCP, and `ham-ctl lease claim` / `lease submit` over a seat
(PR 76). Both call the same engine verbs, so the records are the same.

**Which work is external.** A chain's fleet row gets `runner = "external"`: this agent works in this
chain only as an external agent. The matcher never launches a Bridge instance for an external-runner
row, for first work or for rework. Leases and reviews follow the normal rules otherwise. A task is
"external work" when its assignee's fleet row is external-runner. (PR 80 marks its record chains with
a paused fleet row; R1 replaces that with `runner = "external"`, so pause keeps its user meaning.)

Requirements:

| # | Requirement |
| --- | --- |
| R1 | Fleet rows carry `runner`: `bridge` (default, today) or `external`. Settable from the chain's fleet UI and over MCP (`chains.configure`). The matcher, idle timers and placement recovery never launch or restart an external-runner row. |
| R2 | The task page and board show "External agent" on external work. With an external instance working on it, they show its label, kind and a link that opens its session (the sealed `conversation_url`, decrypted on the device like other sealed fields). Without one, they show "Waiting for an external agent". |
| R3 | MCP `work.pending` (read-only, `mcp:tasks:read`) lists external work across the caller's chains: `ready` and rework-ready tasks, and in-progress or in-review tasks held by an external instance. Each item has task_id, chain_id, title, state, priority, `status` (`unclaimed`, `claimed`, `in_review`, `changes_requested`), and for a held or last-held item the agent_instance_id, `session_id`, label and conversation link. Filters: `session_id`, `unclaimed_only`, `chain_id`, `project_id`. Most checks find nothing, so the empty answer is short (`{"items":[]}`). Workflow tasks and tasks with an output contract are left out (PR 80 refuses them). |
| R4 | `work.start` with a task_id on unassigned or unclaimed external work claims it atomically (one engine lease claim in one unit of work; the second run gets `conflict: task_in_progress`). If the task has no assignee, the claim assigns it to the caller's external agent in the same unit of work. |
| R5 | One fetch returns what the agent needs to start: the task brief (goal, acceptance, inputs), `requirements_revision`, repository and branch (the delivery workspace), earlier handoff notes and submit summaries, and the latest review feedback. `work.start` returns it; `work.pending` items carry enough to choose. |
| R6 | The external instance records `session_id` (provider session id, for example `CLAUDE_CODE_REMOTE_SESSION_ID`), as a lookup key only. Proof that a later call holds the task is a run key issued by `work.start` and stored hashed (12.6 F6a), never the session id or link. |
| R7 | Finish: `work.finish` records PR or commit links and runs the normal submit and review gate. User approvals stay the user's. A later scheduled run may finish the work if it presents the run key. |
| R8 | Rework: when changes are requested, the task stays external work and goes back to the last external holder (recorded on the task, since `work.finish` detaches the instance). `work.pending` lists it as `changes_requested` with that session. It is offered to other sessions (`unclaimed`) only when that holder's instance was detached or revoked by the user, or after the user reassigns it. |
| R9 | Quiet sessions: a claim with no activity past the chain's quiet window shows `quiet` in the UI and in `work.pending`, never done. Takeover of a quiet claim needs the run key or the user (12.6 F6a); intake runs do not steal it. |
| R10 | An MCP-only client can do the whole loop: `work.pending`, `work.start`, `tasks.comment` for progress, `work.finish`, and `work.pending` again for rework, with no ham-ctl. |

Build order: R1 + R2 (one PR), then R3, then R5 + R6, then R4 + R7 + R8 (edits to `work.start` /
`work.finish`, after the PR 80 follow-up lands; agreed with that thread), then R9.

Status: R1 + R2 merged (PR 81). R3 is built as `work.pending` (scope `mcp:tasks:read`): records of
kind `pending_work` with the task and chain titles and the holder's label and link sealed; status
`unclaimed`, `queued`, `claimed`, `changes_requested`, `in_review` or `blocked`; filters `chain_id`,
`project_id`, `agent_id`, `agent_instance_id` (R6's `session_id` lookup replaces it later) and
`unclaimed_only`; an empty list is answered without a decrypting device. Records that `work.start`
opens now use an external-runner fleet row instead of a paused one; `work.finish` still accepts a
record opened with a paused row.

Findings while building the rest:
- R4 needs no code: a published task always has an assignee (REQ-SCHED-3: publish and task
  creation refuse `assignee_required`; only drafts may lack one), so "no external agent yet" is a task no session holds, which `work.pending`
  lists as `unclaimed` and `work.start task_id` claims.
- R6/R7: `work.finish` checks the calling connection, which is the OAuth grant (`Access_View.grant`),
  not one conversation. A later scheduled run on the same connector authorization shares that grant,
  so it can finish the work; no separate run key is needed. Whether a client's scheduled runs reuse
  one authorization is up to the client. A different connector or a re-authorized
  one is a new grant and is refused (`external_not_bound`).
- R5/R8: `tasks.get` now carries `changes_requested_by`, `changes_requested_attempt_no` and
  `changes_requested_summary` (opened like other task text) while the rework for the last review that
  asked for changes is open; findings stay in the task pack, so rework is one fetch. Rework of an external-runner task
  is never launched on a bridge (a task taken from an ordinary row is reworked by its bridge agent); `work.pending` names the session that did it (`changes_requested`),
  or the attached session it waits for (`queued`).

Fixes from the MCP usage review (2026-12-29, issue list N3 to N6):
- N3: `work.finish` requires `agent_instance_id` (the session `work.start` returned). The grant alone
  cannot tell one conversation from another, so a finish without it was accepted for whichever session
  of the connection held the task. A later run without memory gets the id from `work.pending`.
- N4: `work.pending` lists a task whose bridge holder is still being stopped after a takeover as
  `takeover_pending` (not `unclaimed`, and not in `unclaimed_only`), the same code `work.start` refuses
  it with. `rework` follows the task fold's `rework_open` (the last verdict asked for changes and no
  submission, cancel or reopen answered it), so it stays true after a recovery or an answered block.
- N5: the `recovery_managed` refusal no longer says cancelling the recovery task lifts the block:
  cancelling parks the task on the user (`recovery_cancelled`), and only their answer then frees it.
- N6: the hub still cannot tell a session that ended from one still busy in an overlapping run.
  `work.pending` rows carry `holder_last_seen_at` and a resumed `work.start` returns
  `session_last_seen_at`; the session's own `work.start` resume and `tasks.comment` on its task refresh
  it, and the texts tell a run to leave a recently active session alone.

### 12.8 Scope cut: MCP is the one way in (2026-12-24)

Tanmay's choice (2026-12-24): park join codes and seats, cut complexity, and focus on the end result.
**End result:** an external agent on the Ninjy MCP connector, including a scheduled run with no
memory, finds work (`work.pending`), takes it (`work.start`), records progress (`tasks.comment`),
submits it (`work.finish`) and handles requested changes. Ninjy shows which session does it and links
to that session.

**Needed, and where it stands**

| Item | State |
| --- | --- |
| F1 `work.start` / `work.finish`, external attribution | Done (PR 80) |
| R1 + R2 external-runner rows, task page and board show the external agent and its link | Done (PR 81, 86, 87, 88) |
| R3 `work.pending`, R4 claim, R8 rework offered to any session once its session is gone, R10 MCP-only loop | Done (PR 85 to 88) |
| R5 one fetch: brief, revision, review text and findings, previous report | Done (PR 87) |
| R7 + resume: a later run continues an unfinished task by passing `holder_agent_instance_id`; only that session finishes it | Done (PR 87, 88) |
| F3 removing a connection frees its sessions' tasks | Done (PR 87) |
| Takeover of a Bridge agent's waiting claim (F12, one way) | Done (PR 86); waiting on an offline bridge is explained (PR 88) |
| F13 tool texts that make agents track work by default | Done, reworded with each PR |
| Inbox for external agents (`inbox.read` / `inbox.send`, F9 for MCP) | Done, question options included (PR 88) |

**Later (not needed for the end result)**

- F2, seats and `ham-ctl` direct mode, and section 11.2 join codes: parked. The code stays; the UI
  does not offer join codes.
- F4 re-attach by conversation link, R6 provider session id and run keys: resume by
  `agent_instance_id` covers the scheduled-run case.
- F6 lease verbs for external instances over MCP: `work.start` and `work.finish` cover it.
- F7 and F10 are done as `runner: external` on `chains.create`, `tasks.create` and `tasks.update`
  ([mcp-capabilities.md](../mcp-capabilities.md#who-does-the-work-runner)).
- F8 / R9 quiet sessions, F6a to F6d wakes and automations, F11 cloud merge-back, F12 hand-back
  from an external session to a Bridge agent (the user can switch the row back and reassign).
