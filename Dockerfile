# syntax=docker/dockerfile:1
#
# Heimdall Hub image: static musl ham-hub + ham-ctl and the built Web UI, run as
# a non-root user with all state under /data.
#
#   docker build -t heimdall-hub .
#   docker build --build-arg HAM_APP_VERSION=0.5.150 -t heimdall-hub:0.5.150 .
#   docker buildx build --platform linux/amd64,linux/arm64 -t heimdall-hub .
#
# The Hub is configured entirely through environment variables (see the ENV
# block in the runtime stage, deploy/docker/.env.example and SELF_HOSTING.md).
# A ready-to-run homelab stack (Hub + NATS JetStream + optional Caddy) lives in
# deploy/docker/.
#
# The build matches scripts/ci/build-unix-binaries.sh (the Nix-free CI/release
# path): pinned static native libraries from scripts/unix/build-native-libs.sh,
# the pinned Odin from scripts/ci/install-odin.sh, and
# scripts/unix/build-binaries.sh on Alpine (musl), so both binaries are fully
# static. Every downloaded input is SHA-256 verified against ci/pins.json and
# nix/*-pin.json.

ARG ALPINE_IMAGE=alpine:3.22
ARG NODE_IMAGE=node:22-alpine

# --- Stage 1: pinned static native libraries --------------------------------
# Only the pin files, patches, the nats adapter and the build script are copied,
# so this (slow) layer is reused across every src/ edit and rebuilt only when a
# pin changes.
FROM ${ALPINE_IMAGE} AS native-libs
# The same package set as scripts/ci/build-unix-binaries.sh (minus git/rustup,
# which only the bridge-side components need). clang is Odin's linker driver in
# the next stage; file is build-binaries.sh's static-link check. Package
# versions follow the pinned Alpine release; the libraries that end up in the
# binaries are pinned by SHA-256 in the pin files.
# hadolint ignore=DL3018
RUN apk add --no-cache bash build-base clang cmake curl file linux-headers patch perl python3
WORKDIR /build
COPY ci/pins.json ci/pins.json
COPY nix/libcurl-pin.json nix/nats-windows-pin.json nix/
COPY nix/patches/ nix/patches/
COPY src/lib/nats/adapter.c src/lib/nats/adapter.c
COPY scripts/unix/build-native-libs.sh scripts/unix/build-native-libs.sh
RUN bash scripts/unix/build-native-libs.sh /opt/native-libs

# --- Stage 2: ham-hub and ham-ctl --------------------------------------------
FROM native-libs AS hub-builder
# The pinned Odin compiler (cached unless ci/pins.json changes).
COPY scripts/ci/install-odin.sh scripts/ci/install-odin.sh
RUN bash scripts/ci/install-odin.sh /opt/odin
ENV PATH=/opt/odin:$PATH
COPY scripts/unix/build-binaries.sh scripts/unix/build-binaries.sh
COPY tools/gen_static_skills/ tools/gen_static_skills/
# odin build resolves #load in every file of a package, *_test.odin included:
# Hub/contracts/lib tests embed tests/fixtures/, ctl tests extensions/*/hooks/.
COPY tests/fixtures/ tests/fixtures/
COPY extensions/ extensions/
COPY src/ src/
# Optional release version embedded in the binaries (empty = development build).
ARG HAM_APP_VERSION=
ENV HAM_APP_VERSION=${HAM_APP_VERSION}
# Regenerate the static skill set as the flake does before each Hub build, so
# the embedded skills always match src/prompts/skills.
RUN odin run tools/gen_static_skills -collection:odin_test=src -out:/tmp/gen_static_skills \
        -- src/prompts/skills src/contracts/agent_scaffold_skills_gen.odin \
    && bash scripts/unix/build-binaries.sh /opt/native-libs /out ham-hub ham-ctl

# --- Stage 3: Web UI (dist/) ---------------------------------------------------
FROM ${NODE_IMAGE} AS ui-builder
WORKDIR /build
# The UI build never launches Electron; skip its ~100 MB binary download.
ENV ELECTRON_SKIP_BINARY_DOWNLOAD=1 \
    npm_config_fund=false \
    npm_config_audit=false \
    npm_config_update_notifier=false
COPY package.json package-lock.json ./
RUN npm ci --legacy-peer-deps
COPY index.html vite.config.js postcss.config.js tailwind.config.js \
     tsconfig.json tsconfig.renderer.json tsconfig.electron.json ./
COPY public/ public/
COPY assets/ assets/
COPY scripts/lib/dev-auto-pair.mjs scripts/lib/dev-auto-pair.mjs
COPY src/vite-env.d.ts src/vite-env.d.ts
COPY src/ui/ src/ui/
RUN npm run build

# --- Stage 4: runtime ----------------------------------------------------------
FROM ${ALPINE_IMAGE} AS runtime
# ca-certificates: the system trust store the Hub uses for OIDC, GitHub and
# webhooks (the binary also embeds the pinned Mozilla bundle as a fallback).
# wget (busybox) answers the HEALTHCHECK; tzdata keeps log timestamps sane
# when TZ is set.
# hadolint ignore=DL3018
RUN apk add --no-cache ca-certificates tzdata \
    && addgroup -S -g 10001 heimdall \
    && adduser -S -D -H -u 10001 -G heimdall -h /data -s /sbin/nologin heimdall \
    && mkdir -p /data \
    && chown 10001:10001 /data \
    && chmod 0700 /data
COPY --from=hub-builder /out/ham-hub /out/ham-ctl /usr/local/bin/
COPY --from=ui-builder /build/dist/ /usr/share/heimdall/dist/

