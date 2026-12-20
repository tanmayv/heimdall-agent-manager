# syntax=docker/dockerfile:1
#
# ham-sandbox: the image a bridge's Sandbox_Launcher runs agents in
# (docs/specs/sandboxed-agents.md §5.9, REQ-SBX-9).
#
#   docker build -f deploy/sandbox/Dockerfile --build-arg HAM_APP_VERSION=0.5.162 -t ham-sandbox:0.5.162 .
#   docker buildx build -f deploy/sandbox/Dockerfile --platform linux/amd64,linux/arm64 ...
#
# Contents: a static musl ham-ctl (built exactly like the Hub image and the
# Nix-free release: pinned native libraries, pinned Odin, build-binaries.sh),
# the provider CLI (Claude Code, version pinned by build arg), git, CA
# certificates and the optional tools a project's tool profile may enable. It runs as the non-root user `box` (uid 1001). Nothing secret is
# baked in; the launcher adds the run dir (read-only), the box clone, the
# channel FDs and a non-secret ~/.claude.json seed at run time (S1 findings).
#
# Labels the bridge checks before launching (src/bridge/sandbox_image.odin):
#   org.heimdall.version       must equal the bridge's own version
#   org.heimdall.claude_code   the pinned Claude Code version
# The bridge only launches images referenced by digest (…@sha256:<64 hex>).

ARG ALPINE_IMAGE=alpine:3.22
ARG NODE_IMAGE=node:22-alpine

# --- Stage 1: pinned static native libraries (same as /Dockerfile) -----------
FROM ${ALPINE_IMAGE} AS native-libs
# hadolint ignore=DL3018
RUN apk add --no-cache bash build-base clang cmake curl file linux-headers patch perl python3
WORKDIR /build
COPY ci/pins.json ci/pins.json
COPY nix/libcurl-pin.json nix/nats-windows-pin.json nix/
COPY nix/patches/ nix/patches/
COPY src/lib/nats/adapter.c src/lib/nats/adapter.c
COPY scripts/unix/build-native-libs.sh scripts/unix/build-native-libs.sh
RUN bash scripts/unix/build-native-libs.sh /opt/native-libs

# --- Stage 2: static ham-ctl ---------------------------------------------------
FROM native-libs AS ctl-builder
COPY scripts/ci/install-odin.sh scripts/ci/install-odin.sh
RUN bash scripts/ci/install-odin.sh /opt/odin
ENV PATH=/opt/odin:$PATH
COPY scripts/unix/build-binaries.sh scripts/unix/build-binaries.sh
COPY tools/gen_static_skills/ tools/gen_static_skills/
# odin build resolves #load in every file of a package, *_test.odin included.
COPY tests/fixtures/ tests/fixtures/
COPY extensions/ extensions/
COPY src/ src/
ARG HAM_APP_VERSION=
ENV HAM_APP_VERSION=${HAM_APP_VERSION}
RUN odin run tools/gen_static_skills -collection:odin_test=src -out:/tmp/gen_static_skills \
        -- src/prompts/skills src/contracts/agent_scaffold_skills_gen.odin \
    && bash scripts/unix/build-binaries.sh /opt/native-libs /out ham-ctl

# --- Stage 3: runtime ----------------------------------------------------------
FROM ${NODE_IMAGE} AS runtime
ARG HAM_APP_VERSION=
ARG CLAUDE_CODE_VERSION=2.1.352
# bash: Claude Code's Bash tool needs bash or zsh (it refuses busybox sh).
# git: the box clone and bundle export; ca-certificates: TLS through the egress
# proxy; tini: reaps the CLI's children under `podman run -it`.
# The optional tools (src/bridge/sandbox_tools.json: python3, ripgrep, jq, make;
# npm comes with the base) are installed here, and a project's tool profile
# decides which stay visible: the bridge masks the rest at launch (§5.11).
# hadolint ignore=DL3018
RUN apk add --no-cache bash ca-certificates git tini python3 py3-pip ripgrep jq make \
    && npm install -g --no-fund --no-audit "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && npm cache clean --force \
    && adduser -D -u 1001 -h /home/box -s /bin/bash box \
    && mkdir -p /agent/run /work /out /host-objects /run/heimdall /etc/claude-code \
    && chown box:box /work /out
# The build fails unless the catalog covers every copy of every optional tool.
COPY src/bridge/sandbox_tools.json /etc/heimdall/sandbox-tools.json
COPY scripts/sandbox/check-tools.js /tmp/check-tools.js
RUN node /tmp/check-tools.js /etc/heimdall/sandbox-tools.json && rm /tmp/check-tools.js
COPY --from=ctl-builder /out/ham-ctl /usr/local/bin/ham-ctl
# No setuid/setgid binaries (REQ-SBX-APL-7): Apple's runtime has no
# no-new-privileges flag, so nothing in the image may raise privileges.
RUN found="$(find / -xdev \( -perm -4000 -o -perm -2000 \) -type f 2>/dev/null)"; \
    if [ -n "$found" ]; then echo "setuid/setgid binaries in the image:" >&2; echo "$found" >&2; exit 1; fi
LABEL org.heimdall.version="${HAM_APP_VERSION}" \
      org.heimdall.claude_code="${CLAUDE_CODE_VERSION}" \
      org.opencontainers.image.title="ham-sandbox" \
      org.opencontainers.image.source="https://github.com/tanmayv/heimdall-agent-manager"
USER box
# No self-update in a read-only, no-network box; the version is pinned above.
ENV HOME=/home/box \
    DISABLE_AUTOUPDATER=1
WORKDIR /agent/run
ENTRYPOINT ["/sbin/tini", "--"]
