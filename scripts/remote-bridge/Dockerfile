# syntax=docker/dockerfile:1
#
# Heimdall remote ("cloud") bridge: the image the Cloudflare Worker's Durable Object
# runs per user (deploy/cloudflare, plan docs/plans/c3-remote-bridge-runtime-increments.md
# rev 3 §3.1, §3.5, §3.6; increment 3.5). The build context is THIS directory, so
#
#   scripts/remote-bridge/build-bundle.sh            # bundle/bin/{ham-bridge,ham-ctl,ham-pty-host}
#   podman build -t heimdall-remote-bridge scripts/remote-bridge
#   deploy/cloudflare/deploy.sh ... --image-dir scripts/remote-bridge
#
# all use the same inputs. deploy/ is dockerignored by the repository's own image, so
# the Dockerfile lives here.
#
# Contents
#   /usr/local/bin/ham-bridge, ham-ctl, ham-pty-host   the release bundle (static)
#   /usr/local/bin/claude                               Claude Code, pinned
#   /opt/heimdall/acp-runtimes/claude/claude-acp-r1/0.108.0
#                     the Claude ACP adapter, installed at build time with the bridge's
#                     own install command and checked against the pinned integrity
#                     (C0 change 6); heimdall:box, box reads, only the bridge writes;
#                     with the canonical claude profile's probe receipt (E8-F5)
#   users             heimdall (1000): the bridge; box (1001): ham-pty-host and agents
#   entrypoint        `ham-bridge remote-entry` as root (PID 1): starts the uid helper,
#                     runs the bridge as heimdall with the boot values on fd 3 and
#                     forwards SIGTERM (drain). No shell, no tini: PID 1 reaps.
#
# Nothing secret is baked in. The Worker passes only HEIMDALL_* variables at start.
#
# The kernel user keyring holds the unlocked vault keyring. Podman's default seccomp
# profile refuses add_key (ENOSYS); scripts/remote-bridge/local-run.sh runs this image
# with that profile plus add_key. keyutils is here for diagnostics (keyctl).

ARG NODE_IMAGE=docker.io/library/node:22-alpine

FROM ${NODE_IMAGE}
ARG CLAUDE_CODE_VERSION=2.1.352
# The ACP adapter the bridge pins (src/contracts/acp_provider.odin ACP_CLAUDE_DESCRIPTOR;
# remote_image_test.odin checks these match it).
ARG ACP_ADAPTER_PACKAGE=@agentclientprotocol/claude-agent-acp
ARG ACP_ADAPTER_VERSION=0.108.0
ARG ACP_ADAPTER_INTEGRITY=sha512-Y0HI3CB0DfhpWItCn2RE3xgpen001V2U/bHm3G6ZVKXsElF5N4uYyjYlmgNzZBKcBtZK0JqiE96NMaeVXtgJjw==
ARG ACP_ADAPTER_ROOT=/opt/heimdall/acp-runtimes/claude/claude-acp-r1/0.108.0

# bash: Claude Code's Bash tool needs bash. git: the bridge's mirrors and box's clones.
# keyutils: keyctl for keyring diagnostics. ca-certificates: TLS to the hub and GitHub.
# The node image's own user `node` holds uid 1000, which is heimdall's here.
# hadolint ignore=DL3018
RUN apk add --no-cache bash ca-certificates git keyutils \
    && deluser --remove-home node \
    && addgroup -g 1000 heimdall && adduser -D -u 1000 -G heimdall -h /home/heimdall -s /sbin/nologin heimdall \
    && addgroup -g 1001 box && adduser -D -u 1001 -G box -h /home/box -s /bin/bash box \
    && npm install -g --no-fund --no-audit "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && npm cache clean --force

# The adapter, exactly as acp_adapter_install runs npm, then the checks
# acp_adapter_files_check makes (name, version, lockfile entry and integrity, bin).
RUN mkdir -p "${ACP_ADAPTER_ROOT}" \
    && npm install --prefix "${ACP_ADAPTER_ROOT}" --save-exact --ignore-scripts --no-audit --no-fund \
         "${ACP_ADAPTER_PACKAGE}@${ACP_ADAPTER_VERSION}" \
    && npm cache clean --force \
    && node -e ' \
      const fs = require("fs"); const [root, name, version, integrity] = process.argv.slice(1); \
      const m = JSON.parse(fs.readFileSync(`${root}/node_modules/${name}/package.json`)); \
      const e = JSON.parse(fs.readFileSync(`${root}/package-lock.json`)).packages[`node_modules/${name}`]; \
      if (m.name !== name || m.version !== version || e.version !== version || e.integrity !== integrity) { \
        console.error("ACP adapter does not match the pin"); process.exit(1); } \
      fs.accessSync(`${root}/node_modules/.bin/claude-agent-acp`, fs.constants.X_OK);' \
      "${ACP_ADAPTER_ROOT}" "${ACP_ADAPTER_PACKAGE}" "${ACP_ADAPTER_VERSION}" "${ACP_ADAPTER_INTEGRITY}" \
    && chown -R heimdall:box /opt/heimdall/acp-runtimes \
    && chmod -R u+rwX,g+rX,g-w,o-rwx /opt/heimdall/acp-runtimes \
    && find /opt/heimdall/acp-runtimes -type d -exec chmod g+s {} + \
    && chmod 0755 /opt/heimdall

