# MR0 spike: macOS VM-side launch path

Task MR0 of the approved macOS runtime plan (Mac bridge manages boxes in the Podman VM). Run on 2026-12-19.

- **Host:** Mac mini, macOS 27.2, arm64. Podman 6.2.1, `podman-machine-default` (libkrun, 4 CPU / 4 GiB, rootless).
- **VM:** Fedora CoreOS 45.20261030.3.1, aarch64, SELinux **Enforcing**. The VM is at 192.168.127.2; gvproxy is the gateway.
- **Image:** `localhost/ham-sandbox:m15r1` (0.5.161, Claude Code 2.1.352). It's the latest local build; MR2 rebuilds from `feat`.
- **Scripts:** `scripts/sandbox/macos-spike/`.

## Result: GO for MR1–MR3, with two design changes

| # | Check | Result |
|---|---|---|
| 1 | PTY and stop semantics into the VM | **PASS with plain `ssh -tt`**. **FAIL with `podman machine ssh`**. |
| 2 | VM process → Mac `127.0.0.1` TCP listener | **PASS** via `192.168.127.254` (`host.containers.internal`) |
| 3 | Connected TCP fd → hardened `--network none` box as fd 3, SELinux enforcing | **PASS** |
| 4 | `$HOME` paths mounted into a box | **PASS**. `:Z` is a no-op on virtiofs (see below). |
| 5 | Linux `ham-ctl` taken from the pinned image | **PASS** (static aarch64 ELF, runs on CoreOS) |
| 6 | Latency | ssh p50 128 ms; ssh + dial + hardened box + fd round trip **p50 204 ms, p95 236 ms** |

### Design changes for MR2
1. **Use plain `ssh -tt`, not `podman machine ssh`.** Read the port, user and identity from `podman machine inspect --format '{{.SSHConfig.Port}} {{.SSHConfig.RemoteUsername}} {{.SSHConfig.IdentityPath}}'` (`sshvm.sh`).
2. **The bridge must own the VM's lifetime from a long-lived process.** A VM started by `podman machine start` inside a short-lived command (`ham-ctl shell run`) stopped as soon as that command ended, which matches the S1 gotcha. Under a launchd job that stays alive while the VM runs (`vm-supervise.sh`, started with `launchctl submit`), it stays up. MR2: the bridge supervises the start itself, or via a launchd job it owns.

## Details

### 1. PTY and stop
- **`podman machine ssh -- '<cmd>'`:** prints `not a tty` (no PTY for a command, and there is no `-t` flag). After SIGTERM to the local client, the remote `sleep` **kept running**: an orphan.
- **`ssh -tt core@127.0.0.1 -p <port> -i <identity>`**, under a PTY (`ptytest.py`, the same shape as `ham-pty-host`):
  - `tty` = `/dev/pts/1`.
  - SIGTERM to the local `ssh` ends the remote process (SIGHUP through the PTY).
  - `podman run -it --rm … sleep` under it is **gone** after the SIGTERM. Without `--rm` (M1.2), the container stops and stays for the bridge's reap, as on Linux.
- `stty size` read `0 0` only because the test harness sets no window size. ssh forwards the window size and SIGWINCH as usual.

### 2. VM → Mac loopback
- A listener bound to Mac `127.0.0.1` is reachable from the VM host at `192.168.127.254` (`host.containers.internal`), and from containers on the default rootless network (S1 2C). `192.168.127.1` (gateway) refuses.
- **On the Mac, every such connection comes from `127.0.0.1`.** The bridge can't tell a VM connection from any local process, or from any container on a VM network. That confirms MR1's per-launch, one-shot, mutually authenticated handshake as **required**, not optional.

### 3. TCP fd into the box
In the VM: `exec 3<>/dev/tcp/192.168.127.254/<port>`, then `podman run --rm --preserve-fds 1 --network none --read-only --cap-drop=all --security-opt no-new-privileges --userns=keep-id --pids-limit 256 --memory 512m <image> sh -c 'echo ping >&3; head -c 40 <&3'`.
- Result: `pong:ping-via-tcp-fd`, interfaces `lo` only, label `system_u:system_r:container_t:s0:c285,c729`, exit 0.
- `--dns none` conflicts with `--network none` in this Podman. The launcher already uses `--network none` alone.

### 4. Mounts
- `/Users` is virtiofs mounted with `context=system_u:object_r:nfs_t:s0`. `:Z`, `:z` and no option all work, read and write, because `virt_use_nfs` is **on** in CoreOS. A relabel can't change a `context=` mount, so `:Z` has no effect there.
- **Security note for MR3:**
  - The VM itself sees the whole shared `/Users` (and `/private`).
  - A box sees only its mounts, but a box that escapes to the VM has the user's whole home directory.
  - On Linux, an escape gets the bridge user's files. On the Mac, the same holds, through virtiofs.
- `/tmp` is not shared (S1). Run dir, `/out` and alternates must stay under `$HOME`.

### 5. `ham-ctl` from the image
`podman create <image>`, then `podman cp <c>:/usr/local/bin/ham-ctl …`, then `podman rm`, all inside the VM. The binary is a static aarch64 ELF that runs on CoreOS (`sandbox --help` works). MR2 records its sha256 and refreshes it when the image digest changes.

### 6. Latency (image cached, 10 runs, `lat.py`)
| Path | p50 | p95 | max |
|---|---|---|---|
| `ssh -tt` to the VM, `true` | 128 ms | 149 ms | 228 ms |
| ssh + TCP dial to the Mac + hardened box + fd round trip + exit | 204 ms | 236 ms | 255 ms |

Compared with S1 (hardened box start to exit, p50 ≈ 108 ms), the macOS path adds about 100 ms per launch, mostly the ssh handshake.

## Not covered here (MR1–MR3)
- The HMAC handshake itself (MR1).
- A real Claude session through the transport, bundle ingest and the browser card (MR2, M1.8a).
- How many 4 GB boxes fit in the 4 GiB VM: today, **one**. A Mac default limit or a bigger VM is a user call before the demo.
