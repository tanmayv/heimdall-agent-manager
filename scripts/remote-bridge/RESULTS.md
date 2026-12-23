# C3.5 local container run: results

2026-12-22. The podman machine on an Apple-silicon Mac (linux/arm64, Fedora CoreOS kernel 7.2.11, rootless podman). Image `localhost/heimdall-remote-bridge:c35` (1.02 GB) built from `scripts/remote-bridge/Dockerfile` with a `build-bundle.sh` bundle. The numbers below are from the first run (round 0). Every `local-run.sh test` rewrites the "Latest automated run" section at the end, with the image's `BUNDLE` line (source commit, `+dirty` for an uncommitted tree). Claude Code 2.1.352 and `@agentclientprotocol/claude-agent-acp` 0.108.0 are in the image.

## How it was run

```sh
scripts/remote-bridge/local-run.sh build   # bundle (Odin in localhost/ham-linuxtest:1, ham-pty-host in rust:1.98.1-alpine) + image
scripts/remote-bridge/local-run.sh test    # local-tests.sh: fresh hub and state, the five named tests
bash scripts/remote-bridge/uid-tests.sh    # C3.4 real-uid tests: 20/20 pass
```

`.run/bin/ham-hub` and `.run/bin/ham-dev-proxy` are host builds. The hub is `scripts/local-hub.sh --name c35`, with the mock OIDC provider, NATS, the seed approver and no UI. The fake Worker state server is `fake-worker-state.mjs`. The container reaches both through `host.containers.internal`.

**Enrolment is fully automated.** `remote-approver.mjs draw` draws S and the salt with the UI's own `drawRemoteBridgePairing`. The container starts with `HEIMDALL_PAIR_*`. `remote-approver.mjs approve` then runs the UI's `approveRemoteBridge` as the local hub's seed-approver device: key_mac check, approval with the standing wrap, and the keyring delivered with `pair_mac`.

## Named tests (plan 3.5)