# ---------------------------------------------------------------------------
# Configuration. Every Hub setting is an environment variable; a matching
# command-line flag (appended after the image name) overrides it. An empty
# value means "unset" (the Hub default applies). Never bake secrets into the
# image: pass them at run time (docker run --env-file, compose env_file) and
# prefer the *_FILE variants with mounted secrets.
# ---------------------------------------------------------------------------

# Container defaults: listen on all interfaces, keep the database on the
# volume, serve the bundled Web UI from the Hub host.
ENV HEIMDALL_LISTEN=0.0.0.0:8081 \
    HEIMDALL_DB=/data/hub.db \
    HEIMDALL_STATIC_UI_DIR=/usr/share/heimdall/dist

# REQUIRED: the Hub refuses to start until these are set.
#   HEIMDALL_NATS_URL       NATS >= 2.14 with JetStream, e.g.
#                           nats://heimdall:<url-encoded-password>@nats:4222
#   HEIMDALL_UI_ORIGIN      the https:// origin users open, e.g. https://hub.example.com
#   HAM_OIDC_*              OIDC provider endpoints and clients (docs/auth-oidc.md)
# Empty declarations only (HAM_OIDC_TOKEN_URL is an endpoint, not a token).
# hadolint ignore=DL3064
ENV HEIMDALL_NATS_URL= \
    HEIMDALL_UI_ORIGIN= \
    HAM_OIDC_ISSUER= \
    HAM_OIDC_JWKS_URL= \
    HAM_OIDC_USERINFO_URL= \
    HAM_OIDC_API_AUDIENCE= \
    HAM_OIDC_API_SCOPE= \
    HAM_OIDC_AUTHORIZE_URL= \
    HAM_OIDC_TOKEN_URL= \
    HAM_OIDC_WEB_CLIENT_ID=

# OPTIONAL: OIDC extras and first sign-in.
#   HAM_OIDC_END_SESSION_URL         RP-initiated logout endpoint
#   HAM_OIDC_WEB_CLIENT_SECRET_FILE  path to a mounted client secret (confidential clients)
#   HAM_OIDC_REDIRECT_URI            default <HEIMDALL_UI_ORIGIN>/api/v1/auth/callback
#   HAM_AUTO_PROVISION_USERS         true = create a user on first OIDC sign-in
#   HAM_OIDC_CLAIM_EXISTING_USERS    true = link a new OIDC identity to an existing user by email
ENV HAM_OIDC_END_SESSION_URL= \
    HAM_OIDC_WEB_CLIENT_SECRET_FILE= \
    HAM_OIDC_REDIRECT_URI= \
    HAM_AUTO_PROVISION_USERS= \
    HAM_OIDC_CLAIM_EXISTING_USERS=

# OPTIONAL: homelab networking.
#   HEIMDALL_PREVIEW_ORIGIN              one extra https:// origin for shell previews
#                                        (e.g. https://preview.example.com or https://box.ts.net:8443)
#   HEIMDALL_APP_ORIGIN                  app host pattern, e.g. https://*-app.example.com
#   HEIMDALL_PUBLIC_APP_ORIGIN           webhook / push link origin (default: HEIMDALL_UI_ORIGIN)
#   HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS comma-separated reverse-proxy CIDRs trusted for X-Forwarded-For
#   HEIMDALL_PAIRING_HUB_ORIGINS         extra Hub origins accepted for pairing
ENV HEIMDALL_PREVIEW_ORIGIN= \
    HEIMDALL_APP_ORIGIN= \
    HEIMDALL_PUBLIC_APP_ORIGIN= \
    HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS= \
    HEIMDALL_PAIRING_HUB_ORIGINS=

# OPTIONAL: TLS trust, NATS TLS/JWT, offline mode, observability, Web Push.
#   HAM_TLS_CA_FILE                  PEM bundle that REPLACES the trust store (include public CAs too)
#   HEIMDALL_NATS_CREDS_FILE         NATS client .creds file
#   HEIMDALL_NATS_CA_FILE            CA for a tls:// NATS URL
#   HEIMDALL_UPDATE_CATALOG_OFFLINE  1 = never poll GitHub for bridge releases
#   HEIMDALL_METRICS_ADDR            ipv4:port for the private /metrics + /healthz listener
#   HEIMDALL_VAPID_*                 Web Push keys (PUBLIC_KEY, PRIVATE_KEY_FILE, SUBJECT)
ENV HAM_TLS_CA_FILE= \
    HEIMDALL_NATS_CREDS_FILE= \
    HEIMDALL_NATS_CA_FILE= \
    HEIMDALL_UPDATE_CATALOG_OFFLINE= \
    HEIMDALL_METRICS_ADDR= \
    HEIMDALL_VAPID_PUBLIC_KEY= \
    HEIMDALL_VAPID_PRIVATE_KEY_FILE= \
    HEIMDALL_VAPID_SUBJECT=

# Everything else (bots, GitHub App, budgets, retention, DB tuning, ...) is
# documented in SELF_HOSTING.md and deploy/docker/.env.example.

USER 10001:10001
WORKDIR /data
VOLUME ["/data"]
EXPOSE 8081

# Probe the API listener on loopback. The port follows HEIMDALL_PORT, else the
# port of HEIMDALL_LISTEN (so changing either keeps the probe right); shell
# form on purpose, for that expansion.
# hadolint ignore=DL3025
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD port="${HEIMDALL_PORT:-${HEIMDALL_LISTEN##*:}}"; \
        wget -q -O /dev/null "http://127.0.0.1:${port:-8081}/api/v1/health" || exit 1

ENTRYPOINT ["/usr/local/bin/ham-hub"]
