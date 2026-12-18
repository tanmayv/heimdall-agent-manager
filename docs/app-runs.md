# App and script runs

How the Hub makes an app or a script run, on one machine or on several. What a bridge allows is in
[app-grants.md](app-grants.md).

Code: [service/apps](../src/hub/service/apps) (entries, reconciler, loop),
[shell_session_app.odin](../src/hub/service/shell_session/shell_session_app.odin) (the commands),
[app_session.odin](../src/bridge/app_session.odin) and [app_run.odin](../src/bridge/app_run.odin) (the bridge).

## Intent and reconciler

- **Entries** (`start_app`, `stop_app`, `start_script`, `stop_run`, ...) call `app_authorize`, record who
  acted and store what is wanted: a run, and its `desired` state. They work while the bridge is offline.
- **The reconciler** takes one step of an open run at a time: it reads the stored run, asks the bridge
  what is alive (`app_status`) and sends what is missing. It depends on no answer and no event.
- A process keeps **one session id**; each start is a new **generation**, stored before it is sent. The
  bridge answers a generation it already runs with that process, so a lost answer, a crashed bridge or a
  restarted Hub never makes a second one. After a bridge restart it answers `bridge_reconciling` until it
  has found its surviving processes ([hosted-processes.md](hosted-processes.md)).
- Each bridge has its own worker: a slow machine holds up only its own runs. A run on several machines is
  stepped by the worker of its own bridge, which asks each of its machines in turn.

| Status | Meaning |
|---|---|
| `preparing` | code is fetched and built, or the run waits (see its reason) |
| `starting` | processes start in `needs` order until all are healthy |
| `running` | all healthy, or ended cleanly |
| `degraded` | a process is restarting or unhealthy, or a machine of the run is away |
| `failed` | it stays open until its processes are gone, then it has `finished_at` |
| `stopping`, `stopped` | wanted, and done |

- **Health:** `health.http` must answer 2xx or 3xx; a port without it must accept TCP. 120 s to become healthy;
  a running process that stays unhealthy for 60 s is restarted unless its policy is `never`.
- **Restarts:** 5, with a delay of 1, 2, 4, 8 and 16 s; ten good minutes give the budget back. Then the run fails.
- **Blocked, not failed:** `vault_locked`, `grant_missing`, `grant_mismatch`, `grant_changed`,
  `commit_not_published`, `commit_differs`, `bridge_without_streams`, `app_volume_in_use`, `app_volume_missing`, `secret_locked`, `bridge_offline`, ... are the run's `reason`. They use no budget, and the
  run goes on by itself. A running app whose grant was removed runs on and shows the reason; stopping never needs a grant.
- **Refused:** missing secrets (`secret_missing`, with their names) and a volume on another machine than a process that uses it
  (`volume_on_other_machine`). Secrets and volumes: [app-data.md](app-data.md).

## Several machines

Each role of an environment is bound to a machine (`bindings`); a role without a binding runs on the run's own bridge,
which is the bridge of the first process's role (or the only bound or granted one). The processes of one run may
therefore be on several machines, and reach each other by service name through the registry and streams below. A run
on one machine behaves exactly as before: no listener, no stream, no other bridge asked.

- **The same commit everywhere.** The run's own bridge prepares first and resolves the commit (a dev run's newest
  commit too: never a working tree). Then each other machine prepares that commit, one machine at a time, before
  anything starts. Every machine of the run must advertise `app_streams_v1` (`bridge_without_streams`), hold the grant
  (`grant_missing`, `vault_locked`, ...), be online (`bridge_offline`) and report the same commit and manifest
  (`commit_differs`; also when its checkout lacks the commit, after which it is asked again). Each of these waits,
  spends no budget, and names the machine in `reason_detail`; a build that fails there fails the run, with the
  machine before the message. While a run is on several machines, its own bridge is named the same way.
- **Placement** is fixed when the run's processes are made: each process keeps its bridge for the run. Rebinding a
  role applies to the next run. A volume stays on its machine: a process bound elsewhere is refused
  (`volume_on_other_machine`), and so is a volume that processes on two machines use.
- **Start order** is `needs` order across machines: a process starts once each of its needs runs healthy, wherever it
  runs. A start names its needs on other machines in `remote_needs`; a refusal by one machine (its grant, its vault, its
  link) names that machine.
