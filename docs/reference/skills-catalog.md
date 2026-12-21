# Skills catalog, installs and usage

Heimdall keeps one catalog of every skill an owner's agents can receive, lets
the owner install catalog skills at four scopes, delivers them to every bridge
and provider (at launch and to running agents), and records when agents load
them. The design and its rationale are in
[plans/skills-catalog-and-usage.md](../plans/skills-catalog-and-usage.md);
this page describes what exists.

## Model

| Source | Slug | Editable | How it reaches agents |
| --- | --- | --- | --- |
| `builtin` | the compiled slug (`contracts.AGENT_SCAFFOLD_SKILLS`) | never (REQ-SKILL-8) | always, to every agent |
| `memory` | `mem-<memory id>` | in Memory only | approved `skill` memories, by memory targeting |
| `user`, `imported` | owner-chosen, `[a-z0-9-]{1,64}` | by the owner | by installs |

- The **slug** is the identity: unique per owner across all sources, the
  directory name in the agent's skills folder, and the search key. It is plain
  text on the Hub. Built-in slugs and the `mem-` prefix are reserved.
- A catalog skill has immutable **revisions** (`skill_revisions`). Any change
  to title, description, body or files appends one. Archive removes a skill
  from every agent but keeps its history and usage (there is no delete).
- An **install** (`skill_installs`) makes a catalog skill available at one
  scope: `global` (all agents), `project`, `template` (role) or `agent`. One
  install exists per skill and scope; writing it again updates it. For an agent
  the **most specific install wins** (agent > template > project > global), so a
  disabled narrower install is an exclusion ("everyone except the reviewer
  role"). `pinned_revision` 0 follows the current revision.
- Converting a memory skill (plan ticket T9) copies it into the catalog and
  archives the memory. Memory targeting ANDs its lists; installs OR their
  scopes, so only targeting that maps exactly converts automatically; anything
  else needs the owner to choose the scopes (plan §2.6).

Limits: body 256 KiB of plaintext, 16 extra files and 1 MiB, 2 MiB of sealed
text per revision, 500 catalog skills per owner, 100 catalog and memory skills
delivered to one agent (the rest are skipped with a bridge diagnostic).

## Sealing rule

Title, description, body and files are **vault-sealed**; slug, source, status,
revision numbers, installs and usage are not.

- The Hub refuses unsealed text on create and edit (`skill_not_sealed`), using
  the same whole-envelope check as agent memory proposals. The only exception
  is an owner with no vault enrolled, matching the bridge's vaultless mode.
- The Hub never holds plaintext. It stores and serves ciphertext; the browser
  seals and opens it, and each bridge decrypts with its own keyring when it
  writes the skill into a run directory. A vault bridge refuses unsealed skill
  content; a bridge whose vault is locked skips the skill and reports
  `vault_locked`.
- MCP and search follow the same rule: see below.

## Delivery

- **New launches.** The agent manifest lists the effective catalog set after
  built-in and memory skills, as `{name: <slug>, hash: <blob hash>}`, only for
  bridges that advertise `catalog_skill_v1`. Blobs
  (`heimdall.catalog-skill.v1`) are rendered from `skill_revisions`, not the
  fragment cache. The bridge always generates the frontmatter from slug and
  description.
- **Running agents.** Installing, disabling, pinning, revising or archiving a
  skill sends each affected bridge a `skills_sync` frame (instance ids only).
  The bridge refetches the manifest and applies a skills-only diff to the run
  directory, then queues one inbox notice per added skill. Bridges re-sync every
  running instance when they reconnect, so an offline bridge converges.
- **Delivery state.** After each materialization or sync the bridge reports the
  instance's full delivered table; `GET /api/v1/skills/<slug>` shows it per
  bridge (`deliveries`).

## Usage

Each skill load by an agent is one row in `skill_usage_events`: skill (kind and
ref), revision, agent, instance, chain, task, project, bridge, provider, signal
and time. A daily rollup (`skill_usage_daily`) counts loads and deliveries.

- **Capture** happens on the bridge, at `tool.start` in extension ingest, for
  every provider and transport. A load is a `Skill` tool call naming a delivered
  slug, a read of `<skills dir>/<slug>/SKILL.md`, or a shell command containing
  that path. Only skills Heimdall delivered can match. Repeated matches within
  60 seconds coalesce into one event.
- **Quality** per provider and transport (`exact`, `best_effort`,
  `not_tracked`) comes from the compiled table `skill_usage_quality` in
  `src/contracts/skill_catalog.odin` and is returned with every usage report.
- **Privacy.** An event holds ids, provider, signal and time only, never tool
  input, file paths, command text, prompts or skill content. Usage is
  first-party product data like the memory usage counters, so it is not gated
  by the telemetry opt-in. It is the one durable exception to the
  no-extension-history rule in
  [transient-extension-signals.md](../transient-extension-signals.md).
- **Retention.** Raw events are kept 90 days; daily rollups are kept
  indefinitely.

## Surfaces

### Web UI

Skills (after Memory in the navigation): the catalog list, detail with
revisions, installs, per-bridge delivery and usage, create/edit/import, and the
install dialog. Full-text search over titles and bodies runs in the browser over
the decrypted list.

### REST (owner session)

`GET/POST /api/v1/skills`, `GET/PATCH /api/v1/skills/<slug>`,
`POST /api/v1/skills/<slug>/archive|restore`,
`GET /api/v1/skills/<slug>/revisions`,
`GET/PUT /api/v1/skill-installs`, `DELETE /api/v1/skill-installs/<install_id>`,
`GET /api/v1/skill-effective?agent_id=&project_id=`,
`GET /api/v1/skill-usage` (`group_by=day|skill|agent|provider|chain`) and
`GET /api/v1/skill-usage/events`. Errors: `slug_invalid`, `slug_taken`,
`skill_read_only`, `skill_not_sealed`, `skill_limit_reached`,
`revision_conflict`, `skill_too_large`.

### `ham-ctl`

Agents: `ham-ctl skill list [--installed]` and `ham-ctl skill show <slug>`
(read-only; the bridge decrypts). Agents cannot install skills; an agent that
wants a new skill proposes a `--type skill` memory, which keeps the owner's
approval gate (REQ-SKILL-9). The owner's `ham-ctl skill` also has
`install|uninstall|enable|disable|usage`. Creating skills from the CLI is not
available (it has no owner-side sealing path).

### MCP

| Tool | Capability | What it does |
| --- | --- | --- |
| `skills.list` | `mcp:skills:read` | The merged catalog sorted by slug; filters `source`, `status`, `installed`; keyset paging (default 50, maximum 100). |
| `skills.get` | `mcp:skills:read` | One skill by slug: body, title, description, revision, installs and per-bridge delivery; `revision` reads an older revision. Extra files are not returned (`files_omitted`). |
| `skills.usage` | `mcp:skills:read` | The grouped usage report with per-provider quality, or with `events: true` the raw events newest first (default 50, maximum 200). |
| `skills.install` | `mcp:skills:write` | Install or change the install of a user-added skill at one scope (`enabled`, `pinned_revision`). Built-in and memory skills answer `skill_read_only`. |

- The two capabilities are appended to the signed consent order after
  `mcp:topics:write` (`vault.CONTROL_SCOPE_CAPABILITIES`,
  `src/ui/utils/mcpCapabilities.ts`), so existing grants gain nothing, and
  write never implies read.
- Every call runs through the skill service as the owner, so ownership, the
  read-only rules and install target checks are the REST rules. Another owner's
  skill, project, role or agent answers the same fixed `not_found` text as a
  missing one.
- Replies are built on the Hub. Only sealed title, description and body travel
  through the device or hosted read relay, as `skill` records keyed by slug,
  and are merged back by `mcp.skills_merge`, which fails closed: a reply never
  holds a `vault:v2:` value. Usage, installs and built-in text need no
  decrypting party.
- Uninstalling, creating, editing and archiving stay in the UI and the owner's
  `ham-ctl`.

### Search

The `skill` search type (alias `skills`) covers built-in skills (slug and
compiled text, every owner) and the caller's own catalog skills **by slug
only**, routed to `/skills/<slug>`. Archived catalog skills are found with the
sublabel "archived catalog skill". Memory skills stay under the `memory` type.
Typed parent filters exclude skills, which have no parent.

## Code map

| Concern | Files |
| --- | --- |
| Contracts | `src/contracts/skill_catalog.odin`, `src/ui/api/skillCatalog.ts` |
| Tables | `src/hub/repository/sqlite/migrations/skills_001_catalog.sql`, `skills_002_usage.sql` |
| Catalog, installs, usage queries | `src/hub/service/skill/` |
| REST | `src/hub/transport/http/skills_handlers.odin`, `skill_install_handlers.odin`, `skill_usage_handlers.odin` |
| MCP | `src/hub/service/mcp/skills.odin`, `src/hub/app/mcp_skills.odin`, `src/hub/transport/http/mcp_skills_arguments.odin` |
| Search | `run_skill_search` in `src/hub/repository/sqlite/search_repo_sqlite.odin` |
| Bridge delivery and capture | `src/bridge/bootstrap_skill.odin`, `src/bridge/extension_ingest.odin` |
