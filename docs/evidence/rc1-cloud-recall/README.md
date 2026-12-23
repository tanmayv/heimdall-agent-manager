# RC1: recall on the cloud bridge, measured (P-cloud4 §5)

Date: 2026-12-23. Requirements: REQ-CLD-16, REQ-CLD-17. Evidence only; no product code changed.

## Result

| Question | Answer |
|---|---|
| Does the recall feed refresh after the standing-wrap boot unlock? | **Yes.** No device was online. |
| 5k rebuild time on ½ vCPU | **4.3 s** for decode, open and index (bench at 1k, 5k and 20k). **14–16 s** end to end from container start against the local debug hub (live runs at 2,821 and 5,000 documents; no live 1k run). |
| 5k index RAM | **+25 MiB** in the bench. **+27 MiB** in the live bridge (16.9 → 43.9 MiB RSS). |
| `box` on `bridge.sock` (R-gap-3, REQ-CLD-17) | **Unverified.** The socket admits `box` (`srw-rw---- heimdall:box`), and a process that is not an agent is refused by design. `agent.recall` from a live `box` agent was not run: no agent can launch here without a Claude login. **Owner: C10** (plan §7 step 3). |
| BGE small on ½ vCPU | **21 items/s** for short rows. **14 docs/s** for 256 sealed task titles. A warm sealed cache restores 256 vectors in 13 ms. |
| Cold `MEMORY.md` | **Manifest order, unranked** (focused test, §6). With a cold index the selection is not current, so `bridge_bootstrap_order_recall_memory` returns before ranking (`src/bridge/bootstrap_memory.odin:170-171`, via `prompt_recall_current` at `prompt_recall.odin:185-191`, status `.Cold` at `recall_delivery.odin:184`). `TASK.md` gets the "Prior work not loaded (index warming up)" line instead (`prompt_recall.odin:303`, `:330-338`). |
| **B** | **20 s, provisional; re-measured in C10.** The rule passes on the bench figure: the 5k rebuild (4.3 s) is under 15 s and RAM (+25 MiB) is under 512 MiB. The live time from connected to index ready (14–16 s, arm64, debug hub) sits at the rule's 15 s threshold. |

## Setup

- **Image.** `localhost/heimdall-remote-bridge:rc1` (`c2a55a593a75`), built from this branch with `C35_IMAGE=localhost/heimdall-remote-bridge:rc1 scripts/remote-bridge/local-run.sh build`. `BUNDLE` reads `source=310e47b04231ee3ad1a460592c8cb25e42445bbf`.
- **Machine.** The podman machine is libkrun arm64 with 4 CPUs and 8 GiB, on an Apple-silicon Mac. Every "½ vCPU" figure ran under `podman run --cpus 0.5 --memory 4g` (the `standard-1` shape). Cloudflare `standard-1` is amd64, so its per-core speed will differ. Re-check on `standard-1` in C10.
- **Hub.** A local test hub (`local-run.sh up`, hub `c35`) with debug-built `ham-hub` and `ham-dev-proxy` (`odin build`, no `-o:speed`). It has no production data.
- **Corpus.** 5,000 sealed task documents, sealed by the seed approver's keyring the way the browser seals them (`seed-recall.mjs`). Each has a 6-word title and a description of about 200 words: 2 KiB sealed per document, 10 MiB in total. There are 2,821 in one chain and the rest in a second chain.

## 1. Rebuild time and index RAM (bench, `recall_wake_bench_test.odin`)

The bench is `src/bridge/recall_wake_bench_test.odin`. It is opt-in with `-define:HEIMDALL_RECALL_WAKE_BENCH=<docs>` and runs on Linux only. It runs the wake path, `bridge_recall_feed_decode` followed by `recall_feed_apply_page`, over JSON feed pages of 500 sealed task documents. Each field is opened with the keyring and indexed in FTS5. It is built in `localhost/ham-linuxtest:1` with `-keep-executable`, which also runs it unconstrained. The kept binary then runs under the cloud limits (`wake-bench.sh`):

