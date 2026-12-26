# Heimdall remote bridges on Cloudflare

One Worker and one Durable Object (DO) per user. Each DO owns that user's Container, which runs the unchanged `ham-bridge`. The hub starts, stops, checks and destroys a user's container. The container keeps its encrypted state in the DO. A browser enrols a new remote bridge with a hub-signed one-time ticket.

Design: `docs/plans/c2-cloudflare-worker-increments.md` (rev 3).

## Routes (the complete list)

| Route | Caller | Credential | Answer |
|---|---|---|---|
| `POST /v1/u/<owner>/start` | hub | `Bearer HUB_KEY` | `{state, start_id, boot_verifier}` |
| `POST /v1/u/<owner>/stop` | hub | `Bearer HUB_KEY` | `{state}` |
| `POST /v1/u/<owner>/destroy` | hub | `Bearer HUB_KEY` | `{state}` |
| `GET /v1/u/<owner>/status` | hub | `Bearer HUB_KEY` | `{state, start_id, boot_verifier, enrolled, state_lost, last_restore, generation}` |
| `GET /v1/c/<owner>/state` | container | `Bearer <state token>` | the decrypted state with `X-Heimdall-Generation` and `X-Heimdall-Next-Generation` |
| `PUT /v1/c/<owner>/state/<gen>` | container | `Bearer <state token>` | `{generation, repeated}` |
| `POST /v1/enrol` (+ `OPTIONS`) | browser (UI origin) | hub-signed ticket | `{accepted: true}` |

- Every other path or method answers **403** to the hub key and **401** without a credential.
- The hub key gets 403 on `/v1/c/...` and `/v1/enrol`.
- No route exports state to the hub, sets the image or command, or passes environment variables.
- The container receives only `HEIMDALL_*` variables built by the DO:
  - `HEIMDALL_REMOTE_OWNER`, `HEIMDALL_HUB_URL`, `HEIMDALL_STATE_URL`;
  - `HEIMDALL_STATE_TOKEN`, `HEIMDALL_BOOT_TOKEN`, `HEIMDALL_START_ID`, `HEIMDALL_STATE_SECRET`;
  - on enrolment only, `HEIMDALL_PAIR_CODE` and `HEIMDALL_PAIR_SALT`.

## Configuration

### Secrets (set by `deploy.sh` from files; never in `wrangler.jsonc`, argv or logs)

| Secret | What | Create with |
|---|---|---|
| `HUB_KEY` | The hub's bearer key for the four control routes. The hub holds the same value in `HEIMDALL_REMOTE_WORKER_KEY` (or `_FILE`). | `openssl rand -hex 32 > ~/heimdall-secrets/hub.key` |
| `STATE_KEY` | 32 bytes (64 hex). Per-user state keys are derived from it with HKDF. | `openssl rand -hex 32 > ~/heimdall-secrets/state.key` |

Keep the key files **outside the repository** (for example `umask 077; mkdir -p ~/heimdall-secrets`). `*.key` is gitignored here as a second guard. Losing `state.key` makes every stored state undecryptable (see Rotating secrets).

### Variables (set by `deploy.sh` from arguments)

| Variable | What |
|---|---|
| `HUB_URL` | The hub the bridges dial (https). |
| `WORKER_ORIGIN` | This Worker's public origin. It is also the enrol ticket's audience, so a ticket for another deployment is refused. |
| `UI_ORIGINS` | Comma-separated UI origins allowed to call `/v1/enrol` (CORS). Only https, plus http for localhost. |
| `HUB_TICKET_PUBLIC_KEY` | The hub's enrol-ticket public key: the raw uncompressed P-256 point (65 bytes), base64url. See `tests/fixtures/enrol_ticket.json (repo root)` for the format. |
| `HUB_SILENCE_LIMIT_MS` | Backstop: a container whose hub has been silent this long is stopped (default 6 h). Set it with `--hub-silence-limit-ms`, for example `1800000` (30 min) on a test deployment. Keep it well above 5 min: the hub reads the status of every starting or connected bridge every 5 min, so only a hub that is really gone trips it. |
| `DRAIN_DEADLINE_MS` | After a stop, the container's state token stays valid this long for its drain save, then the container is hard-stopped (default 30 s). |

