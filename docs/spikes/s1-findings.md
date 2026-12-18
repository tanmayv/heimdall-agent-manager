# S1 spike findings — sandboxed agents

- **Task:** `task_18f24f5eca8df423`
- **Spec:** `docs/specs/sandboxed-agents.md` §6 S1
- **Date:** 2026-12-18
- **Host:** Mac mini (macOS 27.2.1, arm64), Podman 6.2.1 (`podman machine`, libkrun VM, rootless), git 2.54.0, Claude Code 2.1.332
- **Linux:** not run. The dawnstar bridge was offline (`bridge_offline`), so the Linux path is still **unverified**.
- **Scripts:** in `docs/spikes/s1/` (throwaway; not product code)

## Summary

| # | Check | Result | Verdict for the spec |
|---|---|---|---|
| 1 | Claude Code through an injecting base-URL proxy | **Pass (OAuth placeholder swap).** API-key mode not run: no API key on this host | **Go.** Box holds `CLAUDE_CODE_OAUTH_TOKEN=<placeholder>`; the proxy strips it and injects the real token. `anthropic-beta` must be forwarded (it carries `oauth-2025-04-20`) |
| 2 | `--network none` + unix sockets to host listeners | **Linux: unverified. macOS: direct host socket FAILS; sidecar relay PASSES** | **Change for macOS:** per-instance relay sidecar inside the VM (see below) |
| 3 | Provider CLI with a read-only run dir | **Pass**, once the run dir is mounted at a fixed box path | **Change:** fixed box paths (`/agent/run`, `/run/heimdall`) instead of host paths |
| 4 | First run in an empty tmpfs `$HOME`, unattended | `-p` mode **passes**. **Interactive mode BLOCKS** on the onboarding theme picker; a seeded `~/.claude.json` **fixes it** | **Change:** the launcher seeds a non-secret `~/.claude.json` into the tmpfs `$HOME` |
| 5 | Bundle export → host-owned copy → strict check → `update-ref`, `.git`-alias refusal | **Pass.** All 6 alias variants refused; benign round trip about 120 ms | **Go.** Keep explicit `index-pack --strict --fsck-objects` |

## Details

### Check 1: model credential injection

- **Proxy:** `model_proxy.py`, a plain-HTTP listener with a path allowlist of `/v1/messages*`. It:
  - strips `authorization` and `x-api-key` from the box
  - adds `authorization: Bearer <real token>` (OAuth mode) or `x-api-key` (API-key mode)
  - speaks TLS to `api.anthropic.com`
- **Command:**
  ```bash
  ANTHROPIC_BASE_URL=http://127.0.0.1:18080 \
  CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-PLACEHOLDER-not-a-secret \
  claude -p "Reply with exactly: SANDBOX_OK" --model haiku
  ```
  The real token was read from the host keychain into the proxy's memory only and never logged.
- **Result:**
  - Output `SANDBOX_OK`, HTTP 200, about 5.4 s end to end.
  - The proxy saw the box send `authorization` (placeholder) and no `x-api-key`.
  - The request carried `anthropic-beta: oauth-2025-04-20,…`. **The proxy must forward `anthropic-beta` unchanged.**
- **API-key injection:** not exercised, because there's no API key on this host. It's the documented gateway mode; verify it in M1.5 with a test key.

### Check 2: socket networking

- **macOS, direct host socket:** fails. A host unix socket under `$HOME` (shared into the VM through virtiofs) is **visible but not connectable** from a `--network none` container (`ECONNREFUSED`).
- **macOS, `/tmp`:** paths under `/tmp` are not shared into the VM at all (`statfs: no such file or directory`). All mounts must live under a shared directory such as `$HOME`.
- **macOS fallback (passes):**
  - A per-instance **relay sidecar** container (`relay.py`) runs inside the VM. It listens on a unix socket in a per-instance Podman volume (sockets work container-to-container inside the VM) and connects to the host over TCP (`host.containers.internal:<port>`).
  - The box mounts the same volume and runs with `--network none --cap-drop=all --security-opt no-new-privileges --read-only`.
  - Result: `GOT b'pong-from-host:ping'`, and the box has only `lo`.
- **Implication for macOS:**
  - On the host, the bridge listener for each instance is TCP on loopback. A TCP peer has no identity, so the **sidecar** must present a per-instance secret. The secret lives only in the sidecar, never in the box.
  - Same-UID host processes on macOS can reach these listeners. That's already accepted in spec §2 (macOS weaker).
- **Linux:** the direct mount of `agent.sock`/`egress.sock`/`model.sock` should work (same kernel, no VM). **Not verified.** Run this check on dawnstar before M1.2 merges.

### Check 3: read-only run dir