```
$ bash docs/evidence/rc1-cloud-recall/wake-bench.sh $PWD 1000 5000 20000
unconstrained: 1000 docs (2.0 MiB sealed), 2 pages: rebuild 388ms, RSS +13.9 MiB, query p50 1.2ms p95 1.3ms
== 1000 docs, --cpus 0.5 --memory 4g
RC1 wake rebuild: 1000 sealed task docs (2.0 MiB sealed), 2 pages: rebuild 810.868417ms, RSS +13.9 MiB (21.3 -> 35.3 MiB), query p50 1.35625ms p95 14.708458ms
unconstrained: 5000 docs (10.0 MiB sealed), 10 pages: rebuild 2.03s, RSS +24.9 MiB, query p50 4.4ms p95 4.9ms
== 5000 docs, --cpus 0.5 --memory 4g
RC1 wake rebuild: 5000 sealed task docs (10.0 MiB sealed), 10 pages: rebuild 4.336068294s, RSS +24.9 MiB (78.8 -> 103.6 MiB), query p50 4.323209ms p95 56.001625ms
unconstrained: 20000 docs (39.9 MiB sealed), 40 pages: rebuild 7.73s, RSS +66.7 MiB, query p50 15.0ms p95 15.5ms
== 20000 docs, --cpus 0.5 --memory 4g
RC1 wake rebuild: 20000 sealed task docs (39.9 MiB sealed), 40 pages: rebuild 16.406871132s, RSS +66.7 MiB (294.0 -> 360.7 MiB), query p50 18.168292ms p95 96.396542ms
```

The RSS before each build includes the sealed pages the bench holds in memory, so the growth (`+`) is the index.

## 2. End to end: wake, standing-wrap unlock, feed refresh (live harness)

`local-run.sh up`, then `enrol` (the enrolment hello took 7.1 s, including the approval), then seeding. Each wake uses `wake-probe.sh`. It runs `local-run.sh stop` and `start` with `--cpus 0.5 --memory 4g` added to `pm run`; the copy in `.run/local-run-limited.sh` was made with `sed`. It then samples the bridge process (pid 3, uid `heimdall`) from `/proc`. The columns are utime and stime in ticks of 10 ms, then VmRSS.

5,000 documents, run 1 (`wake-5000-run1.log`); run 2 is the same within 1 s:

```
hello_ms=806
t=1s 4 3 VmRSS:   16872 kB
t=3s 43 11 VmRSS:   23496 kB
...
t=14s 251 53 VmRSS:   43400 kB
t=16s 254 59 VmRSS:   43916 kB     <- refresh done: CPU and RSS flat from here
t=18s 254 61 VmRSS:   43916 kB
```

2,821 documents (`wake-2821.log`): hello after 544 ms, and the refresh was done by about 9 s.

The container log for the same start reads `bridge remote mode: vault unlocked from the standing wrap`, then `bridge hub runtime ready`. No device was online and no delivery was made. The CPU and RSS growth after the hello is the feed being decoded, opened and indexed.

**Reading:**

- The refresh starts at boot. `main.odin:365` unlocks from the standing wrap before `bridge_task_chain_search_start()` at `main.odin:369`, and the worker's first pass runs at once with the keyring admitted (`unseal_protocol.odin:886-887`).
- The bridge spent 3.1 s of CPU on 5k documents (2.5 s user, 0.6 s system). At ½ vCPU that is about 6 s of wall time.
- **Inference, not a measurement:** the remaining ~9 s of the ~15 s is most likely waiting on ten feed pages from the debug local hub. The evidence is that the bridge used 3.1 s of CPU over ~15 s of wall time, so it was not CPU-bound. Per-page timing was not measured, and neither was a release hub.

## 3. `box` and `bridge.sock`

```
$ podman exec c35-bridge ls -la /run/heimdall/agents/
srw-rw----    1 heimdall box              0 Dec 23 15:14 bridge.sock
$ podman exec -u box -e HEIMDALL_BRIDGE_ENDPOINT=unix:///run/heimdall/agents/bridge.sock c35-bridge ham-ctl recall "rc1seed3" --limit 3
{"v":1,"id":"ham-ctl-agent","ok":false,"error":{"code":"unauthenticated","message":"caller is not a current Heimdall agent (not in a live agent's process tree, or the local agent token is invalid or rotated)"}}
```

