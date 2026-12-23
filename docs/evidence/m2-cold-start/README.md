# M2: cloud bridge cold start (P-cloud4 §6, C0 change 8)

Date: 2026-12-23. Requirement: REQ-CLD-20 (the cold start is the user's wait). Target: connected and eligible for MCP in under 8 s.

**Verdict (acceptance item 2, "or a recorded reason and the best achieved"):**

- **Met on the local Cloudflare dev run: 0.42 s.**
- **Not shown on `standard-1`.** There, only the platform phase was measured (0.70–0.87 s). The in-container leg on Cloudflare is unmeasured: restore of real state, standing-wrap unlock, hub connect and hello. That leg is where C0 spent ~15 s.
- The reason is under "Cloudflare `standard-1`". The remaining check is C10's, below.

## Result

| | Before (C0, Cloudflare `standard-1`, spike image) | Now (local run at ½ vCPU, 4 GiB; Cloudflare row on `standard-1`) |
|---|---|---|
| Bridge boot inside the container | ~15 s idle; 22.7–27.9 s with 1.5 MB of state (`docs/spikes/cloud-c0/README.md:143`) | **0.16–0.17 s** from container start to `bridge hub runtime ready` |
| From `podman run` to hello (`local-run.sh start`) | — | **0.51–0.59 s** |
| Hub view: start → `online/connected`, `runtime_connected` (see note) | — | **0.42 s** (3 runs: 420, 420, 418 ms) |
| Cloudflare `standard-1`, **platform phase only**: Worker `start` → bridge's first request | C0 container start → `onStart`: p50 0.83 s, p95 6.1 s (18 starts) | 0.70–0.87 s (7 wakes, p50 0.80 s). Too few for a p95, and all on nodes that had cached the image |
| Cloudflare `standard-1`: bridge's first request → hub `online/connected` | C0: ~15 s of bridge startup (`docs/spikes/cloud-c0/README.md:61`) | **not measured** (no hub reachable from Cloudflare; see below) |
| Image size | — | 1,017 MB → **982 MB** (−35.5 MB; see change) |

- **Inside the box, on the local run, the target is met by a factor of about 20.**
- **Before and after.** C0's ~15 s was never split into phases inside the bridge, so "before" is C0's coarse numbers. That the drop comes from C3's changes is an **inference**, not a per-phase measurement. Those changes are:
  - restore before exec;
  - unlock from the standing wrap with no device and no keystore round trip;
  - a provider-home bootstrap with no npm work at boot.

  The first local measurement after C3 is in `scripts/remote-bridge/RESULTS.md` (C3.5): 618, 645 and 664 ms from `podman run` to `bridge hub runtime ready`. M2's own before and after for the image change are the local-tests runs `local-tests-m2-before.log` (hello 532 and 545 ms) and `local-tests-m2b-after.log`.
- **On Cloudflare `standard-1` (measured 2026-12-23, below), only the platform phase was measured: 0.70–0.87 s** from Worker `start` to the container's first call back, over 7 wakes.
  - C0 already found this phase fast (p50 0.83 s).
  - The leg C0 found slow was not run on Cloudflare: real restore, unlock, hub connect and hello. The local 0.16 s for that leg cannot rule out a Cloudflare-only cause such as egress, DNS or the hub route.
  - **C10 check (owner: C10):** on `standard-1`, an enrolled cloud bridge with real state, from the hub's start request to the hub's view `online/connected` and MCP-eligible (the field `mcp_bridge_eligible` reads in `src/hub/app/mcp_bridge.odin`). Target: under 8 s. Include at least one wake right after a new image push (first pull).

## Per-phase profile (after, ½ vCPU)

`boot-profile.sh` runs `local-run.sh stop` and `start` with `--cpus 0.5 --memory 4g` added to `pm run`, then prints `podman logs -t` relative to the container's `StartedAt`. Run 4 in full (`boot-profile-full.log`):

```
hello_ms_from_run=566
      63 ms  bridge remote mode: restored 13 files (generation 16)        <- remote-entry: state GET, open, restore
      64 ms  bridge credential loaded from the default location …
      67 ms  bridge providers: catalog=7 present=1
      68 ms  bridge local endpoint unix:/run/heimdall/agents/bridge.sock …
      73 ms  bridge remote mode: vault unlocked from the standing wrap  <- split-key unwrap + install, 5 ms
      76 ms  ham-bridge listening 127.0.0.1 49323 …
     129 ms  bridge acp runtime: piped spawn supported (probe Hub_Connect); advertising acp_runtime_v1
     130 ms  bridge sandbox: runtime podman - auto: Linux uses Podman
     158 ms  bridge hub runtime ready                                     <- hello accepted by the hub
```

| Phase | Time |
|---|---|
| podman create + start (host side; Cloudflare's equivalent is the platform start) | ~50 ms create, plus ~350 ms until the host sees the log line |
| Restore: fetch the state blob from the Worker's state endpoint, verify, unpack 13 files | 63–76 ms |
| Standing-wrap unlock | 5–11 ms |
| Endpoint, providers, listener | ~3 ms |
| ACP runtime probe | ~50 ms |
| Hub connect + hello | ~30–90 ms |

Only the after runs (`m2b`, ½ vCPU) are committed with per-phase timings: `boot-profile-after.log` and `boot-profile-full.log`. The three per-phase runs on `m2` before the image change were not kept. The committed before/after comparison is the local-tests pair: `local-tests-m2-before.log` and `local-tests-m2b-after.log`, both 13/13. The change only removes a duplicate layer, so the boot phases are not expected to move.

## Hub-side readiness

`hub-ready-probe.mjs` signs in once as the seed user and stops the container. It then runs `local-run.sh start` with the cloud limits and polls `GET /api/v1/bridges` every 50 ms. That is the hub's own view, which M0's MCP wait (`mcp_bridge_wait`) and the C7b routing use.

```
{"before":"offline/sleeping/false","transitions_ms":{"offline/sleeping/false/unlocked":1,"online/connected/true/unlocked":420},"local_run_hello_ms":"586"}
{"before":"offline/sleeping/false","transitions_ms":{"offline/sleeping/false/unlocked":2,"online/connected/true/unlocked":420},"local_run_hello_ms":"544"}
{"before":"offline/sleeping/false","transitions_ms":{"offline/sleeping/false/unlocked":2,"online/connected/true/unlocked":418},"local_run_hello_ms":"543"}
```

The hub shows the bridge connected before `local-run.sh`'s own log poll sees the hello line.

**Note (review):** the probe's unlock test matches `/unlock/` anywhere in the JSON. The vault already reads `unlocked` while the bridge sleeps (the transition at 1–2 ms, before the container starts). So the 0.42 s is the time to `runtime_connected` with `remote_state` `connected`; the vault part of the stop condition was already true. The C10 check above uses the field MCP eligibility actually reads.

## Change: no duplicate binary layer (`scripts/remote-bridge/Dockerfile`)

The bundle step was a `COPY` followed by `RUN … chmod 0755`. The chmod rewrites the three binaries into a new 35.5 MB layer (`podman history`: `35.5MB COPY`, then `35.5MB RUN`). The mode is now set with `COPY --chmod=0755`. The result is the same files, `-rwxr-xr-x root:root`, in one layer, and 35.5 MB less to pull on every cold node.

The two big layers remain:

- 424 MB: the ACP adapter install;
- 356 MB: Claude Code, `bash` and `git`.

Both are what the box runs. Trimming them (an npm prune, or dropping the ACP adapter's optional dependencies) changes what agents get, so it is out of M2's scope.

## Checks

- `C35_IMAGE=localhost/heimdall-remote-bridge:m2 scripts/remote-bridge/local-tests.sh` (before the change): **passed 13, failed 0**.
- `C35_IMAGE=localhost/heimdall-remote-bridge:m2b scripts/remote-bridge/local-tests.sh` (after): **passed 13, failed 0**. The cold boot to hello took 530, 531 and 536 ms; the enrolment took 7,156 ms including the approval. `RESULTS.md` "Latest automated run" was rewritten by this run.
- `C35_IMAGE=… scripts/remote-bridge/image-tests.sh` on both images: **1 test, successful** (`remote_image_*`: users, git, production layout; clone on the first lease took 0.10 s).
- Unlock security is unchanged: no source change. The standing wrap and split key are as in C3 (`src/bridge/remote_vault.odin`).

## Cloudflare `standard-1`

The owner approved the deploy on 2026-12-23. A separate Worker, `heimdall-rb-m2`, was deployed to the owner's account with `deploy/cloudflare/deploy.sh` and `instance_type: standard-1`, then removed with `teardown.sh`. The account now has no `heimdall-rb-m2` Worker, container application or image.

**Image.** This branch's `Dockerfile` (with `COPY --chmod`) was used. The amd64 binaries came from the E8 dev image `heimdall-remote-bridge-dev:4daa8692f` (`bundle/BUNDLE`: `source=4daa8692f…`), because this Mac has no amd64 builder image. Between `4daa8692f` and this head there are 5 commits in `src/bridge`/`src/shared`, none in boot or restore.

**What was not measured.** The hub leg on Cloudflare. Cloudflare's quick-tunnel service answered 530 for three fresh `trycloudflare.com` hostnames, so no test hub could be reached from the container. The Worker was deployed with an unreachable `HUB_URL`, and no enrolment was done. So each wake measures the platform phases up to the bridge's first request:

- DO wake;
- container placement and start;
- entrypoint;
- the bridge's restore request (`GET /v1/c/<owner>/state`, 404 because it was not enrolled).

The hub connect and hello is ~0.25 s at ½ vCPU in the local profile above (hello at 0.16–0.17 s after start, hub view at 0.42 s). Restoring real state adds 0.2–0.4 s at 7 KB (C0).

**Method.** `cloudflare/cycle.sh` calls the Worker's hub API (`Bearer HUB_KEY`) for each wake:

1. wait for `status` `stopped`;
2. idle for 20 s or 300 s;
3. `POST start`;
4. find the container's state GET in a `wrangler tail --format json` capture;
5. `POST stop`.

`cloudflare/phases.py` reads the same capture and reports the time on the Worker's own clock, from the Worker receiving `start` to receiving the state GET. That avoids clock skew and the client RTT. Account id, subdomain and start ids are redacted in the logs.

| Wake | Idle before | Worker `start` → container state GET (Worker clock) | Client: `start` response |
|---|---|---|---|
| 1 | 20 s | 874 ms | 1,263 ms |
| 2 | 20 s | 827 ms | 1,226 ms |
| 3 | 20 s | 820 ms | 1,320 ms |
| 4 | 20 s | 698 ms | 1,106 ms |
| 5 | 20 s | 735 ms | 1,191 ms |
| 6 | 300 s | 804 ms | 1,553 ms |
| 7 | 300 s | 724 ms | 1,661 ms |

- Range **698–874 ms** (p50 804 ms). Seven wakes give no meaningful p95. A 300 s idle made no difference.
- The client column includes the round trip from this Mac (India) to the Worker, plus the library waiting for the container port.
- Not covered: a node that has never pulled the image. Every wake here could land on a node that had cached it after the push. A first pull of the 982 MB image is the remaining tail risk. C10 should record at least one wake after a new image push.

## Reproduce

```bash
C35_IMAGE=localhost/heimdall-remote-bridge:m2b scripts/remote-bridge/local-run.sh build
C35_IMAGE=localhost/heimdall-remote-bridge:m2b scripts/remote-bridge/local-run.sh up      # own session
C35_IMAGE=localhost/heimdall-remote-bridge:m2b scripts/remote-bridge/local-run.sh enrol
sed 's/pm run -d --name "$CTR"/pm run -d ${M2_LIMITS:-} --name "$CTR"/' scripts/remote-bridge/local-run.sh > scripts/remote-bridge/.run/local-run-m2.sh  # then set here= to scripts/remote-bridge
cp docs/evidence/m2-cold-start/{boot-profile.sh,hub-ready-probe.mjs} scripts/remote-bridge/.run/
M2_LIMITS="--cpus 0.5 --memory 4g" bash scripts/remote-bridge/.run/boot-profile.sh
C35_IMAGE=localhost/heimdall-remote-bridge:m2b node scripts/remote-bridge/.run/hub-ready-probe.mjs
```
