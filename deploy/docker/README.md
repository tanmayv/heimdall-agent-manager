# Heimdall Hub on Docker (homelab)

A Compose stack for one machine: the Hub image built from the repository's
[`Dockerfile`](../../Dockerfile), its private NATS JetStream broker, and an optional
Caddy reverse proxy for TLS, shell previews and Apps & Scripts. You configure it in
`.env` and nowhere else.

| File | What it is |
|---|---|
| `compose.yaml` | Services `hub`, `nats` and `caddy` (profile `caddy`), networks and volumes |
| `.env.example` | Every setting, in groups: Required, Subdomains, Stack, Optional |
| `nats/server.conf` | JetStream broker; its password comes from `.env` |
| `nats/auth.conf.example` | Optional file-based NATS users instead of the `.env` password |
| `caddy/Caddyfile.dns01.example` | Your own domain, Let's Encrypt via DNS-01 (strategy A) |
| `caddy/Caddyfile.internal.example` | No domain: LAN DNS or sslip.io, Caddy's internal CA (strategy B) |

Every Hub setting is documented in [SELF_HOSTING.md](../../SELF_HOSTING.md) (core
settings table in 1.4).

## Quick start

```bash
cd deploy/docker
cp .env.example .env && chmod 0600 .env
# Required in .env:
#   HEIMDALL_NATS_PASSWORD   openssl rand -hex 32
#   HEIMDALL_UI_ORIGIN       https://hub.example.com
#   HAM_OIDC_*               your OIDC provider (docs/auth-oidc.md)
docker compose up -d --build                  # Hub + NATS; bring your own HTTPS proxy
docker compose --profile caddy up -d --build  # Hub + NATS + Caddy on :80/:443
docker compose ps                             # wait for hub and nats to be "healthy"
docker compose logs -f hub
```

Then open `HEIMDALL_UI_ORIGIN`, sign in, and enroll bridges with
`ham-bridge enroll --hub <HEIMDALL_UI_ORIGIN>` (SELF_HOSTING.md Part 2).

What the stack does for you:

- **Hub**: runs as UID 10001 with no capabilities. The database is in the `hub-data`
  volume and the Web UI is served on the Hub host. Port 8081 is published on
  `127.0.0.1` only (`HEIMDALL_PUBLISH`). Secrets and CA bundles go in `./secrets`,
  mounted read-only at `/run/heimdall`; point the `*_FILE` settings and
  `HAM_TLS_CA_FILE` there and make the files readable by UID 10001.
- **NATS**: JetStream in the `nats-data` volume, on an internal network with no
  route out and no published port. `HEIMDALL_NATS_URL` is derived from
  `HEIMDALL_NATS_PASSWORD`.
- **Proxy trust**: `HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS` defaults to the stack's
  subnet (`HEIMDALL_DOCKER_SUBNET`), so the Hub trusts `X-Forwarded-For` only
  from Caddy and the host's published port.

Browser sign-in needs HTTPS: the Hub's cookies are `__Host-` + `Secure`, and
browsers drop them on `http://192.168.x.y`. Put a TLS proxy in front, either the
bundled Caddy or your own (see "Your own reverse proxy" below).

## Hosts: Hub, previews, apps

| Feature | Setting | Hosts | DNS / certificate |
|---|---|---|---|
| Hub UI + API | `HEIMDALL_UI_ORIGIN` | `hub.example.com` | one name, ordinary certificate |
| Shell previews | `HEIMDALL_PREVIEW_ORIGIN` | `preview.example.com` **or** `hub.example.com:8443` | **one** more name or port. No wildcard |
| Apps & Scripts | `HEIMDALL_APP_ORIGIN` | `<label>.apps.example.com`, one per app | wildcard DNS + wildcard certificate (A, B), or one record per app (C) |

Each is a separate origin for security: code you preview or publish never runs
on the origin that holds your Hub session and unlocked vault. The Hub answers a
preview host only with the preview relay and an app host only with the app
gateway; everything else there is 404. Leave `HEIMDALL_PREVIEW_ORIGIN` or
`HEIMDALL_APP_ORIGIN` empty to switch the feature off. Apps also need the
**apps** experiment, turned on per user in Settings.

The recipes use a zone of its own for apps (`*.apps.example.com`). Then the
wildcard covers nothing else, and one wildcard record plus one wildcard
certificate serve every app.

### Previews need only one extra origin

- **Separate hostname** (recommended): `HEIMDALL_PREVIEW_ORIGIN=https://preview.example.com`.
  One DNS record and an ordinary certificate. The Caddyfiles proxy only `/p/*` and
  `/__heimdall/*` there and answer 404 for everything else.
- **Same hostname, second port**: when you have exactly one name, such as a
  Tailscale MagicDNS name (`box.tailnet.ts.net` has no wildcards), use
  `HEIMDALL_PREVIEW_ORIGIN=https://box.tailnet.ts.net:8443`. The Hub matches the
  port. Caddy serves container port 8443, published as `CADDY_ALT_HTTPS_PUBLISH`.
  For Tailscale Serve, see below. Caveat: browsers scope cookies by host, not
  port. The Hub's `__Host-` cookies are stripped before anything reaches the
  preview and cannot be read across ports. Previewed code could still set
  ordinary cookies for the host, so this suits a personal, single-user hub.
  Distinct hostnames are stronger.