- **Partial failure.** Each step asks every machine about its own processes. A machine that does not answer keeps its
  processes as they were last seen: nothing there is restarted or counted, and its endpoints turn `gone`, so callers on
  the other machines fail fast. The run is `degraded` with that machine's reason and id (`bridge_offline`, `brg_...`); the
  other machines' processes run on, restart under their own policy, and their pages still open. When the machine is
  back, what survived there is found again and what did not is started again; nothing ever moves to another machine.
  When no machine answers the reason names none, as on one machine. Stopping stops what it can reach at once and the
  rest once its machine is back (`stopping` meanwhile); a removed bridge counts as stopped.
- **Open** goes to the exposed process on its own machine ([app-gateway.md](app-gateway.md)).
- **Scripts** run on the machine of their role. A script that needs a process on another machine is started with
  `remote_needs` and the app's run (`app_run_id`): its listener, snapshot and streams are the app run's. The Hub sends
  the app run's snapshot to the script's bridge, which reports the revision it holds in the script run's `app_status`;
  streams from that bridge are allowed for a starting or running script of the same environment and version whose
  manifest entry needs the service.

### In the pages and ham-ctl

- **Bind a role:** Settings → Machines has one choice per role (`Not bound` runs it where the app starts). A refused
  binding shows the Hub's message under the role; a role whose volume is on another machine shows that a start will be
  refused, and a machine that is not approved yet says so. `ham-ctl app bind <app> <role> <bridge-id> [--env dev]` and
  `ham-ctl app unbind <app> <role>` do the same.
- **Where things run:** Processes shows each process's machine and status (a process on an offline machine shows
  `Machine offline`). The service map lists, for each `needs` entry, the machine of that service and whether the call
  stays on the machine (direct) or goes through the Hub. Before a start this is where the bindings would place them.
  `ham-ctl app show <run-id>` has each process's `bridge_id`.
- **Reasons:** a `reason_detail` that is a bridge id is shown with the machine's name ("dawnstar is offline",
  "dawnstar is not approved to run this app", "dawnstar does not have the commit the other machines run",
  "dawnstar is too old to reach the other machines"). A build failure on another machine (`<bridge>: <message>`)
  names it the same way. ham-ctl prints the codes as they are.

## Service registry

Each run has a registry in the Hub (`app_endpoints`, one row per process, keyed by run and service) with a revision
(`app_runs.registry_revision`) that rises with every change.

- **Ready and gone** come from the bridge's `app_status` answer, which reports each session's health. A process
  that runs healthy has a `ready` endpoint (its bridge, protocol, port and generation). One that ended, restarts,
  stops or is unhealthy is `gone`, as of its generation. A late `ready` of an older generation never replaces a
  newer endpoint, and a `gone` row keeps the generation that ended it.
