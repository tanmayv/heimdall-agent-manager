# M2: cloud bridge cold start (P-cloud4 §6, C0 change 8)

Date: 2026-12-23. Requirement: REQ-CLD-20 (the cold start is the user's wait). Target: connected and eligible for MCP in under 8 s.

## Result

| | Before (C0, Cloudflare `standard-1`, spike image) | Now (local Cloudflare dev run, ½ vCPU, 4 GiB) |
|---|---|---|
| Bridge boot inside the container | ~15 s idle; 22.7–27.9 s with 1.5 MB of state (`docs/spikes/cloud-c0/README.md:143`) | **0.16–0.17 s** from container start to `bridge hub runtime ready` |
| From `podman run` to hello (`local-run.sh start`) | — | **0.51–0.59 s** |
| Hub view: start → `online/connected`, vault `unlocked` (MCP-eligible) | — | **0.42 s** (3 runs: 420, 420, 418 ms) |
| Image size | — | 1,017 MB → **982 MB** (−35.5 MB; see change) |

- **Inside the box, the target is met by a factor of about 20.** Most of the gap from C0 was already closed by C3:
  - restore before exec;
  - unlock from the standing wrap with no device and no keystore round trip;
  - a provider-home bootstrap with no npm work at boot.
- **Not covered here:** what remains on Cloudflare is the platform's part:
  - Durable Object wake;
  - container placement;
  - the image pull on a node that has not cached it;
  - the Worker → hub network path.

  These were not measured here because measuring them needs a deploy to the Cloudflare account (see "Open").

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

There are three runs before the image change (`m2`) and three after (`m2b`), all at ½ vCPU. The boot phases are identical within noise (hello at 162–196 ms in the container), as expected: the change only removes a duplicate layer.

## Hub-side readiness

`hub-ready-probe.mjs` signs in once as the seed user and stops the container. It then runs `local-run.sh start` with the cloud limits and polls `GET /api/v1/bridges` every 50 ms. That is the hub's own view, which M0's MCP wait (`mcp_bridge_wait`) and the C7b routing use.

```
{"before":"offline/sleeping/false","transitions_ms":{"offline/sleeping/false/unlocked":1,"online/connected/true/unlocked":420},"local_run_hello_ms":"586"}
{"before":"offline/sleeping/false","transitions_ms":{"offline/sleeping/false/unlocked":2,"online/connected/true/unlocked":420},"local_run_hello_ms":"544"}
{"before":"offline/sleeping/false","transitions_ms":{"offline/sleeping/false/unlocked":2,"online/connected/true/unlocked":418},"local_run_hello_ms":"543"}
```

The hub shows the bridge connected and unlocked before `local-run.sh`'s own log poll sees the hello line.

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

## Open: Cloudflare `standard-1`

This was not measured on Cloudflare. A `wrangler` login for the owner's account is present on this Mac, and a dev Worker image (`heimdall-remote-bridge-dev`) was pushed earlier today. But measuring means deploying this branch's image and Worker to that account, and pointing a test hub at it through a tunnel. That is an outward-facing change, so it needs the owner's go-ahead. C10's end-to-end check on `standard-1` covers it otherwise. The platform phases to record there are:

- the Worker's `start` → `container.start()`;
- the container's first log line;
- `bridge hub runtime ready`;
- the hub's `online/connected`.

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
