# Antigravity and Copilot ACP (System runtime) live smoke — 2026-12-06

Live check of the detect-only System ACP runtimes added on chain branch
`acp-antigravity-relax-versions` (Copilot detect-only + minimum-only version, T1;
Antigravity `agy acp`, T2). Tested source: `a64df7a9` (app version 0.5.128) plus the
smoke helper `tests/e2e/acp_provider_smoke.mjs`. Production hubs, bridges and units
were not touched; every run used a named isolated stack (`scripts/local-hub.sh` /
`scripts/local-bridge.sh`, name `t3-acp`, hub `18981`, proxy `18980`, bridge
`49981`/`49982`).

## Results

| Requirement | Host | Result |
| --- | --- | --- |
| REQ-AGY-5 Antigravity initialize, prompt/reply, permission round-trip | riverwood (`agy` 1.5.25) | **Pass** |
| REQ-VER-2 Copilot launches with the user-installed CLI | dawnstar (`copilot` 1.0.91) | **Blocked on host CLI version** (minimum 1.0.114). The minimum-version gate itself works as intended. |

dawnstar's `agy` is 1.2.16 (NixOS system package, no `acp` subcommand), so the
user moved the Antigravity run to riverwood. Per the user, neither CLI was upgraded or
built, and no provider credentials were copied into the isolated HOME.

### Antigravity on riverwood

Evidence: [antigravity-acp-smoke-riverwood-2026-12-06.json](evidence/antigravity-acp-smoke-riverwood-2026-12-06.json).

| Step | Observation |
| --- | --- |
| Detection | Provider-scoped discover: `state=present`, `/home/tanmay/.local/bin/agy`, `1.5.25`, transports `[pty, acp]`, `runtime_kind=system`, `acp_adapter.state=error` ("ACP initialize probe is required for the selected profile; use Re-check"). |
| Re-check | `POST /bridges/:id/providers/antigravity/acp-adapter {"action":"install"}` (probe only): `state=ready`, `version=1.5.25`, minimum `1.5.0`, `acp_availability={available:true, reason:ready}`. Bridge log: `ACP probe CLI version: antigravity 1.5.25`. |
| Enable ACP | `PUT /bridges/:id/providers/antigravity {"enabled":true,"transport":"acp"}` succeeded. |
| Launch (ask) | `inst_18eead3ec41398f5`, model `claude-sonnet-5-5-low`, `runtime_transport=acp`, `running`. Native session `d8e9e1f8-…`, `auth_required=false`, `embedded_context=true`. Native config confirms the model split: Model `claude-sonnet-5-5`, Thinking Level `low`, Mode `default`. |
| Permission allow ×3 | Native `session/request_permission` (options `allow`/`allow_once`, `deny`/`reject_once`) became Hub permission blockers (`acpperm_…`) for `./bin/ham-ctl agent start-success`, `./bin/ham-ctl lease next; cat MEMORY.md` and the agent's `ham-ctl chat send`. Each was resolved `allow` (`resolved:true, delivered:true`); the journal dropped the inbound request and the native stdout sequence advanced. |
| Prompt and reply | "Remember marker AGYSMOKE51. Reply with the marker only." → agent message `AGYSMOKE51`. |
| Permission deny | "Run exactly: touch $HOME/agy-deny-marker …" → blocker `acpperm_6253d88e…` for `touch $HOME/agy-deny-marker`, resolved `deny` (`delivered:true`). The marker does not exist in either the isolated or the real HOME. agy then ended the turn without a chat reply (its behaviour after `reject_once`); the journal returned to `phase=ready` with no pending inbound/outbound and the instance stayed `running`. |

The instance ran with **no provider files seeded** into its isolated HOME
(`--providers ,`), yet agy was signed in, so agy's sign-in is not stored in
HOME-relative files that `local-bridge.sh` isolates (most likely the desktop keyring).
An isolated HOME therefore does not isolate the agy account.

### Copilot on dawnstar

Evidence: [copilot-acp-outdated-dawnstar-2026-12-06.json](evidence/copilot-acp-outdated-dawnstar-2026-12-06.json).

System Copilot `/nix/store/…-github-copilot-cli-1.0.91/bin/copilot` reports
`GitHub Copilot CLI 1.0.91.` After the probe-only Re-check the bridge reports
`acp_adapter.state=outdated`, `version=1.0.91`, `adapter_version=1.0.114`,
`runtime_kind=system` and error `acp_copilot_outdated: The selected Copilot executable is
older than the minimum supported version 1.0.114; upgrade it on the bridge host`;
`acp_availability={available:false, reason:adapter_outdated}`. A full Copilot ACP session
stays blocked until the user upgrades the host CLI to 1.0.114 or later.

