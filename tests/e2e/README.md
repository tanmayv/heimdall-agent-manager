# Task 18 canonical E2E runner

`run_task18_canonical.py` is the single top-level runner for the canonical Teams v1 E2E surface required by `task-19f4b590d38`.

## Contract

- Uses an isolated daemon/data directory only.
- Default isolated daemon port is `49422`.
- Writes per-scenario transcripts under `tests/e2e/transcripts/<timestamp>/` unless `--artifacts-dir` is provided.
- Drives user-visible actions through a browser automation harness against `data-debug-id` selectors. The Electron app no longer ships a debug-control server (REQ-ELECTRON-NO-REMOTE-DEBUG-1).

### Validating memory edit/archive (supersede model)

Memory edit is a **supersede**, not an in-place mutation. Submitting an edit
proposal for `mem_A` and approving it creates a NEW active record `mem_B`
(`result.memory_id` from the propose response) and archives the original
`mem_A`. Archive marks the target record `status=archived` on approval. Both
edit and archive land as pending proposals that require approval before the
durable change applies.

To validate edit durably through the UI (Memory Management surface):

1. Select the record, choose `edit`, change the body, and `memory-form-submit-btn`.
   The success message now names the resulting record id (`supersedes into mem_B`).
2. Approve the pending proposal via `memory-pending-approve-<memoryId>`.
3. Verify durability: the resulting record (auto-selected) is `status=active` with
   the new body and an incremented `version`; the original is `status=archived`.
   Backend check: `POST /user-rpc {action: memory_show, memory_id: mem_B}` (or
   `memory_list include_all_statuses=true`).

Archive: choose `archive`, submit, approve via `memory-pending-approve-<memoryId>`,
then confirm the record is `status=archived` (version incremented).
- Uses CLI/HTTP helpers only for isolated setup/teardown, passive assertions, model/preflight checks, and transcript collection.
- Does **not** substitute synthetic agents for the required real `pi`/Codex scenario. Missing `pi`, Codex model mapping, display server, or Electron dependencies produce explicit preflight blockers.
- Uses a runner-owned isolated wrapper credentials path. Pass `--wrapper-credentials-path <file>` or set `HEIMDALL_E2E_WRAPPER_CREDENTIALS=<file>` to copy an existing provider credentials file into that isolated path; otherwise the runner creates an isolated empty credentials file and relies on provider config/environment.

## Run modes

Preflight only, suitable for machines that may not have external pi/Codex credentials:

```bash
python3 tests/e2e/run_task18_canonical.py --preflight --allow-external-blockers
```

Strict preflight, fails non-zero when external prerequisites are missing:

```bash
python3 tests/e2e/run_task18_canonical.py --preflight
```

Canonical run on a UI-capable machine with real pi/Codex credentials:

```bash
python3 tests/e2e/run_task18_canonical.py --scenario all
```

Run one scenario:

```bash
python3 tests/e2e/run_task18_canonical.py --scenario solo-user-proxy
```

## Canonical scenarios

1. `coding-two-teams-real-pi` — two coding teams on one git-backed project, real `pi` agents using Codex model mapping, clean merge, nudge/status evidence.
2. `solo-user-proxy` — solo `vcs_kind=none` chain with user-facing creation driven through UI and user_proxy/Needs-attention approval surface.
3. `research-report-memory-restart` — research/report scaffold with `Team_Project` memory surviving daemon restart.
4. `legacy-migration-copy` — legacy migration on a fresh copy of live `data_dir`; never against the live DB.
5. `idle-shutdown-auto-boot` — idle shutdown followed by auto-boot/nudge on first ready task with UI status correctness.
6. `redux-ui-freshness` — Redux-backed UI stays synchronized without manual refresh.
7. `coordinator-contact-invariants` — validates coordinator-only user contact invariants `BS-6`, `UI-5`, and `API-4`; structured `Needs attention` prompts remain allowed.

## Transcript outputs

Each run writes:

- `preflight.json` — local prerequisites and explicit blockers.
- `runner-transcript.json` — summary across selected scenarios.
- `<scenario-id>/transcript.json` — per-scenario steps, assertions, blockers, and artifact paths.
- optional `<scenario-id>/*.png` — UI evidence captured by the browser harness.

