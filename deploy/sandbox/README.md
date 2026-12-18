# ham-sandbox image

The image a bridge's sandbox launcher runs agents in. See `docs/specs/sandboxed-agents.md` §5.9 (REQ-SBX-9) and `docs/spikes/s1-findings.md`.

| | |
|---|---|
| Build file | `deploy/sandbox/Dockerfile` (multi-stage; `ham-ctl` is built like the Hub image) |
| Contents | static musl `ham-ctl`, Claude Code (`CLAUDE_CODE_VERSION`, default `2.1.352`), git, CA certificates, tini; optional tools a project's tool profile picks from (npm, python3 + pip, ripgrep, jq, make: `src/bridge/sandbox_tools.json`, checked at build time by `scripts/sandbox/check-tools.js`) |
| User | `box` (uid 1001), non-root; `HOME=/home/box` (the launcher mounts a tmpfs there) |
| Fixed paths | `/agent/run` (run dir, read-only), `/work` (box clone), `/out` (bundles) |
| Labels | `org.heimdall.version` (must equal the bridge version), `org.heimdall.claude_code` |
| Published | `ghcr.io/<owner>/heimdall-sandbox:<version>`, built and pushed by `.github/workflows/sandbox-image.yml` on release tags |

## Build locally

```bash
docker build -f deploy/sandbox/Dockerfile --build-arg HAM_APP_VERSION=0.5.161 -t ham-sandbox:0.5.161 .
# or: podman build -f deploy/sandbox/Dockerfile --build-arg HAM_APP_VERSION=0.5.161 -t localhost/ham-sandbox:0.5.161 .
```

## Bridge policy

The bridge launches only images that pass both checks (`src/bridge/sandbox_image.odin`):
- **Digest reference:** the image is referenced as `repo@sha256:<64 hex>`, never by tag alone.
- **Matching version:** the `org.heimdall.version` label equals the bridge's own version. `ham-ctl` and the agent-socket protocol inside the box track the bridge release.

Anything else fails the launch closed.

## Not in this image yet

- **`ham-ctl sandbox forward`**, the in-box channel forwarder over inherited FDs, arrives with M1.3/M1.5.
- **The non-secret `~/.claude.json` seed** is written by the launcher at run time (M1.2), not baked in.

## Known limits (until the M2 Nix image)

- **Base images aren't pinned by digest.** They're tag-pinned (`alpine:3.22`, `node:22-alpine`), and Claude Code is pinned by version, not by an integrity hash. This matches the Hub Dockerfile.
- **What makes builds reproducible:** the published image is digest-pinned, and the bridge launches only that digest. The release-manifest wiring for that is in M1.2.
- **Labels are a compatibility check, not a supply-chain control.** Anyone building an image can set `org.heimdall.version`. The trusted control is the digest recorded in the release manifest (M1.2).
