# C3 delivery plan: ham-bridge as a remote bridge in the Cloudflare container

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · plan task `task_18f38b4a32b75adf` · C3 `task_18f34470ff984fa2` · REQ-CLD-4/9/11 · P-cloud3 §4.1–§4.3, §5 · C0 changes 1, 2, 3, 6, 7, 8 and 10 · reviewed increments, each verified by Spec Reviewer (Fable).*

## 1. What C3 delivers
The unchanged ham-bridge, plus a **remote mode**, runs in the container the Worker starts (C2). In that mode it:
- **On first boot** enrols itself without a person: it uses the pairing code S the browser drew (`HEIMDALL_PAIR_CODE`/`_SALT`), and the device kind is `remote_bridge`.
- **On every boot:**
  - restores its state from the Worker;
  - unlocks the vault with **no device online** (standing wrap + hub half + the Cloudflare state secret);
  - sets up the provider home and the ACP adapter.
- **Saves** its state after every credential refresh and on drain.
- **Drains** on SIGTERM within the budget.
- **Reports** undecryptable state.
- **Gives** agents the owner's sealed Claude credential through their env only.

Carried in from other plans:
- the undecryptable-state report endpoint (C1 plan §4);
- running agents under a separate uid (C12 plan §1.1);
- the drain-time WIP push through C12.3's `wd_git_remote` wrapper.

## 2. Facts from the code
- **No remote kind in the bridge yet.** No `remote_bridge`, `vault-wrap` or wrap key exist in `src/bridge`. The library and hub support exist (`pair_remote_bridge_payload`, `vault.pairing.odin:271`; `bridge_grant.odin:295-330`; `GET /api/v1/bridge/self/vault-wrap`).
- **No SIGTERM handler** (`setup_cmd.odin:747`). Agents run detached through ham-pty-host. The only drain C0 had was its entrypoint trap.
- **Persisted files** (credential, `.refresh`, `.meta-v1`, `.pending-rotation-v1`, `.refresh-request-v1`, identity key, epoch floor, `retry-journal-v1.json`, `provider_profiles.json` + `profile-secrets/`, `local-tokens.jsonl`, config) live under the config and data dirs. **The vault keyring is in the kernel `@u` keyring** and is lost on restart, so every boot must unlock again.
- **Refresh publication** ends in `bridge_renewal_finish_published` (`credential_state.odin:652`). That is the save hook: after publish, never inside `commit_pair`.
- **Enrolment** draws S itself (`enroll_device_flow.odin:1202-1227`), may reissue the code, and restarts the service. Remote mode takes S from env, never reissues, and does not restart.
- **Env:** `bridge_agent_env_strip` removes only `HEIMDALL_*` names that look secret. **`HEIMDALL_PAIR_CODE`/`_SALT`/`_STATE_URL`/`_START_ID` would reach agents.**
- **Agent uid:** agents run as the bridge's uid. No setuid code exists. Podman boxes need nested containers, which Cloudflare does not offer.
- **State contract (C2 rev 3):**
  - GET returns 200 with `X-Heimdall-Generation`/`Next-Generation`, 404 `no_state` or 410 `state_lost`;
  - PUT `<gen = next>`, with an idempotent repeat on the same mac, 409 `{current}` and 413 over 8 MiB;
  - the state token stays valid through the drain.

## 3. Design
1. **Remote mode.** It is selected by `HEIMDALL_REMOTE_OWNER` + `HEIMDALL_STATE_URL` at start, in-process in `ham-bridge` (new `remote_*.odin` files), not in a shell entrypoint.
   - The first thing it does is **read and unset every `HEIMDALL_*` bootstrap variable** from the process env, so nothing the bridge or agents spawn inherits them.
   - The agent deny list also gains `HEIMDALL_PAIR_*`, `HEIMDALL_STATE_*`, `HEIMDALL_BOOT_*` and `HEIMDALL_START_ID` as a second lock.