## Findings

| # | Kind | Finding and repro |
| --- | --- | --- |
| 1 | Harness / likely explains `iss_18ea47c53c7b766f` | The bridge sends blocker snapshots only for instances with a live tool-stream lease (`bridge_blockers_drain_outgoing` iterates `bridge_tool_live_demands`). With no viewer, `GET /agent-instances/:id/blockers` stays `revision 0, []` although the journal holds an unanswered `session/request_permission` with a `blocker_id`. Repro: ask instance, prompt that runs a command, poll the REST endpoint only; then open `/api/v1/tool-activity/stream` and send `{"type":"subscribe","version":2,"views":[{conversation_id,instance_ids}]}` and the card appears within a second. `acp_provider_smoke.mjs watch` does this. Open question for the product: a pending approval is invisible to Hub-side attention/notifications while no viewer is attached. |
| 2 | Product (low) | Hub `activity_status` reads `idle` while an ACP permission is pending (status taken with the permission unanswered). The bridge log shows no `ACP_ACTIVITY … requested="waiting_user"` for source `acp`; the `antigravity_extension` source is rejected for ACP instances as designed. Repro: same as 1, read `GET /agent-instances/:id` while the journal has pending inbound. |
| 3 | Product (low) | Antigravity catalog fallback models are stale against agy 1.5.25: it lists `gemini-3.8/3.7/3.6-flash-*`, `gemini-3.1-pro-*`, `gpt-oss-120b-medium`, while `agy models` offers `gemini-4-{neon,carbon,hydrogen}-*` and `gemini-pro-orchestrator*`; the Claude entries overlap. `models_source=static_fallback`, `models_state=not_checked`. |
| 4 | UX (by design) | With an outdated System CLI, `PUT …/providers/copilot {"transport":"acp"}` returns `409 acp_installing` and starts a new Re-check every time (provider_handlers.odin re-detects every not-ready state), so it never settles while the CLI stays outdated. Provider status still says `outdated` correctly. |
| 5 | Harness | `local-bridge.sh start --hub` fails to seed the sample chain: `POST /task-chains/:id/tasks -> 400 task_prose_unsealed` (scripts/local-runtime/bridge-chain.mjs). The bridge keeps running. |
| 6 | Log noise | `bridge context window mismatch: provider reported 1000000, config/default says 200000` for antigravity `claude-sonnet-5-5`. |

## Reproduction

riverwood has no `/nix` (rootless nix-portable with bwrap): built binaries are visible
only inside `nix develop`, so the stack runs inside one `nix develop` kept alive by a
`ham-ctl shell serve` session, and stops with it.

```bash
for p in ham-hub ham-bridge ham-ctl ham-dev-proxy ham-pty-host; do nix build .#$p -o .heimdall/t3-bin/$p; done
# inside nix develop: link <out>/bin/* into .heimdall/t3-flat, then
scripts/local-hub.sh start --name t3-acp --no-ui --no-plan-limits --hub-port 18981 --proxy-port 18980 \
  --ui-port 15973 --oidc-port 18990 --bin-dir "$PWD/.heimdall/t3-flat"
scripts/local-bridge.sh start --name t3-acp --hub t3-acp --auto-enroll --isolated-home --providers , \
  --port 49981 --local-endpoint-port 49982 --bin-dir "$PWD/.heimdall/t3-flat"

export ACP_SMOKE_NAME=t3-acp ACP_SMOKE_PROVIDER=antigravity ACP_SMOKE_MODEL=claude-sonnet-5-5-low
H="node --import ./tests/helpers/vaultEndpointHarness.ts tests/e2e/acp_provider_smoke.mjs"
$H setup
ACP_SMOKE_WAIT_MS=45000 $H prompt 'Remember marker AGYSMOKE51. Reply with the marker only.'
ACP_SMOKE_WAIT_MS=25000 $H watch allow      # repeat while cards keep arriving
$H journal
$H prompt 'Run exactly this shell command: touch $HOME/agy-deny-marker . …'
ACP_SMOKE_WAIT_MS=40000 $H watch deny

scripts/local-bridge.sh stop --name t3-acp
scripts/local-hub.sh stop --name t3-acp
```

`npm ci --ignore-scripts` (or a `node_modules` link) is needed for the helper. The
helper refuses non-loopback hubs; it writes decrypted evidence to
`.heimdall/acp-smoke-evidence/<provider>` (not committed).
