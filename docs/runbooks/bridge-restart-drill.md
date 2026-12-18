# Runbook: bridge restart drill (REQ-HP-8)

**Status: draft procedure, not yet executed.** The evidence sections are filled in when the drill runs.

This drill checks the hosted-process lifecycle ([hosted-processes.md](../hosted-processes.md),
[shared-browser.md](../shared-browser.md) "Bridge restart") end to end against a real bridge, a real
`ham-pty-host` and a real Hub. It covers PTY agents, ACP agents, apps and the shared browser.

## 0. Safety rules

- **Never run this on a production bridge or hub** (the installed Mac mini bridge, dawnstar, brolabs)
  without the user's explicit approval for that run. The default target is a sandboxed local stack
  (`scripts/local-hub.sh` + `scripts/local-bridge.sh`) built from the drill checkout.
- Every `kill` in this runbook targets a pid you have just read **and checked** with
  `ps -o pid,pgid,command -p <pid>`. Never use `pkill`/`killall` patterns: the installed bridge,
  its `ham-pty-host` and its Chromium share the binary names.
- Restart the sandbox bridge by signalling **only the bridge pid** (`kill -TERM <pid>`), never its process
  group. Production services run with `KillMode=process` (systemd) or `AbandonProcessGroup` (launchd).
  `local-bridge.sh stop` signals the whole group (`lr_stop_svc`, `kill -TERM -- -<pid>`). On Linux,
  `lr_spawn` starts the bridge under `setsid`, and the bridge starts the daemon without a new session
  (`bridge_os_start_daemon`). So `stop` also kills `ham-pty-host` and its children, and that is
  step 3's scenario, not step 1's.
- Do not run the drill from a `ham-ctl shell run` session that you will stop or kill: on macOS
  (no `setsid` binary) the sandbox bridge and its daemon stay in that session's process group.

## 1. Preconditions

| Item | Value / check |
|---|---|
| Checkout | a clean worktree of `main` that contains the REQ-HP-1..7 work (core and apps, agents, browser, Hub budgets, spawn_collision, roster-loss hint). Record `git rev-parse HEAD`. |
| `ham-pty-host` | built **from the same checkout** (it needs REQ-HP-6: daemon identity, spawn meta, `exited_at`). Do not use an installed bridge's binary; `local-dev.sh` falls back to that when `--bin-dir` has none. |
| Chromium | a headed-capable Chromium/Chrome, passed with `--browser-binary` (an isolated home does not see Playwright's cache). |
| Ports | free, and different from the installed bridge's ports. Suggested: hub 28081, proxy 28080, UI 25173, OIDC 28090, bridge 49527, endpoint 49528. |
| State root | `export HEIMDALL_LOCAL_STATE_ROOT="$HOME/.cache/hp8-drill"` (keep it short; a socket path over 103 bytes falls back to `/tmp/heimdall-<uid>/<hash>.sock`). |

Build (run in the checkout; Rust from the chain's user-approved scratch toolchain, exported in the
same shell):

```sh
export RUSTUP_HOME=<scratch>/rust/rustup CARGO_HOME=<scratch>/rust/cargo PATH="$CARGO_HOME/bin:$PATH"
cargo build --release --manifest-path tools/pty_host/Cargo.toml
scripts/local-dev.sh build --name drill            # prints the bin dir it built into
cp tools/pty_host/target/release/ham-pty-host "$HEIMDALL_LOCAL_STATE_ROOT/bin/drill/"
```

Start the stack:

```sh
scripts/local-dev.sh up --name drill --bin-dir "$HEIMDALL_LOCAL_STATE_ROOT/bin/drill" \
  --hub-port 28081 --proxy-port 28080 --ui-port 25173 --oidc-port 28090 \
  --bridge-port 49527 --endpoint-port 49528
# once, for the browser: stop the bridge and start it with the binary recorded
scripts/local-bridge.sh stop --name drill
scripts/local-bridge.sh start --name drill --browser-binary <chromium>
```

**Isolation check (stop if any fails):**

```sh
B="$HEIMDALL_LOCAL_STATE_ROOT/bridges/drill"
grep -n 'data_dir\|daemon_id\|port' "$B/config.toml"   # data_dir = "$B/data"
BRIDGE_PID=$(awk '{print $1}' "$B/run/bridge.pid"); ps -o pid,pgid,command -p "$BRIDGE_PID"
lsof -a -p "$BRIDGE_PID" -U | grep pty-host            # the drill's daemon socket -> $SOCK
lsof -t "$SOCK"                                        # the drill's ham-pty-host pid -> $DAEMON_PID
ps -o pid,ppid,pgid,command -p "$DAEMON_PID"           # binary is the drill build
ls "$B/data/hosted"                                    # ledgers appear here once something runs
```

The installed bridge's `~/.local/share/heimdall/hosted` must not change during the drill (`ls -la` it
before and after).

## 2. Evidence to capture at every checkpoint

Write everything under `$HEIMDALL_LOCAL_STATE_ROOT/evidence/<step>/` and attach it to the task as an
artifact (or a task comment) when done.

| What | How |
|---|---|
| Daemon roster (key, pid, state, meta, `exited_at`) | `"$DRILL_BIN/ham-pty-host" --socket "$SOCK" list` |
| Process tree | `ps -o pid,ppid,pgid,lstart,command -p <pids>` for the bridge, daemon, agents, app, Chromium |
| Ledgers | `ls -l "$B/data/hosted"/*/` and `cat` the records; `cat "$B/data/hosted/browser-sessions.json"` |
| Bridge log | `"$B/logs/bridge.log"`: `hosted: reported exit —`, `hosted: orphan left running —`, `bridge_reconciling`, `spawn_collision`, `bridge hub runtime ready`. An adopt is not logged: prove it from the roster and the ledger (same pid and generation; the record still `running`). |
| Hub state | the UI (instances, app runs, browser panel), and the hub log under `$HEIMDALL_LOCAL_STATE_ROOT/hubs/drill/logs/`: instance status/run_count, app run state/restart count, browser session holder |
| Timing | `date +%s.%N` before each action and when the Hub shows the result |