2. **State blob.** A versioned tar of an **allowlist** of paths under one root (the files listed in §2). It excludes ACP runtimes, caches, `~/.claude` history and logs (C0 change 10). The size is checked before PUT, with a warning at 6 MiB and a refusal at 8 MiB (logged, retried after pruning the excluded classes).
   - **Restore before anything reads config.** 200 → unpack. 404 + `PAIR_*` env → first boot. 404 without `PAIR_*`, or 410 → report undecryptable/lost (§3.4) and exit non-zero.
   - **Save after every refresh publication, after enrolment, after the first unlock, and on drain.** The PUT uses the next generation, repeats the same generation on a lost response, and logs (never retries forever) on 409.
3. **Remote enrolment and unlock.**
   - **First boot:** generate the identity key and a **persistent wrap keypair**. Enrol through the device grant with `kind = remote_bridge`, S and the salt from env, `hub_origin = bridge_hub_pair_origin(HEIMDALL_HUB_URL)`, and `bridge_wrap_public_key`. No code reissue, no service restart. Then fetch `vault-wrap` (the hub half exists after the approval commits). Seal the wrap private key with `K = HKDF(state_secret ‖ hub_half)` and save.
   - **Every boot:** fetch `vault-wrap`, derive K, open the sealed wrap private key, and open the wrap. Then run the existing checks (owner pin, epoch floor, `bridge_chain_verify(expected_kind = .Remote_Bridge)`) and store the keyring in the keystore. Unlock failure → report (§3.4) and exit.
4. **Undecryptable-state report (hub + bridge).**
   - The hub learns `boot_verifier` + `start_id` from the Worker start answer (C7a `ensure_started` / C4) and stores them on the `remote_bridges` record (migration).
   - `POST /api/v1/remote-bridge/report {owner, start_id, boot_token, reason}` is accepted only if `SHA-256(boot_token)` equals the stored verifier for that `start_id`. It calls `on_state_undecryptable` (needs_reenroll, audited). It answers the same refusal to anyone else.
   - The bridge calls it for undecryptable state, a failed unlock, 410, or "404 without `PAIR_*`".