### Hub side
- `HEIMDALL_REMOTE_WORKER_URL` (or `--remote-worker-url`) is this Worker's origin.
- `HEIMDALL_REMOTE_WORKER_KEY` or `HEIMDALL_REMOTE_WORKER_KEY_FILE` is the `HUB_KEY` value.
- `HEIMDALL_REMOTE_TICKET_KEY_FILE` names the hub's enrol-ticket signing key: a P-256 private key in PKCS#8 PEM (`-----BEGIN PRIVATE KEY-----`), kept outside the repository and the database. The hub refuses to start with a malformed key; without one, Enable answers `not_configured`. The ticket audience is the origin of `HEIMDALL_REMOTE_WORKER_URL`, so it must equal `WORKER_ORIGIN`. Make the key pair and the Worker's `HUB_TICKET_PUBLIC_KEY`:

  ```sh
  umask 077
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ~/heimdall-secrets/ticket.key
  openssl pkey -in ~/heimdall-secrets/ticket.key -pubout -outform DER | tail -c 65 | base64 | tr '+/' '-_' | tr -d '=\n'
  ```

### Web UI side
The browser hands the Worker the pairing code, so the UI takes the Worker's origin from its **build**, never from the hub (`src/ui/utils/remoteWorkerOrigin.ts`). A UI built without it shows no Enable ("This build of the app has no cloud bridge service").

| Build variable | Flake override | What |
|---|---|---|
| `VITE_REMOTE_WORKER_ORIGIN` | `remoteWorkerOrigin` | This Worker's origin. Must equal the hub's `HEIMDALL_REMOTE_WORKER_URL`. |
| `VITE_REMOTE_HUB_ORIGIN` | `remoteHubOrigin` | The Worker's `HUB_URL`, only when it is not the UI's own origin (for example the UI is served from `web.example.com` but bridges dial `hub.example.com`). The pairing keys bind the hub origin on both sides, so a mismatch leaves the approval waiting until it times out. Leave it empty otherwise. |

With the flake, override the UI package instead of setting the variables by hand:

```nix
heimdall = inputs.heimdall.packages.${system}.heimdall.override {
  remoteWorkerOrigin = "https://heimdall-remote-bridge.example.workers.dev";
  remoteHubOrigin = "https://hub.example.com"; # optional
};
```

The build fails if either value is not an https origin without a path (http is allowed for `localhost` and `127.0.0.1`). With `npm run build`, export the `VITE_*` variables instead.

## The image

The container image (`ham-bridge` plus the remote-bridge entrypoint) is built by C3. `deploy.sh` takes either:
- `--image <registry tag>`, an image already pushed to `registry.cloudflare.com`; or
- `--image-dir <dir>`, a directory with a `Dockerfile`. wrangler builds and pushes it, then the Worker is deployed pinned to the **pushed registry tag**. With podman, a locally built digest differs from the pushed one (C0 change 11).

Without Docker, `scripts/docker-podman` is used as wrangler's Docker binary. It drops `--provenance` and `--load`, which podman rejects.

## Deploy

```sh
npm ci
./deploy.sh --account <cloudflare account id> \
  --image registry.cloudflare.com/<account>/heimdall-remote-bridge:<tag> \
  --hub-url https://hub.example --worker-origin https://heimdall-remote-bridge.<you>.workers.dev \
  --ui-origins https://app.example --ticket-public-key <b64url point> \
  --hub-key-file ~/heimdall-secrets/hub.key --state-key-file ~/heimdall-secrets/state.key
```

Check first without an account login or upload: add `--dry-run`. It validates every argument, writes the same pinned config and runs `wrangler deploy --dry-run` against it.

Every value is validated before anything runs: origins are `https://host[:port]` (UI origins may also be `http://localhost`), the ticket key is base64url, `--name` is lower-case letters, digits and dashes.

**Order and partial failure.** The script deploys the Worker, then sets `HUB_KEY`, then `STATE_KEY`. With `--keep-secrets` (no key files) it only deploys; the Worker keeps the secrets it has. Until both secrets exist the Worker is safe but useless: every control call gets 401 (no hub key) and a container start fails without starting anything (no state key). If a step fails, fix the cause and re-run `deploy.sh` with the same arguments; every step is repeatable. With `--image-dir`, a failed build or push prints wrangler's output and stops before the secrets.

The script refuses to run without every argument, and it asks you to **type the account id** to confirm. Pass `--confirm <account id>` only for unattended runs. You need a wrangler login (`npx wrangler login`) for that account. Log out afterwards (`npx wrangler logout`) on shared machines.

## Update to a release's image

