# C11 delivery plan: increments, each verified by Spec Reviewer (Fable)

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 2** · implements REQ-CLD-11 of the approved plan P-cloud3 (`task_18f37d1d3f21bde7`, §4.1–§4.2)*

Where to read it: the repo (`docs/plans/c11-remote-bridge-increments.md` on this task's branch) and the plan facet `facet:task_18f37f38bd4f7a1d:<attempt>:plan`.

**rev 2 changes (Spec Reviewer round 1):**
- per-increment files, out-of-scope items, named tests and stop conditions;
- a coverage table (§4);
- the lib→hub kind coupling and where the hub opens (§3);
- the `"bridge"` guard audit assigned to increments;
- C11.1's real status.

## 1. Why increments
The user asked on 2026-12-22 (`msg_18f37f1b6e3c4a82`, `msg_18f37f1fe6816785`) for two things:
- build C11 in increments, each verified by Spec Reviewer (`agt_18f24e369789f04b`, Fable);
- have this plan reviewed too.

**Every increment:**
- is one task on its own branch, merged into `feat/sandboxed-agents` only when approved;
- leaves the build and all existing tests green;
- **changes nothing for existing `browser`, `bridge` or `recovery` devices**.

## 2. Design (from P-cloud3 §4.1–§4.2, unchanged)
- **The kind.** `remote_bridge`: `kind_policy = {receives_wrap}` only. It cannot approve, count as an approver, or be root. A local `bridge` still gets **no** standing wrap.
- **Its approval looks like a browser approval.** `subject_ecdh_pub` is the bridge's **persistent wrap key**, with `subject_wrap_alg` set. `wrap_sha256` covers a keyring wrap at version+1. The revoke and rotate coverage checks then include it through `kind_policy`.
- **Pairing.** The context kind is `remote_bridge`, and `key_mac` covers `identity|ecdh|wrap|challenge`. The **browser** draws S and `pair_salt`, and S goes only to the Worker (C2). The browser verifies `key_mac` before it signs the approval or seals any wrap. The bridge still demands `pair_mac` on first pin, against the kind it enrolled as.
- **Split wrap key.** The hub keeps a 32-byte per-remote-bridge hub half. It releases the half together with the current wrap only to an authenticated boot of an approved, non-revoked, enabled remote bridge, and audits each release.

## 3. The lib→hub kind coupling (found in the C11.1 review)
The hub takes kind validity and wrap eligibility from the vault lib (`domain.vault_kind_valid`, `vault_kind_policy`, `src/hub/domain/vault_directory.odin:225-231`). So adding a kind to the lib opens the hub unless the hub's bridge guards cover it.

- **Closed in C11.1.** The hub guards (`verify_request` `.Self` and `.Approved`, `register`, `approve` in `vault_directory/service.odin`) now refuse **every bridge-like kind** (`vault.device_kind_id_is_bridge`). The bridge grant commit still requires `subject_kind == "bridge"`. Test: `test_vault_remote_bridge_kind_not_enrollable_yet` (register is refused and leaves no pending row; the grant commit is refused).
- **Opened in C11.3, and only on the grant path.** `check_bridge_approval` and the commit accept `remote_bridge` there. The browser-style path stays closed permanently.
- **The guard audit is split by increment:**
  - **C11.2** covers every UI `'bridge'` match (`vaultDirectoryVerify.ts:368,495,603,619`, `vaultDeviceFlows.ts`, `devicesPanelModel.ts:103`, `DevicesPanel.tsx:188`, `SecureForm.tsx`, `mcpWorker.ts:58`).
  - **C11.3** covers every hub and bridge literal `kind == "bridge"`:
    - hub: `mcp_bridge.odin:35`, `channel_vault_authority.odin:55`, `mcp_worker_handlers.odin:59`, `device_auth_handlers.odin:344,382,430,458,461`;
    - bridge: `secure_form.odin:262`, `control_job.odin:96`.
  
  Each audited site gets a recorded decision: widen to bridge-like, keep `"bridge"` only, or not applicable.

## 4. Coverage: every P-cloud3 §4.1–§4.2 clause → increment
| Clause | Increment |
|---|---|
| New kind `Remote_Bridge`: receives_wrap only; local bridge gets no wrap | **C11.1** (lib), C11.2 (TS), C11.3 (hub enforcement) |
| `key_mac` over identity + ECDH + **wrap** key + challenge | **C11.1** (lib + vectors), C11.2 (TS) |
| The browser draws S; S never reaches the hub | **C11.5** (UI). Worker transport is **C2** |
| The browser verifies `key_mac` before signing or wrapping | **C11.5** |
| The bridge demands `pair_mac` on first pin, for its own kind | **C11.1** (`bridge_chain_verify` `expected_kind`). The bridge calling it with `.Remote_Bridge` is **C3** |
| Worker origin pinned in the UI build; one-time ticket scope | **C2** (endpoint) + **C6** (UI config). Not C11 |
| Hub Worker credential limited to start/stop/status/destroy | **C2**. Not C11 |
| Standing wrap; rotate and revoke must cover remote bridges | **C11.3** (hub), **C11.5** (browser fan-out) |
| Bridge fetches its current wrap at boot; missed epochs caught up | **C11.4** (hub endpoint), **C3** (bridge fetch and unlock) |
| Split key: hub half, release conditions, audit, cut-off on disable | **C11.4** (hub). Sealing the wrap key under KDF(state secret, hub half) is **C3** |
| Same-operator trust statement | **C11.5** (docs), **C6** (settings copy) |
| Tests: substituted key refused (browser) | C11.1 (MAC level), **C11.5** (flow level) |
| Tests: first unseal without `pair_mac` refused | Existing `test_pairing_bridge_first_pin` + **C3** for the remote kind |
| Tests: `bridge` never gets a standing wrap | C11.1, **C11.3** |
| Tests: Worker credential 403 except on allowed routes | **C2** |
| Tests: revoked remote bridge cannot fetch; rotation skipping it refused | **C11.4**, **C11.3** |

## 5. Increments

### C11.1: shared Odin vault lib (`task_18f37eb234574068`)
- **Status:** round-1 changes requested; rework submitted (`ea664e457` on top of `0e93b9ff2`). **Not yet a stable base**: C11.2 starts only after it is approved.
- **In scope:**
  - `src/lib/vault/{statement,pairing,bridge_chain}.odin` and the vectors generator plus fixture (additions only);
  - the hub guards in `src/hub/service/vault_directory/service.odin` (keeping the hub closed, §3).
- **Out of scope:** opening any hub path, the UI, and the bridge runtime.
- **Tests:**
  - `test_algorithm_allowlists_reject_unknown` (policy);
  - `test_pairing_remote_bridge_vectors`;
  - `test_bridge_chain_remote_bridge_kind_is_bound`;
  - `test_vault_remote_bridge_kind_not_enrollable_yet`;
  - `gen_vault_v2_vectors.mjs --check`.
- **Depends on:** this plan.
- **Stop when:** Spec Reviewer approves (the user is also a reviewer).

### C11.2: UI vault mirror (`task_18f37f38d860d66c`)
- **In scope:**
  - `src/ui/utils/vaultStatements.ts` (kind and policy);
  - `vaultPairing.ts` (`pairRemoteBridgePayload`, `remote_bridge` context and `key_mac` kind);
  - `vaultDirectoryVerify.ts` (accept `remote_bridge` exactly where the lib does, with `expected kind` semantics matching `bridge_chain_verify`; `wrapRecipients` includes approved remote bridges);
  - the UI half of the guard audit (§3).
- **Out of scope:** new flows, network calls, and the hub.
- **Tests:**
  - `tests/ui_vault_pairing_test.ts`: the `remote_bridge` vector, a substituted wrap key fails, a plain-bridge payload fails;
  - `tests/ui_vault_keyring_test.ts`: policy;
  - `tests/ui_vault_directory_verify_test.ts`: `wrapRecipients` includes a `remote_bridge` and never a `bridge`; the remote proof verifies only as remote;
  - the full `npm test` vault globs stay green.
- **Depends on:** C11.1 approved.
- **Stop when:** Spec Reviewer approves.

### C11.3: hub enrolment and approval with a standing wrap (`task_18f37f3917576cfd`)
- **In scope:**
  - `device_auth/{bridge_grant,grant_store,service}.odin`;
  - `transport/http/device_auth_handlers.odin` (`/device/authorize` takes the kind and `wrap_public_key`; `pair_key_mac` over the remote payload);
  - `vault_directory/service.odin` (`check_bridge_approval` and `commit_bridge_approval` for `remote_bridge`: `subject_ecdh_pub == grant wrap pub`, `subject_wrap_alg` set, a wrap required and checked with `check_wrap`, the wrap stored at commit);
  - `app/wiring.odin` minter;
  - any migration needed for grant columns;
  - the hub and bridge half of the guard audit (§3).
- **Out of scope:** the wrap fetch endpoint, the hub half, UI flows, and the bridge runtime.
- **Tests (named in the submission):**
  - a remote approval without a wrap → refused;
  - a remote approval naming a different wrap key than the grant → refused;
  - a `bridge` approval carrying a wrap → refused;
  - `/device/authorize` with a `key_mac` over a substituted wrap pub → the grant cannot be approved;
  - revoke or rotate missing an approved `remote_bridge` → refused, and with it → accepted;
  - the existing `test_vault_bridge_entry_lifecycle` and `tests/device_auth_*` pass. On macOS, link those with the static native libs.
- **Depends on:** C11.2.
- **Stop when:** Spec Reviewer approves.

### C11.4: hub wrap fetch and split-key hub half (`task_18f37f3931f41fa8`)
- **In scope:**
  - a migration (hub half per remote device, plus an audit table or event);
  - generating the half in `commit_bridge_approval` for `remote_bridge`;
  - `GET /api/v1/bridges/self/vault-wrap` (bridge-token auth) returning `{wrap, hub_half}` only when the device is Approved, not revoked or retired, and the bridge is enabled;
  - an audit record per release;
  - deleting the half on revoke and disable;
  - redaction (the half never appears in logs or other responses).
- **Out of scope:** the bridge consuming it (C3) and the Worker (C2).
- **Tests:**
  - a local bridge gets 403;
  - a revoked, retired or disabled remote bridge → refused;
  - each release writes an audit row;
  - the response wrap is the current epoch's;
  - the half is absent from the device list and directory responses and from logs.
- **Depends on:** C11.3.
- **Stop when:** Spec Reviewer approves.

### C11.5: UI flows and docs (`task_18f37f394d1bc84e`)
- **In scope:**
  - a UI service API (for C6) that draws S and `pair_salt` and keeps S in memory;
  - an in-memory approval that resolves the grant by lookup, verifies `key_mac` over the remote payload, builds the `remote_bridge` approval with a wrap sealed to the verified wrap key, and delivers `pair_mac`;
  - rotate and revoke fan-out covering remote bridges (`deviceVault.ts`, `vaultDeviceFlows.ts`);
  - docs: the vault model doc (new kind, split key, trust statement).
- **Out of scope:** settings UI (C6) and the Worker call (C2).
- **Tests:**
  - a hub-substituted identity or wrap key → refused before any signature or wrap (no POST observed);
  - the approval carries a wrap that opens with the wrap private key;
  - rotation includes the remote bridge;
  - S never appears in any request to the hub (request recorder).
- **Depends on:** C11.4.
- **Stop when:** Spec Reviewer approves. C3 and C6 then unblock.

## 6. Boundaries with other tasks
- **C2 (Worker):** the enrolment endpoint that carries S, the one-time ticket, the pinned origin on the Worker side, and the limited hub credential.
- **C3 (bridge):**
  - the persistent wrap key;
  - sealing it under KDF(state secret, hub half);
  - fetching the wrap and hub half at boot;
  - calling `bridge_chain_verify(..., .Remote_Bridge)`;
  - consuming the preset S;
  - the remote-kind first-pin test.
- **C6 (settings):** the UI that calls C11.5's API, the pinned Worker origin in the UI build config, and the settings copy.

## 7. Review rules and escalation
- C11.2–C11.5 are reviewed by Spec Reviewer (Fable). C11.1 also lists the user.
- Each submission names its commits, commands, results and the tests above. The user can review any increment.
- If an increment shows the design is unsound (a path that gives a `bridge` a wrap, or lets the hub learn S), I stop and block on the user.
- If this plan changes, it is resubmitted here.
