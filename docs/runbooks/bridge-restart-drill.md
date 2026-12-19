# Runbook: bridge restart drill (REQ-HP-8)

This drill checks the hosted-process lifecycle ([hosted-processes.md](../hosted-processes.md),
[shared-browser.md](../shared-browser.md) "Bridge restart") end to end against a real bridge, a real
`ham-pty-host` and a real Hub, for PTY agents, ACP agents, apps and the shared browser. It was first run
on 2026-12-18 (section 6); the procedure below is the one that run used.

## 0. Safety rules

- **Never run this on a production bridge or hub** (the installed Mac mini bridge, dawnstar, brolabs)
  without the user's explicit approval for that run. The target is a sandboxed local stack
  (`scripts/local-hub.sh` + `scripts/local-bridge.sh`) built from the drill checkout, with its own state
  root, ports, sockets, data directory and browser profile. No service install, no enrollment with a real hub.
- Every `kill` targets a pid you have just read **and checked** (`ps -o pid,pgid,command -p <pid>`).
  Never use `pkill`/`killall` patterns: installed bridges, their `ham-pty-host` and Chrome share the names.
- Restart the sandbox bridge by signalling **only the bridge pid** (`kill -TERM <pid>`), as production
  does (`KillMode=process` / `AbandonProcessGroup`). `local-bridge.sh stop` signals the whole process group
  (`lr_stop_svc`: `kill -TERM -- -<pid>`), and the bridge starts its daemon without a new session
  (`bridge_os_start_daemon`), so `stop` also kills `ham-pty-host` and its PTY children: that is step 3's
  scenario, not step 1's.
- **Scrub the installed Heimdall from `PATH`.** An agent's shell carries the production bridge's `bin/` on
  `PATH`; anything the sandbox resolves from `PATH` (for example the daemon `ham-bridge enroll --headless`
  starts, finding F1) would be the installed binary.
- macOS has no `setsid(1)`, so `lr_spawn` would leave the sandbox in the caller's process group (for
  example a `ham-ctl shell run` session that gets killed later). Put a drill-only shim on `PATH`:
  `exec /usr/bin/perl -MPOSIX -e 'POSIX::setsid(); exec { $ARGV[0] } @ARGV or die' -- "$@"`.

## 1. Preconditions and setup