- **Failure with host paths:** with `--read-only` rootfs, mounting the run dir at its **host path** fails (`workdir … does not exist`), because Podman can't create the mountpoint in a read-only rootfs.
- **Pass with a fixed box path:** mount at a fixed path instead:
  ```bash
  podman run --rm --network none --cap-drop=all --security-opt no-new-privileges --read-only \
    --pids-limit 256 --memory 2g --cpus 2 \
    --tmpfs /home/box:rw,size=256m,mode=1777 --tmpfs /tmp:rw,size=256m -e HOME=/home/box \
    -v <instance volume>:/run/heimdall -v <run dir>:/agent/run:ro -w /agent/run \
    -e ANTHROPIC_BASE_URL=http://127.0.0.1:8080 -e CLAUDE_CODE_OAUTH_TOKEN=<placeholder> \
    localhost/s1-claude:spike claude -p "Reply with exactly: BOX_OK" --model haiku
  ```
  The in-box node forwarder (`entry.sh`) maps `127.0.0.1:8080` to `/run/heimdall/model.sock`.
- **Result:**
  - Output `BOX_OK`, HTTP 200 through the relay and the proxy, about 10.5 s total.
  - **No file in the run dir changed.** Claude Code writes only under `$HOME` (tmpfs).

### Check 4: unattended first run

- **`-p` mode:** passes with an empty `$HOME`. Claude Code creates `~/.claude/` and `~/.claude.json` itself.
- **Interactive mode** (PTY, which is how Heimdall launches agents): **blocks** on "Welcome to Claude Code … Choose the text style". An unattended wake would hang.
- **Fix (passes):** before launch, write this to the tmpfs `$HOME`:
  ```json
  {"hasCompletedOnboarding": true, "theme": "dark", "bypassPermissionsModeAccepted": true,
   "projects": {"<cwd>": {"hasTrustDialogAccepted": true}}}
  ```
  The interactive session then goes straight to the prompt (bypass permissions on) and accepts input.
- These keys are an **internal CLI format** and can change between versions. M1.2 should add a launch smoke test that fails loudly if onboarding appears.

### Check 5: bundle ingest (`check5.sh`)

- **What was tried:** commits whose tree has a subtree named `.git`, `git~1`, `.GIT`, `.git ` (trailing space), `.g<ZWNJ>it` and `GIT~1`, crafted with `git mktree` and bundled.
- **Result:** both `fetch.fsckObjects` and the explicit `git index-pack --strict --fsck-objects` (on the pack extracted from a host-owned copy) refuse **all six** (`hasDotgit`). `git bundle verify` alone accepts them, so it is **not** a safety check.
- **Benign round trip:** `bundle create` → copy → verify → strict `index-pack` → `update-ref refs/sandbox/<i>/heads/…` → `merge-base --is-ancestor`. **About 120 ms** for a 50-file commit (2.1 KB bundle).
- **Note:** the external report that bundle fetches skip fsck didn't reproduce with git 2.54. We keep the explicit `index-pack` step anyway, so we don't depend on version-specific fetch behaviour. M1.4 should still record a minimum host git version.

### Timings (macOS, libkrun VM, image cached)

| Measurement | Samples |
|---|---|
| Hardened container start to exit (`true`) | 100, 102, 106, 107, 109, 110, 114, 145 ms. **p50 ≈ 108 ms, max 145 ms** |
| Box + relay + Claude `-p` round trip (haiku) | about 10.5 s, dominated by CLI start and the model call |
| Bundle ingest round trip | about 120 ms |
| Spike image size | 685 MB (node:22-alpine + Claude Code + git). **Slim it in M1.6** |

### Operational gotcha

- Starting `podman machine` inside a short-lived foreground command left the VM stuck in "Currently starting" after that command ended. Re-creating the VM fixed it.
- The bridge must run the VM under a supervised long-lived process (or launchd), not tie it to a command's lifetime.

## Proposed spec changes (rev 4)

1. **§5.2 mounts:** box-side paths are fixed (`/agent/run` read-only, `/run/heimdall` sockets, `/work`, `/out`). The sandbox shim and `HEIMDALL_BRIDGE_ENDPOINT` use box paths.
2. **§5.5 macOS transport:** on macOS (Podman VM), each instance gets a **relay sidecar** in the VM that bridges a VM-local unix socket to a host loopback TCP listener. The sidecar holds a per-instance secret; the box holds none. Linux keeps direct socket mounts (to be verified on dawnstar).
3. **§5.2 / §5.7:** the launcher seeds a **non-secret `~/.claude.json`** into the tmpfs `$HOME`, plus a smoke test that fails on onboarding prompts.
4. **§5.6:** the proxy forwards `anthropic-beta`. OAuth placeholder swap is confirmed; the API-key mode test moves to M1.5.
5. **§5.4:** keep the explicit strict `index-pack`; record a minimum host git version. `bundle verify` alone is not a safety check.
6. **§5.9:** set an image size budget and pre-pull at bridge start (the spike image is 685 MB).
7. **Bridge ops:** the Podman VM lifecycle is supervised by the bridge (macOS).
