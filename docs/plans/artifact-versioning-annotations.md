# Implementation Plan: Artifact Versioning, Targeted Patches, Anchored Annotations & `@mention` Notifications

## 1. Outcome & Scope

Upgrade Heimdall's artifact system from immutable single-shot blobs to **versioned, surgically patchable, collaboratively annotatable artifacts** across Hub (`src/hub`), Bridge (`src/bridge`), CLI (`src/ctl`), MCP (`src/hub/service/mcp`), and UI (`src/ui`) — establishing the exact foundation needed for a future spatial artifact board.

### In Scope
1. **Artifact Versioning (`v1..vN`)** — Stable `art_...` identity with immutable encrypted version snapshots, optimistic concurrency (`base_version`), per-version `change_summary`, rollback (as a new version), `artifact://<id>@vN` pinned links, and UI version switcher + diff view.
2. **Token-Cheap Targeted Reads & Edits** — Client-side `ham-ctl` (and MCP) `outline`, scoped `read`, `--with-context` comment reads, and atomic `patch` operations (`replace_text`, `replace_lines`, `replace_section`, `json_patch`, and per-member `html-bundle` `patch_file`/`put_file`/`delete_file`/`rename_file`) so small edits in large artifacts consume ~50–150 tokens instead of thousands.
3. **Anchored Comment Threads** — Resolvable threads (`open` | `resolved` | `outdated`) bound to `artifact_version` with resilient typed anchors:
   - **Markdown / text / diff / json:** W3C-style text quote + prefix/suffix context (+ fallback line range) with cross-version fuzzy re-anchoring.
   - **Image / Video:** normalized `0.0..1.0` bounding box (+ optional `timestamp_ms` for video).
   - **HTML bundle (`html-bundle`):** multi-signal anchor (`page_path` + semantic `#id`/`[data-*]`/CSS selector + `text_quote` + fallback normalized `bbox` & `viewport_width`), picked via a **host-side transparent overlay** that preserves `sandbox="allow-same-origin"` (no `allow-scripts`) and Safari/WebKit compatibility.
4. **Hub-Blind `@mention` Tagging & Batched Notifications** — Client-parsed plaintext `mentions` routing metadata alongside vault-sealed comment prose, delivering durable event-inbox + zero-payload agent wake notices, with GitHub-PR-style **batched review submission** so multi-pin feedback triggers one coherent agent wake.

