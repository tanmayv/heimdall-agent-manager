# S1 spike findings: sandboxed agents (rev 2)

- **Task:** `task_18f24f5eca8df423`
- **Spec:** `docs/specs/sandboxed-agents.md` §6 S1
- **Date:** 2026-12-18
- **Rev 2:** addresses the Fable review of rev 1 (`487da4438`).

## Environment
- **Host:** Mac mini, macOS 27.2.1, arm64. Podman 6.2.1 with `podman machine` (libkrun VM, rootless). Host git 2.54.0. Host Claude Code 2.1.332.
- **Image:** `s1-claude:spike`, pinned to **Claude Code 2.1.352** (`Containerfile`).
- **"Linux" in this doc means the Podman VM's own kernel:** Fedora CoreOS, 7.2.11, SELinux **Enforcing**, commands run through `podman machine ssh`. **It is not dawnstar.** The dawnstar bridge was offline throughout.
- **Scripts** (throwaway, not product code) are in `docs/spikes/s1/`:
  - `check1.sh` + `model_proxy.py`
  - `check2.sh` (parts A/B/C), `check2_fd.sh`, `relay.py`
  - `check4_pty.py` (host), `check4_box.py` (in box)
  - `check5.sh`
  - `Containerfile`, `entry.sh`

## Verdicts

| # | Mechanism | Verdict | Gate |
|---|---|---|---|
| 1a | Model endpoint: **OAuth placeholder swap** | **GO** | — |
| 1b | Model endpoint: **API-key injection** (the formal path) | **NOT VERIFIED** (no API key on this host) | **M1.5** must test it with a test key before merging |
| 1c | Which `anthropic-beta` headers must be forwarded | **NOT VERIFIED**: the strip test was not run (see check 1) | M1.5 |
| 2a | Linux: box ↔ bridge through a **bind-mounted unix socket file** | **NO-GO as written.** SELinux (enforcing) refuses it (`EACCES`). It works only with `--security-opt label=disable`, which we don't want | — |
| 2b | Linux: box ↔ bridge through an **inherited, pre-connected socket FD** (`podman --preserve-fds`) | **GO (VM kernel, SELinux enforcing)**; dawnstar still unverified | **M1.3 / M1.5 may not merge** until it's verified on dawnstar (or another real Linux bridge host) |
| 2c | macOS: relay sidecar in the Podman VM | **Untested design, OUT of M1** unless the user decides otherwise | Requirements below |
| 3 | Read-only run dir | **GO**, with fixed box paths | — |
| 4 | Unattended interactive first run, **inside the box** | **GO with a seeded `~/.claude.json`. Unseeded = NO-GO** (the CLI exits) | M1.2 adds the seed and a smoke test |
| 5 | Strict bundle ingest + `.git`-alias refusal | **GO** | M1.4 notes below |

## M1.5 follow-up (2026-12-18)
- **1b API key:** injection verified against the **real** `api.anthropic.com` with an invalid key. Upstream answered `authentication_error: invalid x-api-key`, so the key went out as `x-api-key` and the box's bearer was stripped (`test_sandbox_routes_real_network`, opt-in). No API key exists on this host, so a successful API-key call is not run here (the same test runs one with `HEIMDALL_SANDBOX_TEST_API_KEY`). **By the user's decision, the real end-to-end call was verified with the subscription instead:** in OAuth-swap mode, with the box sending only the OAuth placeholder plus `anthropic-beta: oauth-…`, `api.anthropic.com` returned **HTTP 200 with a streamed reply** (`HEIMDALL_SANDBOX_TEST_OAUTH_TOKEN`; the token came from the host keychain and was never printed).
- **1c `anthropic-beta`:** forwarded unchanged (the safe default); it is no longer an open question for the design.
- **Interactive paths:** only `POST /v1/messages` (smoke test, in-box interactive session).
- **Streaming:** the endpoint streams (chunked relay, tested with a chunked SSE upstream and in the box).
- **2b on dawnstar:** still unverified (dawnstar offline). The M1.5 transport adds no new FD: everything rides the 2b channel.

## Check 1: model endpoint (`check1.sh`, `model_proxy.py`)

**What the proxy does:**
- Plain-HTTP listener with a path allowlist of `/v1/messages*`.
- Strips `authorization` and `x-api-key` from the box.
- Injects the real credential; TLS to `api.anthropic.com`.
- **Buffers whole responses.** Streaming through the endpoint is **untested**.

**1a OAuth swap (GO):**
- **Command:** on the host, `ANTHROPIC_BASE_URL=http://127.0.0.1:18080 CLAUDE_CODE_OAUTH_TOKEN=<placeholder> claude -p … --model haiku`, then the same in the box (check 3) through the relay.
- **Result:** `SANDBOX_OK` / `BOX_OK`, HTTP 200.
- **Proxy log:** the box sent `authorization` (placeholder) and no `x-api-key`. The request carried `anthropic-beta: oauth-2025-04-20,…`.

