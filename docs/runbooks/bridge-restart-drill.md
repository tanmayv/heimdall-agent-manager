# Runbook: bridge restart drill (REQ-HP-8)

This drill checks the hosted-process lifecycle ([hosted-processes.md](../hosted-processes.md),
[shared-browser.md](../shared-browser.md) "Bridge restart") end to end against a real bridge, a real
`ham-pty-host` and a real Hub, for PTY agents, ACP agents, apps and the shared browser. It was first run
on 2026-12-18 (section 6), re-run after the F1-F6 fixes on 2026-12-19 (section 7) and again after the
N1-N3 fixes the same day (section 8); the procedure below is the one the latest re-run used.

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
| Ports | **check they are free** (`lsof -nP -iTCP -sTCP:LISTEN`): other local stacks commonly hold 28080-28090, 25173, 49527. The 2026-12-18 run used hub 38081, proxy 38080, UI 35173, OIDC 38090, bridge 49627, endpoint 49628; the 2026-12-19 re-runs used 41081/41080/41173/41090 and 49927/49928 (state root `~/.cache/hp8r`), then 43081/43080/43173/43090 and 49827/49828 (`~/.cache/hp8n`). The agent CDP port is derived from the data dir: read it from the bridge log (`CDP proxy listening on`). |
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
daemon's command line, as a child of the piped child (Chrome, the ACP adapter). Pick the daemon by its
parent, not by `grep 'ham-pty-host daemon'` alone: the bridge that started it, or `1` once that bridge
process has exited (after the first bridge-only restart the daemon is re-parented to launchd; a watchdog's
parent is always a piped child).

After enrolling, compare the daemon list with the before list (`ps -axo pid,ppid,pgid,command | grep 'ham-pty-host daemon'`).
Since the F1 fix the only new daemon is the bridge's own, from `$DRILL_BIN` and in the bridge's
process group. If any other daemon appeared, that is a regression of F1: record it, and kill it only
after `ps -E -p <pid>` shows the drill's environment.

**Isolation check (stop if any fails):** `grep -n 'data_dir\|daemon_id\|^port' "$B/config.toml"` shows
`data_dir = "$B/data"`; the bridge's daemon is `$DRILL_BIN/ham-pty-host daemon --socket $B/endpoint/pty-host-<brg>.sock`;
`ps -E -p <bridge pid>` has no `/.local/share/heimdall/bridges/` on `PATH`; record the installed stacks'
processes (`ps -axo pid,ppid,pgid,lstart,command | grep -E 'ham-bridge|ham-pty-host|ham-hub'`) to compare at teardown.

### Driving the sandbox

