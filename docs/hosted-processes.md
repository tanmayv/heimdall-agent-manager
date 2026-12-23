# Hosted processes

One restart-safe lifecycle for every long-running process the bridge keeps under `ham-pty-host`:
apps and scripts, agents (PTY and ACP) and the shared browser. A bridge-only restart
re-adopts live processes, reports the ones that died while it was away, never collides with what the
daemon still holds, and refuses starts it cannot judge yet with a retriable code.

Code: [hosted_process.odin](../src/bridge/hosted_process.odin) (the core),
[hosted_process_app.odin](../src/bridge/hosted_process_app.odin) (the app adapter, the reference),
[hosted_process_agent.odin](../src/bridge/hosted_process_agent.odin) (the agent adapter, PTY and ACP),
[hosted_process_conformance_test.odin](../src/bridge/hosted_process_conformance_test.odin) (the kit and an
in-memory daemon). Daemon side: REQ-HP-6 in `tools/pty_host` (identity, spawn meta, `exited_at`).

## The core

```mermaid
flowchart LR
  Hub -->|intents| Core
  Ledger[(ledger on disk)] <--> Core
  Daemon[ham-pty-host roster + identity] <--> Core
  Core -->|adopt / exited / health| Adapter
```

| Piece | What it does |
|---|---|
| **Ledger** | `<data_dir>/hosted/<kind>/<hex(key)>.json`: `{kind, key, generation, spec_digest, pid, start, boot, daemon_id, state, launch}`. Written as `spawning` **before** a spawn, `running` once it has a pid, and on adopt (which keeps `launch`); deleted when the exit was handed to the adapter, or by `hosted_forget_run` when the kind reported it on its own path. `launch` is the kind's own launch record, opaque to the core. |
| **`hosted_spawn`** | The only spawn path. A live entry of the same generation is the answer (a start sent again), unless the spawn sets `replace_live`. Anything else under the key (an exited tombstone, an older generation, an entry without meta) is closed first. Then the adapter's `ready` hook, the ledger write, and the spawn with meta `{"hosted_kind","generation","spec_digest"}` merged into the kind's own meta object. A pipe child's daemon generation comes back in `pipe_generation`. |
| **`hosted_reconcile_pass`** | From the daemon's identity, a **complete** roster, the ledger and the adapter's Hub intents, decides each key with `hosted_decide` (below). Nothing is touched when the roster cannot be read. Runs at the first Hub connection after boot, on every reconnect, when the gate asks for it, and from the 30 s sweep when the daemon's `daemon_id` changed. |
| **`hosted_exited`** | Every other exit (the daemon's `ChildExited`, the sweep, a refused kill): the adapter reports, and the record of that run is dropped (a newer generation's record stays). |
| **`hosted_gate`** | `""` once the first pass completed; before that the retriable `bridge_reconciling`, and `pty_host_unreachable` once the daemon stayed unreachable for 20 s. It never blocks; it asks for a pass. |
| **Silent daemon** | A daemon that accepts connections but does not answer (stopped, deadlocked) counts as unreachable, and never keeps the bridge off the Hub: `ensure_daemon`'s ping has a 2 s deadline (`PTY_HOST_PING_TIMEOUT_MS`), read-only queries (list, capture) 5 s, and the Hub-connect path skips a daemon already found silent (the Hub drops a session whose hello comes 3 s after the upgrade). A silent daemon is neither retired nor replaced: it may still hold every run. Requests that change the daemon (spawn, restart, close, signal, input) keep no deadline, so a daemon acting late can never launch or report twice; the bounded ping in front of them refuses a daemon that is already silent. After three failures the dependency breaker answers for 30 s without asking, so starts work again within about 30 s of the daemon answering. |
| **Health** | Three states. `Alive`; `Dead`; `Unknown` (a probe timed out), re-checked with a backoff from 1 s to 30 s and never treated as `Dead` on its own. A process still `Unknown` after the adapter's `unknown_grace` gets `Force_Restart`. |

### The reconcile table (`hosted_decide`)