**1b API key: not verified.** There's no API key on this host.

**1c `anthropic-beta`: not verified.** I didn't test whether stripping it breaks the call. The strip run reads the host token from the keychain, and it was aborted by the tool-permission layer, so I didn't retry. M1.5 decides with a test key (forwarding unchanged is the safe default).

**Paths:**
- Every request the CLI made in these runs was `POST /v1/messages`.
- **No `deny_path` entries** were logged in `-p` mode.
- Interactive-mode paths through the proxy weren't logged separately. M1.5 should log denials in interactive runs before it fixes the allowlist.

## Check 2: box ↔ bridge transport (`check2.sh`, `check2_fd.sh`)

**A. macOS host socket → VM container (`check2.sh A`): FAIL.**
- A host unix socket under `$HOME`, shared via virtiofs, is visible in the box but `connect()` gives `ECONNREFUSED`.
- `/tmp` isn't shared into the VM at all.

**B. Linux kernel, socket file (`check2.sh B`): FAIL under SELinux.**
- **Setup:** the listener runs on the VM side, the box mounts the directory (`-v dir:/run/heimdall:z`), and the box runs with `--network none --read-only --cap-drop=all --security-opt no-new-privileges --userns=keep-id`.
- **Result:** `PermissionError: [Errno 13]` on `connect()`. `getenforce` = Enforcing, and the socket is labelled `unconfined_u:object_r:default_t`.
- **Same command plus `--security-opt label=disable`: works.** The reply came back, the box has only `lo`, and `SO_PEERCRED` showed the host-visible peer (`peer_pid=3918 peer_uid=501`).
- **Conclusion:** SELinux denies `container_t` → `connectto` on a host-process socket. Disabling labels isn't acceptable for a security boundary. dawnstar (Fedora) is likely to behave the same.

**B'. Linux kernel, inherited FD (`check2_fd.sh`): PASS under SELinux enforcing.**
- **Setup:** the launcher creates a `socketpair`, keeps one end, and passes the other as fd 3 with `podman run --preserve-fds 1`, plus the same hardened flags **and labels left on**.
- **Result:** the box sent `ping-via-fd` and got `pong` back; `netdevs: ['lo']`; exit 0.
- **Design consequences (for M1.3/M1.5; spec rev 4):**
  - There are **no socket files**. Identity is the inherited FD, which only that box has, so the 0700 socket-dir / same-UID impersonation concern goes away.
  - One FD is one stream. The in-box helper (`ham-ctl sandbox forward`) must **multiplex** many `ham-ctl` calls, CONNECTs and model requests over one FD per channel (agent / egress / model), with framing. Alternatively, it requests new connections and receives FDs with `SCM_RIGHTS`, but that's untested under SELinux.
  - The PTY-host launch must keep the FD open across `podman run`. ham-pty-host spawns `podman`, so the bridge has to hand the FD to pty-host, or pty-host has to create the pair.

**C. macOS relay sidecar (`check2.sh C`): byte relay PASS, design untested, OUT of M1.**
- **What was tested:** an **unauthenticated** byte relay. `relay.py` sends no secret and the VM-side socket is mode 0666. The sidecar uses the default rootless network so it can dial `host.containers.internal`.
- **Requirements a later task must meet before adopting it:**
  1. The host TCP listener authenticates **every** connection with a per-launch secret bound to the launch key, and rejects mismatches. Any local process and any VM container can dial it, and TCP has no `SO_PEERCRED`.
  2. The sidecar can reach **only** that one host port, with no general egress.
  3. The sidecar image is pinned and takes no box-writable input other than the relayed stream.
  4. The VM-side socket is owned by the box uid, not world-writable. Alternatively, the sidecar passes an FD to the box as in B'.
- **Scope:** M1 stays Linux-only, per the spec. Shipping on macOS is a user decision.

## Check 3: read-only run dir

**With host paths: fails.** With `--read-only` rootfs, a mount at the run dir's **host path** fails (`workdir … does not exist`), because the mountpoint can't be created.

**With fixed box paths: passes.** Command (macOS, with the check 2C relay providing `/run/heimdall/model.sock`):
```bash
podman run --rm --network none --cap-drop=all --security-opt no-new-privileges --read-only \
  --pids-limit 256 --memory 2g --cpus 2 --tmpfs /home/box:rw,size=256m,mode=1777 --tmpfs /tmp:rw,size=256m \
  -e HOME=/home/box -v s1inst:/run/heimdall -v ~/.cache/s1run:/agent/run:ro -w /agent/run \
  -e ANTHROPIC_BASE_URL=http://127.0.0.1:8080 -e CLAUDE_CODE_OAUTH_TOKEN=<placeholder> \
  localhost/s1-claude:spike claude -p "Reply with exactly: BOX_OK" --model haiku
```
- **Result:** `BOX_OK` in about 10.5 s, and **no file in the run dir changed**.

