---
name: apps-and-scripts
description: Find, run, offer and write Apps & Scripts — the owner's long-running apps (start/stop on their machines, open remotely, share by secret link) and parameterised project scripts (deploy, release, backup, data fixes) run with typed inputs through `ham-ctl app`. Load before running a deploy, release or other operational command for a project, before starting something the user wants to keep running or reach remotely, when work looks repeatable, or when writing a `.ninjy/apps/<slug>.json` manifest.
---

# Apps & Scripts (`ham-ctl app`)

A project's **package manifest** `.ninjy/apps/<slug>.json` declares:

- an **app**: long-running `processes` the owner starts and stops on their own machines from anywhere (web UI, Ninjy chat, `ham-ctl`, MCP), opens at its own URL and shares by secret link. The Hub keeps it in the wanted state across restarts and offline machines.
- **scripts**: one-off commands with typed `inputs`, run the same way by the user, by Ninjy and by agents. One script is one reviewed entry point for an operation: everyone sets the inputs and triggers it, nobody retypes the commands.

A package may hold an app, scripts or both. Everything runs from a published commit (the publish rule's branch or tag) on machines the owner granted. Apps & Scripts is an experiment: `experimental_feature_disabled` means ask the user to enable it in Settings > Experimental.

## 1. Use what exists before you improvise

Before you deploy, release, migrate, back up, reindex or run any other operational command for a project, look for a script:

```bash
ham-ctl app list --project <project-id>     # apps of the project, status, machines
ham-ctl app scripts <app> [--env dev]       # processes, scripts and their inputs
```

If a script fits, run it instead of your own commands, and report the run id:

```bash
cat > inputs.json <<'EOF'
{"target": "staging", "dry_run": true}
EOF
ham-ctl app run <app> <script> --inputs-file inputs.json [--env dev]
ham-ctl app runs <app> [--env dev] --limit 5   # status, inputs, who started it
ham-ctl app logs <run-id> [--grep <text>]      # the script's output
```

- The inputs file is one JSON object: plain values as JSON; a `secret` input is a string; a `file` input is a path or a list of paths. Secrets and files are sealed by `ham-ctl` and never stored at the Hub. Never put a secret on the command line.
- Run with `dry_run` (or the script's equivalent) first when the script offers it and the operation is destructive or outward-facing, and show the user the plan.
- A script uses the app's running version, else the newest published one. To try unmerged work, use `--env dev` with a dev grant on the branch.
- Start, stop, restart and roll back apps with `ham-ctl app start|stop|restart|rollback <app> [--env prod|dev]`; `ham-ctl app show <app>|<run-id>` says why a run waits (`reason`, `reason_detail`).
- If no script fits, do the work as usual. Then decide whether to offer one (§3).

## 2. When to offer an app

Offer, in one sentence, to make it an app when the user wants something that should:

- keep running after this session, or be started and stopped on demand;
- be opened from their phone or another machine, or by Ninjy;
- run on a particular machine, or on several machines that talk to each other;
- be shared with someone by link.

`ham-ctl shell serve` and preview links are temporary and tied to an agent session. An app is the durable form. Example: "This dashboard dies with my session. Want me to package it as an app you can start, stop and open from anywhere?" Offer once; do not build it unasked.

## 3. When to offer a script

Offer to turn the work into a script when any of these hold:

- the same operation is likely to be repeated (by the user, by Ninjy or by agents), e.g. deploy, release, backup, restore, seed, reindex, rotate a key, regenerate a report, a recurring data fix;
- it differs between runs only in a few values (environment, version, date, a name, a toggle);
- it is risky enough that everyone should use one reviewed path instead of ad-hoc commands;
- the user wants to trigger it remotely or hand it to someone else.

Do not offer it for one-off, exploratory or still-changing work. Say what the inputs would be: "We will deploy again. Want a `deploy` script with inputs `target` (staging/prod) and `dry_run`?"

## 4. Writing a good script

```json
{
  "version": 1,
  "name": "Shop",
  "scripts": {
    "deploy": {
      "role": "ops",
      "run": "scripts/deploy.sh",
      "timeout": 900,
      "secrets": ["DEPLOY_TOKEN"],
      "inputs": [
        {"name": "target", "type": "choice", "label": "Target", "options": ["staging", "prod"], "default": "staging", "required": true},
        {"name": "version", "type": "text", "label": "Version tag", "help": "Release tag, e.g. v1.4.2", "pattern": "v[0-9]+\\.[0-9]+\\.[0-9]+", "patternHint": "vMAJOR.MINOR.PATCH"},
        {"name": "dry_run", "type": "toggle", "label": "Dry run", "help": "Show what would change, change nothing", "default": true}
      ]
    }
  }
}
```

- **Parameterise.** Everything that varies between runs is an input; nothing environment-specific (hosts, paths, versions, accounts) is hard-coded. Prefer the narrowest type: `choice` / `multi-choice` over free text, `toggle` for flags, `number` with `min`/`max`/`step`/`unit`, `date`, `text` with `pattern` and `patternHint`, `file` with `accept`/`maxFiles`/`maxSizeMb`, `secret` for credentials. Every input has a clear `label`; add `help` where the meaning is not obvious, a safe `default`, and `required` when there is no sensible default.
- **Read inputs from the environment.** Each input arrives as `INPUT_<NAME>` (name upper-cased; a toggle is `true`/`false`, a multi-choice a JSON list, a file input its folder). `NINJY_INPUTS` is a JSON file of all non-secret inputs; `NINJY_RUN_DIR` is the run's own folder for outputs. Nothing is pasted into the command, so never build shell commands from input text without quoting.
- **Safe by default.** Destructive or outward-facing scripts get a `dry_run` toggle defaulting to `true`. Make them idempotent (safe to run twice). Validate every input first and fail fast with a clear message.
- **Non-interactive.** No prompts, no TTY. Exit non-zero on failure. End with a short summary of what was done (and for a dry run, what would be).
- **Secrets** are `secret` inputs (per run) or names in `secrets` (stored per environment, set by the owner). Never in plain inputs, logs, the repo or the summary.
- **Declare what it touches:** `timeout` in seconds, `needs` (processes of the app it calls; the app must then be running), `volumes` (a script using an unshared volume needs the app stopped).
- **Keep the logic in the repo.** `run` is a thin call to a versioned file such as `scripts/deploy.sh`; `build` prepares dependencies. One operation per script, named as a verb (`deploy`, `backup-db`, `reindex`).
- Names: processes, roles and volumes are `a-z`, `0-9` and inner dashes; input names `a-z`, `0-9` and underscores. A manifest names roles, never machines; sharing is never declared in it. Unknown fields are refused. Details: `docs/apps-api.md`, `docs/app-runs.md`, `docs/app-data.md`.

## 5. From manifest to something people can run

1. Write or extend `.ninjy/apps/<slug>.json` and the script file in your task's worktree; commit it through the normal task and review flow.
2. Once merged to the publish branch (default `main`, pushed to `origin`), it is a new version: `ham-ctl app check <app>` looks now.
3. A new package needs `ham-ctl app create --project <id> --manifest <path>/.ninjy/apps/<slug>.json [--branch <b>|--tag <pattern>]`, which also validates the manifest. Ask the user before creating an app in their project.
4. **Owner steps.** Tell the user exactly what is left; do not do these unasked:
   - grant a machine: `ham-ctl app grant <app> --bridge <id> --path <checkout> [--env dev]` (or the app's Settings page);
   - bind a role to a machine: `ham-ctl app bind <app> <role> <bridge-id>`;
   - set stored secrets: `ham-ctl app secret set <app> <NAME> --value-file <file>`.
5. Run it once (dry run first) and report the run id and outcome.

## 6. Sharing

The only sharing is a secret link to the prod app's exposed web process. Only the owner in person can create one. An agent proposes it with an action card whose label says exactly what happens (`action-cards` skill):

```bash
ham-ctl action create --title "Share Photos" --operations '[{"op":"app.link.create",
  "label":"Create a secret link, for 24 hours: anyone who has it can open app photos",
  "args":{"app_id":"photos","expires_in_hours":24}}]'
```

Never ask for, relay or store a link URL. Scripts and dev environments cannot be shared.

## 7. When it does not run

| Reason | What to do |
|---|---|
| `experimental_feature_disabled` | Ask the user to enable Apps & Scripts in Settings > Experimental |
| `grant_missing`, `grant_mismatch`, `grant_changed` | Owner grants (again) the machine for this env and rule (§5) |
| `vault_locked`, `bridge_offline` | The machine's vault is locked or it is offline: tell the user which machine (`reason_detail`) |
| `secret_missing` | `details.secrets` names them; the owner sets them |
| `commit_not_published`, `ref_not_found` | Push or merge to the publish rule, then `app check` |
| `manifest_invalid` | Fix the manifest; the message names the field |
| `inputs_need_ui` (MCP) | MCP sends plain inputs only; use `ham-ctl app run` or the UI for file and secret inputs |

Blocked runs (grant, vault, offline) wait and resume by themselves; they are not failures.
