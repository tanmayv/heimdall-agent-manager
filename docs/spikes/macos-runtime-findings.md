# MR0 spike: macOS VM-side launch path

Task MR0 of the approved macOS runtime plan (Mac bridge manages boxes in the Podman VM). Run on 2026-12-19.

- **Host:** Mac mini, macOS 27.2, arm64. Podman 6.2.1, `podman-machine-default` (libkrun, 4 CPU / 4096 MiB, rootless).
- **VM:** Fedora CoreOS 45.20261030.3.1, aarch64, SELinux **Enforcing**. The VM is at 192.168.127.2; gvproxy is the gateway.
- **Image:** `localhost/ham-sandbox@sha256:5784c438da98de6eb7de3352e48548da308dc7d6ccafb9d2057aa191a4cad993` (local tag `m15r1`: 0.5.161, Claude Code 2.1.352). Every check below uses the **digest** form. MR2 rebuilds the image from `feat`.
- **Scripts:** `scripts/sandbox/macos-spike/`. `evidence.sh` re-runs checks 0–6a. `cold.sh` gives the 6b timings.
- **Full raw transcript:** `docs/spikes/macos-runtime-evidence.txt`, since removed from the tree (`git show 0b3302289:docs/spikes/macos-runtime-evidence.txt`). The excerpts below are copied from it, with paths shortened.

## Result: GO for MR1–MR3, with these design rules for MR2

| # | Check | Result |
|---|---|---|
| 1 | PTY, window size and stop into the VM | **PASS with plain `ssh -tt`**. **FAIL with `podman machine ssh`**. |
| 2 | VM process → Mac `127.0.0.1` TCP listener | **PASS** via `192.168.127.254` |
| 3 | Connected TCP fd → hardened `--network none` box as fd 3, SELinux enforcing | **PASS** |
| 4 | `$HOME` paths mounted into a box | **PASS**. `:Z` is a no-op on virtiofs. |
| 5 | Linux `ham-ctl` taken from the image **by digest** | **PASS** |
| 6 | Latency | warm p50 198 ms / p95 232 ms. **Cold** (VM stopped → first box done): 8.4–9.0 s. |

**Design rules for MR2:**
1. **Use plain `ssh -tt` into the VM, never `podman machine ssh`.** Read the port, user and identity from `podman machine inspect`.
2. **Pin the VM's host key.** `sshvm.sh` uses `StrictHostKeyChecking=no` and `UserKnownHostsFile=/dev/null`, which is fine for a spike only. The launch path carries a per-launch secret over this ssh connection to `127.0.0.1:<port>`, so MR2 must pin the VM host key (read once from the VM, stored in a bridge-owned `known_hosts`) and must not copy these options.
3. **Any signal to the local ssh client ends the whole box session** (check 1: TERM, KILL and INT all do). `ham-pty-host` escalates to SIGKILL and can `killpg` (`tools/pty_host/src/daemon.rs:748,841`). So **a user interrupt must reach the box as PTY bytes (`^C`), never as a signal to the launcher process.** Stop stays the bridge's own `podman stop` and reap.
4. **The bridge owns the VM lifetime from a long-lived process,** never a short-lived command. A VM started inside `ham-ctl shell run` stopped when the run ended.
5. **Restart rule:** after a stop, **wait until the old `gvproxy`/`krunkit` processes have exited** before starting again. A start issued while they were still exiting failed and rolled back, yet `podman machine inspect` still said `running` while ssh was refused (6b). Health means a successful ssh, not the inspect state.
6. **Launch timeout:** budget about **10 s** for a cold VM plus the first box (measured 8.4–9.0 s), and about 0.3 s for a warm launch.

## 1. PTY, window size and stop

`ptytest.py` runs the command under a PTY as `ham-pty-host` does, sets the window size to 40×132 (`TIOCSWINSZ`), sends one signal to the local client, then reports any remote leftover and the container state.

**`podman machine ssh`: FAIL** (no PTY, and the remote process is orphaned):
```console
$ python3 ptytest.py --signal TERM -- podman machine ssh -- 'tty; stty size; exec sleep 301'
WINSIZE SET: 40 132
OUTPUT: not a tty
stty: 'standard input': Inappropriate ioctl for device
SIGNAL: SIGTERM child status: (42334, 15)
REMOTE (pgrep -af 'sleep 30'): 6469 sleep 301
```

