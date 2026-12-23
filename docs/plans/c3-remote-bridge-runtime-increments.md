# C3 delivery plan: ham-bridge as a remote bridge in the Cloudflare container

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 3** · plan task `task_18f38b4a32b75adf` · C3 `task_18f34470ff984fa2` · REQ-CLD-4/9/11 · P-cloud3 §4.1–§4.3, §5 · C0 changes 1, 2, 3, 6, 7, 8 and 10 · reviewed increments, each verified by Spec Reviewer (Fable).*

**Rev 3** answers round 2:
- the restore resets only a commit marked as WIP, and the WIP branch is force-updated with a lease, so repeated drains keep working (§3.7);
- the setup-token process has a stated uid, home and directory that agents cannot write (§3.5);
- a failed save is retried on a timer, not only on the next trigger (§3.2);
- the WIP step budget, untracked files, a failure outcome, the bundle hand-off, the 3.1/3.4 split for quiescing agents, and the acceptance row for "a drain never loses uncommitted work".

**Rev 2** answered round 1:
- the first pin uses the browser's `pair_mac`, never vault-wrap data (§3.3);
- the hub learns the boot verifier for starts it did not make (§3.4);
- the bridge uid never runs git in an agent-writable repository (§3.6);
- the drain WIP push has an order, a budget, failure reports and a restore (§3.7);
- save rules for 409, 5xx and overlap (§3.2);
- bootstrap values are kept out of `/proc/<pid>/environ` (§3.1);
- the credential upload route and a setup-token flow that is never relayed (§3.5);
- stop conditions for 3.5 and 3.6, and MCP eligibility (3.2).

## 1. What C3 delivers
The unchanged ham-bridge, plus a **remote mode**, runs in the container the Worker starts (C2). In that mode it:
- **On first boot** enrols itself without a person. It uses the pairing code S the browser drew; the device kind is `remote_bridge`. The browser then pins the account root over unseal v2 with `pair_mac`, exactly as C11.5 built it.
- **On every boot:**
  - restores its state from the Worker;
  - unlocks the vault with **no device online** (standing wrap + hub half + the Cloudflare state secret), against the root pinned on first boot;
  - sets up the provider home and the ACP adapter.
- **Saves** its state after every credential refresh and on drain.
- **Drains** on SIGTERM within the 30 s budget: agents stop, WIP is pushed or reported, and the state is saved.
- **Reports** undecryptable state.
- **Gives** agents the owner's sealed Claude credential through their env only.

Carried in from other plans:
- the undecryptable-state report endpoint (C1 plan §4);
- running agents under a separate uid (C12 plan §1.1);
- the drain-time WIP push through C12.3's `wd_git_remote` wrapper;
- the remote-kind first-pin test (C11 §4/§6).