| Roster | Ledger / intent | Decision |
|---|---|---|
| alive | any | **Adopt** (the roster's generation and pid win) |
| exited | record or intent | **Report exited** with the daemon's code, then close the tombstone |
| any | `spawning` record, no intent | **Forget** (that spawn never happened; a tombstone under it is closed) |
| absent | record names another `daemon_id` | **Report exited**, lost (the old daemon took its children) |
| absent | same or unknown daemon, OS identity gone (or never recorded) | **Report exited**, lost |
| absent | same or unknown daemon, OS identity alive | **Orphan**: alive outside the daemon, never reported, logged |
| absent | same or unknown daemon, identity unreadable | **Keep**: asked again next pass |
| row of this kind (meta) | none | **Close tombstone** if exited, **Orphan** if alive |
| row without meta | none | not this kind's: untouched |

A key known only from an intent (a process started before the ledger existed) is decided as a running
record with no daemon id and the intent's identity. A daemon that cannot report its identity (older than
REQ-HP-6) never counts as replaced.

With `strict_exit` (agents) the two "absent" rows need proof: a record on another daemon is probed like
any other, and an identity that cannot be read is **Keep**. Only an OS identity that is gone reports.

Before acting on a key a pass takes the adapter's `claim` (when it has one) and releases it after. A claim
must not block: a kind's start may hold its own per-key lock while it waits for the kind lock, so the pass
only tries; a busy key is kept for the next pass.

## Adding a kind