## 3. Drill

Set up the workload once:

1. **PTY agent**: start one seeded agent on a PTY provider (for example `claude`) from the local UI.
2. **ACP agent**: start one on an ACP provider (for example `codex` or `copilot`).
3. **App**: a project app with a health port and `restart: always` (for example a
   `.ninjy/apps/drill-http.json` running `python3 -m http.server $PORT`).
4. **Shared browser**: from the PTY agent, `ham-ctl browser open https://example.com`; in the UI's browser
   panel **take control** of that tab as the person.

Record the baseline (section 2). Note each pid, `run_count`, the app's `run_seq` and restart count,
and the tab's target id and holder (`viewer`).

### Step 1 — bridge-only restart: everything is adopted

```sh
kill -TERM "$BRIDGE_PID"; while kill -0 "$BRIDGE_PID" 2>/dev/null; do sleep 0.2; done
scripts/local-bridge.sh start --name drill
```

| Expect | Pass when |
|---|---|
| daemon untouched | `$DAEMON_PID` alive, same `lstart` |
| no relaunch | roster pids and generations equal the baseline, with no new roster entry; the Hub `run_count` and app `run_seq` are unchanged |
| Hub view | agents, app and browser reported running within one reconcile |
| person keeps control | the tab is the same target; the holder is still `viewer` |
| agent input refused | from the agent, `ham-ctl browser click`/`type` on that tab is refused (the control gate, `browser_control.odin`); `ham-ctl browser snapshot` (a read) still works |

### Step 2 — kill each process: exits are seen, restarts are clean

Kill one at a time (`kill -KILL <pid>` after `ps` confirms it), timing each:

| Kill | Pass when |
|---|---|
| PTY agent child | the Hub shows the exit within seconds (`pty_child_exited`, right `run_count`); the next wake/start succeeds |
| ACP agent child | `acp_runtime_reconcile` recovers or reports it lost; the instance can be woken again |
| app | the run is reported exited and restarted once (`restart: always`), with a new pid and no `spawn_collision` |
| Chromium | the session sees `browser_exited`; the next `ham-ctl browser open` launches **exactly one** new Chromium (roster: one `browser/<hash>` entry) |

### Step 3 — stop the bridge, kill the daemon, start the bridge

```sh
kill -TERM "$BRIDGE_PID"; wait for exit
ps -o pid,command -p "$DAEMON_PID"; kill -KILL "$DAEMON_PID"   # takes its children with it
scripts/local-bridge.sh start --name drill
```

| Pass when |
|---|
| a new daemon with a new `daemon_id`; the first reconcile reports every old entry exited (log `hosted: reported exit — … lost`) |
| the PTY agent: exit published, or an `agent_roster_loss` hint followed by the Hub probe marking it stopped |
| the Hub restarts the app once; agents start again on request; no `spawn_collision` in the log |
| restart budgets: app restart count incremented only by the real restart, not by refusals; no `restart_budget_spent` |
| no surviving orphans: `ps` shows none of the baseline pids |

### Step 4 — stall CDP `/json/version`: no duplicate browser

```sh
CHROME_PID=<pid of the browser/<hash> roster entry>
kill -STOP "$CHROME_PID"
# from the agent: ham-ctl browser open https://example.org   (expect a failure after ~3 s, not a launch)
"$DRILL_BIN/ham-pty-host" --socket "$SOCK" list                 # still one browser entry, same pid
kill -CONT "$CHROME_PID"
```

Pass when: `/json/version` times out → `Unknown` → one 3 s retry → the open fails; no second
Chromium on the profile (`ps`, roster); after `SIGCONT` the next open uses the same browser.

### Step 5 — starts during the reconcile window are retried, not failed

Make the window observable: stop the bridge, and right after `local-bridge.sh start` (before
`bridge hub runtime ready`) ask for an app start and an agent wake from the UI. If the window is too
short to hit by hand, stop the daemon process with `kill -STOP "$DAEMON_PID"` before starting the
bridge, issue the starts, then `kill -CONT` (≥ 20 s turns `bridge_reconciling` into
`pty_host_unreachable`; both are retriable).

Pass when: the bridge log shows `bridge_reconciling` (or `pty_host_unreachable`) refusals; the Hub
keeps the app run and the agent retriable (no `app_start_failed`, no failed instance, the restart
count is unchanged) and both start once the pass completes.

## 4. Failures

Any step that does not pass is a finding: record the step, the exact commands, timings, the log
excerpt and the roster/ledger before and after, then file it (`ham-ctl issue create`, or a finding on
the drill task) with a minimal reproduction. Do not fix it as part of the drill.

## 5. Teardown

```sh
scripts/local-dev.sh down --name drill          # kills the bridge's process group, then the hub
"$DRILL_BIN/ham-pty-host" --socket "$SOCK" list || true   # expect: no daemon
ps -o pid,command -p <every recorded pid>       # expect: none
```

Keep `$HEIMDALL_LOCAL_STATE_ROOT/evidence`; remove the rest of the state root only after the evidence is
attached. Confirm the installed bridge's `~/.local/share/heimdall/hosted` is unchanged.

## 6. Evidence log

_To be filled in by the drill run: date, checkout commit, host, then one table per step (expected,
observed, pass/fail, evidence file)._