| Item | Value / check |
|---|---|
| Checkout | a worktree of `main` with REQ-HP-1..7 (hosted core and apps, agents, browser, Hub budgets, spawn_collision, roster-loss hint). Record `git rev-parse HEAD`. |
| `ham-pty-host` | built **from the same checkout** (REQ-HP-6: daemon identity, spawn meta, `exited_at`) and copied into the bin dir; never an installed one (`local-dev.sh` falls back to an installed bridge's binary when `--bin-dir` has none). |
| Chrome | `--browser-binary "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"`; its profile is derived from the sandbox `data_dir` (`bridge_browser_profile_dir`), and so is its CDP port (`stream_profile_port`). |
| Ports | **check they are free** (`lsof -nP -iTCP -sTCP:LISTEN`): other local stacks commonly hold 28080-28090, 25173, 49527. The 2026-12-18 run used hub 38081, proxy 38080, UI 35173, OIDC 38090, bridge 49627, endpoint 49628. |
| State root | `HEIMDALL_LOCAL_STATE_ROOT=$HOME/.cache/hp8-drill` (short: socket paths over 103 bytes fall back to a hashed `/tmp` path). |
| Node deps | the approver and the drill client import `tests/` helpers and `ws`: link or install `node_modules` in the checkout (it is git-ignored). |

```sh
# env.sh (source it in every drill shell)
export HEIMDALL_LOCAL_STATE_ROOT="$HOME/.cache/hp8-drill" HEIMDALL_LOCAL_KEYSTORE=file
export HEIMDALL_E2E_NATS_BIN="$HOME/.cache/heimdall-ci/nats-server/nats-server"
export DRILL_BIN="$HEIMDALL_LOCAL_STATE_ROOT/bin/drill" B="$HEIMDALL_LOCAL_STATE_ROOT/bridges/drill"
export PATH="$HEIMDALL_LOCAL_STATE_ROOT/tools:$PATH"          # the setsid shim
PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '/.local/share/heimdall/bridges/' | paste -sd: -)"; export PATH

# build (Rust: the user-approved scratch toolchain, exported in the same shell)
cargo build --release --manifest-path tools/pty_host/Cargo.toml --target-dir "$HEIMDALL_LOCAL_STATE_ROOT/pty-target"
scripts/local-dev.sh build --name drill --build native     # -> $DRILL_BIN (ham-hub, ham-bridge, ham-ctl, ham-dev-proxy)
cp "$HEIMDALL_LOCAL_STATE_ROOT/pty-target/release/ham-pty-host" "$DRILL_BIN/"

# start (no UI needed: a scripted viewer plays the person)
scripts/local-hub.sh start --name drill --build none --bin-dir "$DRILL_BIN" --no-ui --plan hobbyist \
  --hub-port 38081 --proxy-port 38080 --ui-port 35173 --oidc-port 38090
scripts/local-bridge.sh start --name drill --hub drill --auto-enroll --build none --bin-dir "$DRILL_BIN" \
  --port 49627 --local-endpoint-port 49628 --browser-binary "<chrome>"
```

On macOS every piped child has a parent-death watchdog: a fork of the daemon that `ps` lists with the
daemon's command line, as a child of the piped child (Chrome). Pick the daemon by its parent (the bridge),
not by `grep 'ham-pty-host daemon'` alone.

After enrolling, check for a daemon the enrollment left running (`ps -axo pid,pgid,command | grep 'ham-pty-host daemon'`,
compare with the before list; F1) and kill only one whose environment is the drill's
(`ps -E -p <pid>`).

**Isolation check (stop if any fails):** `grep -n 'data_dir\|daemon_id\|^port' "$B/config.toml"` shows
`data_dir = "$B/data"`; the bridge's daemon is `$DRILL_BIN/ham-pty-host daemon --socket $B/endpoint/pty-host-<brg>.sock`;
`ps -E -p <bridge pid>` has no `/.local/share/heimdall/bridges/` on `PATH`; record the installed stacks'
processes (`ps -axo pid,ppid,pgid,lstart,command | grep -E 'ham-bridge|ham-pty-host|ham-hub'`) to compare at teardown.

### Driving the sandbox

| Need | How |
|---|---|
| user REST calls | sign in like the UI: `hubLogin()` / `sessionHeaders()` from `tests/e2e/hubOidc.mjs` against the dev proxy, `Origin` = the hub's UI origin (CSRF) |
| the person in the browser | a viewer WebSocket client: `POST /api/v1/me/ws-ticket`, connect `/api/v1/browser/sessions/<id>/view?ticket=…` with that `Origin`, send `{"type":"browser_viewer_control","protocol_version":1,"payload":{"action":"take"}}` and keep the socket open |
| PTY and ACP agents | `PUT /api/v1/bridges/<brg>/providers/claude {"transport":"pty"}`, `POST /api/v1/agent-instances {agent_id, bridge_id, provider, model, project_id}`; then `{"transport":"acp"}` (the first PUT installs the ACP adapter into the sandbox data dir; retry on `acp_installing`) and create the second. An instance without an override follows the bridge's transport on every start: pin the PTY one with `POST /agent-instances/<id>/reconfigurations {…, "runtime_transport":"pty"}` |
| agent commands (`ham-ctl app …`, `ham-ctl browser …`) | the bridge identifies agents by process ancestry, and `POST …/input` needs a vault-sealed payload, so type into the PTY agent through the **drill** daemon: `( printf '!'; sleep 0.8; printf '%s' '<cmd> > out 2>&1'; sleep 0.5; printf '\r' ) \| script -q /dev/null "$DRILL_BIN/ham-pty-host" --socket <drill sock> attach --instance <pty inst>` (Claude Code `!` bash mode: runs as the agent's child, no model turn). Always pass `--socket`: the default is the main bridge's |
| app | a throwaway repo with a local bare `origin` and `.ninjy/apps/drill-http.json` (`port: "http"`, `restart: "always"`, `run: "sh ./serve.sh"` with `exec python3 -m http.server "$PORT"`); enable `PUT /api/v1/me/experiments/apps {"enabled":true}`; as the agent: `ham-ctl app create/grant/bind/check/start` |
| Hub state | `GET /api/v1/agent-instances/<id>`, `GET /api/v1/browser/sessions`, and the hub DB read-only: `agent_instances`, `app_runs`, `app_processes` |

## 2. Evidence at every checkpoint

Under `$HEIMDALL_LOCAL_STATE_ROOT/evidence/<step>/`: the daemon roster
(`"$DRILL_BIN/ham-pty-host" --socket <sock> list`), the process table of the sandbox, the hosted ledgers
(`$B/data/hosted/<kind>/*.json`, `browser-sessions.json`), the Hub views above, the bridge log slice
(`$B/logs/bridge.log`; the passes log `hosted: <kind> pass — Hosted_Pass{…}`, exits `hosted: reported exit —`;
an adopt has no own line), and a 250 ms state poll with timestamps around every action.

## 3. Drill

Workload: a PTY agent, an ACP agent, the app, and a shared tab the PTY agent opened
(`ham-ctl browser open https://example.com`) with the person holding control. Record pids, `run_count`,
the app run, its restarts and generation, and the tab holder.

| Step | Action | Pass when |
|---|---|---|
| 1 bridge-only restart | `kill -TERM <bridge pid>`; `local-bridge.sh start` | daemon pid unchanged; roster identical (pids, rows); passes `adopted` every kind; Hub `run_count`, app run and restarts unchanged; session re-announced with holder `viewer`; a re-attached viewer gets control; agent `browser click`/`type` refused `human_control`, `snapshot` passes |
| 2 kill each | `kill -KILL` the PTY child, the ACP child, the app process, Chrome; poll the Hub | each exit on the Hub within ~1-2 s; `POST …/start` re-wakes each agent; the app restarts once with a new pid and generation, no `spawn_collision`; the next `browser open` launches exactly one Chrome |
| 3 daemon death | `kill -TERM <bridge>`, `kill -KILL <daemon>`, start the bridge | the first pass reports every old entry exited (PTY via the roster-loss hint and the Hub probe); the app restarts once; agents restart on `/start` with no collision; no `restart_budget_spent`; no duplicate browser |
| 4 CDP stall | `kill -STOP` the roster's Chrome; agent `browser open`; `kill -CONT` | the open fails after ~3-4 s (`not launching another browser on its profile`); still one Chrome; after CONT the same Chrome serves |
| 5 reconcile window | restart the bridge and send SIGSTOP to the daemon **on the `bridge hub runtime ready` log line** (a tight tail loop), send an agent restart and an app restart, `kill -CONT` after ~30 s | refusals are retriable (`bridge_reconciling`) and both starts complete after CONT; nothing is marked failed. Freezing the daemon before the bridge starts is the F5 case: since its fix the bridge reaches the Hub within seconds and refuses starts with `pty_host_unreachable` after 20 s (before it, the bridge never reached the Hub). |

## 4. Failures

Any check that does not pass is a finding: record the step, commands, timings, log slice and the
roster/ledger/Hub state before and after, and file it with a minimal reproduction. Do not fix it as part
of the drill.

## 5. Teardown

`scripts/local-bridge.sh stop --name drill` and `scripts/local-hub.sh stop --name drill` (the bridge stop
kills the bridge's process group). A daemon started by an **earlier** bridge process sits in that earlier
bridge's group and survives: stop it with `"$DRILL_BIN/ham-pty-host" --socket <drill sock> stop` (then TERM if
it is still there), and kill the drill's other leftovers, each checked first: Chrome on the drill profile
(before the F4 fix a piped child outlived its daemon, even its `Stop`), the viewer client. Confirm that
`ps` shows no process with the state root in its command line, that the installed stacks' process list
matches the one recorded before, and keep `evidence/`.

## 6. Run of 2026-12-18 (Mac mini, sandboxed local stack)

Checkout `e271014fe` (origin/main) plus this runbook. Report: artifact `hp8-restart-drill-report.md`
(art_18f255b5dd561eb4); raw evidence (rosters, pids, ledgers, Hub states, logs, timings):
`hp8-restart-drill-evidence` (art_18f255afe5dc02e5); both on task_18f24a600c87623a. Issues:
F1 iss_18f2559e88918ab5, F2 iss_18f2559a454a05c3, F3 iss_18f2559a2e0b7a49, F4 iss_18f2559e9e55fc39,
F5 iss_18f2559eb52c4682, F6 iss_18f2559a5d6a2f71.

| Step | Result | Findings |
|---|---|---|
| 1 bridge-only restart | PASS for the PTY agent, app, browser, session and control gate; **FAIL** for the ACP agent and the agent CDP proxy | F2, F3 |
| 2 kill each | PASS (exits on the Hub in ~1.2-1.5 s; re-wake, app restart and a single browser relaunch all clean) | O1, O2 |
| 3 daemon death | PASS for the PTY agent, app, restarts, no collisions/budget spend; **FAIL** for the ACP agent; Chrome survives the daemon unmanaged | F2, F3, F4 |
| 4 CDP stall | PASS | – |
| 5 reconcile window | PASS for the app (`bridge_reconciling`, then completed); **FAIL** for the agent restart (stuck `launching`); freezing the daemon before start keeps the bridge off the Hub | F5, F6 |

- **F1** `ham-bridge enroll --headless` (via `local-bridge.sh --auto-enroll`) starts a `ham-pty-host` daemon resolved from `PATH` and leaves it running after enrollment.
- **F2** After a bridge-only restart (and after daemon death) an ACP agent is set `blocked`/`startup_blocked` (`acp_recovery_close_unconfirmed`, `acp_reconcile.odin:119`/`124`) instead of re-attached (live child) or exited (dead child). Reproduced on 4 of 4 bridge restarts.
- **F3** The agent CDP proxy listener (`browser_cdp_proxy.odin:96`) is not close-on-exec: the daemon spawned after it, and every daemon child (ACP adapter, Chrome) inherit it, so after any bridge restart the proxy cannot listen (`Address_In_Use`) and the agent CDP port accepts connections nobody serves, until every inheritor is gone.
- **F4** Chrome, a piped child, survives the death of its daemon; the next pass reports it exited (lost) while it keeps running outside any roster (re-used by CDP identity, never stopped by the bridge).
- **F5** With a daemon that accepts but does not answer (SIGSTOP), a starting bridge blocks in `local_socket::recv` before the Hub connection and stays offline (5 min 42 s observed) rather than opening its gate with `pty_host_unreachable` after 20 s.
- **F6** An agent restart sent while the gate is closed (first pass not complete) is neither refused nor launched on the bridge; the Hub keeps the instance `launching` with the new run_count while the old run keeps running.
- O1 (minor) PTY children killed by a signal show `exited(1)` / exit 1; pipe children show 137.
- O2 (minor) After a browser exit the next launch is generation 0 again (`hosted_process_browser.odin:273-275`), not "previous plus one" as hosted-processes.md says.