# The probe receipt for the canonical claude profile (acp_adapter_marker_write's
# heimdall-probes/claude.json, an ACP_Runtime_Binding). The bridge reports the adapter
# ready only with a receipt, and only Install/Re-check writes one; the hub's automatic
# re-detect for an adapter provider is a discovery that never probes. /opt comes fresh
# from the image on every start, so without this every launch fell back to the terminal
# (agent_acp_fallback reason=adapter_error). The receipt is written only after the same
# check the bridge's probe makes: the adapter, run as box, answers initialize with
# protocol 1. A profile the user changes needs a Re-check, as on any bridge.
RUN cd /tmp && node -e ' \
      const { spawn, execFileSync } = require("child_process"); const fs = require("fs"); \
      const [root, name, version, integrity, descriptor, revision] = process.argv.slice(1); \
      const cli = /^(\d+\.\d+\.\d+)/.exec(execFileSync("claude", ["--version"], { encoding: "utf8" }).trim()); \
      if (!cli) { console.error("claude --version printed no version"); process.exit(1); } \
      const child = spawn("su", ["-s", "/bin/sh", "box", "-c", `cd /tmp && HOME=/home/box exec ${root}/node_modules/.bin/claude-agent-acp`], { stdio: ["pipe", "pipe", "inherit"] }); \
      const fail = (why) => { console.error(`ACP probe failed: ${why}`); child.kill("SIGKILL"); process.exit(1); }; \
      const timer = setTimeout(() => fail("no initialize answer within 30 s"), 30000); \
      child.on("exit", (code) => fail(`adapter exited (${code})`)); \
      let buf = ""; \
      child.stdout.on("data", (chunk) => { \
        buf += chunk; let nl; \
        while ((nl = buf.indexOf("\n")) >= 0) { \
          const line = buf.slice(0, nl); buf = buf.slice(nl + 1); let m; \
          try { m = JSON.parse(line); } catch { continue; } \
          if (m.id !== 1) continue; \
          if (m.result?.protocolVersion !== 1) fail("initialize did not answer protocol 1"); \
          clearTimeout(timer); child.removeAllListeners("exit"); child.kill("SIGKILL"); \
          const arch = process.arch === "x64" ? "amd64" : process.arch; \
          fs.mkdirSync(`${root}/heimdall-probes`, { recursive: true }); \
          fs.writeFileSync(`${root}/heimdall-probes/claude.json`, JSON.stringify({ provider: "claude", descriptor_id: descriptor, \
            descriptor_revision: Number(revision), package_name: name, package_version: version, package_integrity: integrity, \
            cli_version: cli[1], profile: "claude", platform: `Linux/${arch}`, bootstrap_filename: "CLAUDE.md", profile_revision: 0 })); \
          process.exit(0); \
        } \
      }); \
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1, \
        clientInfo: { name: "heimdall", version: "image-build" }, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false } } }) + "\n");' \
      "${ACP_ADAPTER_ROOT}" "${ACP_ADAPTER_PACKAGE}" "${ACP_ADAPTER_VERSION}" "${ACP_ADAPTER_INTEGRITY}" claude-acp 1 \
    && chown -R heimdall:box "${ACP_ADAPTER_ROOT}/heimdall-probes" \
    && chmod 2750 "${ACP_ADAPTER_ROOT}/heimdall-probes" && chmod 0640 "${ACP_ADAPTER_ROOT}/heimdall-probes/claude.json"

# The mode is set on COPY: a chmod in a later RUN would store the three binaries
# (about 35 MB) a second time in its own layer, and every cold start pulls it (M2).
COPY --chmod=0755 bundle/bin/ham-bridge bundle/bin/ham-ctl bundle/bin/ham-pty-host /usr/local/bin/
COPY bundle/BUNDLE /opt/heimdall/BUNDLE
# Only a bundle from build-bundle.sh (or a release tarball): one `source=` line and no
# test-build marker of any kind.
RUN grep -qx 'source=[A-Za-z0-9._+-]*' /opt/heimdall/BUNDLE && ! grep -qi 'harness' /opt/heimdall/BUNDLE \
    && /usr/local/bin/ham-bridge --version

LABEL org.heimdall.claude_code="${CLAUDE_CODE_VERSION}" \
      org.heimdall.acp_adapter="${ACP_ADAPTER_PACKAGE}@${ACP_ADAPTER_VERSION}"

# The Worker's stop is SIGTERM: remote-entry forwards it and the bridge drains (§3.7).
STOPSIGNAL SIGTERM
WORKDIR /
ENTRYPOINT ["/usr/local/bin/ham-bridge", "remote-entry"]
