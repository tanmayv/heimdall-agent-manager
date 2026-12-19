# Runbook: search and recall recovery drill (REQ-SR-6)

This drill checks, end to end against a real Hub, bridge and browser UI, that task-chain search and recall
survive a bad document, a Hub outage during the first sync and a locked vault (REQ-SR-1..5: bridge fault
isolation, stage logging and retry; Hub `recall_ready`/`skipped`/`last_error`; UI gating and messages).
It was first run on 2026-12-19 (section 4).

## 1. Safety and isolation

Same rules as [bridge-restart-drill.md](bridge-restart-drill.md) section 0. Use a sandboxed
`scripts/local-hub.sh` + `scripts/local-bridge.sh` stack with its own state root, ports and sockets.
Scrub `/.local/share/heimdall/bridges/` from `PATH`, put the `setsid` shim on `PATH`, enroll nothing with
a real hub, and check every pid before you kill it. Record the installed stacks' processes first, and
compare them at teardown.

## 2. Setup

| Item | Value / check |
|---|---|
| Build | `scripts/local-dev.sh build --name sr6 --build native` (sets `HAM_KEYSTORE_FILE=1`); `ham-pty-host` from the same tree, or an earlier drill's binary when `git diff --stat <its rev> HEAD -- tools/pty_host` is empty |
| Hub, with UI | `local-hub.sh start --name sr6 --build none --bin-dir $DRILL_BIN --plan hobbyist --hub-port 45081 --proxy-port 45080 --ui-port 45173 --oidc-port 45090 --public-origin http://127.0.0.1:45070` (the forwarder origin must be a pairing origin, or enrollment through it fails) |
| Hub drop seam | a drill-only TCP forwarder `127.0.0.1:45070 -> hub 45081` with a control port. Modes: `up`; `down`, which closes the listener and every connection, so the bridge gets ECONNREFUSED while the UI still reaches the Hub; `faildocs`, which answers 503 to `GET /api/v1/bridge/task-chain-search/documents` |
| Bridge | `local-bridge.sh start --name sr6 --hub sr6 --hub-url http://127.0.0.1:45070 --auto-enroll --build none --bin-dir $DRILL_BIN --port 45627 --local-endpoint-port 45628`. Pass the same `--hub-url` on every restart (`enrolled with … use a new --name` otherwise) |
| Browser | headless Chrome with `--remote-debugging-port` and a throwaway `--user-data-dir` under the state root, driven over CDP (no Puppeteer in `node_modules`). The dev proxy signs it in, and on this run the UI paired the device without a code. Open the palette with `Meta+K` and `Tab` to Recall. The chain-search surface is the sidebar (`sidebar-chain-search-toggle`, `sidebar-chain-search`) |
| Seed | chains created with `POST /api/v1/task-chains` and titles sealed by the UI's own `encryptVaultText` (seed approver keyring via `openSeedApprover`). The bad chain is a well-formed `vault:v2:<vault>:e<epoch>:` token with two ciphertext bytes flipped, so the GCM tag fails |
| Evidence | the Hub row every second (`GET /api/v1/bridges`: `status`, `vault_status`, `task_chain_search_ready`, `task_chain_search_revision`, `recall_ready`, `task_chain_search_skipped`, `task_chain_search_last_error`). `$B/logs/bridge.log` has no timestamps, so time the bridge's fetches from the forwarder log |

**Locking the vault.** No runtime "lock" exists: `bridge_vault_lock` is reached only from
`ham-bridge vault reset`, which also revokes the identity. `bridge_vault_shutdown` has no caller, so the
file-keystore keyring survives a restart. To lock, stop the bridge (`kill -TERM <bridge pid>`), delete
`$B/keystore/keyring-<bridge>_*` and start it again: it comes up `locked`, as after a keystore purge.
An open UI page delivers the key on its own (`autoUnsealLockedBridges`, 0.4-3 s jitter, 30 s cooldown).
To observe the locked state, hold a CDP session that fails `*/unseal*` requests (`Fetch.enable` +
`Fetch.failRequest`). Stop it and reload the page to let the UI unlock the bridge.

## 3. Scenarios

| # | Action | Pass when |
|---|---|---|
| 1 bad document | seed the undecryptable chain while the index is ready (incremental path); the full-rebuild path is covered by 2 and 3 | Hub row `task_chain_search_ready:true`, `skipped:1`, `last_error:"decrypt"`; log `search_index_error stage=decrypt chain_id=<id>`; palette Recall and chain search return the readable chains |
| 2 Hub drop during the first sync | forwarder `faildocs`, bridge-only restart (the first sync fails with 503), then `down` for ~60 s, then `up` | log `stage=fetch hub_status=503`; refreshes back off 5 s → 10 s → 20 s → 30 s; while failing, the row shows `last_error:"fetch_status_503"` and the sidebar shows "…index on your bridge failed to build; see the bridge's log"; while down, the row is `offline` and both surfaces say "No bridge is online…"; after `up` both flags recover with the same bridge pid, and the full rebuild skips the bad chain (`skipped:1`, `decrypt`) |
| 3 lock, unlock | lock as in section 2, capture, then unlock through the UI | while locked: no chain fetches, row `vault_status:"locked"`, `recall_ready:false`, and both surfaces say "Your bridge is online, but its vault is locked…"; on unlock the bridge fetches `after_revision=0` at once (not on the 30 s cadence) and the row returns to ready, `skipped:1` |

Teardown: stop Chrome and the forwarder, then `local-bridge.sh stop`. Stop the daemon of the first
bridge process with `ham-pty-host --socket <sock> stop`, then `local-hub.sh stop`. Check that no process
or listener of the sandbox is left and that the installed stacks match the baseline. Delete the
sandbox keystore, credentials, approver key and browser profile, and keep `evidence/`.

## 4. Run of 2026-12-19 (Mac mini, sandboxed local stack)

Checkout `538ea5bc1`: main with task_18f2aabfdb1c8c2a (bridge, REQ-SR-1..3) and task_18f2aabfdb1cbc68
(Hub + UI, REQ-SR-4..5). Task: task_18f2aabfdb1cc64d. Evidence: `~/.cache/sr6/evidence/` on the Mac mini,
with Hub rows, actions, the forwarder log and screenshots, one directory per scenario.

| Scenario | Result |
|---|---|
| 1 bad document | PASS. The row went from revision 4 to revision 5 with `ready:true, skipped:1, last_error:"decrypt"` within 22 s of the seed. The log has `search_index_error stage=decrypt chain_id=chain_18f2ad712ad3ceb8`. Recall found "Invoice reconciliation" |
| 2 Hub drop | PASS. 503 refreshes at :46, :47 (Hub-connect kick), :53, +10 s, +20 s, then 30 s. The 503, down and recovered messages were all correct. The first fetch after `up` came at +3 s: a full rebuild, then ready with `skipped:1`. Bridge pid unchanged |
| 3 lock, unlock | PASS. The locked messages were correct and the UI's unseal was blocked once. After the reload, the full-rebuild fetch came ~3 s later (within the UI's auto-delivery jitter). The bridge had made no chain fetch while locked |
| teardown | PASS. No sandbox process or listener left; production processes identical to the baseline (18) |

- **S1** (minor, iss_18f2addabc244a39) Search flags reach the Hub only on the next heartbeat (up to 45 s).
  After the unlock, the row read `unlocked` with `ready:false, recall_ready:false` for 20 s. After the
  startup 503 it kept `last_error:""` for 44 s. Meanwhile the UI said "still building".