### Out of Scope (Deferred to Future Phase)
- Spatial infinite-canvas **Artifact Board** (Phase 3, will build directly on these versioned `art_...` IDs, threads, and `@mention` pipeline).
- Content-addressed per-member file blob splitting for `html-bundle` ZIPs in SQLite (v1 keeps each version's ZIP archive byte-identical with `(owner_user_id, sha256)` dedup; per-member blob splitting can follow if multi-version large-bundle storage grows noticeably).
- Replacing Task System v2 review verdicts (`approve` / `request_changes`); artifact comments remain feedback/discussion, with an optional UI shortcut to reference open comments during review.

---

## 2. Constraints & Repository Baseline

- **Base branch & PR tracking (`origin/main` → Draft PR):** `/Users/tanmayvijayvargiya/heimdall-agent-manager` is currently checked out on `dev/cp5-run2` (109 commits behind `origin/main` `152ba0b05` / `v0.5.160`). Immediately after plan approval:
  1. Fetch latest `origin/main` and create a dedicated feature worktree `/Users/tanmayvijayvargiya/heimdall-artifact-collab` on branch `feat/artifact-versioning-annotations`, leaving `dev/cp5-run2` untouched.
  2. Point this chain's directory to the new feature worktree so every worker task merges into `feat/artifact-versioning-annotations`.
  3. Commit the approved plan doc (`docs/plans/artifact-versioning-annotations.md`), push the branch to `origin`, and open a **Draft GitHub PR** (`feat/artifact-versioning-annotations` → `main`) via `gh pr create --draft`.
  4. After each task (`T1`–`T7`) passes Opus review and merges into `feat/artifact-versioning-annotations`, push to `origin` and update the PR description checklist + verification log. Mark the PR ready for review after `T7` passes; never merge to `main` without explicit user approval.
- **Fleet:** Configured on `brg_18ef88801525dbe1` (`Tanmays-Mac-mini.local`) with `worker` (`agt_18dbb3d25b612dcd`, capacity 2), `reviewer` (`agt_18dbb3d25c4e8afe`, capacity 2), and `UX & Design Reviewer (opus)` (`agt_18eb04f17759249e`, capacity 2) all pinned to `claude` / `opus`. Every UI task (`T5`, `T6`) requires review by **both** `reviewer` and `UX & Design Reviewer (opus)` to guarantee strict Ninjy design-system compliance.
- **Zero-knowledge Vault boundary (`vault:v2:...`):**
  - **Sealed client-side:** version content payload, `change_summary`, comment/reply bodies, anchor `text_quote`/`prefix`/`suffix`.
  - **Plaintext structural metadata:** `artifact_id`, `version_no`, `size_bytes`, `sha256`, `thread_id`, `status`, `anchor_kind`, numeric bbox/line/viewport/timestamp coords, `page_path`, `selector`, `mentions[]` (`kind`, `id`), timestamps.
  - Because `ham-hub` never sees plaintext, both **targeted patching** and **comment context extraction** execute locally in `ham-ctl` (holding the account keyring), and **`@mention` extraction** runs client-side in UI / `ham-ctl`.
- **HTML bundle security invariant (`src/ui/components/HtmlBundlePreview.tsx`):** Never add `allow-scripts` to `sandbox="allow-same-origin"`. Because WebKit/Safari ignores host-registered DOM event listeners inside a script-disabled iframe, Annotate mode MUST use a host-side transparent overlay `<div>` over the iframe and map pointer coordinates via synchronous parent reads (`iframe.contentDocument.elementFromPoint(x, y)` + `getBoundingClientRect()`).
- **SQLite migrations (`src/hub/repository/sqlite/migrations.odin`):** Use **namespaced migrations** (`artifacts_001_versions.sql`, `artifacts_002_annotations.sql`) embedded via `#load(...)` so they never collide with release version sync migrations (`387_...`).
- **Storage quota accounting (`src/hub/service/budgets/storage.odin`):** Version inserts go through `storage_artifacts_check` under `tx_mutex`, and the hourly `usage_reconcile_run` SQL sum includes `artifact_versions` (deduplicated by stored blob) so `heimdall_usage_reconcile_drift_total` stays zero.
- **Lock ordering & UoW:** All multi-row writes (`artifacts` head + `artifact_versions` row, or thread + comment + mentions + event outbox) commit inside a single `Unit_Of_Work` under `tx_mutex`, flushing Hub→Bridge wake commands only after commit (`tx_mutex -> Bridge_Runtime_Connection.state_mutex`).
- **Design system (`DESIGN.md`):** UI additions use only `src/ui/tokens.css` variables, neutral grey surfaces, gold accent for action/focus, borders over shadows, WCAG 2.1 AA contrast & keyboard focus, ≥44px touch targets, and 360px mobile layout with no horizontal scroll.

### Approvals Already Granted
- User explicitly requested: artifact versioning & updates, targeted edits to preserve tokens, anchored annotations (text, bounding box, HTML node), `@mention` agent tagging & notifications, Ninjy design-system UI flow with `<IconButton>` commenting/viewing controls in the artifact viewer, using the `opus` model for worker and reviewer agents, and **tracking all work in a GitHub PR** (authorizing pushing the feature branch and creating/updating a Draft PR against `main`).
- **Pending approval:** This implementation plan (no code changes, branch pushes, PR creation, or worker dispatch until approved).

---

## 3. Requirements

### Versioning (`REQ-ART-V*`)
- **REQ-ART-V1:** Every artifact has a stable `artifact_id` (`art_...`), `current_version` (integer ≥ 1), and immutable rows in `artifact_versions` (`version_no`, `content`, `size_bytes`, `sha256`, `mime`, `content_type`, `change_summary`, `author_kind`, `author_id`, `author_instance_id`, `created_at`). Existing rows backfill as `v1` with zero downtime.
- **REQ-ART-V2:** Creating a new version requires `base_version` (optimistic concurrency); mismatch returns HTTP `409 version_conflict` with `{current_version}`.
- **REQ-ART-V3:** `GET /api/v1/artifacts/:id/versions` lists version metadata (without blobs); `GET /api/v1/artifacts/:id/content?version=N` and `.../download?version=N` return the exact bytes of version `N` (defaulting to `current_version`).
- **REQ-ART-V4:** Rollback (`POST /api/v1/artifacts/:id/rollback`) creates a new head version `v(N+1)` copying `target_version`'s payload rather than deleting history.
- **REQ-ART-V5:** `artifact://<id>` resolves to latest; `artifact://<id>@vN` pins to version `N` across chat, task comments, Markdown rendering, and `/library/artifacts/:id?v=N`.
- **REQ-ART-V6:** Storage budget checks (`storage.artifacts`) and hourly reconciliation account for stored version bytes; identical `(owner_user_id, sha256)` payloads do not double-store or double-charge.

### Token-Cheap Targeted Reads & Patches (`REQ-ART-P*`)
- **REQ-ART-P1:** `ham-ctl artifact outline <id> [--version N]` prints a compact structural outline locally after decryption (Markdown headings + line ranges, `html-bundle` file manifest + `#id`/`[data-*]` landmarks, JSON top-level keys) without printing raw content.
- **REQ-ART-P2:** `ham-ctl artifact read|content <id> [--version N] [--lines A-B] [--section "<heading>"] [--file <member>]` returns only the requested slice.
- **REQ-ART-P3:** `ham-ctl artifact patch <id> --base-version N --summary "..." (--ops-file <json> | --replace ...)` applies deterministic local edits and uploads `v(N+1)`:
  - Text/Markdown/diff: `replace_text` (fails closed on 0 or >1 matches), `replace_lines`, `replace_section`, unified diff.
  - JSON: RFC 6902 `json_patch` (`add`, `replace`, `remove`).
  - `html-bundle`: `patch_file` (`replace_text` / `replace_lines` / `replace_id_outer` on one archive member), `put_file`, `delete_file`, `rename_file` — re-validates manifest/allowlist/15 MiB limit via `src/lib/html_bundle` without emitting untouched members.
- **REQ-ART-P4:** `ham-ctl artifact update <id> --base-version N --summary "..." (--file | --directory | --content | --stdin)` supports full-file/directory updates and `ham-ctl artifact versions|rollback` expose version history.
- **REQ-ART-P5:** MCP parity (`artifacts.versions`, `artifacts.update`, `artifacts.patch`) allows small targeted edits well inside MCP body limits.

### Anchored Comment Threads & `@mentions` (`REQ-ART-C*`)
- **REQ-ART-C1:** Threads live in `artifact_comment_threads` (`thread_id` `ath_...`, `artifact_id`, `artifact_version`, `status` `open|resolved`, `anchor_kind` `general|text|image_bbox|video_bbox|html_node`, `anchor_json` with plaintext structural coords/selectors + sealed quote fields, `resolved_in_version`, `resolved_by`, timestamps) with replies in `artifact_comments` (`acmt_...`) and mentions in `artifact_comment_mentions`.
- **REQ-ART-C2:** REST API under `/api/v1/artifacts/:id/threads`, `/threads/:tid/replies`, `/threads/:tid/status`, plus `POST /api/v1/artifacts/:id/review-batch` (atomic batch create + single notification dispatch), and matching `/api/v1/agent-actions/artifacts/threads/*` + Bridge proxy RPCs.
- **REQ-ART-C3:** `ham-ctl artifact comments <id> [--open-only] [--version N] [--with-context] [--context-lines 15]` decrypts locally and attaches only the anchored excerpt (±N lines or referenced HTML element snippet) per thread to minimize agent input tokens.
- **REQ-ART-C4:** Client-extracted plaintext `mentions: [{kind: "instance"|"agent"|"user", id}]` trigger:
  - Durable outbox/inbox event (`artifact.comment_mentioned`) containing IDs only (zero sealed prose).
  - One zero-payload Hub→Bridge wake notice (`notify_artifact_mention`) per mentioned running agent instance per comment or review batch (debounced/coalesced per batch). If a durable `agent_id` has an active instance in the artifact's chain/project, route to it; otherwise record durable inbox notification and surface availability status cleanly.
  - UI WebSocket `resource_changed` (`artifact`, `artifact_thread`) so open viewers live-update without reload.
- **REQ-ART-C5:** `ham-ctl artifact comment <id>` supports replying, posting anchored comments, tagging `--mention <id,...>`, and resolving (`--resolve` / `--addressed-in-version N`).

### UI Experience (`REQ-ART-U*`)
- **REQ-ART-U1:** Migrate legacy `daemonApi.ts` / `endpoints/artifacts.ts` stubs to `/api/v1/artifacts/:id/...`, add client-side vault sealing for comment bodies, `change_summary`, and text quotes, and wire WebSocket cache invalidation.
- **REQ-ART-U2:** `ArtifactViewer.tsx` displays a version selector (`v1..vN`, timestamp, decrypted `change_summary`), historical-version banner with jump-to-latest & restore, and a clean text/Markdown/JSON diff toggle (`Compare with v(N-1)`).
- **REQ-ART-U3:** **Ninjy-native commenting & viewing controls in `ArtifactViewer.tsx` (both full-page `DocumentViewerHeader` and embedded aux-pane mode):**
  - **Enable commenting via `<IconButton>` (`aria-pressed`):** An `<IconButton>` action in the viewer header toggles **Comment / Annotate mode** on/off (highlighted with the Ninjy gold accent token `#f4b740` / `accent-tint` when active, neutral grey border/surface when inactive, ≥44px touch target). When enabled:
    - **Markdown / text / diff / json:** selecting text opens a Ninjy surface popover to add a comment anchored by quote+context (+ fuzzy re-anchoring across versions), plus an action to add a general (unanchored) comment.
    - **Image / Video:** dragging on the canvas creates a normalized `0..1` bounding box (capturing `timestamp_ms` for video) with numbered gold-accented pin overlays.
    - **`html-bundle`:** a host-side transparent overlay over `HtmlBundlePreview.tsx` highlights hovered elements and picks HTML nodes via synchronous `iframe.contentDocument.elementFromPoint(x, y)` + `getBoundingClientRect()` (preserving `sandbox="allow-same-origin"` without `allow-scripts` and full Safari/WebKit compatibility).
  - **View & manage comments via `<IconButton>`:** A companion `<IconButton>` in the viewer header opens/closes the **Comments drawer** (showing open-thread count with an accessible label), allowing users to view all comments, filter (`Open` / `Resolved` / `Unanchored`), jump to pins, add new comments/replies, and resolve threads.
- **REQ-ART-U4:** **Thread drawer, Ninjy design system & batched `@mentions`:**
  - Strictly adheres to `DESIGN.md` & `src/ui/tokens.css` (neutral-grey surfaces `bg-100`/`bg-200`, 1px `border`/`border-strong` instead of heavy shadows, `Source Serif 4` headings + `IBM Plex Sans` interface copy, gold accent only for action/focus/active comment mode, status colors always paired with words, full keyboard nav & 360px responsive bottom-sheet/drawer with no horizontal scroll).
  - **"Unanchored (from vN)"** section preserves comments whose anchors were deleted/moved in newer versions, with a one-click jump to view on `vN`.
  - **`@mention` autocomplete** reuses `src/ui/components/chat/AtMentionPopup.tsx` (chain/project agents + `@user`) and defaults to **Batched Review mode** (stage multiple pins → single **"Send N comments"** button triggering one coalesced agent wake).

---

## 4. Phased Task Breakdown (Opus Worker & Reviewer Fleet)

All tasks below are assigned to `worker` (`agt_18dbb3d25b612dcd`, `claude`/`opus`) and reviewed by `reviewer` (`agt_18dbb3d25c4e8afe`, `claude`/`opus`). UI tasks (`T5`, `T6`) additionally require review by `UX & Design Reviewer (opus)` (`agt_18eb04f17759249e`, `claude`/`opus`) for Ninjy `DESIGN.md` conformance, accessibility, and 360px responsiveness.

```mermaid
flowchart LR
  T1["T1: Hub Versioning\nSchema + API"] --> T2["T2: Hub Threads\n& @mention Wakes"]
  T1 --> T3["T3: CTL/Bridge\nPatch & Scoped Reads"]
  T1 --> T5["T5: UI Versioning,\n@vN Links & Diff"]
  T2 --> T4["T4: CTL Comments,\nMCP & Skill"]
  T3 --> T4
  T2 --> T6["T6: UI Annotations,\nHTML Picker & @mentions"]
  T5 --> T6
  T4 --> T7["T7: E2E Verification\n& Integration Polish"]
  T6 --> T7
```

| ID | Task | Depends On | Key Files Touched |
|---|---|---|---|
| **T1** | **Hub artifact versioning schema, storage quota, service & HTTP/agent-action API** | — | `src/hub/repository/sqlite/migrations/artifacts_001_versions.sql`, `migrations.odin`, `src/hub/domain/content.odin`, `src/hub/repository/iface/content_repo.odin`, `src/hub/repository/sqlite/content_repo_sqlite.odin`, `usage_repo_sqlite.odin`, `src/hub/service/content/content_service.odin`, `src/hub/transport/http/content_handlers.odin`, `agent_action_handlers.odin`, `src/hub/app/wiring.odin` |
| **T2** | **Hub anchored comment threads, batch review API, `@mention` routing & Bridge wake** | T1 | `src/hub/repository/sqlite/migrations/artifacts_002_annotations.sql`, `migrations.odin`, `src/hub/domain/artifact_comments.odin`, `src/hub/repository/sqlite/artifact_comments_repo.odin`, `src/hub/service/content/artifact_comments.odin`, `src/hub/transport/http/artifact_comment_handlers.odin`, `resource_events.odin`, `src/hub/app/wiring.odin`, `src/bridge/agent_api.odin`, `src/bridge/hub_command_dispatch.odin`, `src/bridge/hub_runtime_client.odin`, `src/bridge/sealed_op.odin` |
| **T3** | **`ham-ctl` & Bridge versioning, `outline`, scoped `read`, and client-side atomic `patch`** | T1 | `src/bridge/agent_api.odin`, `src/ctl/agent_mode.odin`, `src/ctl/hub_mode.odin`, `src/ctl/artifact_patch.odin` (new), `src/ctl/artifact_outline.odin` (new), `src/ctl/args.odin`, `src/ctl/help.odin`, `src/lib/html_bundle/html_bundle.odin` |
| **T4** | **`ham-ctl` comment threads (`--with-context`), MCP tool parity & `artifact-authoring` skill** | T2, T3 | `src/ctl/artifact_comments.odin` (new), `src/ctl/agent_mode.odin`, `src/hub/service/mcp/artifacts.odin`, `src/hub/app/mcp_artifacts.odin`, `src/hub/transport/http/mcp_tools.json`, `mcp_resource_arguments.odin`, `src/prompts/skills/artifact-authoring/SKILL.md` (+ `tools/gen_static_skills`) |
| **T5** | **UI artifact versioning, `artifact://id@vN` links, version switcher & diff view** | T1 | `src/ui/api/daemonApi.ts`, `src/ui/api/endpoints/artifacts.ts`, `src/ui/components/markdownRender.ts`, `src/ui/utils/artifactPage.ts`, `src/ui/components/ArtifactViewer.tsx`, WS event invalidation bridge |
| **T6** | **UI anchored annotations (text, bbox, HTML node overlay), thread drawer & batched `@mentions`** | T2, T5 | `src/ui/utils/artifactAnnotations.ts`, `src/ui/components/ArtifactViewer.tsx`, `src/ui/components/HtmlBundlePreview.tsx`, `src/ui/components/artifacts/ArtifactThreadDrawer.tsx` (new), `ArtifactAnnotationOverlay.tsx` (new), reusing `src/ui/components/chat/AtMentionPopup.tsx` |
| **T7** | **End-to-end verification, regression check & integration polish** | T4, T6 | Full Odin test suites (Hub, CTL, Bridge targeted), `npm run typecheck && npm test && npm run build`, live smoke check of create → `patch` → annotate → batched `@mention` wake → `--with-context` → resolve |

---

## 5. Risks & Mitigations

| Risk | Mitigation |
|---|---|
| **Safari/WebKit script-disabled iframe ignores DOM event listeners** | Annotate mode on `HtmlBundlePreview` uses a host-side overlay capturing pointer events and querying `iframe.contentDocument.elementFromPoint(x, y)` synchronously — zero listeners or scripts inside the iframe. |
| **Hub-blind vault breaks `@mention` parsing or server-side diffs** | All patching, diffing, outline extraction, `--with-context` slicing, and `@mention` parsing happen client-side (`ham-ctl` / browser UI); Hub stores sealed prose + plaintext routing IDs (`mentions[]`). |
| **Multi-pin feedback floods an agent with concurrent wakes** | UI defaults to staged/batched review submission (`POST /api/v1/artifacts/:id/review-batch`) sending one coalesced wake notice per mentioned agent. |
| **Brittle anchors after edits (`v1 → v2`)** | Text uses quote+prefix+suffix fuzzy matching; images/video use normalized `0..1` coords; HTML uses `page_path + semantic selector + text_quote + bbox` fallback; unmatched anchors stay visible in an "Unanchored (from vN)" drawer. |
| **Storage budget drift on versioned artifacts** | `artifact_versions` writes go through `storage_artifacts_check` under `tx_mutex`, and `usage_repo_sqlite.odin` reconciliation counts versioned rows accurately. |
| **macOS local Odin test quirks** | Follow `MEMORY.md` guidance: run Hub/CTL Odin tests via `nix develop` (or pinned `~/.cache/heimdall-ci/odin` with static libcurl/libssl flags) and filter targeted Bridge tests with `-define:ODIN_TEST_NAMES=...`. |

---

## 6. Verification Strategy

- **Hub (`src/hub`):** Unit & SQLite migration/repo/handler tests covering `v1` backfill, `409 version_conflict`, rollback-as-new-version, storage quota counting + reconciliation, thread CRUD, batch review `@mention` event emission, and zero-payload wake delivery.
- **CLI & Bridge (`src/ctl`, `src/lib/html_bundle`, `src/bridge`):** Unit tests for `replace_text` ambiguity fail-closed, `replace_lines`, `replace_section`, `json_patch`, `html-bundle` `patch_file`/`put_file`/`delete_file` preserving unchanged binary assets and manifest rules, `outline`, `--with-context` slicing, and vault encrypt/decrypt round-trips.
- **UI (`src/ui`):** `npm run typecheck`, `npm test` (adding tests for `@vN` links, version switcher/diff, text fuzzy re-anchoring, normalized bbox math, host-overlay HTML node anchoring, batched `@mention` submission, and vault sealing), and `npm run build`.
- **End-to-end:** Run a real cycle against the updated Hub/Bridge/UI: upload `html-bundle` `v1` → annotate an HTML node + image bbox + Markdown sentence → submit batched `@mention` → verify single agent wake → agent runs `comments --with-context` and `artifact patch` → verify `v2` renders updated page and thread resolves cleanly.
