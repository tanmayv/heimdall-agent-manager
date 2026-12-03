# Apps API and `ham-ctl app`

How an owner sees and runs apps and scripts. How a run is made is in [app-runs.md](app-runs.md), what a
machine allows in [app-grants.md](app-grants.md).

Code: [app_handlers.odin](../src/hub/transport/http/app_handlers.odin), service
[catalog.odin](../src/hub/service/apps/catalog.odin) and [versions.odin](../src/hub/service/apps/versions.odin),
[app_cmds.odin](../src/ctl/app_cmds.odin). The pages are in [components/apps](../src/ui/components/apps).

## Access

- Every route needs the `apps` experiment of the caller's owner (403 `experimental_feature_disabled`), then
  `app_authorize`. An app of someone else answers like a missing one (404); lists and counts hold only own apps.
- An agent's instance token acts for its owner, and is recorded as itself (`started_by`, `stopped_by`). A bridge
  credential alone is refused.
- The only sharing is secret links ([app-links.md](app-links.md)), which only the owner in person can make or end.
  App deletion and its preview are also limited to the owner in person.
- AI connectors read apps over MCP with the `mcp:apps:read` permission (`apps.list`, `apps.get`, `apps.runs`)
  and create, edit, bind roles, check for versions, start, stop, restart, roll back and run scripts with
  `mcp:apps:write` (`apps.create`, `apps.update`, `apps.configure`, `apps.control`): see
  [mcp-capabilities.md](mcp-capabilities.md#apps). They act as the owner through the same service and
  `app_authorize`, and are recorded as the AI connection: actor kind `mcp` with the connection's grant id in
  `started_by`, `stopped_by` and the environment's `desired_changed_by`. MCP runs scripts with plain inputs only
  (a file or secret input is `inputs_need_ui`), never returns a secret value, and grants, secret values, volumes
  and app deletion stay owner-only in the UI.
- Actor kinds are `user`, `agent`, `internal` and `mcp`. A refused start with `cause` `secret_missing` also
  carries `details.secrets`, the names of the missing secrets (never a value).

## Routes

Under `/api/v1`. `{app}` is an id or a slug, `{env}` is `prod` or `dev`. A body is a JSON object with only the
fields named here.

| Route | What |
|---|---|
| `GET /apps[?project_id=]` | list, with status and `update_available` of each environment |
| `POST /apps` | `{project_id, name, description?, manifest_path, release: {kind: branch\|tag, ref}}`. The slug is that of `.ninjy/apps/<slug>.json`. Makes `prod` and `dev` |
| `GET`, `PATCH /apps/{app}` | show; change `{name?, description?, release?}` |
| `GET /apps/{app}/deletion` | preview affected secret references and outstanding machine orders |
| `DELETE /apps/{app}` | `{confirm, references?, grants?, volumes?}` ([deletion below](#delete-an-app)) |
| `GET /apps/{app}/versions` | versions, newest number first |
| `PUT`, `DELETE /apps/{app}/envs/{env}/bindings/{role}` | `{bridge_id}`: the machine of a role |
| `GET`, `POST .../grants`, `POST .../grants/revoke` | status; `{bridge_id, sealed}`: send or remove a grant |
| `POST .../check` | look for a new version now |
| `GET .../package[?commit=]` | processes, scripts and inputs of what would run |
| `POST .../start`, `POST .../restart` | `{version?}` in prod, `{commit?}` in dev; 202 `{run, note}` |
| `POST .../rollback` | `{version?}`, by default the version before the one that ran last |
| `POST .../stop` | stop the app |
| `POST .../scripts/{script}/runs` | `{inputs?, version?\|commit?}`; `inputs` is the JSON object as text |
| `GET .../secrets` | name, version, whether there is a value, who changed it; never a value or ciphertext |
| `PUT`, `DELETE .../secrets/{NAME}` | `{sealed}`, or `{sealed, from_env_id, from_name}` to reuse one: [app-data.md](app-data.md) |
| `GET .../volumes`, `POST .../volumes/{id}/delete` | list; `{confirm, sealed}`: the volume's name again and the owner's sealed order |
| `GET`, `POST .../links`, ... | secret links: [app-links.md](app-links.md) |
| `GET .../runs[?limit=]` | history, newest first (50, at most 200) |
| `GET /app-runs/{run}`, `POST /app-runs/{run}/stop` | one run and its processes |
| `POST /app-runs/{run}/inputs` | `{sealed}`: one secret or file part of a script run |
| `GET /app-runs/{run}/logs` | `process`, `offset`, `limit`, `grep`; a process is needed when there are several |

`inputs` is text because the Hub checks exactly what was sent, and because authentication refuses any body with a
member named `token`. A secret in it is `{"secret":true}`; a value there is refused and not repeated.

## Versions

- A version is a commit a bridge found under the app's publish rule: the branch's tip, or the highest tag that
  matches. A commit is recorded once, and a version never changes.
- **Looking** is `app_release`, a bridge command under the prod grant: it fetches, resolves the rule and reads the manifest
  of the commit. It checks out, builds and starts nothing, and reports names and inputs, never a command. A
  rule or manifest path other than the granted one is `grant_mismatch`.
- The Hub looks at a start without a version, on `check`, and every 10 minutes for apps whose prod environment is
  granted somewhere. `checked_at` and `check_error` are the last look.
- **Start** uses the newest version. If the machine cannot look (offline, locked, busy, no network, no grant)
  it uses the newest one known and says why in `note`. If the newest commit itself cannot run (`manifest_invalid`,
  `ref_not_found`, ...) or none is known, the start is refused; an older version runs only when it is named.
- A **running** app is never changed: `update_available` says that the rule names another version. A start of a
  running app returns its run. **Restart** stops it and starts the newest version, which waits until the old processes
  are gone. **Rollback** does so with an older version; the next plain start is the newest again.
- A new publish rule forgets the newest version. Grant the app again, because a grant names the rule.
- **Dev** has its own grant, which may name another branch. A dev run is a commit, not a version.
- A script uses the running app's version, else what a start would use. It needs no app run before it.

## Grants

The caller seals a grant for one bridge process (`boot_id`), with a nonce and a time, as [app-grants.md](app-grants.md)
says. The Hub passes it on unread and keeps a flag after the bridge accepted it. Status asks each flagged or bound
bridge: `granted`, or the code it would refuse with (`grant_missing`, `vault_locked`, `bridge_offline`, ...). A grant or
removal needs the bridge online. `ham-ctl app grant` and `revoke` do the sealing.

## Delete an app

Deletion stops all app and script runs in both environments, revokes secret links and machine grants, and
removes all managed volumes, secrets, release snapshots, logs and run history. The project, Git repositories,
and tracked manifest file are kept. The same slug can be registered again after deletion succeeds. Bridge
build and checkout caches are not managed by deletion.

1. Read `GET /apps/{app}/deletion`. Review `references` (app id, slug, environment and secret name). Those
   secrets will be unset in the listed apps. Those apps and their runs stay. Existing processes may still
   have the old value until stopped. Historical audit entries pointing to the deleted source secret are removed.
2. Send `DELETE /apps/{app}` using the preview's app id, the exact slug as `confirm`, and the preview's
   `references` unchanged. A changed list must be reviewed again before deletion can start.
3. For each preview grant and volume item without `removed: true`, submit an `{id, sealed}` in the corresponding array. Start with
   the same owner-sealed `app_grant_remove` or `app_volume_delete` document as for individual cleanup. The
   item's `env_id` is the document's `session_id` and its `bridge_id` identifies the machine. For a volume,
   include its `name`. The Hub checks the confirmation and the machine verifies the sealed order.

Success is 200 with `{deleted: true}`. If the app is stopping or a machine has not acknowledged cleanup,
the Hub reports the pending work (409, `app_delete_pending`) and retains the app record. The app is no longer
startable. Fix the reported problem, get a fresh preview and sealed orders, and repeat the request. An
offline but enrolled machine must come back online. If a machine was removed or its enrollment revoked, the
Hub forgets its records without a sealed order and does not claim to erase any data still on that machine.
A bridge that reports it is too old must be updated before it can remove logs or verify volume deletion. The CLI and app detail dialog handle the preview and sealing.

## Live updates

After each stored change of an app the Hub sends its owner `resource_changed` with `resource: "app"` and the app's id (empty
when all links were turned off). It holds nothing else; the pages read again.

## Address

Each environment gets a `url_label` when it is made: 8 characters of `a-z` and `2-9` without `i`, `l`, `o`, from the
system's random source, unique across the Hub. Nobody chooses or changes it. `url` is where its owner opens it, or
empty while the Hub has no `--app-origin` ([app-gateway.md](app-gateway.md)).

## ham-ctl

`ham-ctl app list | show | create | update | delete | bind | unbind | grants | grant | revoke | check | versions | start | stop |
restart | rollback | scripts | run | runs | logs | link | secret | volumes | volume delete`; `ham-ctl app --help` has the flags. Unknown flags are refused.

`run <app> <script> --inputs-file <file.json>` reads one JSON object: a secret is a string, a file input a path or a list of
paths. Secrets and files are sealed and sent after the run was made; if one does not arrive the run is stopped. No value is
taken from the command line.

`secret set <app> <NAME> --value-file <file>` seals a value here, and `volume delete <app> <name> --confirm <name>` an order for the
volume's machine. The browser does the same for what the pages send.

`delete <app> --confirm <slug>` prints the dependent app secrets it will unset and seals the machine orders.

`create` checks the manifest locally and sends only its name, its path in the repository and the rule.

## Limits

- Looks use one machine, the one prod is bound to or granted on. A first fetch of a large repository may take longer than
  a look waits (30 s); the fetch goes on and a later look finds it.
- The log of a failed build is not shown yet.