## 2. Facts from the code
- **No remote kind in the bridge yet.** No `remote_bridge`, `vault-wrap` or wrap key exist in `src/bridge`. The library and hub support exist (`pair_remote_bridge_payload`, `vault.pairing.odin:271`; `bridge_grant.odin:295-330`; `GET /api/v1/bridge/self/vault-wrap`).
- **First pin (C11.5 as built):** after approval the browser waits for the bridge to connect and delivers the keyring by unseal v2 with `pair_mac` (`src/ui/utils/remoteBridgePairing.ts:11-14, 54-55, 74-75`). The bridge checks it in `bridge_pairing_first_pin_ok` with armed pair keys (`src/bridge/unseal_protocol.odin:205-217`): a process without armed pair keys never pins a root. The pair deadline is `PAIR_CODE_TTL_SECONDS` (10 min, `enroll_device_flow.odin:1204-1205`); a cold boot takes 15–28 s.
- **No SIGTERM handler** (`setup_cmd.odin:747`). Agents run detached through ham-pty-host, a daemon the bridge starts on first use and reaches over a socket (`pty_host_runtime.odin:217`). The only drain C0 had was its entrypoint trap. C0 measured that a PID-1 shell ignores SIGTERM (C0 README:67).
- **Persisted files** (credential, `.refresh`, `.meta-v1`, `.pending-rotation-v1`, `.refresh-request-v1`, identity key, epoch floor, `retry-journal-v1.json`, `provider_profiles.json` + `profile-secrets/`, `local-tokens.jsonl`, config) live under the config and data dirs. **The vault keyring is in the kernel `@u` keyring** and is lost on restart, so every boot must unlock again.
- **Refresh publication** ends in `bridge_renewal_finish_published` (`credential_state.odin:652`). That is the save hook: after publish, never inside `commit_pair`.
- **Enrolment** draws S itself (`enroll_device_flow.odin:1202-1227`), may reissue the code, and restarts the service.
- **Env:** `bridge_agent_env_strip` removes only `HEIMDALL_*` names that look secret, so `HEIMDALL_PAIR_CODE`/`_SALT`/`_STATE_URL`/`_START_ID` would reach agents. `unsetenv` does not change `/proc/<pid>/environ`: the kernel serves the original env block.
- **Agent repositories:** agent worktrees share the managed clone as their git dir (`delivery_workspace.odin:417-423`). A worktree is created from the destination base with `worktree add -b <branch> <workdir> <base>` (:421). `wd_git_process_run` turns hooks off and scrubs env, but repository config still applies (`core.fsmonitor`, `filter.*.clean`, `core.sshCommand`, `diff.external`, URL-keyed helpers). Chain dead ends: box-controlled git config executes on the host (task_18f24e3849223823#1); upload-pack in an untrusted repo and box-writable alternates (task_18f24e3849223823#2); "dubious ownership" for a repo of another uid (task_18f24f5eca8e3945#1).
- **The bridge advertises `mcp_transform_v1`** in `BRIDGE_RUNTIME_FEATURES` (`hub_runtime_client.odin:5206`). Once it is unlocked and has its unseal identity, it is MCP-eligible.
- **State contract (C2 rev 3):**
  - GET returns 200 with `X-Heimdall-Generation`/`Next-Generation`, 404 `no_state` or 410 `state_lost`;
  - PUT `<gen = next>`: an idempotent repeat on the same mac, 409 `{current}` for a different mac or gen, 413 over 8 MiB;
  - the state token stays valid through the drain, and the DO hard-stops the container 30 s after stop;
  - `status` returns `start_id` and `boot_verifier` for the running start, whoever started it.
- **Hub starts:** the Worker also starts a container on enrolment (`/v1/enrol`, C2 rev 3 §2.4), and Cloudflare can restart one in a rollout ("hello without our start", C1 plan §3). C7a's `ensure_started` does not store the start answer.
- **Migrations:** 395 is the latest on feat; 396 is C12.1's. C3 takes 397 and 398 if nothing else lands first, otherwise the next free numbers.

## 3. Design

### 3.1 Remote mode and the bootstrap values
- **Selected** by `HEIMDALL_REMOTE_OWNER` + `HEIMDALL_STATE_URL`, in-process in `ham-bridge` (new `remote_*.odin` files), not in a shell entrypoint.
- **Entrypoint (`ham-bridge remote-entry`, PID 1, root):**
  1. Reads every `HEIMDALL_*` bootstrap value and overwrites them in its own env block.
  2. Starts the uid helper (§3.6).
  3. Forks the bridge as `heimdall` with a **clean environment**: no bootstrap names at all. The values are passed on an inherited pipe (fd 3) that the bridge reads once and closes.
  4. Stays PID 1. It forwards SIGTERM/SIGINT to the bridge, reaps children, and exits with the bridge's status.

  Root's `/proc/1/environ` is unreadable to `heimdall` and `box`, and the values in it are overwritten anyway.
- The agent deny list still gains `HEIMDALL_PAIR_*`, `HEIMDALL_STATE_*`, `HEIMDALL_BOOT_*` and `HEIMDALL_START_ID` as a second lock.
- **Values in memory:** the bridge keeps the state token, the state secret and the boot token in memory only. S and the pair keys are wiped after the first pin (§3.3).

### 3.2 State blob and saves
- **What is saved:** a versioned tar of an **allowlist** of paths under one root (the files in §2). It excludes ACP runtimes, caches, `~/.claude` history, logs and worktrees (C0 change 10). The size is checked before PUT: warn at 6 MiB; at 8 MiB prune the excluded classes and retry, then refuse (logged).
- **Restore before anything reads config:**

  | Answer | Action |
  |---|---|
  | 200 | unpack |
  | 404 with the `PAIR_*` values | first boot |
  | 404 without them, or 410 | report (§3.4) and exit non-zero |

  - **Fallback restore** (`X-Heimdall-Generation` < `Next-Generation` − 1): the restored refresh token may already be spent. The bridge tries one refresh. A reuse refusal revokes the family, and C1.3's family-revoked hook moves the record to `needs_reenroll`. The bridge exits without looping and logs `state_stale`.
- **Save triggers:** after every refresh publication, after enrolment, after the first pin, after each unlock, and on drain.
- **One saver:** a mutex-serialised saver with a **dirty flag**. A trigger marks the state dirty and wakes the saver. The saver snapshots the state at the start of each PUT, so concurrent triggers produce increasing generations.
- **PUT rules:**
  - **Lost response:** resend the **same bytes** to the same generation; the Worker answers 200 `repeated`.
  - **409 `{current}`:** set `next = current + 1`, take a fresh snapshot and retry once.
  - **5xx, 503 or a timeout:** 3 attempts with backoff (0.5, 1, 2 s). Then the state stays dirty and the saver **retries on its own timer** (2, 4, 8, 16, then every 30 s) until a save lands, as well as on the next trigger and at drain. A blob that holds a spent refresh token is therefore stale for seconds, not until the next refresh.
  - **413:** prune, retry once, then log and keep the state dirty.

### 3.3 Remote enrolment, first pin and unlock
**First boot, in order:**
1. Generate the identity key and a **persistent wrap keypair**.
2. Derive the pair keys from the env S and salt with context kind `remote_bridge`, and **arm** them. The deadline is `PAIR_CODE_TTL_SECONDS` from the start; a cold boot uses 15–28 s of the 10 min.
3. Enrol through the device grant with `kind = remote_bridge`, S and the salt from the boot values, `hub_origin = bridge_hub_pair_origin(HEIMDALL_HUB_URL)`, and `bridge_wrap_public_key`. No code reissue, no service restart.
4. Connect. The browser (C11.5) delivers the keyring by unseal v2 with `pair_mac`. **The root is pinned only by that unseal, checked by `bridge_pairing_first_pin_ok` with the armed keys.** A pin without a valid `pair_mac`, or with a root the hub substituted, is refused.
5. Fetch `vault-wrap` (the hub half exists after the approval commits). Seal the wrap private key with `K = HKDF(state_secret ‖ hub_half)`.
6. **Save.** The pin and the sealed wrap key are in the first saved blob.
7. Wipe S and the pair keys. They are never on disk or in the blob.
8. If the enrolment is not approved before the code expires, the bridge exits non-zero **without a report**: nothing is broken, it was just never approved.

**Every later boot:**
1. Fetch `vault-wrap`, derive K, open the sealed wrap private key, and open the wrap.
2. **Only against the root already pinned in the restored blob:** run the existing checks (owner pin, epoch floor, `bridge_chain_verify(expected_kind = .Remote_Bridge)`), then store the keyring in the keystore.
3. A vault-wrap unlock with no pinned root is refused.
4. If unlock fails: report (§3.4) and exit.

**MCP eligibility:** after unlock the bridge has its unseal identity and already advertises `mcp_transform_v1`. 3.2 tests that the hub lists it as MCP-eligible (the signal C7b expects).

### 3.4 Undecryptable-state report (hub and bridge)
**The record** (`remote_bridges`, migration 397) gains `start_id` and `boot_verifier`. Sources, in order:
1. **Starts the hub makes.** 3.2 extends C7a's start thread to store the Worker's start answer on success, CAS-guarded by the kick's version. This is a recorded scope change on C7a, done in 3.2.
2. **Starts the hub did not make** (enrolment, rollout restart): when a report names a `start_id` that is not the stored one, the hub reads Worker `status` **once**, stores that `start_id` and verifier, then compares. Status reads are rate-limited per owner: at most 1 per 10 s and 6 per minute; over the limit the report gets the common refusal.

**Lifetime of the stored values:**
- They are replaced by each newer start answer or status read.
- They are cleared when the record moves to `disabled` or `needs_reenroll`.
- They are kept through `sleeping`, because a crash-looping container reports before its hello.

**The endpoint:** `POST /api/v1/remote-bridge/report {owner, start_id, boot_token, reason}`, unauthenticated by design.
- It is accepted only when the record is active (`sleeping`, `starting`, `connected` or `draining`) and `SHA-256(boot_token)` equals the stored verifier for that `start_id`, compared in **constant time**.
- On acceptance it calls `on_state_undecryptable` (needs_reenroll, audited).
- Every refusal gets the same answer.
- The bridge calls it for undecryptable state, a failed unlock, 410, or 404 without `PAIR_*`.

### 3.5 Provider home and credentials
**Provider home and ACP:**
- Bootstrap the Claude home every boot: onboarding and trust keys, as `provider-home.mjs` does (C0 change 2).
- The ACP adapter is installed in the image at build time into the path the bridge uses (C0 change 6).

**Sealed credential (REQ-CLD-9):**
- **Store:** migration 398, `provider_credentials (owner_user_id, provider, kind, envelope, version, updated_at, updated_by, PRIMARY KEY (owner_user_id, provider))`. It holds ciphertext only, and every write is audited.
- **Envelope:** a vault envelope with AAD `heimdall-provider-credential-v1|<owner>|<provider>|<kind>`, where kind is `oauth_token` or `api_key`. It is a fixture shared with C6: `tests/fixtures/provider_credential_envelope.json`, built from a test key only.
- **Routes:**
  - `GET /api/v1/bridge/self/provider-credential` returns the envelope with its `version` (ETag).
  - `PUT /api/v1/bridge/self/provider-credential` accepts writes only from the owner's **remote** bridge that the active record names (`is_remote_bridge` and `unlock_allowed`). It is owner-bound and audited.
  - C6's browser flow writes through its own user route to the same table.
- **Use:** the bridge opens the envelope with the keyring and keeps the credential in memory. It **refetches on every agent launch** with `If-None-Match`, so a re-login applies without a restart. It injects `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY` into the agent env only. The credential is never on disk or in the blob.

**In-bridge `claude setup-token`:**
- **First step:** verify that it runs headless. If it does not, **stop and block on the coordinator** (the brief's fallback to the user).
- **Where it runs:** in a **private PTY owned by the bridge process**, not ham-pty-host and not a shell session. Nothing from that PTY is relayed or kept as scrollback.
- **As whom:** the bridge uid (`heimdall`), with a **fresh `HOME`** (`~heimdall/setup-home/<run id>`, 0700) and an **empty 0700 working directory**, both created for the run and deleted after it. The env is cleared except `PATH`, `HOME`, `TERM` and `LANG`. `box` cannot write either directory, so the claude CLI loads no agent-planted settings, hooks or MCP config. The agents' Claude home (§3.5 bootstrap) is never used by this process.
- **What the browser sees:** only the authorisation URL, matched by a fixed pattern, plus fixed status words.
- **The code the user pastes** reaches the bridge as a sealed device message (like unseal), and the bridge writes it to the PTY.
- **The token:** the bridge buffers the PTY output until the process exits, parses the token from the whole buffer (so a token split across chunks is still found), seals it, PUTs only the envelope, and wipes the buffer.

### 3.6 Agent uid separation
**Users:**
- The entrypoint runs as root. The bridge runs as `heimdall` (uid 1000); agents and ham-pty-host run as `box` (uid 1001).
- **CAP_SETUID** is held only by a minimal **root uid helper**, a child of the entrypoint. It accepts requests on a socket from uid 1000 only (`SO_PEERCRED`), runs a fixed argv set **as `box` only** with a fixed env, and has no other capability. It starts ham-pty-host as `box` and runs the box-side git commands below. Nothing else keeps a capability after start.

**Files:**
- Bridge files (config, data, token files, the sealed wrap key, the blob inputs, `local-tokens.jsonl`) are `heimdall` 0700/0600.
- The managed clone, its git dir and the worktrees are **owned by `box`**.

**Git:**
- **The bridge uid never runs git in a box-owned repository** and never sets `safe.directory`.
- Network git (fetch, push, merge push) runs as `heimdall` in a **bridge-owned bare mirror** (`~heimdall/mirrors/<repo>`), on C12.3's wrapper, with config neutralised. Box-side repo config cannot reach it.
- Objects cross between the mirror and the box repo only as **bundle files**:
  - Inbound: the bridge makes a bundle from the mirror; `box` fetches from it.
  - Outbound: `box` makes a bundle of the branch; the bridge fetches from it into the mirror. **Hand-off:** `box` writes the bundle in its own spool directory. After the `box` command has exited, the root helper moves it into a root-owned hand-off directory (`root:heimdall 0750`, file 0640) that `box` cannot write, and only then gives the bridge the path. `box` cannot swap the file after the hand-off.

  `git fetch <bundle>` reads a data file and runs nothing in the source repo.
- Worktree creation, commits and merges inside the box repo run as `box` through the helper, with no token in their env.

**ham-ctl:** agents still run ham-ctl as `box`. Its socket accepts `box`; the token-bearing work happens in the bridge.

**Local bridges** are unchanged; all of this is remote mode only.

### 3.7 Drain on SIGTERM (30 s budget)
| Step | Who | Budget | Notes |
|---|---|---|---|
| 1. Stop taking work | bridge | at once | lease pulls and agent launches refused |
| 2. Quiesce agents | 3.1: the bridge signals them directly (same uid until 3.4); 3.4: the helper as `box` | 5 s | SIGTERM, then SIGKILL at 5 s |
| 3. WIP commit + bundle | helper as `box` | 3 s **in total**, all worktrees **in parallel** | `git add -A` (untracked files included, ignored files left out), a commit with the trailer `Heimdall-WIP: <task_id>`; no token. A commit or bundle that fails or runs out of time is reported `wip_commit_failed` |
| 4. Push WIP | bridge in the mirror | until t = 18 s | C12.3 wrapper, per-task timeout; unfinished pushes are reported |
| 5. Save state | bridge | starts by t = 18 s at the latest, 8 s reserved | always runs, even if step 4 timed out |
| 6. Exit 0 | bridge, then PID 1 | 4 s margin | |

- **Which worktrees:** every worktree of a task this bridge holds (active lease or waiting claim) that has uncommitted changes or unpushed commits. They are pushed to `heimdall-wip/<task_id>`.
- **Token:** C12.2's authorised set must include "drain push of a task held on this bridge, active or waiting". This is a recorded requirement on C12.2. If the mint is refused, the outcome is reported (below), never silent.
- **Workflow files:** if the WIP touches `.github/workflows/`, it cannot be pushed with a contents-only token (C12 §3.5; the `workflows:write` decision is still the user's). The outcome is reported as `workflow_files_not_pushed`.
- **Branch update:** `heimdall-wip/<task_id>` is updated with a **forced push with lease** of that one ref only (`--force-with-lease=refs/heads/heimdall-wip/<task_id>:<the tip the mirror last fetched>`). C12.3's wrapper allows a forced update only on `refs/heads/heimdall-wip/*`. A restore resets the WIP commit away, so the next drain's tip is not a descendant; the forced update keeps every later drain working. The branch is deleted after the task's next delivery push.
- **Reporting:** `POST /api/v1/bridge/self/wip-report {task_id, outcome, branch, head, wip_commit}`, where outcome is `pushed`, `push_failed`, `mint_refused`, `workflow_files_not_pushed`, `wip_commit_failed` or `timed_out`. `head` is the task's real head before the drain. `wip_commit` is the WIP commit id, or null when the worktree had only unpushed commits and nothing uncommitted. These are enum values, no prose. The hub records them on the task as a structured facet and shows a warning card unless the outcome is `pushed`, so the user is never told work is safe when it is not.
- **Restore:** when a worktree is recreated for a task whose last report is `pushed`, the bridge fetches `heimdall-wip/<task_id>` into the mirror and bundles it to `box`. `box` creates the worktree at the fetched tip. **Only if the tip equals the reported `wip_commit` and carries the `Heimdall-WIP` trailer**, it mixed-resets to the tip's parent (the reported `head`), so the changes are uncommitted again as before the drain. Otherwise (only unpushed commits) nothing is reset and the head is exactly the reported `head`.
- **Clone on start:** nothing is pre-cloned. The first lease for a project after a start clones into the mirror with C12.3's mint, then bundles to `box`.
- **Measured:** C0 saw a 3.0–3.4 s stop with nothing to push.

## 4. Increments
| # | Task | Scope | Tests (named) | Depends · stop |
|---|---|---|---|---|
| **3.1** | **Remote mode, state blob, saves, drain skeleton** | `remote-entry` (env overwrite, clean-env fork, fd-3 values, signal forwarding, reaping); `remote_mode.odin`; `remote_state.odin` (allowlist tar, restore, serialised saver with dirty flag, 409/5xx/413 rules, fallback restore); refresh hook in `bridge_renewal_finish_published`; SIGTERM drain steps 1, 2, 5, 6 (no WIP yet); widened deny list | `bridge /proc/self/environ holds no bootstrap value after start` · `PID 1 env values are overwritten` · `agents never see HEIMDALL_PAIR_/STATE_/BOOT_/START_ID` · `restore 200 unpacks exactly the allowlist` · `404 with PAIR values is first boot` · `save after refresh publish, never inside commit_pair` · `lost PUT response resends the same bytes (200 repeated)` · `409 with current adopts current+1 and the next save lands` · `save failing with 5xx is retried and lands before exit` · `concurrent save triggers produce increasing generations` · `blob over 6 MiB warns, over 8 MiB is pruned then refused` · `fallback restore with a spent refresh token ends in needs_reenroll, no loop` · `SIGTERM via PID 1 stops agents, saves, exits 0 within budget` (fake state server + fake agents) · `a save that failed is retried without a new trigger` | C2.4. Stop if the refresh path cannot be hooked without changing its crash-recovery order. |
| **3.2** | **Remote enrolment, first pin, unlock, report** | non-interactive enrol (remote kind, S from fd 3, armed pair keys, wrap keypair, no reissue or restart); first pin only by unseal v2 with `pair_mac`; vault-wrap unlock against the pinned root; wipe of S and pair keys. Hub: migration 397 (`start_id`, `boot_verifier`); C7a start thread stores the start answer; report endpoint with a rate-limited status read for unknown `start_id`; clearing rules | `first boot enrols as remote_bridge with the browser's S and saves the pin` · `pair key MAC uses the remote payload` · `first pin without a valid pair_mac is refused (remote kind)` · `a hub-substituted root on first boot is refused` · `vault-wrap unlock with no pinned root is refused` · `S and pair keys are never in the blob or on disk` · `enrolment not approved before the code expires exits without a report` · `restart unlocks from wrap + hub half + state secret with no device online` · `wrong state secret or hub half fails unlock and reports` · `epoch floor and chain kind are enforced` · `after unlock the hub lists the remote bridge as MCP-eligible` · hub: `report with the right boot token -> needs_reenroll (audited)` · `report from an enrolment-started container is accepted` · `report after a rollout restart is accepted` · `a boot token of an earlier start is refused` · `another bridge / a local bridge / no token / wrong start_id refused alike` · `unknown start_id triggers at most 1 status read per owner per 10 s and 6 per minute` · `verifier cleared on disabled and needs_reenroll` · `410 and 404-without-PAIR are reported` | 3.1, C7a. Stop if the hub half cannot be read right after the approval commit (ordering). |
| **3.3** | **Provider home, ACP, sealed Claude credential, setup-token** | provider-home bootstrap each boot; migration 398 + GET/PUT routes + envelope fixture shared with C6; open and inject on each launch (`If-None-Match`); setup-token in a private PTY: URL-only relay, sealed code in, token parsed from the whole buffer, sealed and PUT (or a documented headless blocker) | `claude home has onboarding and trust after every boot` · `sealed credential reaches CLAUDE_CODE_OAUTH_TOKEN of a launched agent and nothing on disk or in the blob` · `API key variant` · `upload from a local bridge or another owner refused` · `the hub stores and returns ciphertext only` · `a re-login is used by the next launch without a restart` · `token split across PTY chunks never reaches the relay` · `nothing but the URL and status words leaves the setup PTY` · `setup-token yields a sealed envelope; the token is never shown, logged or written` (or the blocker) · `agent-planted claude settings are not loaded by the setup-token process` | 3.2. Stop and block if setup-token cannot run headless. |
| **3.4** | **Agent uid separation** | root uid helper (`SO_PEERCRED`, box only, fixed argv and env); ham-pty-host as `box`; box-owned clone and worktrees; bridge-owned bare mirror; bundle transfer both ways; git in the box repo only as `box`; file modes | `agent-planted repo config (fsmonitor, clean filter, sshCommand, credential helper) never executes as the bridge uid on WIP commit, push, fetch or merge` · `the bridge never sets safe.directory and never runs git in a box-owned repo` · `agent cannot read /proc/<bridge pid>/environ, the bridge keyring, the sealed wrap key, the blob inputs or local-tokens.jsonl` · `the uid helper refuses any caller but uid 1000 and any target but box` · `box cannot replace an outbound bundle after the hand-off` · `quiescing agents moves to the helper (drain still stops them within 5 s)` · `agents still read and write their worktrees` · `an agent can still run ham-ctl (lease next, submit) as box` · `local bridges unchanged` | 3.1. Stop and ask if the bridge's existing git paths (fetch, merge push) cannot move onto the mirror and bundles inside this increment, or if ham-pty-host needs changes beyond being started as `box`. |
| **3.5** | **Image and local container run** | `scripts/remote-bridge/Dockerfile` (deploy/ is dockerignored) with the release bundle, the claude CLI, a pre-installed ACP adapter, the two users and `remote-entry`; clone on first lease into the mirror; a local harness: podman + a fake Worker state server + a local hub | `cold boot to hello in a local container` (time recorded, C0 change 8) · `stop/start unlocks with no device online` · `clone a test repo on the first lease` · `podman stop drains, saves and exits 0 inside the deadline` · `blob size recorded` | 3.1, 3.2, 3.3, 3.4 (both env locks, §3.1 and §3.6). Stop and ask if the kernel user keyring is unavailable in the container runtime, or the helper cannot change uid there. |
| **3.6** | **Drain-time WIP push and restore** | drain steps 3–4 with the budget split; WIP report route and task facet + card; restore on worktree re-creation; WIP branch clean-up | `a drain never loses uncommitted work: drain with changes, start, the worktree contains them uncommitted` · `WIP push failure is reported to the hub per task` · `drain with a waiting claim still pushes or reports` · `workflow-file WIP is reported, not silently dropped` · `a push past t = 18 s is reported timed_out and the state is still saved` · `drain with only unpushed commits restores the same head, nothing is reset` · `two drains in a row with no delivery push between them both end pushed and restore the latest work` · `untracked files are restored; ignored files are not committed` · `a WIP commit that fails or times out is reported wip_commit_failed` · `several worktrees fit the 3 s WIP step in parallel` | 3.5, C12.3; C12.2 includes the drain authorisation. Stop and ask if C12.3's wrapper cannot push a branch for a task outside C12.2's authorised set, or if the push cannot fit the drain budget. |

**Dependencies:** 3.1 → 3.2 → 3.3 → 3.5 → 3.6, with 3.4 after 3.1 and before 3.5. C7.2 depends on 3.5.

**Recorded on other tasks when this plan is approved:**
- **C7a:** its start answer is persisted by 3.2.
- **C12.2:** authorise the drain push for held tasks.
- **C6:** shares the credential envelope fixture and table.
- **C12.3:** its wrapper allows a forced update with lease only on `refs/heads/heimdall-wip/*`.
- **C3 itself (for the user approving C3):** "a drain never loses uncommitted work" is delivered as **pushed, or reported with a warning card** when the push cannot happen (mint refused, push failed, timed out, WIP commit failed, workflow files with a contents-only token).

**C3's acceptance mapping:**

| Acceptance item | Increments |
|---|---|
| boot, drain, restore | 3.1, 3.5 |
| WIP push + clone | 3.5, 3.6 |
| credential | 3.3 |
| unlock after stop/start | 3.2, 3.5 |
| setup-token | 3.3 |
| a drain never loses uncommitted work (pushed, or reported with a card) | 3.6 |

## 5. Risks
- **setup-token headless:** unknown; checked first in 3.3, with a blocker path.
- **Mirror and bundles (3.4):** moves existing bridge git paths in remote mode; it has a stop condition.
- **Drain budget:** a large WIP push may not fit 18 s. It is reported `timed_out` and the state save is protected.
- **Blob size:** C0 measured about 1.6 MB; the allowlist keeps it bounded.
- **Ready time:** C0 measured 15–28 s against a target under 8 s; 3.5 records it and does not promise it.
