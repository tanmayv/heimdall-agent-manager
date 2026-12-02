# App and script runs

How the Hub makes an app or a script run on one machine. What a bridge allows is in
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
  has found its surviving processes.
- Each bridge has its own worker: a slow machine holds up only its own runs.

| Status | Meaning |
|---|---|
| `preparing` | code is fetched and built, or the run waits (see its reason) |
| `starting` | processes start in `needs` order until all are healthy |
| `running` | all healthy, or ended cleanly |
| `degraded` | a process is restarting or unhealthy, or the bridge is away |
| `failed` | it stays open until its processes are gone, then it has `finished_at` |
| `stopping`, `stopped` | wanted, and done |

- **Health:** `health.http` must answer 2xx or 3xx; a port without it must accept TCP. 120 s to become healthy;
  a running process that stays unhealthy for 60 s is restarted unless its policy is `never`.
- **Restarts:** 5, with a delay of 1, 2, 4, 8 and 16 s; ten good minutes give the budget back. Then the run fails.
- **Blocked, not failed:** `vault_locked`, `grant_missing`, `grant_mismatch`, `grant_changed`,
  `commit_not_published`, `app_volume_in_use`, `app_volume_missing`, `secret_locked`, `bridge_offline`, ... are the run's `reason`. They use no budget, and the
  run goes on by itself. A running app whose grant was removed runs on and shows the reason; stopping never needs a grant.
- **Refused:** missing secrets (`secret_missing`, with their names), a volume on another machine (`volume_on_other_machine`) and
  roles bound to different machines (`needs_other_machine`, `several_machines`). Secrets and volumes: [app-data.md](app-data.md).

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
  next `app_status` closes it, two minutes after it was last given to a start. Needs on the same machine get the service's own port, as before. Until the stream relay exists, a
  connection to a listener is accepted and closed at once, with the reason in the bridge's log.
- **Feature:** a bridge advertises `app_streams_v1`. The Hub sends neither `app_registry` nor `remote_needs` to a
  bridge without it; a start that needs it waits with `bridge_without_streams`.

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

- One machine per run: roles bound to different machines are still refused, so remote needs and other bridges'
  snapshots are not used yet. A file part is at most about 256 KiB of data, because a bridge command holds 1 MiB.
- Run folders and input files are not pruned yet.
- The Hub sees process, script and input definitions (labels too) and plain input values, never a command.
- A script's timeout is not enforced while its bridge has restarted and cannot reach the Hub.
