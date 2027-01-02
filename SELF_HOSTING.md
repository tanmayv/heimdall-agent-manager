# Heimdall Self-Hosting Guide

Heimdall is a hub-and-bridge system. The hub (daemon + web UI) runs on one central
device and stores all durable state. A bridge runs on each device where AI agent
processes (Claude Code, Codex, etc.) actually execute. The two sides communicate over
HTTPS, so they can live on different machines, networks, and operating systems.

---

## Upgrade order: hub, then bridges

For the action pipeline and Phase S start convergence, upgrade the hub first,
verify its health and the bridge start-begin endpoint, then upgrade bridges.
Bridge-initiated notice and bot wakes need that endpoint to obtain a valid
generation; an older hub cannot supply it. Keep the previous bridge binary
available until staging checks pass.

The hub negotiates `start_agent_v1` from each bridge's hello: updated bridges
receive `start_agent`, while older bridges continue to receive `launch_agent`
and `wake_agent`. The legacy adapters remain supported, so a mixed bridge
fleet is expected during rollout. The command negotiation alone does not remove
the hub-first requirement for bridge-initiated starts.

Validate manual Start/Restart, task worker/reviewer launch and confirmation,
quota refusal/recovery, notice fallback after a lost process, and a stopped bot
receiving a web message. Also exercise reconnect with a stale live row and an
unconfirmed task grant. The Phase S checklist is
[the T26 E2E list](docs/plans/action-triggers-spec.md#t26-phase-s-integration-and-e2e-amendment-s2).
Deploy to Mundus through the release change request; Brolabs requires the user's
explicit approval after staging evidence.

## Part 1 — Hub and UI (one device, internet/VPN-accessible)

The hub is the central control plane. It exposes a REST/WebSocket API that bridges,
the web UI, and `ham-ctl` all connect to. It only needs to run on one machine.

### 1.1 What the hub needs

| Component | Purpose |
|-----------|---------|
| `ham-hub` | Odin binary — HTTP/WS server, task/memory/agent state, SQLite persistence |
| `ham-ctl` | CLI for humans and agents |
| Web UI / Electron app | React + Vite dashboard (optional for server-only setups) |
| A TLS terminator | nginx, Caddy, or Tailscale — exposes hub to internet or VPN |

### 1.1a Docker quickstart (homelab)

The repository's [`Dockerfile`](Dockerfile) builds one Hub image: static `ham-hub` and
`ham-ctl` plus the Web UI, which the Hub serves itself (`HEIMDALL_STATIC_UI_DIR`). It runs
as UID 10001, keeps the database in the `/data` volume, has a `HEALTHCHECK` on
`/api/v1/health` and is configured only through environment variables (no secrets baked
in). [`deploy/docker/`](deploy/docker/README.md) adds a Compose stack: the Hub, its private
NATS JetStream broker and an optional Caddy for TLS, previews and apps.

```bash
cd deploy/docker
cp .env.example .env && chmod 0600 .env
# Edit .env: HEIMDALL_NATS_PASSWORD (openssl rand -hex 32), HEIMDALL_UI_ORIGIN, HAM_OIDC_*
docker compose up -d --build                  # Hub + NATS; your own proxy -> 127.0.0.1:8081
docker compose --profile caddy up -d --build  # ... or with the bundled Caddy on :80/:443
docker compose ps                             # hub and nats become "healthy"
```

`.env` is the only file you edit; every Hub setting below can go in it. The image alone:

```bash
docker build -t heimdall-hub .
docker run -d --init -p 127.0.0.1:8081:8081 -v heimdall-hub:/data \
  --env-file hub.env heimdall-hub     # hub.env: HEIMDALL_NATS_URL, HEIMDALL_UI_ORIGIN, HAM_OIDC_*
```

[`deploy/docker/README.md`](deploy/docker/README.md) covers DNS, certificates and the
reverse proxy for the Hub, preview and app hosts, including setups without a domain.
The rest of Part 1 explains each setting.

### 1.2 Build dependencies

**Nix (recommended — all dependencies are pinned)**

```bash
# Install Nix with flakes support
curl -L https://nixos.org/nix/install | sh
# Enable flakes (add to ~/.config/nix/nix.conf or /etc/nix/nix.conf)
echo "experimental-features = nix-command flakes" >> ~/.config/nix/nix.conf
```

**Manual build dependencies (if not using Nix)**

| Dependency | Version | Purpose |
|------------|---------|---------|
| Odin compiler | ≥ 2024-11 (LLVM 18/21) | Compiles hub, bridge, ctl |
| SQLite 3 | ≥ 3.40 | Hub database (linked at build time) |
| Node.js | ≥ 20 | Builds the web UI |
| npm | ≥ 10 | UI dependency management |
| Electron | from npm | Desktop app wrapper |

### 1.3 Building

**With Nix (recommended)**

```bash
git clone https://github.com/tanmayv/heimdall-agent-manager
cd heimdall-agent-manager

# Build hub binary
nix build .#ham-hub

# Build CLI
nix build .#ham-ctl

# Build web UI (for browser access)
nix build .#heimdall

# Run the hub directly (wraps ham-hub with correct --migrations-dir)
nix run .#hub -- --db /var/lib/heimdall/hub.db --port 8081
```

**Manual build**

```bash
# Clone the repo
git clone https://github.com/tanmayv/heimdall-agent-manager
cd heimdall-agent-manager

# Build hub
odin build src/hub -collection:odin_test=src -out:./bin/ham-hub

# Build CLI
odin build src/ctl -collection:odin_test=src -out:./bin/ham-ctl

# Build UI (outputs to dist/)
npm install --legacy-peer-deps
npm run build
```

### 1.4 Running the hub

```bash
# Create data directory
mkdir -p /var/lib/heimdall

# OIDC provider (required: users sign in only with OIDC; see docs/auth-oidc.md)
export HAM_OIDC_ISSUER=https://auth.example.com/application/o/heimdall/
export HAM_OIDC_JWKS_URL=https://auth.example.com/application/o/heimdall/jwks/
export HAM_OIDC_USERINFO_URL=https://auth.example.com/application/o/userinfo/
export HAM_OIDC_AUTHORIZE_URL=https://auth.example.com/application/o/authorize/
export HAM_OIDC_TOKEN_URL=https://auth.example.com/application/o/token/
export HAM_OIDC_END_SESSION_URL=https://auth.example.com/application/o/heimdall/end-session/
export HAM_OIDC_API_AUDIENCE=heimdall-api
export HAM_OIDC_API_SCOPE=heimdall.api
export HAM_OIDC_WEB_CLIENT_ID=<provider client id>

# Required NATS server: provision it as described in "NATS JetStream (required)".
# Load an authenticated HEIMDALL_NATS_URL from a private environment file.
set -a
. /etc/heimdall/hub-nats.env
set +a

# Start the hub (migrations are embedded in the binary; --migrations-dir is optional)
ham-hub \
  --db /var/lib/heimdall/hub.db \
  --port 8081 \
  --host 127.0.0.1 \
  --ui-origin https://hub.example.com
```

Each core setting is a flag or an environment variable. Precedence is built-in default,
then environment, then flag. An empty variable counts as unset. A malformed value or an
unknown flag stops the hub with exit code 2.

| Flag | Environment | Default | Meaning |
|---|---|---|---|
| `--listen` | `HEIMDALL_LISTEN` | `127.0.0.1:8081` | `<ipv4>:<port>` to bind (`0.0.0.0:8081` in a container). |
| `--host` | `HEIMDALL_HOST` | `127.0.0.1` | IPv4 bind address; refines `--listen`. |
| `--port` | `HEIMDALL_PORT` | `8081` | Port; refines `--listen`. |
| `--db` | `HEIMDALL_DB` | `./hub.db` | SQLite database (`-wal`/`-shm` files sit next to it). |
| `--migrations-dir` | `HEIMDALL_MIGRATIONS_DIR` | `src/hub/repository/sqlite/migrations` | Embedded migrations are used when the directory does not exist. |
| `--ui-origin` | `HEIMDALL_UI_ORIGIN` | (required) | https origin of the Web UI; sign-in and CSRF checks use it. |
| `--preview-origin` | `HEIMDALL_PREVIEW_ORIGIN` | empty (previews off) | See 1.6a. |
| `--preview-legacy-path` | `HEIMDALL_PREVIEW_LEGACY_PATH` | `false` | Unsafe same-origin preview route (1.6a). |
| `--app-origin` | `HEIMDALL_APP_ORIGIN` | empty (apps cannot be opened) | See 1.6c. |
| `--static-ui-dir` | `HEIMDALL_STATIC_UI_DIR` | empty (off) | Absolute path of a built `dist/`, served on the Hub host only (1.6b). |
| `--forwarded-for-trusted-cidr` | `HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS` (or `..._CIDR`) | `127.0.0.1/32` for the Hub, none for app hosts | Comma-separated proxy CIDRs trusted for `X-Forwarded-For`; a value replaces the default for both. |
| `--nats-url` | `HEIMDALL_NATS_URL` | (required) | See "NATS JetStream (required)". |

The OIDC settings are the `HAM_OIDC_*` variables above ([docs/auth-oidc.md](docs/auth-oidc.md)).
Other settings appear with their features below. In Docker,
[`deploy/docker/.env.example`](deploy/docker/.env.example) lists the ones a homelab needs.

The hub refuses to start without the OIDC settings and `--ui-origin` (an https origin).
Configure the provider as described in [docs/auth-oidc.md](docs/auth-oidc.md#authentik-setup-mundus-as-the-example)
and link existing users with `ham-hub users link-oidc` (or set
`HAM_AUTO_PROVISION_USERS=true` / `HAM_OIDC_CLAIM_EXISTING_USERS=true` deliberately).
For local development use `tools/mock-oidc` (see its README).

The hub binds to `127.0.0.1` by default. Put nginx/Caddy in front to expose it over
HTTPS. The web UI is a static bundle, served by the same reverse proxy or by the hub itself
with `--static-ui-dir` (1.6b).

For inbound event webhooks, prefer `/api/v1/hooks/<id>` with a Bearer header.
The URL-only form `/api/v1/hooks/<id>/<token>` is a credential: **anyone with this
URL can post events**. Exclude `/api/v1/hooks/` requests from reverse-proxy access
logs, or mask everything after the webhook ID (including query strings) in access,
error, tracing and load-balancer logs. The hub redacts the token in its own request
wrapper; it cannot redact a proxy or sender's earlier copy. Rotate the token if
a full URL has been recorded. See [webhook ingress](docs/webhook-ingress.md) for
the API, configurable limits and the hub request-path recording audit.

**Idle task-chain coordinators** are stopped automatically. These settings are hub-wide, with no
per-chain override:

| Setting | Default | Meaning |
| --- | --- | --- |
| `--coordinator-idle-completed-seconds` / `HEIMDALL_COORDINATOR_IDLE_COMPLETED_SECONDS` | `3600` | Stop a coordinator this long after the last user event while its chains are completed. |
| `--coordinator-idle-seconds` / `HEIMDALL_COORDINATOR_IDLE_SECONDS` | `21600` | Stop a coordinator this long after the last user event, whatever the chain status. |

`0` disables a timer. Only user events count as activity and reset the timers:
- the user chatting with the coordinator;
- the user answering its questions or action cards;
- the user's verdict on a chain task;
- the user changing a chain task's requirements.

**Silent work leases** are reported, never expired. When a confirmed work lease shows no holder
activity for one window, the hub nudges the holder once; if the holder is still silent one window
after the nudge, the chain coordinator gets a `task.lease_stalled` event and a `[taskv2] lease_stalled`
notice naming the task, the holder and the last activity time.

| Setting | Default | Meaning |
| --- | --- | --- |
| `--lease-stall-seconds` / `HEIMDALL_LEASE_STALL_SECONDS` | `1200` | Silence window before the nudge, and again before the coordinator notice. `0` disables. |

A chain can override the window with a positive `lease_stall_seconds` in its defaults; the hub-wide
`0` still disables it. Activity is any of: the lease grant or confirmation, a `lease heartbeat`, or any
task event recorded by the holder (task comments, heartbeat notes, requirement acknowledgements).
Submit, handoff and block end the watch.

**Recovery tasks** (on by default; `--recovery-tasks false` / `HEIMDALL_RECOVERY_TASKS=false` turns them off):
a ticket that is stuck in review, out of attempts, without a running agent or unplaceable waits for a recovery
task of the chain coordinator instead of raising a user card. A finished branch that does not merge goes back to
its worker once. The user is asked only when recovery is not possible, fails again or is cancelled, when a
second merge fails, or when a machine stays offline for more than 2 minutes. Turning it off leaves open
recoveries to finish.

A stop is deferred while the coordinator is busy, holds a task lease, or has unread user input.
The instance then shows *Stopped automatically* with the reason.

### 1.4a Billing and plan enforcement

A self-hosted hub with no Paddle credentials or price ID is unlimited by default.
If any Paddle API key, client token, webhook secret, or Hobbyist price ID is set,
plan limits turn on, even when checkout is not fully configured. Set enforcement
explicitly to control it independently of checkout:

```bash
# Enforce catalog plans and account overrides without requiring Paddle.
export HEIMDALL_BILLING_ENFORCE_PLAN_LIMITS=true

# The flag takes precedence over the environment.
ham-hub --db /var/lib/heimdall/hub.db --billing-enforce-plan-limits false
```

With enforcement enabled, Free includes **one bridge**, **view-only agent
terminals**, **two concurrent terminal streams**, and **no user shells**.
Hobbyist includes three bridges (a cloud bridge counts as one), terminal input,
unlimited streams, and user shells.
Agent `run`/`serve` automation keeps working. Counts use `-1` for unlimited;
`0` means zero allowed.

The hub returns `402 plan_limit_reached` with limit details and an Account upgrade
path. Excess WebSocket streams receive a typed error and close `4402`. Over-limit
bridges are disabled rather than revoked and can be re-enabled after an upgrade
or override. Existing sessions are not killed.

For catalog configuration, the entitlement/override table, SQL examples,
30-second cache behavior, and a manual preview checklist, see
[Account billing and plan limits](docs/account-billing.md).

### 1.4b GitHub connection (optional)

With a GitHub App set up, users connect GitHub in **Settings > Integrations**.
Pull requests from task branches (`heimdall/<task>`) then join their chain, and a
merged pull request lands its tasks, squash merges included. GitHub tells the hub
through the app's webhook; nothing polls GitHub. The hub must be reachable from
GitHub at its public address.

Register one GitHub App per hub (GitHub: **Settings > Developer settings > GitHub
Apps > New GitHub App**; for an organization, its **Settings > Developer settings**):

| Field | Value |
|---|---|
| Callback URL | `https://<hub>/api/v1/forge/github/callback` |
| Request user authorization (OAuth) during installation | on |
| Setup URL | leave empty (the callback above is used) |
| Webhook URL | `https://<hub>/api/v1/forge/github/webhook` |
| Webhook secret | a long random string (also `HEIMDALL_GITHUB_WEBHOOK_SECRET`) |
| Repository permissions | **Pull requests: Read-only**, **Metadata: Read-only** (nothing else) |
| Subscribe to events | **Pull request** |
| Where can it be installed | Any account (or only yours, for a private hub) |

Then generate a client secret and set, on the hub:

```bash
export HEIMDALL_GITHUB_APP_SLUG=your-app-slug      # from the app's public URL, github.com/apps/<slug>
export HEIMDALL_GITHUB_CLIENT_ID=Iv1.xxxxxxxx
export HEIMDALL_GITHUB_CLIENT_SECRET=...           # server-side only, never printed
export HEIMDALL_GITHUB_WEBHOOK_SECRET=...
# Optional, for picking repositories on the New project page: the app's
# private key (GitHub: the app's settings > Private keys > Generate).
export HEIMDALL_GITHUB_PRIVATE_KEY_FILE=/run/secrets/github-app.pem
# GitHub Enterprise Server only:
# export HEIMDALL_GITHUB_WEB_URL=https://github.example.com
# export HEIMDALL_GITHUB_API_URL=https://github.example.com/api/v3
```

`HEIMDALL_PUBLIC_APP_ORIGIN` decides where the browser returns after connecting.
Connecting signs the user in with GitHub once to see which installations of the
app they may use; that GitHub token is not stored. With the private key set,
the hub signs a short-lived app token to list the repositories each linked
installation can see (read-only, kept in memory for under an hour), and the New
project page offers them instead of asking for URLs. Without it, repositories
are added by URL. Uninstalling the app on GitHub removes every user's link to it.

**Cloud bridges** push and fetch through this App, with short-lived tokens for one
repository at a time. That needs the App's **Contents** permission raised to **Read and
write**, and the private key set. See [docs/remote-bridge-git.md](docs/remote-bridge-git.md)
for the change, what it lets the hub do, and the errors.

A project no longer needs a folder: one that lives in its repositories launches
chats in a checkout of its primary repository on each machine (the machine's own
linked checkout, or a worktree of a managed clone made on first use).

### 1.5 Systemd service (Linux hub)

Create `/etc/systemd/system/heimdall-hub.service`:

```ini
[Unit]
Description=Heimdall Hub
After=network-online.target heimdall-nats.service
Wants=network-online.target heimdall-nats.service

[Service]
Type=simple
User=heimdall
Group=heimdall
# HAM_OIDC_* settings (see 1.4); the client secret, if any, by file path only
EnvironmentFile=/etc/heimdall/hub-oidc.env
EnvironmentFile=/etc/heimdall/hub-nats.env
# Memory (see "Hub memory limits" below): fewer glibc malloc arenas, a soft and a
# hard cgroup limit, and the private Prometheus endpoint so RSS can be watched.
Environment=MALLOC_ARENA_MAX=2
MemoryHigh=1536M
MemoryMax=2G
ExecStart=/usr/local/bin/ham-hub \
    --db /var/lib/heimdall/hub.db \
    --migrations-dir /usr/local/share/ham-hub/migrations \
    --port 8081 \
    --host 127.0.0.1 \
    --ui-origin https://hub.example.com \
    --metrics-addr 127.0.0.1:9464
Restart=on-failure
RestartSec=5s
StateDirectory=heimdall
WorkingDirectory=/var/lib/heimdall

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now heimdall-hub
```

#### Hub memory limits

The hub is one long-lived process with many threads (one per WebSocket and dispatch
worker), so recommended settings bound how much memory it can hold:

- `Environment=MALLOC_ARENA_MAX=2` caps glibc's per-thread malloc arenas. Without it,
  each busy thread can get its own arena, and freed memory stays as RSS that no other
  thread reuses.
- `MemoryHigh=` is a soft limit. Above it the kernel reclaims and throttles the hub
  instead of letting it grow. `MemoryMax=` is the hard ceiling: past it, the kernel
  OOM-kills and restarts only the hub (`Restart=on-failure`), not other services on the host.
  The values above (1.5 GiB / 2 GiB) are a starting point. Set `MemoryHigh` to about
  2–3× the hub's steady-state RSS, and set `MemoryMax` somewhat above that.
- `--metrics-addr 127.0.0.1:9464` turns on the private Prometheus endpoint (loopback
  only). Use it to watch `process_resident_memory_bytes`, and see
  [1.8](#18-hub-telemetry-prometheus--grafana-optional) to scrape it. Sample `VmRSS` in `/proc/<pid>/status` if you do
  not run Prometheus.

### 1.6 NixOS module (hub + nginx)

In `nix-homelab-config` or any NixOS flake:

```nix
{
  inputs.heimdall.url = "github:tanmayv/heimdall-agent-manager";

  nixosConfigurations.myhub = nixpkgs.lib.nixosSystem {
    modules = [
      inputs.heimdall.nixosModules.heimdall-nats
      {
        services.heimdall-nats = {
          enable = true;
          authFile = "/run/secrets/heimdall-nats-auth.conf";
        };
        environment.systemPackages = [
          inputs.heimdall.packages.x86_64-linux.ham-hub
          inputs.heimdall.packages.x86_64-linux.ham-ctl
        ];

        systemd.services.heimdall-hub = {
          description = "Heimdall Hub";
          after = [ "network-online.target" "heimdall-nats.service" ];
          wants = [ "heimdall-nats.service" ];
          wantedBy = [ "multi-user.target" ];
          # For password auth, use the EnvironmentFile below to override this
          # with nats://heimdall:<URL-encoded-password>@127.0.0.1:4222.
          environment.HEIMDALL_NATS_URL = "nats://127.0.0.1:4222";
          serviceConfig = {
            ExecStart = ''
              ${inputs.heimdall.packages.x86_64-linux.ham-hub}/bin/ham-hub \
                --db /var/lib/heimdall/hub.db \
                --migrations-dir ${inputs.heimdall.packages.x86_64-linux.ham-hub}/share/ham-hub/migrations \
                --port 8081 --host 127.0.0.1 --ui-origin https://hub.example.com \
                --metrics-addr 127.0.0.1:9464
            '';
            # Memory limits; see "Hub memory limits" in 1.5.
            Environment = [ "MALLOC_ARENA_MAX=2" ];
            MemoryHigh = "1536M";
            MemoryMax = "2G";
            # HAM_OIDC_* (see 1.4 and docs/auth-oidc.md); keep secrets in files (sops/agenix).
            EnvironmentFile = [
              "/run/secrets/heimdall-hub-oidc.env"
              "/run/secrets/heimdall-hub-nats.env"
            ];
            Restart = "on-failure";
            StateDirectory = "heimdall";
            DynamicUser = true;
          };
        };

        # Serve hub API + web UI via nginx
        services.nginx.virtualHosts."hub.example.com" = {
          enableACME = true;
          forceSSL = true;
          locations."/" = {
            proxyPass = "http://127.0.0.1:8081";
            proxyWebsockets = true;
          };
        };
      }
    ];
  };
}
```

### NATS JetStream (required)

Every hub requires **nats-server 2.14 or newer** with JetStream enabled; there is no SQLite queue fallback.
Only the hub connects to NATS. Bridges and agents use the hub API and do not need
NATS access or credentials. Keep the broker on loopback for a single-host deployment.

#### Actions rollout and rollback

Upgrade the **hub first, then bridges**. Actions require a bridge that reports
`event_pipeline_v1`; until a bridge is updated it cannot run actions. Old bridges
can keep their existing connection and ordinary task/message paths.

This release is **forward-only** (C2): the hub adds `sched.def.>` and enables
`allow_msg_schedules` and `allow_msg_ttl` on `HEIM_EVENTS`. Those flags cannot be
removed. An older hub cannot bring its event relay up against the upgraded stream;
an older NATS server loses schedule support. Do not downgrade either in place.
Before upgrading, back up SQLite and snapshot the JetStream store consistently.
Rollback requires restoring both snapshots with the matching previous binaries.
The action schema reset discards existing actions and run history (R1); recreate
wanted actions after the upgrade. There is no data backfill.

An action starts its target even when you stopped that agent yourself. **Disable
the action to stop future action wakes.** Stopping the agent alone is not an off
switch. Schedule and event triggers, placement rules and run history are available
behind the owner's `actions` experiment.

#### Authentication and hub settings

For the local examples below, create a private server configuration fragment at
`/etc/heimdall/nats-auth.conf` (or provision it with sops/agenix on NixOS):

```text
authorization {
  users: [
    { user: "heimdall", password: "REPLACE_WITH_A_RANDOM_PASSWORD" }
  ]
}
```

This is a **server auth fragment**, distinct from a NATS client `.creds` file.
The NixOS module combines it with the server configuration at runtime.
The Docker and plain systemd examples use the [NATS configuration include directive](https://docs.nats.io/reference/config/)
with paths relative to the server configuration directory.
Protect it with mode `0600`; the systemd examples use `LoadCredential` so its
source can remain root-owned. The Docker example needs a copy readable by the
container's NATS user. A dedicated broker lets the hub manage streams and consumers
without restricting its JetStream API subjects.

Create `/etc/heimdall/hub-nats.env` (root-owned, mode `0600`) for the hub:

```bash
HEIMDALL_NATS_URL=nats://heimdall:REPLACE_WITH_URL_ENCODED_PASSWORD@127.0.0.1:4222
```

For the NixOS example, provision the same content at
`/run/secrets/heimdall-hub-nats.env`.
Use a URL-encoded password in the URL. Load this file through the hub's
`EnvironmentFile` rather than embedding secrets in a Nix expression or command line.

| Hub environment | Equivalent flag | Meaning |
|---|---|---|
| `HEIMDALL_NATS_URL` | `--nats-url` | Required broker URL; use `tls://` for a TLS broker. |
| `HEIMDALL_NATS_CREDS_FILE` | `--nats-creds-file` | Optional path to a client JWT/NKey `.creds` file for a broker configured for that authentication mode. |
| `HEIMDALL_NATS_CA_FILE` | `--nats-ca-file` | Optional trusted CA PEM file for TLS. |

The password-based local examples leave the two optional settings unset. For an
external JWT/TLS broker, put these paths in the private environment file and make
the files readable by the hub service (including a dynamic user, if used):

```bash
HEIMDALL_NATS_URL=tls://nats.example.com:4222
HEIMDALL_NATS_CREDS_FILE=/run/credentials/heimdall-hub.service/nats.creds
HEIMDALL_NATS_CA_FILE=/etc/heimdall/nats-ca.pem
```

For example, add `LoadCredential=nats.creds:/etc/heimdall/hub.creds` to the hub
unit to provide that client credential without exposing its root-owned source.

#### NixOS

Import `inputs.heimdall.nixosModules.heimdall-nats` and configure:

```nix
services.heimdall-nats = {
  enable = true;
  authFile = "/run/secrets/heimdall-nats-auth.conf";
};
```

The module creates `heimdall-nats.service`, enables JetStream, and persists its
store under `/var/lib/heimdall-nats` with a dynamic system user and mode `0700`.
Importing the module alone starts nothing. It does not create a hub service;
the inline example above shows the hub URL and `after`/`wants` ordering.
Use `Wants`, not `BindsTo`, so a broker outage does not stop the hub.

| `services.heimdall-nats` option | Default | Meaning |
|---|---|---|
| `enable` | `false` | Opt in to the broker service. |
| `package` | `pkgs.nats-server` | Server package. |
| `listenAddress` | `"127.0.0.1"` | Client listen address. |
| `port` | `4222` | Client port; adjust the hub URL if changed. |
| `authFile` | `null` | Required when enabled: absolute string path outside the Nix store to the server auth fragment. |

No firewall port is opened. Restart the broker after replacing its auth file so
systemd reloads the credential. Back up the JetStream store alongside hub state.

#### Docker

The Compose stack in [`deploy/docker/`](deploy/docker/README.md) already runs this broker
next to the Hub (password from `.env`, no published port). For a standalone broker,
install Docker and use a persistent named volume for JetStream. Create
`/etc/heimdall/nats-server.conf`:

```text
host: "0.0.0.0"
port: 4222
jetstream { store_dir: "/data" }
include "auth.conf"
```

The broker listens on the container interface; publish it only on host loopback:

```bash
docker volume create heimdall-nats
docker run -d --name heimdall-nats --restart unless-stopped \
  -p 127.0.0.1:4222:4222 \
  -v heimdall-nats:/data \
  -v /etc/heimdall/nats-server.conf:/etc/nats/server.conf:ro \
  -v /etc/heimdall/nats-auth.conf:/etc/nats/auth.conf:ro \
  nats:2.14.7 --config /etc/nats/server.conf
```

Ensure the volume and mounted auth fragment are accessible to the image's NATS
user. For a hub also in Docker, use a private Docker network and the broker's
container name instead of `127.0.0.1` in the hub URL. The plain hub systemd
example's `heimdall-nats.service` ordering applies to the systemd broker below;
with Docker, order the hub after the service managing the container instead.

#### Plain systemd

Install `nats-server` from your OS package manager or the
[official server releases](https://github.com/nats-io/nats-server/releases).
The example assumes `/usr/local/bin/nats-server`; adjust it to the installed path.
Create `/etc/heimdall/nats-server.conf`:

```text
host: "127.0.0.1"
port: 4222
jetstream { store_dir: "/var/lib/heimdall-nats" }
include "../../run/credentials/heimdall-nats.service/auth.conf"
```

Create `/etc/systemd/system/heimdall-nats.service`:

```ini
[Unit]
Description=Heimdall NATS JetStream
After=network.target

[Service]
DynamicUser=true
StateDirectory=heimdall-nats
StateDirectoryMode=0700
LoadCredential=auth.conf:/etc/heimdall/nats-auth.conf
ExecStart=/usr/local/bin/nats-server --config /etc/heimdall/nats-server.conf
Restart=on-failure
RestartSec=5s
UMask=0077
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now heimdall-nats.service
sudo systemctl restart heimdall-hub.service
sudo journalctl -u heimdall-nats.service -u heimdall-hub.service
```

#### Startup and degraded health

Without `HEIMDALL_NATS_URL` (or `--nats-url`) the hub refuses to start with
a clear configuration error. The hub creates/updates its `HEIM_EVENTS` stream
idempotently at boot.

If NATS becomes unreachable at runtime, the hub keeps serving requests and its
transactional SQLite outbox buffers events. `/health` reports, for example:

```json
{"events":{"status":"degraded","outbox_backlog":42}}
```

Restore NATS connectivity and the relay drains the backlog in order. Monitor the
event health and backlog; restarting the hub is not required for recovery.

### 1.6a Preview origin (required for previews)

Shell-session previews (`ham-ctl shell serve --port N`) run code from your projects in the
browser. Served from the hub's own origin, that code has your full hub privileges, so the hub
serves previews only from a **separate origin**:

```bash
ham-hub ... \
  --ui-origin      https://hub.example.com \
  --preview-origin https://hub-preview.example.com   # empty = previews are disabled
```

Without `--preview-origin` previews are off: sessions report an empty `preview_url`, the preview
sidebar says so, and `/api/v1/preview/` answers 404.

The hub then returns every preview link as `preview_url = <preview-origin>/p/<session-id>/`, and
**any request for that host is answered only by the preview relay**. Hub APIs, UI and assets are
never served there. Point the preview host at the **hub API listener directly**: a UI/static layer with an
SPA fallback would swallow `/p/…`. As defense in depth, proxy only `/p/` and return 404 for everything else.

**Requirements**

1. **DNS + TLS:** one record for `hub-preview.example.com` pointing at the same reverse proxy. A normal
   (HTTP-01) certificate is enough.
2. **No forward-auth.** The hub authenticates the preview host itself with a host-only
   `__Host-heimdall_preview` cookie. It is minted on the preview host from a one-time, browser-bound
   ticket that `<ui_origin>/api/v1/preview-auth/start` issues to the signed-in owner (details in
   [docs/auth-oidc.md](docs/auth-oidc.md#preview-origin)). Unauthenticated preview navigations
   bounce through the hub UI origin automatically.
3. **Reverse proxy:** forward `/p/` **and** `/__heimdall/` on the preview host to the **hub API
   listener**, keep the `Host` header, and return 404 for everything else.
4. **Same-site note:** if the preview host shares the hub's registrable domain (as in this example),
   the hub's CSRF guard (Origin / `Sec-Fetch-Site` checks on mutating requests and WebSocket handshakes)
   is what stops previewed code from acting through your browser session. Keep `--ui-origin` set
   correctly.

**Legacy same-origin route.** The old `/api/v1/preview/<session-id>/` route on the hub origin
answers **404** by default, with or without `--preview-origin` (code served from it could call every
hub API as the viewer). `--preview-legacy-path true` reopens it, for old links or a local dev hub
without a preview host (`scripts/dev-stack.sh` does this); the hub then logs a `WARNING:` line at
startup. Do not use the opt-in on a shared hub.

**What reaches the previewed app.** On both routes the hub strips its own cookies
(`__Host-heimdall_*`) and any `authentik_*` cookies. Only the preview origin additionally forwards
the app's other cookies and the vault request signature headers
(`X-Heimdall-Device-Id`/`-Ts`/`-Nonce`/`-Sig`, so a Heimdall hub can be previewed and paired). On the
legacy route `Authorization: Bearer …` is dropped because it may be a hub bearer; other schemes
(Basic, Digest) pass through. On the preview origin the hub ignores `Authorization` for its own auth,
so the header belongs to the app and is forwarded unchanged.

**nginx (NixOS) example**

```nix
services.nginx.virtualHosts."hub-preview.example.com" = {
  enableACME = true;
  forceSSL = true;
  # Only preview paths and the hub's preview sign-in endpoints reach the hub.
  locations."/".return = "404";
  locations."/__heimdall/".proxyPass = "http://127.0.0.1:8081";
  locations."/p/" = {
    proxyPass = "http://127.0.0.1:8081";   # the hub API listener, not a UI/static layer
    proxyWebsockets = true;
    extraConfig = ''
      proxy_set_header Host $host;          # the hub dispatches on Host
      proxy_buffering off;                  # streaming / SSE through the relay
      proxy_read_timeout 1h;
    '';
  };
};
```

**Caddy example**

```caddy
hub-preview.example.com {
	route {
		reverse_proxy /__heimdall/* 127.0.0.1:8081
		reverse_proxy /p/* 127.0.0.1:8081 {
			flush_interval -1
		}
		respond 404
	}
}
```

**Check it**

```bash
curl -sI https://hub-preview.example.com/p/anything/ -H 'Sec-Fetch-Mode: navigate'
#   signed out: 302 to https://hub.example.com/api/v1/preview-auth/start?...&bind=...
# In a signed-in browser: https://hub-preview.example.com/api/v1/me must be 404, never hub JSON.
```

### 1.6b Serving the web UI (compression and caching)

The web UI is the static `dist/` from `npm run build` (`$out/share/heimdall/dist` in the Nix
package). Either the hub serves it, or your reverse proxy does.

**From the hub (`--static-ui-dir` / `HEIMDALL_STATIC_UI_DIR`).** Off by default; the Docker
image sets it to `/usr/share/heimdall/dist`. The hub then answers `GET`/`HEAD` for UI paths on
the Hub host only, never on preview or app hosts and never under `/api`. Unknown routes fall
back to `index.html`. `assets/*` is sent as immutable and everything else as `no-cache`. One
`reverse_proxy` to the hub is then enough; add compression in the proxy (`encode zstd gzip`
in Caddy, `gzip on` in nginx).

**From the reverse proxy.** Two settings decide how fast it loads (the snippets below show
only those; keep your TLS and auth directives):

- **Compression.** The JS is text and shrinks about 4× with gzip, more with brotli.
- **Caching.** Everything under `assets/` has a content hash in its file name, so it can be
  cached forever; a release ships new names. `index.html`, `notification-sw.js` and
  `manifest.webmanifest` keep their names and must be revalidated, or browsers keep loading
  the previous release.

**nginx**

```nginx
gzip on;
gzip_types text/css application/javascript application/json image/svg+xml application/manifest+json;

root /usr/share/heimdall/dist;

location /api/v1/ {
    proxy_pass http://127.0.0.1:8081;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
}
location /assets/ {
    add_header Cache-Control "public, max-age=31536000, immutable";
}
location / {
    add_header Cache-Control "no-cache";
    try_files $uri /index.html;
}
```

**Caddy**

```caddy
hub.example.com {
    encode zstd gzip
    handle /api/v1/* {
        reverse_proxy 127.0.0.1:8081
    }
    handle {
        root * /usr/share/heimdall/dist
        @hashed path /assets/*
        @unhashed not path /assets/*
        header @hashed Cache-Control "public, max-age=31536000, immutable"
        header @unhashed Cache-Control "no-cache"
        try_files {path} /index.html
        file_server
    }
}
```

**Check it**

```bash
curl -sI -H 'Accept-Encoding: gzip' https://hub.example.com/ | grep -i cache-control    # no-cache
js=$(curl -s https://hub.example.com/ | grep -o 'assets/index-[^"]*\.js')
curl -sI -H 'Accept-Encoding: gzip' "https://hub.example.com/$js" | grep -iE 'content-encoding|cache-control'
# expect: content-encoding: gzip (or br/zstd) and cache-control: ... immutable
```

### 1.6c App hosts (optional; needed to open apps)

Apps (the `apps` experiment) each get their own host, for example `https://k3mpq7xz-app.example.com/`. Without this
setting apps run, but nobody can open them, and the hub says so at startup.

```bash
ham-hub ... \
  --ui-origin      https://hub.example.com \
  --preview-origin https://hub-preview.example.com \
  --app-origin     'https://*-app.example.com' \
  --forwarded-for-trusted-cidr 127.0.0.1/32      # the proxy; * above is the app's label: 8 letters and digits, made by the hub
```

`--forwarded-for-trusted-cidr` (or `HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS`) takes a
comma-separated list, e.g. `127.0.0.1/32,172.30.81.0/24` for a host proxy plus a Docker network.

The `*` comes first and is followed by `-` or `.` and a domain, so every app host is **one DNS label** below it. The hub
refuses to start when the pattern is not `https://`, when `--ui-origin` is empty, or when the pattern covers the host of
the UI, the preview origin, the identity provider or a pairing origin (`https://*.example.com` would). A host that fits
the pattern is only ever answered by the app gateway; without an app it is 404. How it works, and what reaches an app:
[docs/app-gateway.md](docs/app-gateway.md).

**Requirements**

1. **Wildcard DNS.** DNS has no `*-app` wildcards: create `*.example.com` pointing at the reverse proxy. Records that
   exist, such as `hub.example.com`, keep precedence. The wildcard makes every other name reach the proxy too, so give
   the proxy a default host that answers 404. To avoid that, use a zone of its own: `*.apps.example.com` with
   `--app-origin 'https://*.apps.example.com'`.
2. **Wildcard certificate** for the same name: `*.example.com`, or `*.apps.example.com` (a wildcard covers one label, so
   `*.example.com` does not cover that one). Wildcards need a DNS-01 challenge.
3. **Reverse proxy:** forward only hosts of the form `<8 characters>-app.example.com`, every path and method, to the
   **hub API listener**. Keep `Host` (the hub dispatches on it) and `Origin`, allow WebSocket upgrades and turn response
   buffering off. No UI or static layer, no forward-auth: the hub signs the owner in itself.
   Set `X-Forwarded-For` to the client's address, **replacing** what the client sent, and name the proxy with
   `--forwarded-for-trusted-cidr` (the proxy's address as the hub sees it). App hosts do not use that setting's default: without it the header is
   ignored there, and all visitors share one set of rate limits.
4. **A tunnel or CDN in front** must accept the wildcard host and its certificate, and must not cache. The hub marks app
   answers `private` ([app-gateway.md](docs/app-gateway.md), Caching), but a cache rule that ignores the origin overrides that.

```nginx
server {
  listen 443 ssl;
  server_name "~^[a-z2-9]{8}-app\.example\.com$";   # quoted: nginx reads a bare { as a block
  # ssl_certificate for *.example.com
  location / {
    proxy_pass http://127.0.0.1:8081;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;     # not $proxy_add_x_forwarded_for: visitors choose that
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $connection_upgrade;   # the usual map of $http_upgrade
    proxy_buffering off;
    proxy_read_timeout 1h;
    client_max_body_size 50m;
  }
}
```

**Same-site notes.** When app hosts share the hub's registrable domain, a browser sends the owner's hub cookies along
with requests an app's code makes to the hub, and an app may set cookies for the whole domain.

- The hub's, the preview's and the apps' own cookies are `__Host-` cookies: no other host can read or replace them. The
  hub refuses every request and WebSocket whose `Origin` is an app host, and its CSRF guard refuses the rest. Keep
  `--ui-origin` right and do not let the proxy drop `Origin` or `Sec-Fetch-*`.
- Other services on the domain need the same care: an app's code can send requests to `auth.example.com` or `nas.example.com`
  with the viewer's cookies. Use `__Host-` or host-only cookies and CSRF protection there.
- A separate domain for apps removes all of this. Prefer it when you can, as with a hub on `hub.example.com` and
  `--app-origin 'https://*-app.example-apps.net'`. Sign-in works the same.

Check:

```bash
curl -sI https://abcdefgh-app.example.com/            # 404 from the hub, no Hub JSON
curl -s  https://abcdefgh-app.example.com/api/v1/me   # 404
# A real app host, signed out, in a browser: hub sign-in, then back to the app.
```

### 1.7 Single-user / VPN setup with dev-proxy (no TLS cert required)

> **When to use this:** You are the only user, the hub is reachable only through a
> private VPN (Tailscale, WireGuard, etc.) or a local network, and you do not want to
> manage TLS certificates. If the hub is publicly accessible on the internet, **do not
> use this approach** — use a real TLS terminator (nginx + ACME, Caddy, or Tailscale
> HTTPS) so that credentials and agent traffic are encrypted in transit.

> **Browser sign-in needs HTTPS.** Users sign in with OIDC and the hub requires an
> `https://` `--ui-origin` (session cookies are `Secure` `__Host-` cookies). A plain-HTTP
> setup below is therefore only suitable for **bridge** traffic; serve the UI origin over
> HTTPS (e.g. Tailscale HTTPS or Caddy with an internal CA). `HAM_OIDC_ALLOW_INSECURE_LOCALHOST=1`
> is for development on `localhost` only.

For a personal, VPN-only deployment you can skip the reverse proxy entirely and use
a simple dev-proxy (e.g. `caddy reverse-proxy` in plain HTTP mode, or a one-liner
`socat`/`nginx` forward) that just routes plain HTTP to the hub. The hub itself
already handles all authentication; the only risk you are accepting is that traffic
on the VPN is unencrypted — acceptable when the VPN itself provides the transport
security.

**Option A — Caddy as a plain HTTP proxy (no certificates)**

```bash
# Install Caddy, then create /etc/caddy/Caddyfile:
:80 {
    reverse_proxy 127.0.0.1:8081
}
```

```bash
sudo systemctl enable --now caddy
```

Bridges and the web UI connect to `http://<vpn-ip>` (port 80). No certificate
management needed.

**Option B — socat one-liner (quick test / no daemon)**

```bash
# Forward public VPN port 8080 → hub on 127.0.0.1:8081
socat TCP-LISTEN:8080,fork,reuseaddr TCP:127.0.0.1:8081
```

Bridges connect to `http://<vpn-ip>:8080`. This is a foreground process; wrap it in
a systemd unit or `tmux` session if you want it to persist.

**Option C — nginx plain HTTP proxy**

```nginx
# /etc/nginx/sites-available/heimdall
server {
    listen 80;
    server_name _;   # or your VPN hostname

    location / {
        proxy_pass         http://127.0.0.1:8081;
        proxy_http_version 1.1;
        proxy_set_header   Upgrade $http_upgrade;
        proxy_set_header   Connection "upgrade";
        proxy_set_header   Host $host;
    }
}
```

```bash
sudo ln -s /etc/nginx/sites-available/heimdall /etc/nginx/sites-enabled/
sudo systemctl reload nginx
```

**Configuring bridges to use a plain HTTP hub**

When the hub is served over plain HTTP, pass its `http://` API origin to
`ham-bridge enroll` and to the bridge service. The Hub supplies its configured
browser origin in the authorize response:

```bash
ham-bridge enroll \
  --hub http://<vpn-ip> \
  --bridge-token-file ~/.config/heimdall/bridge-token
```

It prints a link and a short code; open the link on any device, check the code and key
fingerprint match what this machine shows, and approve. Add `--headless` if this
machine has no browser of its own.

The `--hub` flag in the systemd/launchd service should match (e.g.
`http://100.x.x.x` for a Tailscale IP).

### 1.8 Hub telemetry (Prometheus + Grafana, optional)

The hub keeps Prometheus metrics in-process at all times (cheap atomics) and
serves them on a **separate, private listener** when asked to:

```bash
ham-hub ... --metrics-addr 127.0.0.1:9464        # or HEIMDALL_METRICS_ADDR=127.0.0.1:9464
curl -s http://127.0.0.1:9464/metrics | head
```

- Off by default (`--metrics-addr` empty). The flag takes an IPv4 `host:port`
  only; keep it on loopback — `/metrics` will carry owner ids once fleet
  metrics land, and it is never routed on the public port.
- The listener answers only `GET /metrics` and `GET /healthz`, one request at
  a time, with 5 s socket timeouts. Content type is
  `text/plain; version=0.0.4; charset=utf-8`.
- What you get today: `heimdall_http_requests_total{route,method,status_class}`
  (route = matched **pattern**, never the raw path; `unmatched` otherwise),
  `heimdall_http_request_duration_seconds` (router dispatch only — WebSocket
  upgrades and the preview relay are excluded), `heimdall_http_in_flight`,
  `heimdall_http_accept_errors_total`, the standard `process_*` family from
  `/proc/self`, `heimdall_hub_build_info{version,commit}`, and the lib's own
  `heimdall_metrics_series` / `heimdall_metrics_scrape_duration_seconds`.
- DB latency / lock-contention telemetry (`heimdall_db_*`, extra
  `heimdall_sqlite_*` families and `db_slow_request` log lines) is **on by
  default** (`HEIMDALL_DB_TELEMETRY` unset = `basic`); set
  `HEIMDALL_DB_TELEMETRY=off` and restart to opt out. Any other value fails
  boot. See [`docs/reference/db-telemetry.md`](docs/reference/db-telemetry.md).
- Fleet metrics (`heimdall_bridge_*`, `heimdall_ws_*`, `heimdall_shell_*`,
  `heimdall_preview_*`, `heimdall_lsp_sessions`, SQLite/reaper/auth/billing
  counters) carry `bridge_id` at most; the owner appears only on
  `heimdall_bridge_info`, which disappears when the bridge disconnects. Join:
  `heimdall_shell_sessions * on(bridge_id) group_left(owner) heimdall_bridge_info`.
- **Bridge host resources** arrive only in the 30-minute `bridge_telemetry_v1`
  rollups (the heartbeat carries none) and are exported as
  `heimdall_bridge_telemetry_*` (latest window per bridge, see
  [`tools/telemetry/hub/README.md`](tools/telemetry/hub/README.md)). The older
  per-heartbeat gauges (`heimdall_bridge_process_resident_bytes`,
  `heimdall_bridge_host_load1`, `heimdall_instance_resident_bytes{provider}`, …)
  are only fed by bridges from before the rollups.
  **The account's Bridge telemetry switch** (Settings → Telemetry, one switch for
  every bridge of the account, off by default) governs the rollups, the error
  events in 1.9, the diagnostics frame and the bridge's local Telegraf exporter.
  The hub sends it in `bridge_ready` and on `set_telemetry`. What each of them
  contains: [`docs/telemetry.md`](docs/telemetry.md).

**Full stack on the NixOS hub host** (Prometheus 15 d / 8 GB, node_exporter,
blackbox probe of your public URL, Grafana behind Authentik OIDC for the
`heimdall-admins` group only):

```nix
imports = [ "${inputs.heimdall}/tools/telemetry/hub/nixos-telemetry.nix" ];
services.heimdall-telemetry = {
  enable = true;
  telemetryDir = "${inputs.heimdall}/tools/telemetry/hub";
  publicUrl = "https://hub.example.com";
  grafanaDomain = "grafana.example.com";
  authentikUrl = "https://auth.example.com";
  oauthClientSecretFile = "/run/secrets/grafana-oauth";   # from your secrets manager
};
# and add `--metrics-addr 127.0.0.1:9464` to systemd.services.heimdall-hub ExecStart
```

Authentik needs a group `heimdall-admins`, an OAuth2/OIDC provider +
application with redirect URI `https://grafana.example.com/login/generic_oauth`,
and a group-membership policy bound to that application. Grafana additionally
enforces `role_attribute_strict`, so a user outside the group is refused even
if Authentik lets them through. Alert rules live in
`tools/telemetry/hub/alerts.yml` (`promtool check rules` clean); import
Grafana.com dashboard **1860** for host graphs and the provisioned
**Heimdall / Hub Health** for the hub (**Heimdall / Hub DB** for DB latency and lock
contention). Details, non-Nix snippets and how a dashboard update reaches Grafana:
[`tools/telemetry/hub/README.md`](tools/telemetry/hub/README.md).

### 1.9 Bridge error events (why a bridge is failing)

Bridges relay **structured warn/error events** to the hub over their existing
WebSocket: a `code` from a fixed enum (`hub_connect_failed`, `hub_ws_closed`,
`provider_missing`, `agent_exited_early`, `pty_host_unreachable`,
`update_apply_failed`, …) plus a few typed fields (`stage`, `reason`,
`provider`, `exit_code`, `hub_status`, …) whose values are integers or enum
names. **No free text ever leaves the bridge** — no paths, argv, hostnames,
output — so there is nothing to scrub; the hub renders the human sentence from
`code` + fields. The bridge keeps a 256-entry ring, dedups identical events into
a `count`, and flushes ≤ 10 entries / ≤ 4 KiB per frame after each
`bridge_ready` (so the reason for the *previous* disconnect arrives on
reconnect). The account's Bridge telemetry switch (off by default) gates it
on both ends: while it is off the bridge queues and sends no events and the hub
drops any it receives; the local stderr line is always printed. Turning the
switch off does not delete events already stored; they expire after 7 days or
can be deleted with the `DELETE` below.

On the hub, every event is:

- **counted**: `heimdall_bridge_errors_total{code,level}` (fleet-wide),
  `heimdall_bridge_errors_by_bridge_total{bridge_id}`, plus
  `heimdall_bridge_log_entries_total`, `..._log_dropped_total` (bridge ring
  drops), `..._log_queue_dropped_total` (hub queue overflow),
  `heimdall_bridge_frames_rejected_total{reason="log_*"}`;
- **stored** in SQLite (`bridge_log_events`, ≤ 500 rows per bridge, 7 days,
  written by one background thread in batches — never from a socket reader);
- **readable by the owner** in *Settings → Bridges → Recent errors*, or
  `GET /api/v1/bridges/{bridge_id}/events?limit=100&before_id=<id>` →
  `{events:[{id,ts_ms,received_at,level,code,fields,count,message}],has_more,next_before_id}`;
  `DELETE …/events` purges. Revoking a bridge deletes its events.

Per-connection abuse bounds: 300-event burst then 20 per 10 s, 4 KiB frames,
unknown codes → `other`, unknown field keys → entry rejected.

**Optional log backend.** Start the hub with

```bash
ham-hub ... --log-push-url http://127.0.0.1:9428     # or HEIMDALL_LOG_PUSH_URL
```

and the same writer thread also POSTs each committed batch to
`<url>/insert/loki/api/v1/push` (VictoriaLogs; Loki accepts the identical
body). Stream labels are only `{job="heimdall-bridge", level}`; `bridge_id`,
`code`, hub `version` and the fields are structured metadata — never `owner`.
2 s timeout, 4xx dropped, 5xx retried once, failures in
`heimdall_log_push_failures_total`; the SQLite ring and the owner API never
depend on the backend. On the NixOS hub host:

```nix
services.heimdall-telemetry.logs.enable = true;   # VictoriaLogs 127.0.0.1:9428, 15 d,
                                                  # journald upload (ham-hub, nginx, …),
                                                  # Grafana VictoriaLogs datasource + plugin
# and add `--log-push-url http://127.0.0.1:9428` to the heimdall-hub ExecStart
```

That provisions the **Heimdall / Bridge Events** dashboard (errors by code,
per-bridge rate, codes first seen in 24 h, event stream) and a *Bridge errors*
row on **Fleet**; `alerts.yml` gains `HeimdallBridgeDangerousErrors`,
`HeimdallBridgeUnknownErrorCodes`, `HeimdallBridgeUpdateFailures`,
`HeimdallLogPushFailures`, `HeimdallBridgeLogQueueDrops`. The hub's own
journal arrives via `systemd-journal-upload` (whole-host journal — filter with
`_SYSTEMD_UNIT:"heimdall-hub.service"` in LogsQL).

---

### 1.10 Upgrading from trusted-proxy (forward-auth) authentication

Hubs before OIDC-only authenticated browsers with forward-auth identity headers
(`X-authentik-*`) and offered Hub user tokens (`hut_`). Both are gone.

1. **Back up the database.**
2. **Configure the provider** (one OAuth2/OIDC provider shared with native apps; add
   `<ui_origin>/api/v1/auth/callback` as a redirect URI) — see
   [docs/auth-oidc.md](docs/auth-oidc.md#authentik-setup-mundus-as-the-example).
3. **Set the HAM_OIDC_* environment** (1.4) and keep `--ui-origin` (https).
4. **Remove from the hub command line**: `--trusted-proxy-cidr`, `--login-url`, `--logout-url`
   — they now **abort startup**, as does a leftover `HAM_AUTH_MODE`. If the hub sits behind a
   proxy and you relied on the CIDR for client-IP logging/rate limits, use
   `--forwarded-for-trusted-cidr` (no auth meaning).
5. **Remove forward-auth** (Authentik outpost, `auth_request` / `forward_auth`, `X-authentik-*`
   header injection) in front of the hub and the preview host; on the preview host forward
   `/p/` and `/__heimdall/` (1.6a).
6. **Link existing users** so they keep their data: `ham-hub users link-oidc --user <id>
   --subject <sub>` per user, or one deploy with `HAM_OIDC_CLAIM_EXISTING_USERS=true` (claims the
   existing user whose name equals the provider `preferred_username` on first sign-in; requires
   non-editable usernames). New users are created only with `HAM_AUTO_PROVISION_USERS=true`.
7. **User tokens**: migration 135 deletes all `hut_` tokens; `ham-ctl` user mode and the
   Electron app cannot sign in until they gain OIDC support. Bridges are unaffected.

## Part 2 — Bridge (one per agent-running device)

The bridge runs on every machine where AI agent processes execute — your laptop,
workstation, desktop, any server that spawns Claude Code / Codex sessions. It
connects outbound to the hub and never needs to be publicly reachable itself.

> **Fast path:** section 2.1 installs prebuilt binaries with a single
> `curl | bash` line and manages the node through the `heimdall` CLI. Sections
> 2.2–2.10 cover the same ground manually (source builds, hand-written service
> files, Nix/Home Manager) for advanced setups.

### 2.1 Install a bridge

One command, headless, on Linux, macOS and Termux:

```bash
curl -fsSL install.ninjy.ai | bash -s -- --hub https://hub.example.com
```

`install.ninjy.ai` serves [`scripts/install.sh`](scripts/install.sh) (also attached to every
release; any copy works, it does not depend on where it was fetched from). It is a thin
bootstrap and does only this:

1. detects the OS and architecture (`linux|darwin|termux`-`amd64|arm64`);
2. resolves the newest **promoted** release (not draft, not prerelease) that carries
   `SHA256SUMS` and this target's bundle, or the release named by `--version TAG`;
3. downloads `heimdall-local-<target>-<tag>.tar.gz` and verifies it against exactly one
   `SHA256SUMS` entry (nothing runs when it does not match);
4. runs the bundle's `ham-bridge setup --headless` with every other argument passed
   through, then deletes its temporary copy.

Bootstrap options: `--version TAG|latest`, `--bundle FILE --checksum-file FILE` (an
already-downloaded bundle, verified first), `--uninstall` (runs `ham-bridge uninstall`
instead), `--name NAME` (alias of `--profile NAME`), `--help`. Everything else goes to
`ham-bridge setup`: `--hub URL`, `--profile NAME`, `--new-bridge`, `--reuse-bridge ID`,
`--json-progress` (machine-readable progress, [docs/bridge-setup-progress.md](docs/bridge-setup-progress.md)).
Requires `curl`, `tar` and `sha256sum` (or `shasum`); run as your login user, not root.

`ham-bridge setup` is the single install/enroll implementation (the desktop app and
the tray drive the same command). It runs one transaction and rolls back to the previous
install when a step fails:

| Step | What happens |
| --- | --- |
| lock, stage | takes the per-profile install lock; snapshots the current install for rollback |
| binaries | copies the bundle's binaries into the profile's `bin/`, keeping `bin.bak` |
| config, ports | writes or migrates `config.toml`, `hub-url`, `profile`; keeps or allocates two loopback ports |
| service | renders and registers the user service (systemd user unit, LaunchAgent, runit on Termux, Scheduled Task on Windows) |
| enroll | unless already enrolled to this Hub: prints the browser approval link and waits; a machine enrolled by another account is confirmed, the old bridge revoked and its secrets wiped |
| extensions | installs or repairs the bundled provider extensions; self-heals ones installed from another source |
| start, verify | (re)starts the service and waits until the bridge runs and is connected to the Hub |

Paths for the default profile of `https://hub.example.com`:

| | Linux / Termux | macOS | Windows |
| --- | --- | --- | --- |
| Service | `~/.config/systemd/user/heimdall-bridge-hub-example-com.service` (Termux: `$PREFIX/var/service/ham-bridge`) | `~/Library/LaunchAgents/heimdall-bridge-hub-example-com.plist` | Scheduled Task `heimdall-bridge-hub-example-com` |
| Config, credential | `~/.config/heimdall/bridges/heimdall-bridge-hub-example-com/` | same | `%APPDATA%\heimdall\bridges\heimdall-bridge-hub-example-com\` |
| Binaries, data, logs | `~/.local/share/heimdall/bridges/heimdall-bridge-hub-example-com/` | same | `%LOCALAPPDATA%\heimdall\bridges\heimdall-bridge-hub-example-com\` |

After the install, manage the bridge with `ham-bridge` (in the profile's `bin/`):

```bash
ham-bridge status --json                         # every installed profile and its state
ham-bridge enroll --hub https://hub.example.com  # re-enroll (--new-bridge for a new id)
ham-bridge update --version latest               # or --version vX.Y.Z (see 2.11)
ham-bridge uninstall --hub https://hub.example.com [--keep-data | --purge]
```

**Troubleshooting.** Every `ham-bridge setup` failure names the step, what was tried and
whether the previous install was restored; re-running the same command is safe. Common
causes: the Hub URL is unreachable from this machine (check TLS trust with
`ham-bridge --probe-hub <url>`), no user session for the service manager (run in your
login session; on Linux `loginctl enable-linger $USER` keeps the bridge running after
logout), or `termux-services` not running on Termux (`pkg install termux-services`, then
restart Termux).

### 2.1.1 Windows quick install

From a normal (non-admin) PowerShell on Windows 10/11 x64:

```powershell
& ([scriptblock]::Create((irm install.ninjy.ai/ps1))) -Hub https://hub.example.com
# or, with the options in the environment (the `| iex` form takes no arguments):
$env:HEIMDALL_HUB = 'https://hub.example.com'; irm install.ninjy.ai/ps1 | iex
```

`install.ninjy.ai/ps1` serves [`scripts/install.ps1`](scripts/install.ps1), the Windows
twin of `install.sh`: it resolves the newest promoted release (or `-Version TAG`),
downloads `heimdall-local-windows-amd64-<tag>.zip`, verifies it against `SHA256SUMS` and
runs `ham-bridge.exe setup --headless`. Parameters: `-Hub`, `-Name` (profile),
`-Version`, `-NewBridge`, `-ReuseBridge ID`, `-JsonProgress`, `-Uninstall`,
`-Bundle ZIP -ChecksumFile FILE`; other arguments pass through to `ham-bridge`.
Environment equivalents for `| iex`: `HEIMDALL_HUB`, `HEIMDALL_BRIDGE_NAME`,
`HEIMDALL_VERSION`. From a checkout:
`powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install.ps1 -Hub https://hub.example.com`.

### 2.1.2 Several bridges for one OS user (profiles)

By default `install.sh` installs **one** bridge per Hub for an OS user: the
service name comes from the Hub URL alone (`heimdall-bridge-<hub>`, e.g.
`heimdall-bridge-hub-example-com`), so a second run against the same Hub
reinstalls that bridge rather than adding another. To run a second bridge to the
**same Hub** from the **same OS account** — typically so a second Heimdall user
(a colleague, or your own second account) gets their own bridge on this machine —
give it a profile name with `--name` (or `HEIMDALL_BRIDGE_NAME`):

```bash
# Existing default bridge, enrolled as Heimdall user A: unchanged.
# Second bridge for Heimdall user B on the same Hub:
curl -fsSL install.ninjy.ai | bash -s -- --hub https://hub.example.com --profile bob

# Same thing through the environment:
curl -fsSL install.ninjy.ai | HEIMDALL_BRIDGE_NAME=bob bash -s -- --hub https://hub.example.com
```

`--name` wins over `HEIMDALL_BRIDGE_NAME` when both are set. A profile name is
1–31 characters of lower-case letters, digits and `-`, starting with a letter or
digit (`^[a-z0-9][a-z0-9-]{0,30}$`); anything else is refused before the
installer touches the machine.

**What a profile gets.** The profile is appended to the service name as
`heimdall-bridge-<hub>_<profile>` (e.g. `heimdall-bridge-hub-example-com_bob`).
The Hub part never contains `_`, so a profile name can never collide with
another Hub's bridge. Everything else derives from that name, so each profile
is a fully separate bridge:

| | Default bridge | Profile `bob` |
| --- | --- | --- |
| Service (Linux) | `~/.config/systemd/user/heimdall-bridge-hub-example-com.service` | `~/.config/systemd/user/heimdall-bridge-hub-example-com_bob.service` |
| Service (macOS) | `~/Library/LaunchAgents/heimdall-bridge-hub-example-com.plist` | `~/Library/LaunchAgents/heimdall-bridge-hub-example-com_bob.plist` |
| Config, token | `~/.config/heimdall/bridges/heimdall-bridge-hub-example-com/` | `~/.config/heimdall/bridges/heimdall-bridge-hub-example-com_bob/` |
| Binaries, data, extensions | `~/.local/share/heimdall/bridges/heimdall-bridge-hub-example-com/` | `~/.local/share/heimdall/bridges/heimdall-bridge-hub-example-com_bob/` |
| CLI wrapper | `<data dir>/bin/ham-ctl-heimdall-bridge-hub-example-com` | `<data dir>/bin/ham-ctl-heimdall-bridge-hub-example-com_bob` |

The CLI wrapper is for you: it runs `<data dir>/bin/ham-ctl` with that profile's
config and endpoint, and `ham-bridge setup` rewrites it on every install and
update. Agents never use it: the service sets `HEIMDALL_HAM_CTL_BIN` to
`<data dir>/bin/ham-ctl` itself, and the bridge falls back to the `ham-ctl`
next to `ham-bridge` if that variable names a missing file.

Each profile also gets its own loopback port pair, its own bridge id and
credential, and its own vault key (keyed by bridge id, see 2.1). The profile is
recorded in `<config dir>/profile`, and the systemd unit's `Description` ends in
`(profile bob)`. Without `--name`, names, paths and file contents are exactly
what earlier installers produced.

**Enroll the profile as the right Heimdall user.** Enrollment approves the
bridge for whichever Heimdall account is signed in to the browser that opens the
link. For a second user's profile, open the link in a browser where *that* user
is signed in (another browser profile or a private window), or hand the link and
code to them. Each bridge only ever acts for the account that approved it. To
enroll later, run `ham-bridge enroll --hub <url> --profile <name>`.

**Manage a profile by passing the same `--profile` again.** `ham-bridge enroll`,
`update` and `uninstall` act only on the bridge named by `--hub` plus `--profile`;
without `--profile` they act on the default bridge, never on a profile:

```bash
# Re-enroll only bob's bridge (e.g. approve it as a different user)
ham-bridge enroll --hub https://hub.example.com --profile bob

# Remove only bob's bridge; the default bridge keeps running
ham-bridge uninstall --hub https://hub.example.com --profile bob
```

`ham-bridge uninstall --keep-data` removes the profile's service and binaries and
keeps its credential, config and agent data, so re-installing with the same
`--profile` picks the enrollment back up; `--purge` also wipes the secrets.
Installing a profile never retires or copies another bridge's service or credential.

**Termux does not support profiles.** One Termux install runs one bridge, the
runit service `ham-bridge` (see [Bridge on Android](#appendix--bridge-on-android-termux)),
so a profile is refused there before anything changes. Use a separate Android
user or device instead.

**Provider extensions are shared by every bridge of the OS user.** Each bridge
ships its own copy of the Heimdall provider extensions in
`<data dir>/extensions`, but the place the agent CLIs *register* a plugin is per
OS user, not per bridge: Claude Code's plugin and marketplace settings under
`~/.claude`, the Codex plugin marketplace under `~/.codex`, and the Antigravity
(`agy`) plugin list. All bridges of one OS user, profiles included, therefore
share a single registration, pointing into one bridge's `extensions` directory.
Installing the extension from a bridge follows a **no-downgrade rule**:

- If the provider already has the Heimdall extension registered and enabled at
  the **same or a newer** version than the one this bridge ships, the install
  succeeds and the registration is **left unchanged** (it reports *already
  installed … registration left unchanged*). An older bridge therefore never
  re-points the shared registration to its own older copy.
- If the registered version is **older**, unknown, disabled, broken or absent,
  the install registers this bridge's copy as before and verifies it.

In practice: with all bridges on the same release, nothing changes. With
versions skewed, the newest bridge's extension stays registered and older
bridges use it too. Keep profiles on the same release (let self-update run, or
update each one). `--uninstall` keeps `<data dir>/extensions`, so it never breaks
the shared registration; deleting a profile's data directory by hand can, if the
registration points into it. In that case install the provider extension again
from a remaining bridge.

### 2.2 What the bridge needs

| Component | Purpose |
|-----------|---------|
| `ham-bridge` | Odin binary — agent supervisor, shell job executor, fs explorer |
| `ham-pty-host` | Rust binary — spawns agent CLIs in real PTYs (replaces tmux wrapper) |
| `ham-ctl` | CLI used by agents to read/send messages, update tasks, etc. |
| libcurl (built in) | HTTPS client for every bridge → hub REST call; linked statically at the pinned version (`nix/libcurl-pin.json`), nothing to install |
| `socat` | TLS transport for the bridge → hub WebSocket (default backend; not bundled — system `PATH`) |
| `openssl` | Legacy fallback WebSocket TLS transport (`HAM_TLS_BACKEND=s_client`; not bundled — system `PATH`) |
| The agent CLI | `claude`, `codex`, or any other supported CLI |

### 2.3 Build dependencies

**Nix (recommended)**

Same Nix setup as the hub. The bridge and pty-host are built from the same flake.

**Manual build dependencies**

| Dependency | Version | Purpose |
|------------|---------|---------|
| Odin compiler | ≥ 2024-11 (LLVM 18/21) | Compiles bridge, ctl |
| Rust toolchain | stable (≥ 1.77) | Compiles ham-pty-host |
| cargo | (with Rust) | Rust build tool |
| libcurl (dev headers not needed) | the pin in `nix/libcurl-pin.json` (≥ 8.11 accepted unpinned) | HTTPS client (`src/lib/httpc`; `nix develop` provides the pinned build) |
| socat | ≥ 1.7 | Bridge → hub WebSocket TLS tunnel |
| openssl / libssl | ≥ 1.1 | WebSocket TLS; socat OpenSSL engine |

### 2.4 Building

**With Nix**

```bash
# Build bridge binary (links the pinned libcurl's shared library from the store;
# socat + openssl on PATH via wrapProgram)
nix build .#ham-bridge

# Release binaries for the public tarballs (no nix store references — these are
# what the release workflow ships; REQ-INST-16). Linux: fully static musl ELFs
# with the pinned libcurl + OpenSSL 3 + zlib linked in; macOS: the same libraries
# static, only system frameworks dynamic; ham-pty-host fully static.
nix build .#release-ham-bridge .#release-ham-ctl .#release-ham-pty-host

# Build pty-host (Rust — hermetic crane build)
nix build .#ham-pty-host

# Build CLI
nix build .#ham-ctl


# Or run the bridge directly (sets all required env vars automatically)
nix run .#bridge -- --hub https://hub.example.com --bridge-token-file ~/.config/heimdall/bridge-token
```

**Manual build**

```bash
# Bridge (Odin)
odin build src/bridge -collection:odin_test=src -out:./bin/ham-bridge

# CLI (Odin)
odin build src/ctl -collection:odin_test=src -out:./bin/ham-ctl

# pty-host (Rust — must be in tools/pty_host/)
cd tools/pty_host && cargo build --release
cp target/release/ham-pty-host ~/bin/ham-pty-host
```

### 2.5 First-time enrollment

Enrollment is **browser-approved**. This machine asks the hub for a short code, prints
it together with a link and a key fingerprint, and a human approves it in a browser; the
hub then delivers an expiring access credential (`hba_…`) to this machine directly.

**There is no enrollment token.** Nothing is created on the hub beforehand, and nothing
secret is copied between machines — so there is no secret to paste, mistype, or leave in
shell history. If you are looking for `ham-ctl bridge enroll-token --new`, the `hbe_`
one-time token, or `heimdall enroll <token>`, all three are **deleted**.

**Enrollment must be completed before the bridge can connect** — the bridge will refuse
to start (or will immediately exit) if it has no valid credential file. Once enrollment
is done, start (or restart) the bridge normally using the same file; the bridge refreshes
its own credential and no re-enrollment is needed unless the file is lost or the bridge
is explicitly revoked.

> **Order matters:** run `ham-bridge enroll` first, then start `ham-bridge`. You cannot
> enroll through a running bridge instance — enrollment is a one-shot CLI command that
> writes the credential file and then exits.

**Enroll the bridge on the device**

```bash
mkdir -p ~/.config/heimdall
ham-bridge enroll \
  --hub https://hub.example.com \
  --bridge-token-file ~/.config/heimdall/bridge-token
# → Prints a link, a short code and a key fingerprint. Open the link on any device,
#   check the code and fingerprint match what this machine shows, and approve.
#   Writes the hba_ credential to ~/.config/heimdall/bridge-token (mode 0600) and
#   records the hub URL and bridge id in ~/.config/heimdall/config.toml.
#   The command exits when enrollment is complete.
#
#   Add --headless if this machine has no browser of its own.
```

`--hub` takes the **Hub API origin**. The Hub's `--ui-origin` setting supplies the
browser URL in the authorize response; clients never derive one hostname from the
other. `HAM_BRIDGE_HUB_URL` sets the Hub origin from the environment.

**Re-enrolling: reuse the bridge or register a new one.** When the config already
records a bridge id (`daemon_id`) for this hub, `ham-bridge enroll` offers that id to
the approver for reuse. The id is only a hint: the approval page shows it only to its
owner, and the approver chooses. Reusing it keeps the bridge's id, name and history.
The previous identity, credential and config stay in place until the hub commits the
new enrollment, and a rollback (denied, expired, or the vault key was never
delivered) restores them. `--reuse-bridge <brg_id>` offers another of your bridges.
`--new-bridge` offers none. The two flags are mutually exclusive. The command prints
the outcome as `Re-enrolled existing bridge <id>` or `Registered new bridge <id>`.
`ham-bridge enroll --hub <url>` keeps the config so the previous id is offered, and
`ham-bridge enroll --hub <url> --new-bridge` registers a new bridge.

Selecting an existing bridge on the approval page also works after reinstalling,
when the local config no longer contains its ID. On every platform, a saved local
identity for the selected bridge is backed up before replacement and restored if
enrollment fails, is cancelled, or expires. A successful commit removes the backup.
The saved identity must belong to the approving account.

Settings → Bridges detects pending new enrollments and replacements every ten
seconds and offers **Cancel**. A replacement's existing bridge remains available
until the replacement commits. The approval page also offers **Cancel enrollment**
while waiting for the enrolling process. Cancellation preserves the old enrollment;
if commit already won the race, the completed enrollment is kept.

For API clients, `GET /api/v1/bridges?include_pending=1` adds
`enrollment_in_progress: true` to enrolled bridges with a pending replacement and
includes pending new bridges once. Replacement targets retain
`enrollment_state: "enrolled"`; new pending bridges use `"pending"`. Cancel an attempt
with `POST /api/v1/bridges/{id}/enrollment/cancel` and respect its `rolled_back` verdict.

**Credential shapes, because the distinction is a security decision and not a naming
detail:** `hba_` is the expiring access credential and the only shape that
authenticates. `hbf_` is a refresh credential, accepted at the refresh endpoint alone.
`hbr_` is the **legacy** non-expiring token — no longer minted and no longer accepted; a
bridge still carrying one is told to re-enroll rather than given a generic rejection.

**Step 3 — Configure vault encryption**

Vault encryption is set up in the UI, not on the command line:

1. Enable encryption once: **Settings → Bridges → Enable Encryption**, and choose
   the master password that protects the vault key in your browser.
2. Unseal each bridge from **Settings → User Vault → Unseal**. The browser delivers the
   key to that bridge (enrollment does the same for a bridge approved while the vault
   is unlocked), and the bridge keeps it in its own per-bridge keyring/Keychain entry
   (see above), so a restart does not need another unseal.

Agents spawned by a bridge get the key from that bridge on demand (`ham-ctl` asks
it over the local socket), so they pick up an unseal without a respawn.
`HEIMDALL_VAULT_KEY=<64-hex>` is honoured by `ham-ctl` only as a **single-bridge
development override**; do not use it for normal operation.

There is no key file and no vault CLI command any more (the `heimdall` CLI was removed). An old
`~/.config/heimdall/vault_key` left over from earlier releases is ignored (it is not
deleted); you may remove it.

**Step 4 — Start (or restart) the bridge normally**

After enrollment the bridge is started exactly the same way every time — just point it
at the token file. No enrollment flags are needed again.

```bash
ham-bridge \
  --hub https://hub.example.com \
  --bridge-token-file ~/.config/heimdall/bridge-token \
  --port 49323

# Or, if you set up the systemd/launchd service (sections 2.8–2.9):
systemctl --user restart heimdall-bridge   # Linux
launchctl kickstart -k gui/$(id -u)/works.earendil.heimdall-bridge  # macOS
```

The bridge reads the token file on every start and reconnects to the hub automatically.
You never need to touch the hub again for this device unless you deliberately revoke
the token.

### 2.6 Bridge token file

The token file is a plain text file containing a single `hbr_…` token:

```
hbr_18abc...
```

- Keep it at mode `0600` (`chmod 600 ~/.config/heimdall/bridge-token`).
- The path is passed to `ham-bridge` via `--bridge-token-file`.
- Losing it requires re-enrollment (Step 1–2 above).
- To revoke a bridge, delete the token record on the hub:
  `ham-ctl bridge revoke --bridge-id <id>`.

### 2.7 Required environment variables

The bridge needs these env vars set (or passed via `nix run .#bridge` which sets them
automatically):

```bash
# Path to ham-pty-host binary
export HEIMDALL_HAM_PTY_HOST_BIN=/usr/local/bin/ham-pty-host

# Enable pty-host agent runtime (recommended; set false to fall back to tmux)
export HEIMDALL_BRIDGE_PTY_HOST=true

# Path to ham-ctl binary (agents call this to communicate with hub)
export HEIMDALL_HAM_CTL_BIN=/usr/local/bin/ham-ctl
```

### 2.8 Systemd user service (Linux bridge)

Create `~/.config/systemd/user/heimdall-bridge.service`:

```ini
[Unit]
Description=Heimdall Bridge
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/ham-bridge \
    --hub https://hub.example.com \
    --bridge-token-file %h/.config/heimdall/bridge-token \
    --port 49323 \
    --local-endpoint-port 49324 \
    --local-run-dir /tmp/heimdall-bridge-local
Environment=HEIMDALL_HAM_PTY_HOST_BIN=/usr/local/bin/ham-pty-host
Environment=HEIMDALL_BRIDGE_PTY_HOST=true
Environment=HEIMDALL_HAM_CTL_BIN=/usr/local/bin/ham-ctl
Restart=on-failure
RestartSec=5s
KillMode=process

[Install]
WantedBy=default.target
```

```bash
systemctl --user daemon-reload
systemctl --user enable --now heimdall-bridge
# Check status
systemctl --user status heimdall-bridge
journalctl --user -u heimdall-bridge -f
```

### 2.9 launchd agent (macOS bridge)

Create `~/Library/LaunchAgents/works.earendil.heimdall-bridge.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>works.earendil.heimdall-bridge</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/bin/ham-bridge</string>
    <string>--hub</string>
    <string>https://hub.example.com</string>
    <string>--bridge-token-file</string>
    <string>/Users/you/.config/heimdall/bridge-token</string>
    <string>--port</string>
    <string>49323</string>
    <string>--local-endpoint-port</string>
    <string>49324</string>
    <string>--local-run-dir</string>
    <string>/tmp/heimdall-bridge-local</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HEIMDALL_HAM_PTY_HOST_BIN</key>
    <string>/usr/local/bin/ham-pty-host</string>
    <key>HEIMDALL_BRIDGE_PTY_HOST</key>
    <string>true</string>
    <key>HEIMDALL_HAM_CTL_BIN</key>
    <string>/usr/local/bin/ham-ctl</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>Crashed</key>
    <true/>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>StandardOutPath</key>
  <string>/tmp/heimdall-logs/heimdall-bridge.out.log</string>
  <key>StandardErrorPath</key>
  <string>/tmp/heimdall-logs/heimdall-bridge.err.log</string>
</dict>
</plist>
```

```bash
mkdir -p /tmp/heimdall-logs
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/works.earendil.heimdall-bridge.plist
launchctl kickstart -k gui/$(id -u)/works.earendil.heimdall-bridge
# Check status
launchctl print gui/$(id -u)/works.earendil.heimdall-bridge
tail -f /tmp/heimdall-logs/heimdall-bridge.err.log
```

### 2.10 Home Manager module (NixOS / nix-darwin bridge)

The flake ships a Home Manager module for declarative bridge setup:

```nix
{
  inputs.heimdall.url = "github:tanmayv/heimdall-agent-manager";

  homeConfigurations.you = home-manager.lib.homeManagerConfiguration {
    modules = [
      inputs.heimdall.homeModules.default
      {
        programs.heimdall = {
          enable = true;
          packageNames = [ "bridge" "ctl" "pty-host" ];

          bridge = {
            enable = true;
            hubUrl = "https://hub.example.com";
            # Path to the enrolled hba_ credential written by `ham-bridge enroll --hub`
            tokenFile = "/home/you/.config/heimdall/bridge-token";
            port = 49323;
          };

          ctl.daemonUrl = "http://127.0.0.1:49323";
        };
      }
    ];
  };
}
```

After `home-manager switch`, a systemd user service (Linux) or launchd agent (macOS)
named `heimdall-bridge` is created and started automatically.

---

### 2.11 Bridge self-update

**Event-ledger upgrades and rollback:** before changing bridge binaries, read
[Event ledger operations](docs/event-ledger-operations.md). A bridge that has
written the v2 ledger must use a v2-compatible binary, including during rollback;
a v1-only binary treats that file as corrupt and erases the deduplication history.


Every update, hub-initiated or local, runs the **new** release's `ham-bridge update`.
There is no separate update script: setup's transaction is the update.

- **From the hub** (Settings → Bridges → Update). The bridge downloads the release
  bundle for its target and the release's signed manifest, verifies them (see
  *Signed releases* below), extracts the bundle into `DATA_DIR/updates/stage`,
  checks that the staged `ham-bridge --version` runs, stops its PTY host (and the agents
  it hosts), then runs the staged `ham-bridge update --bundle <stage> --service <name>
  --detach`. The PTY host is found through its socket's peer process, and only a
  process whose image is `ham-pty-host` is signalled (SIGTERM, then SIGKILL).
  The Hub catalog follows the newest promoted GitHub release (excluding drafts and
  prereleases) with this target's bundle and a valid entry in `SHA256SUMS`, using
  the same release list as the desktop app. Lookups are cached for five minutes.
  An explicit operator `override_version` remains a pin; Settings warns if it is
  older than the promoted release. A pin matching the manifest version retains
  that manifest's target artifact. Other explicit pins may select prereleases,
  but still require a verified target artifact; drafts are excluded. Failed pin
  lookups report why the artifact is unavailable.
  If GitHub cannot be reached or decoded, the Hub
  falls back to `HEIMDALL_UPDATE_MANIFEST_PATH` and reports the reason. Bridge info
  includes `latest_version`, `latest_source` (`promoted`, `override`, or `manifest`),
  `update_warning`, and `update_fallback_reason`.
- **From the command line.**

  ```bash
  ham-bridge update --version latest     # newest promoted release
  ham-bridge update --version v0.6.1     # an exact release
  ham-bridge update --bundle ./unpacked  # a bundle you already downloaded and verified
  ```

  `--version` resolves the GitHub release, downloads the bundle for this OS/arch and
  verifies it against the release's signed manifest (see *Signed releases* below). An
  unknown or unverifiable release is refused, and nothing changes.
- **Signed releases.** Both update paths install a bundle only when the release's
  `heimdall-release-manifest.json` and its `heimdall-release-manifest.json.minisig`
  verify with a release key built into the bridge
  ([docs/release-signing.md](docs/release-signing.md)). The manifest must name the
  requested release, and the bundle must be the file it lists for this target
  (`heimdall-local-<target>-<tag>`, the exact size and SHA-256). The download URL and
  digest the Hub sends are hints only: the bridge fetches the manifest and its
  signature from the **same directory** as the bundle URL, and the Hub's digest must
  equal the signed one. The bridge fetches only `http(s)` URLs and Hub `/api/` paths,
  and refuses local paths, `file://` URLs and an update without a digest. Releases
  v0.5.74 and older have no manifest, so they cannot be installed through the Hub or
  `--version`; use the installer for those.
- **Mirrors and the offline fallback.** A mirror used through
  `HEIMDALL_UPDATE_MANIFEST_PATH` (`tarball_url`) or an operator override must serve,
  next to each bundle, that release's `heimdall-release-manifest.json` and
  `heimdall-release-manifest.json.minisig` exactly as published (do not edit or
  re-sign them), and must keep the bundle's published file name. A mirror that serves
  only the bundle fails with "cannot download the signed release manifest", and
  nothing changes on the bridge. `sha256` in the fallback manifest is the bundle's
  digest (as listed in the release's `SHA256SUMS` and signed manifest); a value that
  differs from the signed digest is refused.
- **What the update does.** The new binary runs `setup` for the profile: it stages the
  binaries, keeps `bin.bak`, re-renders the service (systemd user unit, LaunchAgent,
  Scheduled Task or Termux runit), refreshes provider extensions, restarts the service,
  and waits for it to be running and connected to the hub. If any step fails, it
  restores `bin.bak` and restarts the old bridge. `ham-bridge status --json` shows the
  result.
- **Refusals.** The hub-initiated update is refused before anything is downloaded
  when the bridge is not a `ham-bridge` profile install, or when the hub asks for a
  version older than the running one. Older binaries have no `update` command. To go
  back to an older version, run the installer with `--version`.

#### Upgrading bridges installed before the single `ham-bridge` flow (one time)

Releases before this one applied updates with `scripts/apply-bridge-update.sh` (`.ps1` on
Windows), taken from the new bundle. Bundles no longer ship that script, so **a bridge
installed by an older release cannot be updated from the hub to this release or any
later one**: the update fails before it stops anything, and the old bridge keeps
running. Reinstall it once with the headless installer:

```bash
curl -fsSL install.ninjy.ai | bash -s -- --hub https://hub.example.com
```

```powershell
& ([scriptblock]::Create((irm install.ninjy.ai/ps1))) -Hub https://hub.example.com
```

After that, hub and `ham-bridge update` updates work as described above.

## Quick-start checklist

### Hub (once)
- [ ] Docker: `cd deploy/docker`, fill in `.env`, `docker compose up -d --build` (1.1a); or:
- [ ] Build or install `ham-hub`, `ham-ctl`
- [ ] Create a data directory and run `ham-hub --db …`
- [ ] Put a TLS-terminating reverse proxy in front (nginx/Caddy/Tailscale)
- [ ] Confirm the API is reachable: `curl https://hub.example.com/api/v1/health`

### Each bridge device (once per device)
Recommended — the quick install (section 2.1) handles the first three items:
- [ ] Run the one-line installer:
      `curl -fsSL install.ninjy.ai | bash -s -- --hub https://hub.example.com`
- [ ] Enroll: `ham-bridge enroll --hub https://hub.example.com` — approve the
      printed link and short code in a browser. Nothing to create on the hub first.
- [ ] Start the bridge service (systemd user service or launchd agent)
- [ ] Verify with `ham-bridge status`; confirm the bridge appears in the hub UI
      or via `ham-ctl bridge list`

Manual path (sections 2.2–2.10, for source/air-gapped setups):
- [ ] Build or install `ham-bridge`, `ham-pty-host`, `ham-ctl`
- [ ] Install runtime dependencies: `socat`, `openssl`
- [ ] Enroll: `ham-bridge enroll --hub <hub-origin> --bridge-token-file ~/.config/heimdall/bridge-token`
- [ ] Set `HEIMDALL_HAM_PTY_HOST_BIN`, `HEIMDALL_BRIDGE_PTY_HOST=true`, `HEIMDALL_HAM_CTL_BIN`

### Subsequent runs
The bridge reads `--bridge-token-file` on startup and reconnects automatically.
Re-enrollment is only needed if the token file is lost or the bridge is revoked.

---

## Appendix — Bridge on Android (Termux)

A bridge can run on an Android phone or tablet inside [Termux](https://termux.dev),
supervised by `termux-services` (runit). It uses the dedicated `termux-arm64` release
bundle (`heimdall-local-termux-arm64-<version>.tar.gz`, from v0.3.29). The bridge detects
Termux at run time from `TERMUX_VERSION` or a `$PREFIX` under `/data/data/com.termux`.

**Why a separate bundle:** Android runs every app process, Termux included, under a
seccomp allowlist derived from bionic, and kills the process (`SIGSYS`) on any other
syscall. glibc calls `set_robust_list` at process start before `main`, and Android
blocks that call, so a glibc-static binary dies on launch. The `termux-arm64` bundle's
binaries are linked statically against musl, which makes no blocked call at start-up;
`scripts/release/android-seccomp-probe.sh` checks this. (Release binaries up to v0.5.3
were glibc-static or glibc-linked on `linux-arm64`; since the static-libcurl build the
`linux-arm64` binaries are musl-static too, built by the same recipe. The termux bundle
stays separate because its build identifies itself as `termux-arm64` for self-update.)

### Requirements

- Android 12 or newer (tested on Android 15), aarch64.
- The **Termux:API** Android app (from the same source as Termux itself, F-Droid or
  GitHub; the two must match), plus the matching package, and `termux-services`:

  ```bash
  pkg install termux-api termux-services
  # Restart Termux once so the service daemon starts.
  ```

- `termux-keystore` must work. The installer refuses to run on Termux without it.

### How the vault key is stored on Android

Termux has no kernel keyring (no keyutils, and app processes are seccomp-blocked
from it), and the bridge never writes a plaintext key file. Instead:

1. On the first unseal, the bridge creates a non-exportable RSA-2048 key in the
   Android Keystore under the alias `heimdall-bridge-<bridge_id>`.
2. It signs a fixed per-bridge label with that key and derives an AES-256 key
   (HKDF-SHA256) from the signature.
3. It seals the vault key with AES-256-GCM into
   `~/.config/heimdall/bridges/<bridge_id>/vault_key.sealed` (mode `0600`).

On restart the bridge re-derives the AES key through the Keystore and unwraps the
file once; after that the key is served from the bridge's locked memory. The file is useless without this device's Keystore key. Several bridges on one
device each get their own alias and their own file.

**Fail closed:** if `termux-keystore` is missing, fails or times out, the vault key
is not persisted (enrollment aborts and purges it). Each unseal also signs twice and
refuses if the two signatures differ, then reopens the file it wrote; enrollment
re-checks the file itself before restarting the service. A restarted bridge then reports
`locked`, and a WARN in its log points at **Settings → User Vault → Unseal**.

| Action | Effect on Android |
|--------|-------------------|
| Unseal (Settings → User Vault) | Writes `vault_key.sealed`; creates the Keystore key on first use, or when `termux-keystore list` shows it was removed. If signing fails while the key still exists, the unseal fails and the existing key and file are left untouched |
| Lock (`vault.lock`) | Deletes `vault_key.sealed` and wipes the key from memory; the Keystore key stays |
| Reset (`vault.reset`) | As lock, and also `termux-keystore delete heimdall-bridge-<bridge_id>` |

### Install and enroll

The installer supports Termux directly. It verifies `termux-keystore` and
`termux-services`, installs the `termux-arm64` bundle, creates the runit service
`$PREFIX/var/service/ham-bridge` (`run` + `log/run`, same environment as the systemd
unit), enables it with `sv-enable`, and enrolls:

```bash
pkg install curl socat termux-api termux-services   # then restart Termux once
curl -fsSL install.ninjy.ai \
  | bash -s -- --hub https://hub.example.com
```

If you pass `--version` for a release older than v0.3.29, which has no Termux bundle, the
installer prints a WARN and installs `linux-arm64` instead. That bundle will not start
under Android's seccomp, so drop `--version` or pass a newer release.

One Termux install runs **one** Hub: the released bridge restarts exactly
`$PREFIX/var/service/ham-bridge` after enrollment, so a second `--hub` is refused until
the first is removed (`ham-bridge uninstall --hub <url> --keep-data`).
For the same reason Termux refuses bridge profiles (`--name` / `HEIMDALL_BRIDGE_NAME`,
see 2.1.2).
Per-Hub config lives in `~/.config/heimdall/bridges/<name>/`, binaries and data in
`~/.local/share/heimdall/bridges/<name>/`.

On approval the bridge seals the delivered vault key, reads it back through the
Keystore, and runs `sv restart "$PREFIX/var/service/ham-bridge"`.

Logs: `tail -f "$PREFIX/var/log/sv/ham-bridge/current"`. Status: `sv status ham-bridge`.

If the bridge reports `locked` after a restart (for example after Termux:API was
reinstalled, which wipes its Keystore keys), unseal it again from
**Settings → User Vault → Unseal**.

### Self-update

The update flow is described in
[2.11 Bridge self-update](#211-bridge-self-update). A Termux bridge updates only to the `termux-arm64` bundle. It never falls back to
`linux-arm64`, because a glibc `linux-arm64` bundle (every release up to v0.5.3) dies
under Android's seccomp filter (`set_robust_list`, SIGSYS) and leaves a bridge that
cannot restart.

- **Release target.** The termux bundle is built with
  `-define:HAM_RELEASE_TARGET=termux-arm64`. Its bridge reports `target: termux-arm64`
  in its hello, and the Hub stores it as `os: termux`, `arch: arm64`. A `linux-*` build
  that finds itself under Termux also reports `termux-<arch>`, but it **refuses**
  self-update: reinstall it with `install.sh`.
- **Hub catalog.** The Hub selects a promoted release with a verified `termux-arm64`
  bundle. For the offline fallback manifest at `HEIMDALL_UPDATE_MANIFEST_PATH`, add
  a `termux-arm64` entry under `targets` that
  points to `heimdall-local-termux-arm64-<tag>.tar.gz` and gives its SHA-256 digest.
  Host the release's signed manifest and `.minisig` next to it (see
  [2.11](#211-bridge-self-update), *Mirrors and the offline fallback*); the release's
  signed manifest must list a `termux-arm64` bundle, or the bridge refuses it:

  ```json
  {"version": "0.3.30", "targets": {
    "linux-arm64":  {"tarball_url": ".../heimdall-local-linux-arm64-v0.3.30.tar.gz",  "sha256": "..."},
    "termux-arm64": {"tarball_url": ".../heimdall-local-termux-arm64-v0.3.30.tar.gz", "sha256": "..."}}}
  ```

  If the manifest has no `termux-arm64` entry, **Settings → Bridges** shows
  "v0.3.30 not available for termux-arm64" (`update_artifact_available: false`), and
  starting an update is rejected with "not available for this target".
- **Upgrade the Hub first.** Hubs at v0.3.29 or older do not know `termux-arm64`. They
  refuse the hello of a newer Termux bridge with "unsupported bridge target", so the
  bridge stays offline until the Hub is upgraded.
- **Defence in depth.**
  - The bridge refuses a `download_url` whose file name is another target's
    `heimdall-local-<target>` bundle.
  - The staged binary must run (`ham-bridge --version`) before anything is stopped.
    A glibc `linux-*` binary is killed by Android's seccomp filter, so that check
    refuses it.
- **Service.** `ham-bridge update` drives the runit service with
  `sv down` / `sv up "$PREFIX/var/service/<service>"` and never calls `systemctl`.
  On a failed health check it rolls back and runs `sv up` again.
- **`ham-bridge update --version`.** Resolves the `termux-arm64` asset of the release
  and refuses a release that has none, or whose signed manifest does not list it.

## Provider accounts and local isolation

See [Provider profiles and isolated local homes](docs/provider-profiles.md) for per-bridge account configuration, redacted secret editing, storage/trust boundaries, and the end-to-end isolation smoke.

### Telegram bot configuration

Bots remain off until a user enables the `bots` experiment. Configure the shared
Telegram bot with `HEIMDALL_TELEGRAM_BOT_TOKEN`, or set
`HEIMDALL_TELEGRAM_BOT_TOKEN_FILE` to a file containing the token. The inline
environment token wins over the environment file. The flag
`--telegram-bot-token-file <path>` overrides both; file contents are trimmed.
Token values are secret and must not be logged.

`HEIMDALL_TELEGRAM_API_BASE` overrides the default `https://api.telegram.org`;
`--telegram-api-base <url>` overrides that environment setting.

Set `HEIMDALL_CANONICAL_TELEGRAM=true` to make Telegram available in shared
bot conversations. This is off by default and applies only to owners who
opt into the shared conversation and pair Telegram again. The Hub and the
owner's active Bridge must both support scoped channel vault conversion.
Existing pairings and queued legacy messages never become shared-chat
inputs. Supported incoming files up to 16 KiB are encrypted as ordinary
conversation attachments. Larger files keep their caption with a limit
notice. Outgoing attachments use authenticated links to the web conversation
artifact viewer.

The WhatsApp shared-chat pilot is also off by default. Set
`HEIMDALL_CANONICAL_WHATSAPP_OWNER` to the one designated account's exact
Hub owner ID. The account must still have the `bots` experiment and the
WhatsApp entitlement enabled, opt into the shared conversation and pair
again. This does not convert old messages or open access for other accounts.
A held reply stays on web until a verified message opens a new WhatsApp
reply window on the original pairing. WhatsApp uses the same attachment
limit and outbound link behavior as Telegram.

`HEIMDALL_BOT_TIMERS_JSON` is **for tests only**. It accepts a JSON object of
`Bot_Timer_Config` field names from the bots slice 1 specification, section 14.1.
Durations are in milliseconds; count fields are integer counts. Absent fields
keep their defaults. Unknown keys and noninteger values are refused at startup.

### WhatsApp bot configuration

Bots remain off until a user enables the `bots` experiment. WhatsApp uses Meta's
WhatsApp Cloud API and needs five values from your Meta app:

| Value | Environment variable | File variant | Flag |
|---|---|---|---|
| System-user access token | `HEIMDALL_WHATSAPP_ACCESS_TOKEN` | `HEIMDALL_WHATSAPP_ACCESS_TOKEN_FILE` | `--whatsapp-access-token-file` |
| App secret | `HEIMDALL_WHATSAPP_APP_SECRET` | `HEIMDALL_WHATSAPP_APP_SECRET_FILE` | `--whatsapp-app-secret-file` |
| Webhook verify token (16+ characters you choose) | `HEIMDALL_WHATSAPP_VERIFY_TOKEN` | `HEIMDALL_WHATSAPP_VERIFY_TOKEN_FILE` | `--whatsapp-verify-token-file` |
| Phone number ID | `HEIMDALL_WHATSAPP_PHONE_NUMBER_ID` | `HEIMDALL_WHATSAPP_PHONE_NUMBER_ID_FILE` | `--whatsapp-phone-number-id` |
| WhatsApp Business Account ID | `HEIMDALL_WHATSAPP_BUSINESS_ACCOUNT_ID` | `HEIMDALL_WHATSAPP_BUSINESS_ACCOUNT_ID_FILE` | `--whatsapp-business-account-id` |

An inline variable wins over its file variant; a flag wins over both. File
contents are trimmed. The token, app secret and verify token are secrets and are
never logged. If only some values are set, the hub starts with WhatsApp disabled
and logs which variables are missing.

**Public URL required.** Meta delivers messages by calling your hub. The hub must
be reachable from the internet over HTTPS with a certificate from a public
authority (self-signed certificates are refused) at
`https://<your hub>/api/v1/channels/whatsapp/webhook`. A hub behind NAT needs a
reverse proxy or tunnel that forwards this path. The endpoint answers `404` until
WhatsApp is configured and at least one user has enabled the `bots` experiment,
so enable the experiment before you verify the webhook in Meta.

In the Meta app dashboard, set the callback URL to that address, set the verify
token to the same value as `HEIMDALL_WHATSAPP_VERIFY_TOKEN`, and subscribe to the
`messages` field. Create the message template `ninjy_reply_waiting` (category
Utility, language English `en`, body "Your Ninjy bot has finished its reply to your
last message. Reply here to receive it.", no variables or buttons). Until Meta
approves it, replies written more than 24 hours after a user's last message are
kept and shown in Settings > Bots, and delivered when the user writes again.

`HEIMDALL_WHATSAPP_API_BASE` overrides the default `https://graph.facebook.com`
(tests point it at a fake server); `--whatsapp-api-base <url>` overrides that.

## Action filter limits

`HEIMDALL_ACTION_FILTER_LIMITS_JSON` overrides condition-tree limits hub-wide.
For example, `{"max_depth":4,"max_checks":8,"max_nodes":16,"max_bytes":4096}`.
Unspecified values retain the defaults. Unknown keys, non-integers, nonpositive
values and values outside the supported bounds stop startup. The effective values
are returned in `limits.filter` by `GET /api/v1/actions/trigger-types`.
Overrides validate new saves; lowering them does not disable stored rules.

The keys are `max_depth`, `max_checks`, `max_nodes`, `max_children`, `max_values`,
`max_value_bytes`, `max_field_bytes`, `max_path_segments`, `max_segment_bytes` and
`max_bytes`. Defaults are 4, 16, 24, 16, 32, 256, 128, 4, 64 and 4096 respectively.


### Automation owner limit

HEIMDALL_AUTOMATION_MAX_PER_OWNER sets the maximum saved event/cron automations
per owner (positive integer, default 1000). The hub rejects creation at the limit
with a conflict error; disabling a rule keeps it counted and deleting frees a slot.
Agent-authenticated ham-ctl automations manages only the calling instance owner's
rules. trigger-types reports the effective max_automations_per_owner.