1. **Pick the key and the generation.** The key is the id the daemon, streaming and the Hub already use
   (an app's session id, an agent's instance id, `browser/<profile-hash>`). The generation is the Hub's
   number for one start of it (an app's `run_seq`). Do not put the generation in the key.
2. **Write the adapter** (`Hosted_Adapter`), about four procs:
   - `hub_intents(roster)`: what the Hub wants running here, from the kind's own durable state (the
     pass's complete roster is passed for a kind that only knows intents next to it).
   - `on_adopt(key, generation, pid)`: rebuild the kind's runtime state for a live process. Idempotent
     (a periodic pass adopts what is already adopted). Return `false` when the kind cannot own it.
   - `on_exited(key, generation, exit)`: report to the Hub once; `generation = -1` means "the run you
     have now" (an exit event carries none). Return whether it reported, and for which generation.
   - `health(key)`: the kind's readiness probe, three-state. Map a timeout to `Unknown`.
   - `unknown_grace`: how long `Unknown` is tolerated before `Force_Restart` (0: never).
   - optional `claim` / `release` (a non-blocking per-key lock) and `strict_exit` (above).
   - optional `defer_exit(key, generation)`: true when another owner inside the kind decides this
     exit (an ACP child's recovery). The pass then keeps the key: no report, the daemon entry and the
     record stay, and that owner drops the record with `hosted_forget_run` once it reported.
3. **Start only through `hosted_spawn`.** Put whatever must hold after the old process is gone (a port
   it let go of, a one-shot claim) in `ready`. Gate the start command with `hosted_gate`.
4. **Route every exit through `hosted_exited`**, and call `hosted_reconcile_pass` for the kind from
   `bridge_shell_session_reconcile_now` next to the app pass, so the gate opens only when every kind
   has been decided.
5. **Pass the conformance kit**: write a `Hosted_Conformance` harness whose procs drive the kind's
   production paths, run `hosted_conformance_run` on `Hosted_Fake_Daemon` (swap it in with
   `hosted_fake_install`), and add an opt-in run on a real `ham-pty-host`.

## The conformance kit

`hosted_conformance_run(t, harness)` checks, in order:

1. spawn, bridge restart, adopted with the same pid (and the same start sent again answers that pid);
2. a kill after the restart is reported, exactly once;
3. a death during the bridge's outage is reported;
4. a restart over the daemon's exited tombstone succeeds;
5. a start during the reconcile window gets `bridge_reconciling`, then succeeds after the pass;
6. a new daemon identity marks every old entry exited, and new starts run on the new daemon.

Runs today:

| Test | Daemon |
|---|---|
| `test_hosted_conformance_kit_on_a_minimal_adapter` | in-memory, a toy adapter (proves the kit and the core) |
| `test_app_hosted_conformance` | in-memory, the app adapter |
| `test_app_hosted_conformance_live` | a real `ham-pty-host` (`-define:HEIMDALL_PTY_LIVENESS_LIVE_TEST=true`, binary in `HEIMDALL_HAM_PTY_HOST_BIN`) |
| `test_agent_hosted_conformance_pty`, `_acp` | in-memory, the agent adapter (PTY and pipe children; the ACP harness runs `acp_runtime_reconcile` after each pass, as a reconnect does) |
| `test_agent_hosted_conformance_live` | a real `ham-pty-host`, both transports (same opt-in) |
| `test_browser_hosted_conformance` | in-memory, the browser adapter |
| `test_browser_hosted_conformance_live` | a real `ham-pty-host` (same opt-in); also checks the browser is a piped child |
| `test_browser_real_chromium_under_pty_host` | a real `ham-pty-host` and a real Chromium (same opt-in, plus `HEIMDALL_TEST_CHROMIUM`) |

## Apps

- Key: the Hub's session id. Generation: `run_seq`. Intents: the app session specs plus live map entries.
- `app_start_run` decides New / Restart / Running as before, then spawns through `hosted_spawn`; `ready`
  waits for the port and claims a script's one start.
- `bridge_shell_session_reconcile` leaves app specs alone; the app pass adopts them (rebuilding the
  session from its spec) or reports them. `bridge_shell_session_finalize_exit` sends app exits through
  `hosted_exited`.
- Health: a refused connection or an error status is `Dead`, a timeout `Unknown`. `app_status` reports an
  `Unknown` process healthy for `APP_HEALTH_UNKNOWN_GRACE` (2 min), then unhealthy, and the Hub's own
  `UNHEALTHY_SECONDS` rule restarts it. The bridge never kills an app on its own: for apps the forced
  restart is the Hub's.
- An exit nobody observed is reported as `exited` without an exit code; the Hub counts an unknown code
  as a failure.

## Agents (PTY and ACP)

- Kind `agent`. Key: the agent instance id. Generation: the Hub's `run_count`. The daemon lists pipe (ACP)
  children in the same roster as PTY ones, so one kind covers both transports.
- Start: `bridge_runtime_launch_agent_pty_host` spawns through `agent_hosted_spawn` with `replace_live`
  (its token was already rotated, as before); ACP launch and recovery spawn through
  `acp_hosted_spawn_pipe`, which keeps the ACP meta (`launch_epoch`, `state_path`) and returns the pipe
  generation. A provider test keeps the plain path. The ledger's `launch` holds
  `{transport, provider, model, launch_epoch, launched_at_unix_ms, project_path, token_hash}`.
- Intents: for each roster row that is not another kind's, the instance's current run when its token
  record is still valid and its exit was not handed on. Legacy children (no meta, no record) are found
  this way.
- Adopt: restores `startup.pty_pid`, `startup.rec` (run_count, token hash), the launch record, the
  transport and `pty_process_alive`, so the daemon's later `ChildExited` is published
  (`bridge_pty_host_publish_agent_exit`) and activity and wakes work. An ACP child is only `starting`
  here; its session re-attach stays in `acp_runtime_reconcile` (launch_epoch semantics unchanged).
- Exits (PTY): a tombstone's exit is published like a `ChildExited`, generation-bound
  (`process_exit{pid, exit_code, run_count}`, reason `pty_child_exited`). The pass collects them and
  publishes after it lets go of the kind lock, and only when the run is still the instance's current,
  valid, unreported launch (a launch of a newer run may land in between and is never overwritten).
- Exits (ACP): `defer_exit` leaves every pipe-hosted launch (from its launch record, or for a launch
  from before the ledger, from the ACP journal of its launch epoch) to `acp_runtime_reconcile`, which
  re-attaches, recovers under the same run, or reports it lost. Its terminal paths (lost and closed,
  stop confirmed, terminal checkpoint) fence the launch and drop the record
  (`agent_hosted_acp_exit_handed_on`); after that the pass closes the tombstone without reporting.
- Lost exits (PTY): an exit with no tombstone has no code the Hub accepts: it is recorded locally and
  resolved by the Hub's own probe (`missing_from_pty_roster`). `agent_hosted_report_lost` queues an
  `agent_roster_loss{agent_instance_id, run_count}` hint
  ([agent_roster_loss.odin](../src/bridge/agent_roster_loss.odin)), sent by the hub-runtime loop and
  kept pending while the socket is down (memory only). It is a request to probe, never evidence: the
  Hub ([roster_loss_hint.odin](../src/hub/service/agent/roster_loss_hint.odin)) drops it unless the
  bridge owns the instance, the run is the row's current one and the row is running or unreachable,
  rate-limits it per bridge/instance/run (60 s, 128 rows), and the task engine timer
  (`taskv2.drain_roster_loss_hints`) runs the existing generation-bound probe. Only the probe's
  absence (`missing_from_pty_roster`, `orphan_reaped`) projects the row stopped, guarded by the probed
  generation; a lease holder is left to the terminal probe and its claim rules.
- Each launch's exit is fenced once in the token store (`exit_reported`, per token hash: a bot's idle
  restart and an ACP recovery reuse the run under a new token).
- Stops: a confirmed stop (and the reconnect reap of a user-stopped instance, now with a stop intent so
  its exit reads `stopped`) forgets the instance's records.
- Gate: `bridge_agent_gate` refuses launch, wake and runtime input with `bridge_reconciling` (or
  `pty_host_unreachable`; both retriable, not counted by the Hub) until the first pass, once the Hub
  connection armed it. The agent pass runs in `bridge_shell_session_reconcile_now` before the app and
  browser passes, so the gate opens only when every kind was decided, and again when the daemon's
  identity changes.
- Lock order: the instance's lifecycle lock, then the kind lock (a launch); the pass reaches lifecycle
  locks only through `claim` (a try-lock).

## Shared browser

[hosted_process_browser.odin](../src/bridge/hosted_process_browser.odin),
[browser_session_ledger.odin](../src/bridge/browser_session_ledger.odin).

- Key: `browser/<first 16 hex of sha256(profile)>`. Generation: the ledger's previous one plus one (the
  browser has no Hub run). No Hub intents: the browser is the bridge's own. `on_adopt` and `on_exited`
  only keep the books; a session notices a dead browser on its own CDP connection (`browser_exited`).