## External prerequisites for full canonical pass

- `npm ci` completed, so `node_modules/.bin/electron` exists.
- A display server is available (`DISPLAY` or `WAYLAND_DISPLAY`).
- `pi` is on `PATH`.
- Optional: `--wrapper-credentials-path <file>` or `HEIMDALL_E2E_WRAPPER_CREDENTIALS=<file>` points at provider credentials to copy into the isolated runner config. The canonical runner must not require or mutate `~/.local/share/heimdall/wrapper-credentials.json`.
- `config-test.toml` maps:
  - `cheap = openai-codex/gpt-5.3-codex-spark`
  - `normal = openai-codex/gpt-5.4`
  - `smart = openai-codex/gpt-5.5`
- Port `49422` is free.

## Shared tabs

`ham-ctl stream share` now shares an agent's tab as a shared-browser session
that people open in the Browser tab of the side panel
([docs/shared-browser.md](../../docs/shared-browser.md)). The former full-page
tab-stream fixtures (`tabstream_live.mjs`, `stream_viewer_browser.mjs`) were
retired with that viewer. The bridge side is covered by
`main.test_stream_share_adopts_tab_as_browser_session` and, with
`HEIMDALL_TEST_CHROMIUM`, `main.test_browser_session_real_chromium` (which
adopts a real tab and leaves it open on stop); the link page by
`tests/ui_shared_tab_link_test.ts`.

## Shared browser end to end

`shared_browser_e2e.mjs` checks the shared browser on a private Hub + bridge +
UI (person opens a page, agent clicks through the CDP proxy with its cursor,
take/release control, two Browser tabs, frame rate and bandwidth while
scrolling, phone width). See "End to end" in
[docs/shared-browser.md](../../docs/shared-browser.md#end-to-end) for the
environment variables.

### Agent liveness through a Bridge-only restart (Linux)

Use a private fixture stack and source-built `ham-hub`, `ham-bridge`,
`ham-ctl`, and `ham-dev-proxy` in one directory. Provide two distinct PTY host
binary paths, with the older or retained binary given as `LIVENESS_OLD_PTY_HOST`.

```sh
LIVENESS_BIN_DIR=/path/to/fixture-binaries \
LIVENESS_OLD_PTY_HOST=/path/to/old/ham-pty-host \
LIVENESS_PTY_HOST=/path/to/current/ham-pty-host \
nix develop -c node tests/e2e/agent_liveness_restart.mjs
```

The test creates its own Hub database, Bridge profile, synthetic coordinator
and worker, and lease. It signals only the fixture Bridge, verifies that the
worker stays on the same PID and generation despite a deliberately incorrect
Hub status. It verifies that the PID and lease survive reconnect and malformed
terminal input, then checks explicit replacement readiness, a handoff fenced
by the old child's stop receipt, task completion, and explicit Stop. It does not update or signal an installed Bridge.

The same Bridge liveness provider can be tested against a real daemon-owned
ACP pipe process. Use a pty-host binary with pipe support. The fixture uses an
isolated socket and does not run or authenticate a model provider.

```bash
HEIMDALL_HAM_PTY_HOST_BIN=/absolute/path/to/ham-pty-host \
  nix develop -c odin test src/bridge -collection:odin_test=src \
  -define:HEIMDALL_PTY_LIVENESS_LIVE_TEST=true -define:ODIN_TEST_THREADS=2 \
  -define:ODIN_TEST_NAMES=test_instance_probe_observes_real_pipe_child_and_exit
```

On Linux this pipe-child test also exercises a daemon crash and a fresh empty
roster. A normal child receives its parent-death signal. A child that ignores
SIGTERM is only reaped if its stored PID and start time match, and the Bridge
confirms the exit without fabricating an exit code. Process-group orphan reaping
uses Linux 6.9 or newer pidfds. On older kernels and non-Linux targets, an
independently live orphan remains unverified. If a previously running instance
has no saved process identity (for example it predates the upgrade and was not
observed while still alive), a missing roster row remains inconclusive.
