# RC1b: fast retry of the first recall refresh on a cloud bridge

Date: 2026-12-23. Follows from RC1 (`docs/evidence/rc1-cloud-recall/README.md` §5 item 2). Requirement: REQ-CLD-16 (the first launch after a wake waits up to B = 20 s for the index).

## What RC1 found

- The bridge's search worker runs one refresh pass at boot, right after the standing-wrap unlock.
- If that pass fails to fetch the feed, the next pass comes a full `TASK_CHAIN_SEARCH_REFRESH_SECONDS` (30 s) later. That alone exceeds B.
- RC1 found no failure of the unlock itself, and none of `box` access to `bridge.sock`. The live `box` agent-recall check is owned by C10.

## Change

`src/bridge/task_chain_search_refresh.odin`:

- `bridge_task_chain_search_refresh_delay(remote, ready, retries)` picks the wait after each pass.
- On a remote (cloud) bridge whose recall index is not ready yet, the wait is 2 s, for at most 15 retries (30 s).
- After that, or once the index is ready, the wait is the regular 30 s.
- Local bridges always wait 30 s, as before.

`src/bridge/recall_feed.odin`: `bridge_recall_feed_ready()` reads `index.recall_ready` under the state lock. It turns true after the first committed feed pass, including an empty feed.

No change to the unlock, to `bridge.sock` auth, or to what is kept in RAM (REQ-CLD-21). The retry only re-runs the existing ciphertext fetch.

## Tests

`src/bridge/task_chain_search_refresh_delay_test.odin`:

- `refresh_delay_retries_fast_only_on_a_remote_bridge_until_ready`: local and ready bridges get 30 s, and a remote bridge that is not ready gets 2 s for 15 retries, then 30 s.
- `refresh_delay_ready_within_two_seconds_of_the_hub_after_a_failed_boot`: replays the worker's schedule with the hub reachable from 1 ms, 0.5 s, 3 s, 10 s and 19 s. A remote bridge is ready within 2 s of each, and so within B. A local bridge is ready at 30 s, unchanged.
- `recall_feed_ready_after_the_first_committed_page`: the flag is false with no index and false before the first page, then true after an empty committed page.

```
odin test src/bridge -collection:odin_test=src -define:ODIN_TEST_NAMES=main.refresh_delay_retries_fast_only_on_a_remote_bridge_until_ready,main.refresh_delay_ready_within_two_seconds_of_the_hub_after_a_failed_boot,main.recall_feed_ready_after_the_first_committed_page,main.recall_feed_replaces_and_drops_unopenable_content,main.recall_feed_vault_lock_revokes_pending_pages ...
Finished 5 tests in 3.027ms. All tests were successful.
```

## End to end: a wake whose feed fails for 8 s (local Cloudflare dev run)

**Setup:**

- The local hub was moved to port 18394.
- `feed-fault-proxy.py` listens on the hub's old port 18381, the one the bridge was enrolled against. Until a deadline it answers `503` to any new connection whose first request is a bridge feed: `/api/v1/bridge/recall/documents` or `/api/v1/bridge/task-chain-search/documents`. Everything else is piped through: the hello, the WebSocket and the unlock's wrap fetch.
- `fault-wake.sh <image> 8` sets the deadline to start + 8 s. It starts the container with `--cpus 0.5 --memory 4g`, samples the bridge's CPU ticks and RSS every 0.5 s, and lists the feed requests the proxy saw.
- The corpus is 1,000 sealed task documents.

| Image | Feed failures | First feed request after the fault ends | Index built (RSS +7 MiB) |
|---|---|---|---|
| `rc1` (before: RC1 branch) | 0.3–2.5 s, then silence | **32.45 s** | by ~36 s |
| `rc1b` (this branch) | 0.3–6.7 s, retried every ~2 s | **8.72 s** | by ~10.6 s |

Excerpts are below. The columns are utime and stime ticks, then VmRSS. The full logs are `fault-wake-before.log` and `fault-wake-after.log`.

```
## rc1b
t=  7.5s 0 7 VmRSS:   15488 kB
t= 10.6s 36 30 VmRSS:   22420 kB      <- index built
  6.68s FAIL GET
  8.72s PASS GET                       <- first pass after the fault
## rc1
t= 29.9s 0 17 VmRSS:   15548 kB
t= 33.3s 12 30 VmRSS:   18552 kB
t= 36.3s 45 47 VmRSS:   22352 kB      <- index built
  2.45s FAIL GET
 32.45s PASS GET                       <- next regular period
```

## Other checks

- `C35_IMAGE=localhost/heimdall-remote-bridge:rc1b scripts/remote-bridge/local-tests.sh`: **passed 13, failed 0** (bundle `a06e1283b`). `RESULTS.md` was rewritten by the run.
- **Focused bridge tests on macOS: 116 passed.** That is every `@(test)` in `recall_feed_test`, `task_chain_search_*_test`, `prompt_recall_test` and `remote_*_test`, except the Linux-only image and bench files. The command is `odin test src/bridge -define:ODIN_TEST_NAMES=<those names> …`, and it printed `Finished 116 tests in 1m13.5s. All tests were successful.`
- **Not run: the full `src/bridge` suite.**
  - On Linux (builder image) it did not finish within the 30-minute run cap.
  - On macOS it aborts in the ACP adapter and permission tests (`/private/tmp` path and timing assertions in `acp_adapter_test.odin`, `acp_permission_test.odin`). This change does not touch those files.

## Reproduce

Run from `scripts/remote-bridge` after `local-run.sh up` and `enrol`, and after seeding with `docs/evidence/rc1-cloud-recall/seed-recall.mjs`:

1. Stop the hub: `../local-hub.sh stop --name c35`.
2. In `.run/local-state/hubs/c35/instance.env`, change `18381` to `18394`.
3. Restart the hub with `--hub-port 18394`, using the env from `local-run.sh` `cmd_up`.
4. Create `.run/local-run-fault.sh`: `local-run.sh` with `--cpus 0.5 --memory 4g` added to `pm run`.
5. Copy `feed-fault-proxy.py` and `fault-wake.sh` into `.run/`.
6. Run `bash .run/fault-wake.sh localhost/heimdall-remote-bridge:rc1b 8`.