## Strategy A: your domain, DNS-01 wildcard on a private IP

Real Let's Encrypt certificates for hosts that resolve to a **LAN or Tailscale IP**.
Nothing is exposed to the internet, and no CA needs installing on phones. You need
a domain whose DNS provider has a Caddy module (Cloudflare, DuckDNS, deSEC, Hetzner,
DigitalOcean, Porkbun, Route53, ...) and an API token for it.

1. DNS records in the public zone, or in a split-horizon resolver such as Pi-hole,
   AdGuard Home or Unbound. All point at the Docker host, e.g. `192.168.1.50` or
   its `100.x` Tailscale IP:

   ```text
   hub.home.example.com        A  192.168.1.50
   preview.home.example.com    A  192.168.1.50
   *.apps.home.example.com     A  192.168.1.50
   ```

   (Some routers' DNS rebinding protection drops public names that resolve to
   private IPs; allow the domain there, or use the split-horizon resolver.)

2. `.env`:

   ```bash
   HEIMDALL_UI_ORIGIN=https://hub.home.example.com
   HEIMDALL_PREVIEW_ORIGIN=https://preview.home.example.com
   HEIMDALL_APP_ORIGIN=https://*.apps.home.example.com
   HEIMDALL_CADDYFILE=./caddy/Caddyfile.dns01.example
   CADDY_DNS_MODULES=github.com/caddy-dns/cloudflare
   CADDY_DNS_PROVIDER=cloudflare
   CADDY_DNS_API_TOKEN=<zone DNS edit token>
   ```

3. `docker compose --profile caddy up -d --build`. The first build compiles Caddy
   with the module once. Caddy obtains certificates for the Hub, the preview host
   and `*.apps.home.example.com` through DNS TXT records.