- **Snapshots:** after a change the Hub sends `app_registry` (run, revision, and per service its bridge, protocol,
  state and generation, never another machine's port) to every bridge that has a process of the run, and to no
  other. A bridge keeps the snapshot with the highest revision and reports it in `app_status`; a bridge that holds
  an older one is sent the snapshot again. A run whose services are all gone keeps only its revision; the bridge
  forgets the run once it has no live session of it there (after a two-minute grace).
- **Needs on another machine:** `app_start` names them in `remote_needs`. The bridge opens a loopback listener for
  each before the start and passes it in `NINJY_SVC_<NAME>_HOST/_PORT/_URL`. The listener is kept while the run
  has a live session on that bridge and is recorded in the session, so a restarted bridge opens it again on the same
  port. Once the run has no live session there (it stopped, or the start failed), the bridge's 30 s sweep or the
  next `app_status` closes it, two minutes after it was last given to a start. Needs on the same machine get the service's own port, as before. A
  connection to a listener becomes a stream to the service (below).
- **Feature:** a bridge advertises `app_streams_v1`. The Hub sends neither `app_registry` nor `remote_needs` to a
  bridge without it; a start that needs it waits with `bridge_without_streams`.

## Streams between machines

A connection to a remote-need listener is relayed as raw TCP through the Hub to the service's process on its own
bridge, over the bridges' existing Hub connections (`lib/appstream`, frames in `contracts/app_stream.odin`). The Hub
keeps no buffer for a stream; it forwards and counts.

- **Frames.** Control frames are JSON text: `app_stream_open` (bridge → Hub: run, service, the generation its
  snapshot holds), `app_stream_connect` (Hub → the service's bridge), `app_stream_opened`, `app_stream_window`
  (credit), `app_stream_eof` (one direction finished: half close) and `app_stream_close` (with a reason). Data are
  binary frames of kind `0x05` in the session-frame layout. At most 10,028 bytes of data fit inside the existing
  10,096-byte binary envelope even with the longest stream ID. Stream IDs are chosen by each end and scoped by
  the Hub to the bridge's connection, so IDs from another bridge or an earlier connection never match.
- **Authorization, on every open.** The run is looked up under the owner of the asking bridge (another owner's run
  is `run_not_found`). It must be starting, running or degraded (`run_not_running`). The asking bridge must run a
  process of the run, or of a starting or running script of the same environment and version (`not_in_run`), and one
  of those must declare the service in `needs` (`undeclared_need`). The service's endpoint must be ready (`service_not_ready`) with exactly the requested
  generation (`stale_generation`): a connection meant for a process that has since restarted is refused, never sent
  to its successor. The service's bridge must advertise `app_streams_v1` (`bridge_without_streams`) and be
  connected (`bridge_offline`). `app_stream_connect` carries the generation, and that bridge dials only a running
  process of the run whose session is that generation (`stale_generation` otherwise, so a restart between the Hub's
  check and the dial never reaches the successor), on loopback, on the port its own session records; the Hub never
  names a port (`service_gone`, `connect_failed`).
- **Flow control.** Each direction has a credit window of up to 256 KiB. A sender sends only within the credit the other
  end granted; the receiver grants it back once the bytes are written to its local socket. The Hub checks every data
  frame against the window and closes a stream that exceeds it (`window_exceeded`); so does a bridge. A slow reader
  therefore holds at most one window in its bridge and at most one window in flight at the Hub, per direction.
- **Caps per run.** At most 256 open streams (`run_streams_cap`) and 64 MiB of granted windows
  across both directions (`run_bytes_cap`). The Hub keeps 16 KiB per direction available for each unused stream
  slot. At the default caps the first 119 concurrent streams in a fresh run get 256 KiB per direction, and the
  remaining slots can still open with smaller windows. An open the Hub does not
  answer within 3 s ends with `open_timeout` and resets the program's connection (see "When the Hub is away" below).
- **Closing.** A finished direction is a half close: the other side's answer still arrives. A refused or failed
  stream resets the program's connection (it sees a reset, not a clean end), with the reason in the bridge's log.
  A bridge that disconnects ends its streams (`hub_disconnected` on the bridge, `bridge_offline` to the other end),
  and a service that resets its connection resets the client's (`reset`). A bridge that answers an open or sends data
  on a stream the Hub does not know (the open raced a reconnect) is told to close it (`unavailable`), so it does
  not keep the service's connection. Credits for a stream that ended are not answered: after a graceful end the
  receiving bridge still writes, and credits, what it holds.
- **Hub forwarding is synchronous.** The Hub writes a stream's frames to the other bridge's socket from the reading
  bridge's own reader, under that socket's writer lock, as it does for every other bridge command. Memory stays
  bounded by the windows, but a bridge whose socket is backed up delays everything else the other bridge sends to
  the Hub meanwhile (its terminals and command results too), until that write completes or fails. A per-stream queue at the Hub would remove this; it is not part of B2.
- **Metrics:** stream frames are counted in `bridge_ws_frames` with kind `app_stream`, both directions.
- **Cadence.** On Unix, data arriving on the Hub socket or a frame entering an empty app-stream outbox wakes the
  bridge's Hub loop. It still has a 25 ms idle deadline to service other queues and timers. A busy app stream does
  not sleep between full batches, but every turn gives the other drains a chance to run. Windows retains the
  timed cadence (1 ms for recent stream traffic, 25 ms while idle).

### Relay performance

C3 compared the C1 baseline with larger frames plus readiness-based wakes on Unix. Loopback is
`test_app_stream_load`, which uses the real relay and endpoints but not the Bridge runtime loop or WebSockets.
LAN is the R2 bench app on riverwood → Hub on riverwood → dawnstar over 1 GbE, using isolated Hub and Bridge
processes.

| Relay measurement | Loopback before | Loopback after | LAN before | LAN after |
| --- | ---: | ---: | ---: | ---: |
| Single stream, 256 MiB | 319 MiB/s | 320 MiB/s | 59.1 MiB/s | 111.2 MiB/s |
| Warm 64 B RTT, p50 / p99 | 0.782 / 1.064 ms | 0.787 / 1.065 ms | 3.55 / 4.51 ms | 0.79 / 0.96 ms |
| 100 parallel streams, 2 MiB echoed each | 0.59 s (341 MiB/s per direction) | 0.55 s (363 MiB/s) | 3.02 s (66.2 MiB/s) | 2.03 s (98.5 MiB/s) |
| Quiet connect + first answer, p50 | 1.65 ms | 1.44 ms | 32.21 ms | 4.40 ms |

Quiet means no active streams in the loopback harness (30 samples) and a gap of at least 2.13 s between
requests on the LAN (12 samples), which exceeds the original two-second busy period. The LAN single-stream
result is 1.88× the baseline and near R2's measured direct rate of 112 MiB/s. An earlier 512 KiB window
experiment reached 111.4 MiB/s but left most of the second half of the 100-stream cohort on 16 KiB windows.
The final 256 KiB ceiling keeps that entire cohort on full windows with the same byte cap. The 100-stream
LAN run improved from 3.52 s in that experiment to 2.03 s, with no errors. Streams still share the Bridge
connection, and synchronous Hub forwarding means a backed-up Bridge socket can delay other streams.
Idle Bridge CPU over 15 seconds stayed below 1% of one core on both machines, from 0.33% to 0.20% on
riverwood and from 0.53% to 0.80% on dawnstar.

### When the Hub is away

A remote-need listener stays open, but while its bridge has no Hub connection every connection to it is reset
at once (the bridge logs `no Hub connection`), and nothing is queued for the Hub. Streams open when the connection
drops are reset too (`hub_disconnected`). When the bridge connects again, new connections through the same listener
work, with nothing to restart. If the bridge believes the Hub connection is up but an open goes unanswered for
3 s, it resets the stream (`open_timeout`). That leaves room for two round trips through the Hub and a loopback
dial on the service's bridge, and stays below common client timeouts (5 s in R2). Calls on one machine (direct
ports) are unaffected.

## Scripts

A script run uses the running app's version. It is independent of the app's run, with two rules: a script that uses an
unshared volume of a process needs the app stopped, and a script that needs a process needs the app running.

- **Inputs** are checked by the Hub before anything is stored, and again by the bridge. Plain values are the run's
  history, in plaintext at the Hub. Secrets and files are not part of them: the owner's device seals each secret and each file
  part with the checks of a grant, bound to the run (`app_run_secret`, `app_run_file`), and the Hub passes it on unread and unstored.
  In the inputs a secret is only `{"secret":true}`; a file is its name and size.
- **The script gets** `INPUT_<NAME>` for each value (a toggle is `true` or `false`, a multi-choice a JSON list, a
  file input its folder), `NINJY_INPUTS` (a JSON file with everything but secrets) and `NINJY_RUN_DIR`
  (`<data_dir>/apps/<app>/<env>/runs/<run>`). Nothing is pasted into the command.
- **Secrets** stay in the bridge's memory until the start and reach only the process environment. If they or the files have not
  arrived after 15 minutes the run fails (`inputs_missing`); a bridge restart before the start means sending them again.
- **At most once:** a `started` file in the run's folder. A script whose end nobody saw is `lost`, never run again.
- **Timeout** is enforced by the bridge, and by the Hub 30 s later if the bridge restarted meanwhile.

## Limits

- A file part is at most about 256 KiB of data, because a bridge command holds 1 MiB.
- Nothing moves between machines by itself: no failover, no moving volumes, no replicas.
- Run folders and input files are not pruned yet.
- The Hub sees process, script and input definitions (labels too) and plain input values, never a command.
- A script's timeout is not enforced while its bridge has restarted and cannot reach the Hub.