`box` connects, so the plan's R-gap-3 ("box refused on bridge.sock") does not hold at the socket. The refusal comes from caller authentication (`src/bridge/wrapper_endpoint.odin:363-364`), which is correct for a process that is not an agent.

## 4. BGE small throughput (`recall_benchmark_test.odin`, worker built off-image)

The image ships no `ham-embedding`. The worker was built with `scripts/build-bridge-embedding.sh` (llama.cpp b6620, `HEIMDALL_EMBEDDING_NATIVE=OFF`) in `alpine:3.22` on linux/arm64. The weights are the BGE small GGUF (`363a0a48…`, 25 MB) from an existing local bridge profile. `bge-bench.sh` builds the two opt-in tests with `HEIMDALL_RECALL_BENCH_MODEL_DIR=/emb` and `TIER=small`:

```
== unconstrained (4 cpu)
Sealed cache, 256 small-tier documents: no cache 4.075632586s, cold fill 4.250478086s, warm 22.632667ms, saved 4.052999919s (180.1x)
Bridge small: 10000 rows in 133.29s (75.0 items/s)
== --cpus 0.5 --memory 4g
Sealed cache, 256 small-tier documents: no cache 18.131607342s, cold fill 18.912359384s, warm 12.929541ms, saved 18.118677801s (1402.3x)
Bridge small: 10000 rows in 474.51s (21.1 items/s)
```

The rows are short: one sentence. The 200-word seeded descriptions have about 20× the tokens, so expect fewer than 21 docs/s on real content. 5k documents at 21/s is about 4 minutes, and well over that for long documents. **Re-embedding on every wake is not viable.** RC4 must restore from the sealed cache (13 ms for 256 vectors).

## 5. Gaps and failures for RC1b

No measured path failed. These are the gaps and risks to carry forward:

1. **R-gap-3 is unverified: `agent.recall` was not run from a live `box` agent.**
   - Launching any agent on the test cloud bridge fails with `503 provider_unavailable`, cause `claude_auth_required`. Claude is the only provider installed in the image.
   - Putting the owner's Claude login into a test container is outside the RC1 scope.
   - **Owner: C10** (plan §7 step 3, on `standard-1` with a login). C10 runs `ham-ctl recall` from the live agent and checks that it returns the seeded task.
   - The identity path a live run must pass is the process-tree match in `caller_identity.odin:157-176` and `caller_identity_linux.odin:12-17`.
2. **The first refresh has no fast retry.**
   - If the worker's first pass at boot fails to fetch (hub not reachable yet), the next pass is 30 s later. See `TASK_CHAIN_SEARCH_REFRESH_SECONDS` at `src/bridge/task_chain_search_refresh.odin:12` and the worker loop at `:276-281`.
   - That alone would exceed B = 20 s. RC1b or RC2: on a remote bridge, retry sooner until the first full refresh succeeds. Alternatively, kick `bridge_task_chain_search_refresh_async()` on the hello, as the delivery path already does (`hub_runtime_client.odin:1851`).
3. **End-to-end headroom is about 5 s against the debug hub** (about 15 s against B = 20 s).
   - RC2 should log the time the index becomes ready after the hello.
   - C10 should re-measure on `standard-1` against the test hub.
   - If that measures over 20 s, use the rule's fallback: warm the index before connected, and set B = 45 s.

## 6. Cold `MEMORY.md` ordering (focused test)

The existing test `prompt_recall_unavailable_preserves_all_original_sections` (`src/bridge/prompt_recall_test.odin:263`) covers this.

- It renders `MEMORY.md` with recall from a cold index (no rows, so `recall_ready` is false).
- It asserts the output is byte-identical to the unranked render: the manifest order "Unrelated newest" before "Relevant older".
- It asserts `TASK.md` gets the "Prior work not loaded (index warming up)" line.