5. **Provider and credential.**
   - Bootstrap the Claude home every boot: onboarding and trust keys, as `provider-home.mjs` does (C0 change 2).
   - The ACP adapter is installed in the image at build time into the path the bridge uses (C0 change 6).
   - **Sealed credential (REQ-CLD-9):** the hub stores a per-owner vault envelope (written by C6's browser flow). The bridge fetches it (`GET /api/v1/bridge/self/provider-credential`), opens it with the keyring, keeps it in memory, and injects `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY` into the agent env only. It is never on disk or in the blob.
   - **In-bridge `claude setup-token`:** first verify that it runs headless in a PTY. If it does, capture the token from the PTY stream, seal it with the vault key, and upload only the envelope. If it does not, **stop and block on the coordinator** (the brief's fallback to the user).
6. **Agent uid separation.** The container entrypoint starts as root and runs the bridge as `heimdall` (uid 1000). Agents run as `box` (uid 1001) through a minimal launcher (setuid via a capability-restricted helper, or ham-pty-host spawning with `setresuid`). Bridge files are 0700/0600 `heimdall`, the agent home and worktrees are group-shared. Git children with tokens stay in the bridge uid.
7. **Drain on SIGTERM.** Stop taking work. Push WIP branches through C12.3's `wd_git_remote` (bounded). Stop agents (SIGTERM, then SIGKILL at the budget). Save state. Exit 0. The target is the Worker's 30 s drain deadline; C0 measured a 3.0–3.4 s stop with nothing to push.

## 4. Increments
| # | Task | Scope | Tests (named) | Depends · stop |
|---|---|---|---|---|
| **3.1** | **Remote mode, state blob, save, drain** | `remote_mode.odin` (env read+unset, mode flag), `remote_state.odin` (allowlist tar, restore, save, sizes), a refresh hook in `bridge_renewal_finish_published`, a SIGTERM handler with the drain (no WIP push yet), widened agent env deny list | `bootstrap env is unset before anything spawns` · `agents never see HEIMDALL_PAIR_/STATE_/BOOT_/START_ID` · `restore 200 unpacks exactly the allowlist` · `404 with PAIR env is first boot` · `save after refresh publish, never inside commit_pair` · `lost PUT response retries the same generation (200 repeated)` · `409 is logged, not looped` · `blob over 6 MiB warns, over 8 MiB is refused with excluded classes pruned` · `SIGTERM stops agents, saves, exits 0 within budget` (fake state server + fake agents) | C2.4. Stop if the refresh path cannot be hooked without changing its crash-recovery order. |
| **3.2** | **Remote enrolment, unlock, report** | non-interactive enrol (remote kind, S from env, wrap keypair, no reissue/restart); vault-wrap fetch + sealed wrap key + open + checks; hub: `boot_verifier`/`start_id` on the record (migration 397), report endpoint, C7a/C4 store them | `first boot enrols as remote_bridge with the browser's S and saves` · `pair key MAC uses the remote payload` · `restart unlocks from wrap + hub half + state secret with no device online` · `wrong state secret or hub half fails unlock and reports` · `epoch floor and chain kind are enforced` · hub: `report with the right boot token -> needs_reenroll (audited)` · `another bridge / a local bridge / no token / wrong start_id refused alike` · `410 and 404-without-PAIR are reported` | 3.1, C7a. Stop if the hub half cannot be read right after the approval commit (ordering). |
| **3.3** | **Provider home, ACP, sealed Claude credential, setup-token** | provider-home bootstrap each boot; hub `GET /api/v1/bridge/self/provider-credential` (envelope only; C6 writes it); bridge open + inject into agent env only; setup-token PTY capture + seal + upload (or a documented headless blocker) | `claude home has onboarding and trust after every boot` · `sealed credential reaches CLAUDE_CODE_OAUTH_TOKEN of a launched agent and nothing on disk or in the blob` · `API key variant` · `envelope for another owner refused` · `setup-token yields a sealed envelope; the token is never shown, logged or written` (or the blocker) | 3.2. Stop and block if setup-token cannot run headless. |
| **3.4** | **Agent uid separation** | entrypoint root → bridge `heimdall`, agents `box` through a minimal launcher; file modes | `agent cannot read the bridge token file, /proc of git children, or the sealed wrap key` · `agents still read and write their worktrees` · `local bridges unchanged` | 3.1. Stop and ask if it needs changes to ham-pty-host beyond spawning as another uid. |
| **3.5** | **Image and local container run** | `scripts/remote-bridge/Dockerfile` (deploy/ is dockerignored) with the release bundle, the claude CLI, a pre-installed ACP adapter, users and entrypoint; a local harness: podman + a fake Worker state server + a local hub | `cold boot to hello in a local container` (time recorded, C0 change 8) · `stop/start unlocks with no device online` · `clone a test repo on start` · `blob size recorded` | 3.2, 3.3, 3.4. |
| **3.6** | **Drain-time WIP push** | the drain pushes WIP branches of live worktrees through C12.3's `wd_git_remote` (bounded, inside the deadline) | `a drain never loses uncommitted work: WIP branch pushed to a test repo` · `push failure still saves state and exits` | 3.5, C12.3. |

**Dependencies:** 3.1 → 3.2 → 3.3 → 3.5 → 3.6, with 3.4 after 3.1 and before 3.5. C7.2 depends on 3.5. C3's acceptance items map as follows: boot/drain/restore → 3.1/3.5; WIP push + clone → 3.5/3.6; credential → 3.3; unlock after stop/start → 3.2/3.5; setup-token → 3.3.

## 5. Risks
- **setup-token headless:** unknown; checked first in 3.3, with a blocker path.
- **uid separation in ham-pty-host:** may be larger than it looks; 3.4 has a stop condition.
- **Blob size:** C0 measured about 1.6 MB; the allowlist keeps it bounded.
- **Ready time:** C0 measured 15–28 s against a target under 8 s; 3.5 records it and does not promise it.