## Check 4: unattended first run (`check4_pty.py` host, `check4_box.py` box)

| Where | Seed | Result |
|---|---|---|
| Host, `-p` | none | Passes (it writes `~/.claude*` itself) |
| Host, interactive PTY | none | **Blocks** on the theme picker ("Choose the text style…") |
| Host, interactive PTY | seeded | Prompt accepted, bypass permissions on |
| **Box, interactive PTY (`podman run -it`)** | none | **Exits:** "Unable to connect to Anthropic services … api.anthropic.com: EAI_AGAIN". Onboarding contacts the real host directly, ignoring the base URL; the box has no network |
| **Box, interactive PTY (`podman run -it`)** | **seeded** | **Passes.** Bypass banner, prompt accepted, reply `BOX_INTERACTIVE_OK` through the proxy, about 10 s |

**The seed:**
```json
{"hasCompletedOnboarding": true, "theme": "dark", "bypassPermissionsModeAccepted": true,
 "projects": {"/agent/run": {"hasTrustDialogAccepted": true}, "/work": {"hasTrustDialogAccepted": true}}}
```
- **Which directories it trusts:** the agent's cwd is `/agent/run`, the run dir, as today. The task checkout is `/work`. **Both** are trusted.
- **Fragility:** these are internal CLI keys and could change. M1.2 needs a launch smoke test that fails if onboarding appears.

## Check 5: strict bundle ingest (`check5.sh`)

**Aliases:** eight tree-entry names, all crafted with `git mktree`:
- `.git`, `git~1`, `.GIT`, `.git ` (trailing space)
- `.g<ZWNJ>it`, `GIT~1`
- `.git.`, `.git::$INDEX_ALLOCATION`

**Result:**
- **All eight are refused** (`hasDotgit`) by both `fetch.fsckObjects` and `git index-pack --strict --fsck-objects`.
- `git bundle verify` alone **accepts** them, so it is **not a safety check**.
- Benign round trip: about 113–120 ms. The Fable reviewer re-ran it independently: 67 ms, same refusals.

**For M1.4 (the spike shortcuts the product must not copy):**
- **Ref tip:** the spike takes the tip from the box repo (`git rev-parse` in `../box`) and splits the bundle header by hand. The product must take the tip from the **verified bundle's own ref list** and confirm the tip object is in the indexed pack before `update-ref`.
- **Still untested:** a `.gitmodules` symlink entry. Add it to the M1.4 negative tests.
- **Git version:** record a minimum host git version. The explicit `index-pack` step is the version-independent guard.

## Timings (macOS, libkrun VM, image cached)

| Measurement | Result |
|---|---|
| Hardened container start to exit | 100, 102, 106, 107, 109, 110, 114, 145 ms: **p50 ≈ 108 ms**, max 145 ms |
| Box + relay + Claude `-p` round trip | about 10.5 s |
| Box interactive, seeded, to the first reply | about 10 s |
| Bundle ingest round trip | about 113–120 ms |
| Image size | 685 MB. **Slim it in M1.6** |

## Operational gotcha
`podman machine` started inside a short-lived foreground command got stuck in "Currently starting" after that command ended. Re-creating the VM fixed it. The bridge must supervise the VM's lifetime on macOS.

## Proposed spec changes (rev 4)
1. **§5.2 box paths:** fixed box paths (`/agent/run` read-only, `/work`, `/out`). The sandbox shim uses box paths.
2. **§5.3 / §5.5 transport (Linux):** replace the bind-mounted socket files with **inherited pre-connected FDs** (`--preserve-fds`), one per channel, plus an in-box multiplexing forwarder. This works with SELinux enforcing and removes socket-file impersonation. Gate: verify on dawnstar before M1.3/M1.5 merge.
3. **§5.2 / §5.7 seed:** the launcher seeds a non-secret `~/.claude.json` (trusting `/agent/run` and `/work`) into the tmpfs `$HOME`, plus a smoke test that fails on onboarding or connectivity prompts. **Required, not optional.**
4. **§5.6 model endpoint:**
   - **Verified:** the OAuth placeholder swap.
   - **M1.5 must verify:** API-key injection with a test key; whether `anthropic-beta` is required (forward it unchanged by default); the interactive-mode path set; streaming through the endpoint.
5. **§5.4 bundle ingest:**
   - Keep the explicit strict `index-pack`.
   - Take the tip from the verified bundle's ref list.
   - Add a `.gitmodules` symlink to the negative tests.
   - Record a minimum git version.
   - `bundle verify` alone is not a check.
6. **§5.9 image:** pin the CLI version in the image tag, set a size budget, pre-pull at bridge start.
7. **Ops:** supervise the Podman VM on macOS. macOS support (the sidecar design in 2C) stays **out of M1** pending a user decision.