| Test | Result |
|---|---|
| cold boot to hello in a local container | **PASS**: 645, 664 and 618 ms from `podman run` to `bridge hub runtime ready` (restore, vault-wrap unlock, hello). The enrolment start took 7173 ms, approval included. C0 on Cloudflare measured 15–28 s; the target is under 8 s |
| stop/start unlocks with no device online | **PASS** ×3. Each start gets a new state token, boot token and start ID, and no browser or approver runs. The bridge logs `vault unlocked from the standing wrap` with no keystore warning, and the hub's `bridges` row shows `online/unlocked`, kind `remote` |
| clone a test repo on the first lease | **PASS**: 0.12 s (`image-tests.sh`, in the image as root). The bare mirror `/home/heimdall/mirrors/repo_c35.git` is created as uid 1000, and `/home/box/.heimdall/repos/repo_c35.git` plus the worktree on `heimdall/task_c35` as uid 1001. Nothing was cloned before the lease. The lease pack is synthesized: see "Not covered" |
| podman stop drains, saves and exits 0 inside the deadline | **PASS** ×4: exit 0, `podman stop` 627–652 ms, bridge drain 0.3–0.4 s (no agents), a new generation saved every time |
| claude home has onboarding and trust after every boot (plan 3.3, now in box's home) | Checked by `local-tests.sh` on every start, from round 1 on. Results are in the section below |
| blob size recorded | **PASS**. PUT bytes in order: 4829 (first-boot pin), 5828, 5792 (unlock saves), 20793, 20793, then 22781 per drain and unlock. The steady state is **22.8 KB** (C0: 1.6 MB). The largest file is `provider_catalog.json` (14.9 KB), the hub catalog cache |

Raw numbers are in `.run/results.json` (gitignored).

## Stop conditions

- **Kernel user keyring: available, with two runtime settings.**
  - Podman's default seccomp profile refuses `add_key` (ENOSYS). The harness adds `add_key` to the default profile (`.run/seccomp-keyring.json`).
  - With SELinux, each container gets its own MCS label. The per-uid user keyring outlives the container, so every container after the first one that touched `_uid.1000` gets ENOKEY on `@u` (root, heimdall and box alike, rootless and rootful). The harness runs with `--security-opt label=disable`. After that, uid 1000 stores and reads the keyring and the first pin succeeds.
  - Cloudflare's runtime was not tested (no deploy). C0 saw the keyring work there.
- **The uid helper changes uid: yes.** PID 1 is `remote-entry` (root), the helper is root, the bridge runs as heimdall, and ham-pty-host runs as box (`ps` in the container). `uid-tests.sh` passes 20/20.

## C3.5 integration items

- **Provider home (C3.3):** fixed. It used to write the bridge's `/home/heimdall/.claude.json`.
  - The helper now runs `ham-bridge claude-home` **as box** (op `claude_home`) to write `/home/box/.claude.json`. Trust roots are limited to box's home and the agents directory.
  - Agent spawns get `HOME=/home/box` and `USER`/`LOGNAME=box` (`remote_uid_agent_env_pair` in `bridge_pty_host_env_pairs`, used by the PTY, ACP and probe paths).
- **Real Claude CLI checks:**
  - Trusting `/home/box` also covers its subdirectories. In `~/.heimdall/worktrees/app/task_x`, Claude went straight to the main screen with no trust dialog. An untrusted directory (`/tmp/untrusted`) does show "Quick safety check".
  - An `ANTHROPIC_API_KEY` in the environment makes interactive Claude ask "Detected a custom API key in your environment". The C3.3 API-key variant will therefore stall PTY agents until that key's last 20 characters are in `customApiKeyResponses.approved`. Writing them would put part of the key on disk, so this is **open for a decision**. The OAuth token variant has no prompt.
- **ACP adapter at build time (C0 change 6):** done. It is installed with the bridge's own npm command and checked against the pinned integrity, under `/opt/heimdall/acp-runtimes` (heimdall:box 2750). In uid-separated mode `acp_adapter_root` uses that path, because box cannot read the bridge's 0700 data directory. A real ACP launch was not exercised: no Claude credential.
- **keyutils:** in the image (`keyctl`).
- **ham-ctl shim and run directories:** the shim is 0750 heimdall:box, so box can run it. Run directories stay box read-only (`/run/heimdall/agents` 2750). This is deliberate: a box-writable directory that the bridge writes into would invite symlink attacks. Agents write in their worktrees and in HOME.
- **Fixed, found in the container:** on the first boot, the enrol-only runtime's ham-pty-host (running as heimdall) outlived the re-exec as an orphan. `bridge_remote_reexec` now stops it first. Its process-handle descriptor could be fd 3, which an earlier attempt closed together with the boot pipe.
- **Still listed in the `remote_uid_layout.odin` header, not changed:**
  - language servers and the shared browser run as heimdall;
  - `/proc/<pid>/environ` lookup across uids;
  - UI VCS push/pull refused;
  - liveness reap and force reset signal box's pids directly (`EPERM` across uids).

  New item of the same kind:
  - `bridge fs sandbox root: /home/heimdall` (the UI file browser root is the bridge's home, not box's).
- **Fixed in C3.5b: provider CLIs never run as the bridge under uid separation.**
  - **Probes** (`--version`, `plugin list --json`) run as box through the uid helper (op `provider_cli`: a root-owned CLI, box's fixed env, at most 30 s). The verified real path is executed, while argv[0] stays the invoked name. They therefore read and write box's provider config, which is the one the agents use. A provider profile's own env, such as a config dir, is not carried.
  - **Model discovery** (`provider_models_discover`) runs no probe and reports `unsupported`; the hub keeps the catalogue's models. `local-tests.sh` refreshes models once and then checks that `/home/heimdall/.claude.json` was still not written.
  - **Extension install and uninstall** are refused with a clear message (`unsupported_on_cloud_bridge`); no step runs.
  - The `node`/`npm --version` checks still run as the bridge; they write nothing.
## For E8 (before a deployed image)

- **amd64 image.** Emulated amd64 containers run (`--platform linux/amd64`), but the bundle needs an amd64 builder with Odin and the native libraries.
- **Pinning.** Pin the base image by digest (`node:22-alpine` is a floating tag) and the apk packages. Claude Code is pinned by version only.
- **A real hub lease in the container.** The clone test's lease is synthesized (below).
- **Cloudflare's runtime.** Its seccomp and kernel-keyring behaviour, where `add_key` must be allowed.
- **The keyring after a stop.** Does the unlocked keyring stay in the per-uid kernel keyring after a stop on a shared-kernel runtime? Under podman it outlives the container.
- **File descriptor limit.** The first-boot re-exec hands the boot values on a fresh descriptor at 1000 or above. That needs a soft RLIMIT_NOFILE above 1000; the bridge raises a lower soft limit toward the hard limit. If the hard limit is 1000 or less, it falls back to a fresh descriptor from 64 and logs the cause. Record the Cloudflare container's nofile limits.

## Not covered

- **The lease is synthesized.** A real hub lease needs:
  - a project with a repo, a chain and a task assigned to an agent;
  - an agent instance running on the remote bridge, which in turn needs a Claude credential.

  The test instead calls `bridge_taskv2_ensure_pack_worktree` on the lease pack shape (after `delivery_fill_pack_json`), in the image, with the production layout and uids. That is the proc the bridge runs for a lease pack.
- **Local origin instead of GitHub.** The origin is a local `file://` repository. Only the test binary accepts it, through the test-only seam `remote_git_local_urls_ok`. No build define or setting turns that seam on in a shipped bridge, and the image's bridge refuses anything but GitHub. The token mint is C12.3's and is tested there.

<!-- local-tests.sh: begin -->
## Latest automated run (written by local-tests.sh)

- When: 2026-12-23T16:46:32Z
- Image bundle: `source=a06e1283b3ab671e1935d5d7918aa9510de9fd21`
- Passed 13, failed 0

```
PASS: podman stop drains, saves and exits 0 inside the deadline (enrolled start)
PASS: stop/start unlocks with no device online (start 1: 594 ms to hello, hub online/unlocked)
PASS: claude home has onboarding and trust after every boot (start 1: /home/box/.claude.json uid 1001; no /home/heimdall/.claude.json)
PASS: podman stop drains, saves and exits 0 inside the deadline (start 1: 371 ms, drained in 0.2 s)
PASS: stop/start unlocks with no device online (start 2: 605 ms to hello, hub online/unlocked)
PASS: claude home has onboarding and trust after every boot (start 2: /home/box/.claude.json uid 1001; no /home/heimdall/.claude.json)
PASS: podman stop drains, saves and exits 0 inside the deadline (start 2: 565 ms, drained in 0.4 s)
PASS: stop/start unlocks with no device online (start 3: 584 ms to hello, hub online/unlocked)
PASS: claude home has onboarding and trust after every boot (start 3: /home/box/.claude.json uid 1001; no /home/heimdall/.claude.json)
PASS: podman stop drains, saves and exits 0 inside the deadline (start 3: 323 ms, drained in 0.2 s)
PASS: cold boot to hello in a local container: 594 605 584 ms (enrolment start incl. approval: 7177 ms)
PASS: clone a test repo on the first lease (clone on first lease: 0.10 s)
PASS: blob size recorded: PUT bytes in order: 4829 5828 5792 5792 22781 22781 23124 23124 23124 23124 23124
```
<!-- local-tests.sh: end -->
