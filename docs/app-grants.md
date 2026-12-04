# Standing app grants

A standing grant lets **one bridge** prepare and run **one app environment**, the app and
its scripts, unattended. The Hub is trusted (see below). In normal operation it supplies no command: the bridge derives every command from the
checkout the grant names.

Code: [app_grant.odin](../src/bridge/app_grant.odin) (the grant) and
[app_session.odin](../src/bridge/app_session.odin) (what runs under it).

- **Contents:** app, environment, bridge, project, the owner's checkout path, manifest path,
  and a branch or tag rule. Unknown, missing or invalid fields are refused.
- **Sending:** one `app_grant_op` command whose sealed document passes the same checks as a shell
  `enc_spec`: current vault epoch, bridge, boot, operation and environment (as `session_id`), 60 s
  freshness and a nonce used once. Kinds: `app_grant` and `app_grant_remove`.
- **Storing:** one owner-only file per environment, `<data_dir>/app-grants/<env>.json`, read on
  every lookup. Sending again replaces it; removing it revokes.
- **Hub:** keeps a flag per environment and bridge (`app_grants`) for display. It decides nothing.
- **Commits:** the newest commit of the granted rule, or one the rule contains on `origin` now.
  The rule is fetched every time, so without network or origin the commit is refused.

## Running under a grant

The Hub sends `app_release`, `app_prepare`, `app_prepare_status`, `app_start`, `app_status`, `app_run_input` and `app_volume_delete` only to a bridge with the
`app_session_v1` feature, and only ids, a commit, a run number and what the owner sealed. Each command but `app_status` and `app_volume_delete` needs an unlocked
vault and a grant for that app, environment and project; a refusal has a stable code
(`vault_locked`, `grant_missing`, `grant_mismatch`, `app_not_prepared`, ...).

- **Release** looks: it fetches the granted rule and reports the newest commit with the names in its manifest. It
  checks out, builds and runs nothing ([apps-api.md](apps-api.md)).
- **Prepare** answers at once and works in the background: resolve the commit on `origin`, check it
  out, run the builds. The grant is checked again before each step. Success is recorded on the
  bridge as this commit under exactly this grant. Build output leaves the bridge only vault-sealed.
- **Start** runs a recorded commit. It never fetches or builds, so it works offline; after the
  grant changed, a commit must be prepared again. The command is the manifest's, read from the
  commit itself. `shell_start` cannot start an app, even with a sealed spec.
- **Scripts** are prepared with the app and started by the same command, at most once. Their services
  are those of the app's running run, and their inputs come as [app-runs.md](app-runs.md) says.
- **Again:** `app_start` with the same run number answers with what already runs; a higher number
  restarts the process. Everything is checked and the environment rebuilt before the old process is closed.
- **Volumes:** one user at a time, or a process and its scripts on a shared one ([app-data.md](app-data.md)).
- **State:** `app_status` reports a run's sessions, exits and health, and the registry revision it holds; it needs no grant.
- **Registry:** `app_registry` (and `remote_needs` in `app_start`) go only to a bridge with `app_streams_v1`. It stores the
  run's snapshot and needs no grant: it starts nothing and holds no address of another machine.
- **Streams:** `app_stream_connect` needs no grant either. The Hub authorizes every stream against the run and its
  declared needs, and the bridge dials only a running process of that run, on loopback, on the port its own session
  records ([app-runs.md](app-runs.md#streams-between-machines)).
- **Environment:** `PORT`, `NINJY_SVC_<NAME>_HOST`, `_PORT` and `_URL` for each `needs` entry with a
  port (a loopback listener of this bridge when the service runs on another machine, see
  [app-runs.md](app-runs.md#service-registry)), and volume directories. Values travel only in the pty-host spawn request; the session spec
  on disk holds ids. Declared secrets are opened for the start ([app-data.md](app-data.md)).
- **Ports** are free loopback ports, one per process of a run, kept over a restart.

App sessions (`kind=app`) belong to an app run. Neither chain close nor the 24 hour limit stops them.

## The Hub is trusted

The seal keeps a grant from other users and from whoever reads the Hub's database or traffic. It does not protect a bridge from
its own Hub. This is the owner's decision. A hostile or taken-over Hub could:

- **Make a grant.** A seal does not say what the document is for, and the bridge seals parts of files the Hub asks to view. The Hub
  can write a grant as text into a file, have the bridge seal it, and send it back. The bridge then runs code from any ref of
  a checkout on it, unattended, until the file is deleted.
- **Start a shell** with a command of its choice, the same way. This is older than apps and applies to every bridge.
- **Delete volume data,** or pass one app secret off as another. Those documents are sealed the same way.
- **Choose the script and its inputs.** Under any grant it picks which script of the commit runs, and its plain inputs. A
  script that gives an input to a shell runs the Hub's code.
- **Reach every declared port.** A tunnel goes to any session of the bridge with a declared port. `expose` is
  enforced by the Hub, not by the bridge.

So run bridges only against a Hub you control or trust like the machine itself.

## Limits

- Anyone who holds the vault key can send a grant, including an agent that can already run shells
  on the bridge. `ham-ctl app grant` works for agents, on any bridge of the owner, and nobody is asked in person.
- The Hub can start or stop a granted app, choose an older commit of the granted rule, and
  hold back a grant or a removal. To revoke without the Hub, delete the file on the bridge.
- Whoever can push to the granted ref can run code on the bridge.
- The bridge's OS user is trusted: it can edit the file and the checkout.
- A stored grant has no expiry and stays in force after a vault rotation, a device revocation, and the end of the agent that made it.
- A run on several machines needs a grant on each of them; each bridge checks only its own.
- A port is free when chosen; a program that takes
  it before the process binds it makes that process fail.
- A commit stays startable under the same grant after its branch was rewritten.
- Grants cover commits, not an uncommitted working tree.