**`sshvm.sh` (`ssh -tt`) with a hardened box without `--rm`: PASS** for TERM, KILL and INT. The window size reaches the box:
```console
$ python3 ptytest.py --signal TERM --container mr0-TERM --remote-grep 'sleep 302' -- sshvm.sh 'podman run -it --name mr0-TERM --network none --read-only --cap-drop=all --security-opt no-new-privileges --userns=keep-id --pids-limit 256 --memory 512m localhost/ham-sandbox@sha256:5784c438… sh -c "tty; stty size; exec sleep 302"'
WINSIZE SET: 40 132
OUTPUT: /dev/pts/0
40 132
SIGNAL: SIGTERM child status: (42652, 65280)
REMOTE (pgrep -af 'sleep 302'): 6681 bash -c pgrep -af 'sleep 302' || echo none
CONTAINER mr0-TERM after 1.3s: Exited (129) 2 seconds ago
```
| Signal to local ssh | child status | remote `sleep 302` | container after ~1.4 s |
|---|---|---|---|
| SIGTERM | `(…, 65280)` | none | `Exited (129)` |
| SIGKILL | `(…, 9)` | none | `Exited (129)` |
| SIGINT | `(…, 65280)` | none | `Exited (129)` |

The only `pgrep` match is the `pgrep` itself. Exit 129 = SIGHUP via the closed PTY. Without `--rm` the container stays for the bridge's reap, as on Linux (M1.2).

## 2. VM → Mac loopback
```console
$ python3 listen.py 127.0.0.1 47140 &        # on the Mac
$ sshvm.sh 'getent hosts host.containers.internal gateway.containers.internal; for h in 192.168.127.254 192.168.127.1; do timeout 3 bash -c "exec 3<>/dev/tcp/$h/47140; echo ping-from-vm >&3; cat <&3" && echo " <- via $h" || echo "refused/failed via $h"; done'
192.168.127.254 host.containers.internal
192.168.127.1   gateway.containers.internal
pong:ping-from-vm
 <- via 192.168.127.254
refused/failed via 192.168.127.1
listener log: accepted from ('127.0.0.1', 61684)
```
**On the Mac, the VM connection arrives from `127.0.0.1`.** The bridge can't tell it from any local process, or from a container on a VM network (S1 2C). That makes MR1's per-launch, one-shot, mutually authenticated handshake **required**.

## 3. TCP fd into a hardened box
```console
$ python3 listen.py 127.0.0.1 47141 &        # on the Mac
$ sshvm.sh 'exec 3<>/dev/tcp/192.168.127.254/47141 && podman run --rm --preserve-fds 1 --network none --read-only --cap-drop=all --security-opt no-new-privileges --userns=keep-id --pids-limit 256 --memory 512m localhost/ham-sandbox@sha256:5784c438… sh -c "ls /sys/class/net; echo ping-via-tcp-fd >&3; head -c 40 <&3; echo; cat /proc/self/attr/current; echo"; echo exit=$?'
lo
pong:ping-via-tcp-fd
system_u:system_r:container_t:s0:c143,c593
exit=0
listener log: accepted from ('127.0.0.1', 61693)
```
`--dns none` together with `--network none` is rejected by Podman (`conflicting options`). The launcher already uses `--network none` alone.

## 4. Mounts
```console
$ podman machine ssh -- 'findmnt -no SOURCE,FSTYPE,OPTIONS /Users; getsebool virt_use_nfs'
a2a0ee2c717462feb1de2f5afd59de5fd2d8 virtiofs rw,relatime,context=system_u:object_r:nfs_t:s0
virt_use_nfs --> on
$ podman run --rm <hardened> -v $HOME/.cache/macos-spike/mnt/ro:/agent/run:ro   <image> cat /agent/run/f.txt   → hello
$ podman run --rm <hardened> -v $HOME/.cache/macos-spike/mnt/ro:/agent/run:ro,Z <image> cat /agent/run/f.txt   → hello
$ podman run --rm <hardened> -v $HOME/.cache/macos-spike/mnt/ro:/agent/run:ro,z <image> cat /agent/run/f.txt   → hello
$ podman run --rm <hardened> -v $HOME/.cache/macos-spike/mnt/out:/out:rw <image> sh -c 'echo rw > /out/w-rw.txt && echo wrote'  → wrote
$ podman run --rm <hardened> -v $HOME/.cache/macos-spike/mnt/out:/out:Z  <image> sh -c 'echo Z > /out/w-Z.txt && echo wrote'    → wrote
$ ls -l $HOME/.cache/macos-spike/mnt/out
-rw-r--r--@ 1 <user>  staff  2 Dec 19 11:01 w-Z.txt
-rw-r--r--@ 1 <user>  staff  3 Dec 19 11:01 w-rw.txt
```
- A relabel can't change a `context=` mount, so `:Z` has no effect. Access works because `virt_use_nfs` is on in CoreOS.
- **Security note for MR3:**
  - The VM sees the whole shared `/Users` (and `/private`).
  - A box sees only its mounts, but a box that escapes to the VM reaches the user's whole home directory, written as the user.