Every release tag `vX.Y.Z` builds the cloud bridge image (`Remote bridge image` workflow, artifact kept 30 days). After the hub is deployed at `vX.Y.Z`, move the Worker to the matching image:

```sh
npm ci
./update-image.sh --version X.Y.Z --account <cloudflare account id> --probe-owner <owner id> --dry-run
./update-image.sh --version X.Y.Z --account <cloudflare account id> --probe-owner <owner id>
```

It finds the successful image build for the tag's commit, downloads it into a temporary directory (removed afterwards; about 800 MB free disk needed), checks `SHA256SUMS` and that the image was built from that commit, then reads the live Worker's settings (`HUB_URL`, `WORKER_ORIGIN`, `UI_ORIGINS`, ticket key, timeouts) so nothing is retyped. It pushes the image as `<name>:X.Y.Z` and runs `deploy.sh --keep-secrets` (dry run first). The Worker keeps its `HUB_KEY` and `STATE_KEY`. Finally it probes `/v1/u/<owner>/status` (401 without a credential, 200 with the hub key, which goes to curl on stdin) and checks that the container application runs the new image with unchanged settings.

- `--dry-run` downloads and checks the image and runs the deploy dry run, but pushes and deploys nothing.
- `--hub-key-file` defaults to `~/heimdall-secrets/prod/hub.key` (used only for the probe). `--confirm <account id>` skips the typed confirmation for unattended runs.
- **Rollback:** run it again with the previous version. Old tags stay in the registry, but the build artifact expires after 30 days; re-run the workflow on the tag (`gh workflow run remote-bridge-image.yml --ref vX.Y.Z`) if it has gone.
- Running cloud bridges keep their old image until their next start.
- **From Heimdall:** the `Cloud bridge` package (`.ninjy/apps/cloud-bridge.json`) has an `update-image` script with inputs `version`, `account`, `probe_owner`, `worker_name` and `dry_run` (default on). It runs `app-update-image.sh`, which takes the hub key from the stored secret `CLOUD_BRIDGE_HUB_KEY`. The granted machine needs `gh`, `podman` or `docker`, and a wrangler login for the account.
- Every check runs before the push; any failure stops before the Worker changes. A changed `DRAIN_DEADLINE_MS` is refused (deploy.sh takes it from `wrangler.jsonc`).

## Tear down

```sh
./teardown.sh --account <cloudflare account id> [--name heimdall-remote-bridge]
```

This deletes the Worker, which takes its Durable Objects with it: **every user's remote bridge state and enrolment**. It also deletes the container application and every tag of the image repository. It asks for the typed account id.

- **Exact names only.** The container application and the image repository are both named after the Worker (`wrangler.jsonc` sets the container `name`; `deploy.sh --name` renames both). Teardown selects them from `wrangler containers list --json` and `wrangler containers images list --json` by exact name, so another deployment such as `heimdall-remote-bridge-staging` is never touched. An image you pushed yourself under another repository name is not removed.
- **Re-runnable.** A Worker that is already gone does not stop the cleanup. Any failed step (including a failed list, for example when not logged in) is reported and the script exits non-zero at the end; fix the cause and run it again.

## Rotating secrets
- **`HUB_KEY`:** put the new value on the Worker (`npx wrangler secret put HUB_KEY`), then restart the hub with the same value. Control calls fail between the two steps, and the hub retries 5xx only.
- **Enrol-ticket key:** one key pair. Put the new public key on the Worker (`--ticket-public-key`, re-run `deploy.sh`), then restart the hub with the new private key file. A ticket minted in between fails with 401 `invalid_ticket`, and the browser starts the ceremony again.
- **`STATE_KEY`:** **do not rotate casually.** Every stored state becomes undecryptable: status reports `state_lost`, and each user must set up their remote bridge again. Treat it as a reset.

## Checks (no Cloudflare account needed)

```sh
npm test               # node --test test/*_test.ts (control, state, enrol, scripts)
npm run typecheck      # tsc --noEmit over src/ and test/, incl. the adapter src/index.ts
npm run build:check    # wrangler deploy --dry-run: bundles the Worker, uploads nothing
```

`npm test` also runs `deploy.sh --dry-run` with the real wrangler. The script tests run in a new session without a terminal, so they never wait for a typed confirmation.

## Known follow-up
`wrangler` 4.176 warns that the containers' default ("legacy") scheduling is deprecated in favour of Durable Object scheduling. Moving needs code changes and a replacement application. The C0 measurements and this code use the default scheduling. The move is tracked as a follow-up before production; it is not done here.