| Need | How |
|---|---|
| user REST calls | sign in like the UI: `hubLogin()` / `sessionHeaders()` from `tests/e2e/hubOidc.mjs` against the dev proxy, `Origin` = the hub's UI origin (CSRF) |
| the person in the browser | a viewer WebSocket client: `POST /api/v1/me/ws-ticket`, connect `/api/v1/browser/sessions/<id>/view?ticket=…` with that `Origin`, send `{"type":"browser_viewer_control","protocol_version":1,"payload":{"action":"take"}}` and keep the socket open. A viewer started inside a `ham-ctl shell run` is killed when that run ends (even under the setsid shim), and the next restart then re-announces the session with holder `none`: start a fresh viewer, or keep the restarts and the viewer in one run |
| project and provider | `POST /api/v1/projects {name, slug, repo_url: <bare origin>, vcs_kind: "git", default_path: <app checkout>}`, `PUT /api/v1/projects/<id>/bridge-paths/<brg> {path}`, and `POST /api/v1/bridges/<brg>/providers/discover` (until it runs the provider is "not enabled and present") |
| PTY and ACP agents | `PUT /api/v1/bridges/<brg>/providers/claude {"transport":"pty"}`, `POST /api/v1/agent-instances {agent_id, bridge_id, provider, model, project_id}`; then `{"transport":"acp"}` (the first PUT installs the ACP adapter into the sandbox data dir; retry on `acp_installing`) and create the second. An instance without an override follows the bridge's transport on every start: pin the PTY one with `POST /agent-instances/<id>/reconfigurations {bridge_id, project_id, provider, model, idempotency_key, expected_revision: <configuration_revision>, "runtime_transport":"pty"}` (the full destination and the expected revision are required) |
| agent commands (`ham-ctl app …`, `ham-ctl browser …`) | the bridge identifies agents by process ancestry, and `POST …/input` needs a vault-sealed payload, so type into the PTY agent through the **drill** daemon: `( printf '!'; sleep 0.8; printf '%s' './bin/ham-ctl <cmd> > out 2>&1'; sleep 0.5; printf '\r' ) \| script -q /dev/null "$DRILL_BIN/ham-pty-host" --socket <drill sock> attach --instance <pty inst>` (Claude Code `!` bash mode: runs as the agent's child, no model turn). The agent's `ham-ctl` is `./bin/ham-ctl` in its run directory (the bash-mode cwd), not on `PATH`. Always pass `--socket`: the default is the main bridge's |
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
| 1 bridge-only restart | `kill -TERM <bridge pid>`; `local-bridge.sh start` | daemon pid unchanged; roster identical (pids, rows); passes `adopted` every kind (an ACP agent the reconcile re-attached may count as `kept`); ACP agent stays `running/ready` (F2); nothing but the new bridge listens on the agent CDP port and `/json/version` answers through it (F3); Hub `run_count`, app run and restarts unchanged; session re-announced with holder `viewer`; a re-attached viewer gets control; agent `browser click`/`type` refused `human_control`, `snapshot` passes. Repeat it 5 or more times and note the log order of `taking back a session tab` vs the PTY agent's `agent_hosted_restore` transition (not the `hosted: agent pass` summary, which prints later): take-back first must still keep the session (before the N1 fix, iss_18f295096843451d, it was ended). The app run may read `degraded` for one Hub reconcile (~10 s) when that reconcile lands in the restart gap; restarts and generation must not change. The ACP agent may show `starting` for under a second while the live re-attach completes; `run_count` must not change |
| 2 kill each | `kill -KILL` the PTY child, the ACP child, the app process, Chrome; poll the Hub | each exit on the Hub within ~1-2 s; `POST …/start` re-wakes each agent; the app restarts once with a new pid and generation, no `spawn_collision`; the next `browser open` launches exactly one Chrome. Kill them one at a time when timing exits: four kills at once delayed the app's exit to ~6 s. Kill the ACP child once after a fresh launch and once after a bridge-only restart: both exits reach the Hub in under a second (`child exited … code 137`, then `acp_error_child_closed`; before the N2 fix, iss_18f295097ebc0773, a re-attached child's exit was never reported) |
| 3 daemon death | `kill -TERM <bridge>`, `kill -KILL <daemon>`, start the bridge | Chrome dies with the daemon within ~250 ms (F4); the first pass reports every old entry exited (PTY via the roster-loss hint and the Hub probe; the ACP agent `stopped`/`missing_from_pty_roster`, never `blocked`); the app restarts once; agents restart on `/start` with no collision; no `restart_budget_spent`; the next `browser open` launches exactly one Chrome under the new daemon |
| 4 CDP stall | `kill -STOP` the roster's Chrome; agent `browser open`; `kill -CONT` | the open fails after ~3-4 s (`not launching another browser on its profile`); still one Chrome; after CONT the same Chrome serves. Leave that Chrome running: teardown checks that the daemon can still stop it (before the N3 fix, iss_18f29509942b3855, it could not on macOS) |
| 5 reconcile window | restart the bridge and send SIGSTOP to the daemon **on the `bridge hub runtime ready` log line** (a tight tail loop), send an agent restart (PTY and ACP) and an app restart, `kill -CONT` after ~30 s | agent starts are **held** (`bridge agent start held until the first hosted pass … gate= bridge_reconciling`, F6) and launched once after CONT (`released … requeued= true`); the app restart is refused retriably (`bridge_reconciling`, then `pty_host_unreachable` after ~20 s) and completes after CONT; nothing is marked failed, no `last_error_json` |
| 5b wedged daemon (F5) | `kill -STOP` the daemon **before** restarting the bridge; agent and app restarts; `kill -CONT` after ~40 s | the bridge is `online` on the Hub within seconds (log: `accepts connections but did not answer a ping within 2000 ms … not replacing it`); the agent start is held (F6), the app start refused with `pty_host_unreachable` after ~20 s; after CONT both complete (agent starts can wait up to ~30 s more for the dependency breaker's cooldown). Before the fix the bridge never reached the Hub |

## 4. Failures

Any check that does not pass is a finding: record the step, commands, timings, log slice and the
roster/ledger/Hub state before and after, and file it with a minimal reproduction. Do not fix it as part
of the drill.

## 5. Teardown

`scripts/local-bridge.sh stop --name drill` and `scripts/local-hub.sh stop --name drill` (the bridge stop
kills the bridge's process group). A daemon started by an **earlier** bridge process sits in that earlier
bridge's group and survives: stop it with `"$DRILL_BIN/ham-pty-host" --socket <drill sock> stop`. If
it is still there, kill the drill's other leftovers, each checked first. That means the viewer client,
and Chrome on the drill profile (`ps -ww` shows `--user-data-dir=$B/data/browser-profiles/...`).

The Chrome that was SIGSTOPped and continued in step 4 must go with the daemon's `stop` (2026-12-19
after N3: `stop` returned in 0.009 s, daemon, watchdogs and Chrome gone in 1.4 s). If it does not, that is
a regression of N3 (iss_18f29509942b3855, before the fix `Stop` deadlocked until the Chrome exited):
record it, then `kill -TERM` that Chrome so the daemon, its watchdog and crashpad exit. Confirm that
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

## 7. Re-run of 2026-12-19 after the F1-F6 fixes (Mac mini, sandboxed local stack)

Checkout `a259814d5` (main with F1 8ebe92374, F2 0d8150356, F3 cb034b22d, F4 9d3c282f1, F5 3615a8ff3,
F6 a54343e37 + 4d8c9af4f); task_18f290062dd55b4e. Evidence: `~/.cache/hp8r/evidence/` on the Mac mini
(one directory per step, `*.run.txt` transcripts; drill scripts in `~/.cache/hp8r/tools/`). The six F
issues are marked fixed with their commit and the re-drill evidence.

| Step | Result | Findings |
|---|---|---|
| setup (F1) | PASS: `--auto-enroll` left only the bridge's own daemon, from `$DRILL_BIN` | – |
| 1 bridge-only restart | PASS for every kind: roster identical, daemon unchanged, CDP proxy re-listens (F3), ACP agent stays `running/ready` (F2), control gate and viewer as expected. In 1 of 2 runs the shared session was lost (take-back before the agent pass) | N1 |
| 2 kill each | PASS: PTY, app and Chrome exits on the Hub in ~0.4-1.2 s; re-wake, one app restart, one Chrome. **FAIL** for an ACP child the previous restart re-attached: its exit is never reported (a freshly launched one: 0.45 s) | N2 |
| 3 daemon death | PASS: Chrome gone within 250 ms (F4); PTY and ACP `stopped`/`missing_from_pty_roster` on the first pass (F2); app restarted once; `/start` with no collision or budget spend; one new Chrome | – |
| 4 CDP stall | PASS | (N3 at teardown) |
| 5 reconcile window | PASS: PTY and ACP restarts held and launched once after CONT (F6); app restart retriable then completed; nothing failed | – |
| 5b wedged daemon | PASS: bridge online at +4.8 s with the daemon frozen (F5); starts completed after CONT | – |
| teardown | PASS after a manual `kill -TERM` of the step-4 Chrome; no sandbox process left; installed stacks identical to the baseline | N3 |

- **N1** (iss_18f295096843451d) `stream_share_sweep` runs on every hub-loop turn without the hosted gate: a restored agent-opened session whose PTY agent is not adopted yet is ended `instance_ended` and its tab closed.
- **N2** (iss_18f295097ebc0773) After the F2 live re-attach, the ACP child's death is not published (`startup.pty_pid` likely not restored); the Hub keeps `running/ready`.
- **N3** (iss_18f29509942b3855, pre-existing) macOS `waitid(WEXITED|WNOWAIT)` returns for a stopped child; `pipe_host::wait_child` then blocks in `wait4` holding the child lock, so `signal`/`Stop` deadlock until the child exits.
- O3 (minor) After step 5 the Hub row of the relaunched ACP agent kept the restore's reason text `pty_reconcile_live_child` although it went running through the new launch.

## 8. Re-run of 2026-12-19 after the N1-N3 fixes (Mac mini, sandboxed local stack)

Checkout `82b2e9af7` (main with N1 78b82e329, N2 6c8ee353e, N3 bdb02f64b + 0d79bf8ae; F1-F6 as in section 7);
task_18f2a90fea85a407. Evidence: `~/.cache/hp8n/evidence/` on the Mac mini (one directory per step,
`*.run.txt` transcripts; drill scripts in `~/.cache/hp8n/tools/`, step 1 scored by `score1.sh`). N1-N3 are
marked fixed with their commits and this evidence. No new finding.

| Step | Result | Findings |
|---|---|---|
| setup (F1) | PASS: `--auto-enroll` left only the bridge's own daemon, from `$DRILL_BIN`, in the bridge's group | – |
| 1 bridge-only restart (x7) | PASS 7/7: daemon unchanged, roster identical, CDP proxy re-listens (F3), ACP `running/ready` with the same `run_count` (F2), app run unchanged; session kept 7/7 with take-back before the PTY restore in 4 runs (N1 fixed) | – |
| 2 kill each | PASS: exits on the Hub in under 1 s for the PTY child and for the ACP child re-attached by step 1 (N2 fixed; also 0.44 s fresh and 0.45 s after another restart), app restarted once (new pid, gen 2), one Chrome for two opens, no `spawn_collision` | – |
| 3 daemon death | PASS: Chrome gone within 250 ms (F4); PTY and ACP `stopped`/`missing_from_pty_roster` (F2); app restarted once; `/start` with no collision or budget spend; one Chrome under the new daemon | – |
| 4 CDP stall | PASS: open refused while stalled, one Chrome, same Chrome serves after CONT | – |
| 5 reconcile window | PASS: PTY and ACP restarts held and released (`requeued= true`), launched once (F6); app restart `bridge_reconciling`, then `pty_host_unreachable`, then completed; no `last_error_json` | – |
| 5b wedged daemon | PASS: bridge online at +4.9 s with the daemon frozen (F5); starts completed after CONT | – |
| teardown | PASS without any manual kill: daemon `stop` 0.009 s, daemon, watchdogs and the step-4 Chrome gone in 1.4 s (N3 fixed); no sandbox process or listener left; production bridges unchanged | – |

- O4 (minor, by design) A Hub app reconcile that lands in a bridge-only restart gap reads every machine away and sets the run `degraded` (`src/hub/service/apps/reconcile.odin:508-513`) until the next pass (~10 s); seen once in 7 restarts, restarts and generation unchanged.