- `/tmp` is not shared (S1). Run dir, `/out` and alternates stay under `$HOME`.

## 5. `ham-ctl` from the image, by digest
```console
$ sshvm.sh 'set -e; mkdir -p ~/.local/share/heimdall-sandbox/bin; c=$(podman create localhost/ham-sandbox@sha256:5784c438da98de6eb7de3352e48548da308dc7d6ccafb9d2057aa191a4cad993); podman cp $c:/usr/local/bin/ham-ctl ~/.local/share/heimdall-sandbox/bin/ham-ctl; podman rm $c >/dev/null; sha256sum …/ham-ctl; file …/ham-ctl; …/ham-ctl sandbox --help 2>&1 | head -1'
84449142afc5025d3ba30a29318ae04d5f60f4d48b3375ceb2dd287bf6e12f4a  /var/home/core/.local/share/heimdall-sandbox/bin/ham-ctl
…/ham-ctl: ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV), statically linked, …
usage: ham-ctl sandbox forward [--fd N] … | ham-ctl sandbox launch … | ham-ctl sandbox reap …
```
MR2 keys the extracted helper on the image digest, records its sha256 and re-extracts when the digest changes.

## 6. Latency
**6a. Warm** (VM running, image cached; `lat.py 20`, nearest-rank percentiles):
```console
ssh -tt round trip: n=20 p50=121ms p95=135ms max=136ms
ssh + tcp dial + hardened box + fd round trip: n=20 p50=198ms p95=232ms max=260ms
```
Compared with S1 (hardened box start to exit, p50 ≈ 108 ms), the macOS path adds about 90 ms per launch, mostly the ssh handshake.

**6b. Cold** (`cold.sh`): remove the launchd job and stop the VM, wait for `gvproxy`/`krunkit` to exit, `launchctl submit` the supervisor, poll `sshvm.sh true`, then run one hardened box.

| Run | stop → helpers gone | submit → first ssh | first box after boot | **submit → first box done** |
|---|---|---|---|---|
| 1 | 23 ms | 8282 ms | 247 ms | **8529 ms** |
| 2 | 26 ms | 8149 ms | 238 ms | **8387 ms** |
| 3 | 24 ms | 8742 ms | 250 ms | **8992 ms** |

**Restart race (the reason for rule 5):**
- The first version of `cold.sh` didn't wait for the helpers. Its second run issued `podman machine start` while the previous gvproxy was still exiting.
- The VM log then showed `unable to clean up gvproxy: process has not ended (PID 43396)` and `Machine command rollback completed`.
- After that, `podman machine inspect` reported `running` while ssh to port 55552 was refused, and the script polled forever.
- Recovering needed the stuck `podman machine start`/`stop` processes killed by hand.

## The launchd job left on the Mac mini
The VM currently runs under the spike job `ai.heimdall.spike.podman-vm` (`vm-supervise.sh`, from `launchctl submit`, so not persistent across logout). Check it with `launchctl list | grep ai.heimdall.spike`. Remove it with `launchctl remove ai.heimdall.spike.podman-vm`; then `podman machine stop` stops the VM. MR2 replaces it with the bridge's own supervision.

## Not covered here (MR1–MR3)
- The HMAC handshake itself (MR1).
- A real Claude session through the transport, bundle ingest and the browser card (MR2, M1.8a).
- How many 4 GB boxes fit in the 4 GiB VM: today, **one**. The VM size is a user decision before the demo (asked).