A provider whose module takes something other than a single token (Porkbun's two
keys, Route53's environment credentials) needs its own `acme_dns` line. Copy
`caddy/Caddyfile.dns01.example` to `caddy/Caddyfile`, edit that line, and set
`HEIMDALL_CADDYFILE=./caddy/Caddyfile`.

## Strategy B: no domain, LAN or sslip.io names and Caddy's internal CA

Works offline on a LAN or tailnet and costs nothing. The price is installing one
root certificate on each device. Pick names:

- **sslip.io** (zero DNS setup): every `*.192-168-1-50.sslip.io` resolves to
  `192.168.1.50`. Works for Tailscale IPs too: `*.100-64-0-10.sslip.io`.
- **Local wildcard DNS**: in dnsmasq, Pi-hole or AdGuard Home,
  `address=/heimdall.lan/192.168.1.50` resolves `heimdall.lan` and every name
  under it.

1. `.env` (sslip.io shown; for a LAN zone use `hub.heimdall.lan`,
   `preview.heimdall.lan` and `*.apps.heimdall.lan`):

   ```bash
   HEIMDALL_UI_ORIGIN=https://hub.192-168-1-50.sslip.io
   HEIMDALL_PREVIEW_ORIGIN=https://preview.192-168-1-50.sslip.io
   HEIMDALL_APP_ORIGIN=https://*.apps.192-168-1-50.sslip.io
   HEIMDALL_CADDYFILE=./caddy/Caddyfile.internal.example
   ```

2. `docker compose --profile caddy up -d --build`, then trust Caddy's root CA as
   described next.

### Trust Caddy's internal CA

On every browser and phone that opens Heimdall:

```bash
docker compose cp caddy:/data/caddy/pki/authorities/local/root.crt ./caddy-root.crt
# macOS:   sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain caddy-root.crt
# Linux:   sudo cp caddy-root.crt /usr/local/share/ca-certificates/ && sudo update-ca-certificates
# Windows: certutil -addstore -f ROOT caddy-root.crt
# iOS/Android: install the file as a CA profile/certificate, then enable full trust
```

The Hub needs the same trust whenever it calls a host behind this Caddy, such as
an OIDC provider you run in the same homelab. `HAM_TLS_CA_FILE` **replaces** the
Hub's trust store, so give it the public CAs plus Caddy's root:

```bash
mkdir -p secrets
docker compose exec caddy cat /etc/ssl/certs/ca-certificates.crt \
  /data/caddy/pki/authorities/local/root.crt > secrets/ca-bundle.pem
chmod 0644 secrets/ca-bundle.pem
echo 'HAM_TLS_CA_FILE=/run/heimdall/ca-bundle.pem' >> .env
docker compose up -d hub
```

Caddy's root is valid for years. Repeat this only if the `caddy-data` volume is
recreated. Bridges on other machines that connect to this Hub also need to trust
the root. Add it to their OS trust store (as above), or set `HAM_TLS_CA_FILE` /
`SSL_CERT_FILE` in the bridge's environment
([src/lib/httpc/README.md](../../src/lib/httpc/README.md)).

## Strategy C: a few apps, no wildcard DNS

Each app environment's label is generated once and never changes. With a handful
of long-lived apps you can add one DNS record per app instead of a wildcard.

1. Keep `HEIMDALL_APP_ORIGIN=https://*.apps.example.com`: the Hub still needs the pattern.
2. When you publish an app, read its URL in Apps & Scripts, e.g.
   `https://k3mpq7xz.apps.example.com/`, and add a record for that host:
   `k3mpq7xz.apps.example.com A 192.168.1.50` (or a CNAME to the Hub host, or a
   Cloudflare Tunnel public hostname).
3. Certificates:
   - **With DNS-01 (strategy A)**: nothing to do. The wildcard *certificate* does
     not need a wildcard *DNS record*.
   - **Internal CA (strategy B)**: nothing to do either.
   - **Neither** (an ordinary public Caddy using HTTP-01): list the app hosts
     so each gets its own certificate, and update the list for every new app:

     ```bash
     CADDY_APP_SITE=https://k3mpq7xz.apps.example.com, https://r8tw2bnc.apps.example.com
     ```

## Your own reverse proxy (Traefik, nginx, NPM, Tailscale Serve, cloudflared)

Skip the `caddy` profile and forward to `HEIMDALL_PUBLISH` (default
`127.0.0.1:8081`). If the proxy is another container, attach it to the
`heimdall_frontend` network and forward to `hub:8081`. What the Hub expects:

- **Keep `Host`**: the Hub dispatches Hub, preview and app hosts on it. Keep
  `Origin` and `Sec-Fetch-*` too, allow WebSocket upgrades, and turn response
  buffering off for previews and apps.
- **`X-Forwarded-For`**: set it to the client address, replacing what the
  client sent. Name the proxy in `HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS`; the
  default stack subnet already covers a proxy that reaches the published port
  from the host.
- **Preview host**: forward only `/p/` and `/__heimdall/`, and answer 404
  otherwise.
- **App hosts**: forward everything, with no forward-auth and no caching.
- **No forward-auth** in front of any of them. The Hub signs users in itself
  (OIDC).

nginx and Caddy snippets: SELF_HOSTING.md 1.6a (previews) and 1.6c (apps).

**Tailscale Serve** (one MagicDNS name, HTTPS from Tailscale, no Caddy):

```bash
tailscale serve --bg --https=443  http://127.0.0.1:8081   # Hub
tailscale serve --bg --https=8443 http://127.0.0.1:8081   # previews on the same name
```

```bash
HEIMDALL_UI_ORIGIN=https://box.tailnet.ts.net
HEIMDALL_PREVIEW_ORIGIN=https://box.tailnet.ts.net:8443
```

Check that the proxy keeps `Host`: `curl -s https://box.tailnet.ts.net:8443/api/v1/health`
must answer 404, because the preview host never serves the Hub API. Apps need a
wildcard, which Tailscale names do not have. Use strategy A or B for apps.

## Operations

```bash
docker compose ps                                  # health of hub and nats
docker compose logs -f hub                         # Hub log
git pull && docker compose up -d --build           # upgrade (Hub first, then bridges)
docker compose exec hub ham-hub users create --name alice --email alice@example.com
docker compose exec hub ham-hub users link-oidc --user <user_id> --subject <oidc-sub>
```

- **First sign-in**: `.env.example` sets `HAM_AUTO_PROVISION_USERS=true`, so the
  first OIDC login creates your user. Set it to `false` afterwards if your
  provider has accounts that should not get in, and add people with the
  commands above.
- **Backups**: stop the stack, then snapshot `hub-data` and `nats-data`
  together. A restore needs both from the same moment.

  ```bash
  docker compose stop hub nats
  for v in hub-data nats-data; do
    docker run --rm -v heimdall_$v:/v:ro -v "$PWD":/b alpine tar -C /v -czf /b/$v.tgz .
  done
  docker compose start nats hub
  ```

- **Air-gapped / rate-limited networks**: set `HEIMDALL_UPDATE_CATALOG_OFFLINE=1`
  so the Hub stops polling GitHub for bridge releases.
- **Metrics**: set `HEIMDALL_METRICS_ADDR=0.0.0.0:9464` and scrape
  `HEIMDALL_METRICS_PUBLISH` (default `127.0.0.1:9464`).
- **Image only**, without Compose:

  ```bash
  docker build -t heimdall-hub ../..
  docker run -d --init --name heimdall-hub -p 127.0.0.1:8081:8081 \
    -v heimdall-hub:/data --env-file hub.env heimdall-hub
  ```

  Image defaults: `HEIMDALL_LISTEN=0.0.0.0:8081`, `HEIMDALL_DB=/data/hub.db`,
  `HEIMDALL_STATIC_UI_DIR=/usr/share/heimdall/dist`. Flags after the image name
  override the environment.