- Launch: `browser_ensure` decides as before (identity check, agent port, `DevToolsActivePort`, mode
  settling), then launches through `browser_hosted_launch`: the gate, then the roster. A live entry under
  the key is never closed for a launch: the launch waits up to 5 s for it to exit and otherwise refuses
  (`browser_running`). Chromium runs as a piped child (no TTY) under `/bin/sh -c 'exec "$0" "$@" >/dev/null'`,
  which keeps its pid and keeps its stdout out of the daemon's acknowledged log (a full log stalls the
  child). The display variables (`DISPLAY`, `WAYLAND_DISPLAY`, …) of the bridge go with the spawn, so a
  headed browser opens where the bridge runs. With no daemon the browser is launched directly, as before;
  it moves under the daemon when it next launches.
- The browser dies with its daemon, as every piped child does: Linux sets `PR_SET_PDEATHSIG(SIGTERM)`,
  and on macOS a watchdog armed before exec (`parent_death_watchdog`, `tools/pty_host/src/pipe_host.rs`)
  sends `SIGTERM` to the child's process group when the daemon exits. Chromium ignores stdin EOF, so
  without this a killed daemon left it running outside any roster (F4). After a daemon death the next
  pass reports the browser lost, and the next session launches exactly one under the new daemon. The
  watchdog is a fork of the daemon, so `ps` shows it with the daemon's command line, as a child of the
  piped child (for example of Chrome). It holds no descriptor and exits with the child.
- Health is the CDP identity: verified `Alive`, a refused port `Dead`, a timeout (or another browser on
  the port) `Unknown`. `unknown_grace` is 0: the core never forces a browser restart. A `/json/version`
  that times out is `Unknown`, never `Absent`: `browser_ensure` asks once more with 3 s and otherwise
  fails the open without launching a second browser on the profile.
- A browser launched outside the daemon (an older bridge) is used where it runs, by its CDP identity.
  The only paths that close a browser on purpose (mode settling, the agent port) ask
  `browser_shared_users` first, which counts sessions, agent CDP links, sessions being restored and
  ledger tabs not yet decided.
- Sessions: see [shared-browser.md](shared-browser.md) "Bridge restart" for the session ledger and the
  fail-closed control gate.