`prompt_recall_ranked_memory_preserves_exact_fit_overflow_lookup` (`:132`) is the warm counterpart: the pertinent older memory is ranked first.

```
$ N=$HOME/heimdall-agent-manager/native-libs/lib
$ odin test src/bridge -collection:odin_test=src \
    -define:ODIN_TEST_NAMES=main.prompt_recall_unavailable_preserves_all_original_sections,main.prompt_recall_ranked_memory_preserves_exact_fit_overflow_lookup \
    -extra-linker-flags:"-L$N $N/libham_nats.a $N/libnats_static.a $N/libssl.a $N/libcrypto.a $N/libcurl.a $N/libz.a -framework SystemConfiguration -framework CoreFoundation"
Finished 2 tests in 101.599ms. All tests were successful.
```

This is the behaviour RC2 relies on beyond B: an unranked `MEMORY.md` and the not-loaded line, never stale ranking.

## 7. Cost per user (replaces the plan §8 estimate)

The prices are from `art_18f342ae647927db`: CPU $0.000020 per vCPU-s (active) and memory $0.0000025 per GiB-s. While running, `standard-1` (½ vCPU, 4 GiB) costs $0.00002 per second of extra work. Assume 5,000 documents and 10 wakes a day (300 a month).

| Work per wake | Time at ½ vCPU | Per wake | Per user per month |
|---|---|---|---|
| Lexical rebuild (measured, bench) | 4.3 s | $0.00009 | **about $0.03** |
| BGE re-embed of everything (measured short-row rate, 21/s) | 238 s | $0.0048 | **about $1.40** (a lower bound) |
| BGE re-embed of long documents (estimate, 5/s) | about 1,000 s | $0.02 | about $6 |
| Sealed vector cache, embed only new documents (50 a day) | about 0.3 s restore + 2.4 s/day | ~$0 | **under $0.01**, plus about 8 MB of sealed DO storage |

Vector recall with a persisted sealed cache costs under a cent per user per month. Re-embedding on every wake costs $1.40 to $6 and leaves semantic recall unavailable for minutes after each wake. The plan's §8 range ($0.60 to $1.20) was low because its 25 docs/s assumed short documents.

## Reproduce

Run from the checkout root. The `.run` copies of the scripts are in `scripts/remote-bridge/.run/`, which is gitignored. Copy `seed-recall.mjs` there; its imports are relative to that directory.

```bash
# hub binaries into scripts/remote-bridge/.run/bin (odin build src/hub and src/dev_proxy, static native libs)
C35_IMAGE=localhost/heimdall-remote-bridge:rc1 scripts/remote-bridge/local-run.sh build
C35_IMAGE=localhost/heimdall-remote-bridge:rc1 scripts/remote-bridge/local-run.sh up     # in its own session, not under ham-ctl shell run
C35_IMAGE=localhost/heimdall-remote-bridge:rc1 scripts/remote-bridge/local-run.sh enrol
HEIMDALL_LOCAL_UI_ORIGIN=http://127.0.0.1:15173 node --import ./tests/helpers/vaultEndpointHarness.ts \
  scripts/remote-bridge/.run/seed-recall.mjs --api http://127.0.0.1:18380 \
  --key scripts/remote-bridge/.run/local-state/hubs/c35/approver/device.json --n 5000 --conc 8
sed 's/pm run -d --name "$CTR"/pm run -d --cpus 0.5 --memory 4g --name "$CTR"/' scripts/remote-bridge/local-run.sh > scripts/remote-bridge/.run/local-run-limited.sh   # then set here= to scripts/remote-bridge
bash scripts/remote-bridge/.run/wake-probe.sh
bash docs/evidence/rc1-cloud-recall/wake-bench.sh $PWD 1000 5000
bash docs/evidence/rc1-cloud-recall/bge-bench.sh $PWD   # needs scripts/remote-bridge/.run/emb/{ham-embedding,<sha>.gguf}
```

Seeding gotcha: in a single chain, task creation slows from about 11 to about 1 per second by 3,700 tasks, and returns a `409 conflict` under 16-way concurrency. Spread the corpus over chains, or use `--conc 8` (the seeder retries a 409).
