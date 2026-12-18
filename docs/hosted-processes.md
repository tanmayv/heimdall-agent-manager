# Hosted processes

One restart-safe lifecycle for every long-running process the bridge keeps under `ham-pty-host`:
apps and scripts today, agents (PTY and ACP) and the shared browser next. A bridge-only restart
re-adopts live processes, reports the ones that died while it was away, never collides with what the
daemon still holds, and refuses starts it cannot judge yet with a retriable code.

Code: [hosted_process.odin](../src/bridge/hosted_process.odin) (the core),
[hosted_process_app.odin](../src/bridge/hosted_process_app.odin) (the app adapter, the reference),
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
| **Ledger** | `<data_dir>/hosted/<kind>/<hex(key)>.json`: `{kind, key, generation, spec_digest, pid, start, boot, daemon_id, state}`. Written as `spawning` **before** a spawn, `running` once it has a pid, and on adopt; deleted when the exit was handed to the adapter. |
| **`hosted_spawn`** | The only spawn path. A live entry of the same generation is the answer (a start sent again). Anything else under the key (an exited tombstone, an older generation, an entry without meta) is closed first. Then the adapter's `ready` hook, the ledger write, and the spawn with meta `{"hosted_kind","generation","spec_digest"}`. |
| **`hosted_reconcile_pass`** | From the daemon's identity, a **complete** roster, the ledger and the adapter's Hub intents, decides each key with `hosted_decide` (below). Nothing is touched when the roster cannot be read. Runs at the first Hub connection after boot, on every reconnect, when the gate asks for it, and from the 30 s sweep when the daemon's `daemon_id` changed. |
| **`hosted_exited`** | Every other exit (the daemon's `ChildExited`, the sweep, a refused kill): the adapter reports, and the record of that run is dropped (a newer generation's record stays). |
| **`hosted_gate`** | `""` once the first pass completed; before that the retriable `bridge_reconciling`, and `pty_host_unreachable` once the daemon stayed unreachable for 20 s. It never blocks; it asks for a pass. |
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
record with no daemon id. A daemon that cannot report its identity (older than REQ-HP-6) never counts as
replaced.

## Adding a kind

1. **Pick the key and the generation.** The key is the id the daemon, streaming and the Hub already use
   (an app's session id, an agent's instance id, `browser/<profile-hash>`). The generation is the Hub's
   number for one start of it (an app's `run_seq`). Do not put the generation in the key.
2. **Write the adapter** (`Hosted_Adapter`), about four procs:
   - `hub_intents`: what the Hub wants running here, from the kind's own durable state.
   - `on_adopt(key, generation, pid)`: rebuild the kind's runtime state for a live process. Idempotent
     (a periodic pass adopts what is already adopted). Return `false` when the kind cannot own it.
   - `on_exited(key, generation, exit)`: report to the Hub once; `generation = -1` means "the run you
     have now" (an exit event carries none). Return whether it reported, and for which generation.
   - `health(key)`: the kind's readiness probe, three-state. Map a timeout to `Unknown`.
   - `unknown_grace`: how long `Unknown` is tolerated before `Force_Restart` (0: never).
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
