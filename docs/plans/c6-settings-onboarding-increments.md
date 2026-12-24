# C6 delivery plan: Settings › Remote bridge and browser-only onboarding

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 4** · plan task `task_18f38e1dd052d5c9` · C6 `task_18f344717cdb32a0` · REQ-CLD-5/9/10/13 · P-cloud3 §3 G9/G10/G12, §4.1–§4.3, §5 · D1 = GitHub App only (user decision) · **shared rules: `docs/plans/cloud-shared-rules.md`** (tables, `drain` and holds, admission, the Claude login contract) · reviewed increments, each verified by Spec Reviewer (Fable).*

**Rev 4** answers round 3:
- the device approval is tied to the enrolment marker by nonce, and the expiry pass and takeover win the marker by compare-and-set before they destroy anything (§3.1);
- Enable calls `admission` (6.1 depends on C4.1), and the hold-dependent parts move to 6.5;
- every Enable refusal is checked before anything is destroyed;
- the destroy retry belongs to C6's own expiry pass;
- the hub files in scope are named.

**Rev 3** answered round 2:
- the enrolment marker lives in two columns, migration 402 (shared rules §1);
- the login code's AAD uses an `expires_at` that the start frame now carries (shared rules §5);
- an expired marker and a failed destroy each have an owner;
- the Worker's answers are fully mapped;
- Stop works from sleeping and starting, and a Claude login clears `user_stop`;
- Stop now and the settings routes move to 6.5, so Enable and Disable (6.1, 6.2) no longer wait for C4 and C5.

This plan depends on `docs/plans/cloud-shared-rules.md`, which reached feat with the C4 plan; this branch includes it.

**Rev 2** answered round 1:
- re-enable and Set up again attach to the record's `bridge_id` (§3.2);
- the ceremony destroys any container first, can be cancelled, maps the Worker's answers, and resolves two tabs (§3.2);
- disable's signed revoke is resumable and visible (§3.3);
- REQ-CLD-13 is held for the whole life of the bridge, not just at Enable (§3.1);
- Stop now goes through `drain` with a `user_stop` hold (§3.3);
- the login contract is the shared one (§3.4);
- C6 owns no table (§4);
- New Project follows the bridge kind (§3.6);
- the minor points.

## 1. What C6 delivers
- **Settings › Remote bridge:**
  - status;
  - **Enable** (the C11 browser-drawn pairing, attached to the same bridge when one exists);
  - **Disable** (destroy, revoke, delete the credential), resumable;
  - **Stop now** (held down until you start it);
  - **Set up again** for `needs_reenroll`;
  - limits, idle stop and alert settings (stored in C5's table, enforced by C5), and usage (C5);
  - copy stating the Cloudflare exposure (P-cloud3 §4.2).

  The MCP toggle stays hidden until C7.
- **REQ-CLD-13:** the hub refuses Enable, and refuses the remote device's approval commit, unless the signed directory has an approved Recovery device with a wrap at the current epoch. While a remote bridge is enabled, it refuses to revoke the last such device.
- **Claude only** on remote bridges, with login by subscription (the shared contract with C3.3) or by an API key sealed in the browser; status, replace and remove.
- **Git:** the GitHub App connection (C12; D1 = App only, so no pasted-token form).
- **Onboarding:**
  - Getting Started offers "Use a cloud bridge";
  - "No bridge online" offers **Start remote bridge**;
  - New Project uses repo-URL mode for a remote bridge.

  Launch and Create Chain are C4.4.

## 2. Facts from the code
- **Settings:** sections are `SETTINGS_CATEGORIES` (`SettingsModal.tsx:34-110`) with `renderTabContent` (:260-301). Models to follow: `BotsPanel.tsx`, `GitHubConnection.tsx`.
- **Pairing (C11.5), not called by any UI:**
  - `drawRemoteBridgePairing(hubOrigin)` and `approveRemoteBridgeEnrollment(pairing, label, onProgress, waitSignal)` (`components/devices/remoteBridgeApproval.ts:15-17`; steps in `utils/remoteBridgePairing.ts:63-77`).
  - **Neither takes a target bridge.** The device-grant approval already supports attaching to an existing bridge with `target_bridge_id` (`service/device_auth/page.odin:120-208`).
- **C1 rules:**
  - Re-enrolment is an attach to the same `bridge_id` through that path.
  - Disable keeps the bridges row, so re-enable is the same attach. C6 drives it (C1 plan rev 3 §3).
  - `on_enrolled` refuses an active record for another bridge (`lifecycle.odin:34-51`).
- **Worker enrol** (`deploy/cloudflare/src/core/enrol.ts`):
  - starts a container and answers `{accepted:true}`;
  - answers **409 `container_active`** while one is running, starting or draining, and **401 `invalid_ticket`** for a bad, expired or used ticket;
  - per the C2 plan, for re-enrolment the hub stops the container first.

  `destroy` hard-stops the container and keeps used nonces.
- **Revoke:** `retire_bridge_identities` is only a hint. An identity stays approved in the signed log until an approved browser signs a real revoke (`vault_directory/service.odin:1052-1056`).
- **Recovery:** device kind `recovery` can approve and receives a wrap (`statement.odin:91-99`). The UI's `hasRecoveryKey` ignores wraps and epochs (`deviceVault.ts:236`). No hub helper checks "an approved recovery device with a wrap at the current epoch".
- **Claude only:** `placement.launchable` is the single check that taskv2 also reaches (through `validate_provider_model_intersection`).
- **Tables:** per the shared rules, C3.3 owns `provider_credentials` (398) and its envelope fixture; C5.1 owns `remote_bridge_settings` and `remote_bridges.hold_reason` (400). C6 creates none.

## 3. Design

### 3.1 Hub API (`/api/v1/remote-bridge`, owner session, owner-bound)
| Route | Does | Refuses |
|---|---|---|
| `GET /remote-bridge` | `{state, failure_kind, bridge_id, label, worker_configured, credential: {kind, updated_at} \| null, recovery_ok, revoke_pending, destroy_pending, enrolment: {pending, expires_at} \| null}`; **from 6.5** also `hold` and `settings` | — |
| `POST /remote-bridge/enable` | **(0) every refusal in the next column is checked first, so a refused call destroys nothing**, including **`admission` (C4.1's hook, ignoring `user_stop`; C5 fills it)**; (1) `worker_destroy` for the owner (idempotent; clears a container from an earlier or cancelled attempt, or a needs_reenroll one); (2) mints a one-time enrol ticket; (3) records the enrolment marker in `remote_bridges.enrol_nonce` / `enrol_expires_at` (migration 402, C6.1). The first Enable for an owner with no row creates it (`remote_bridge.get` makes a `disabled` record). The marker survives a hub restart; the expiry pass (below) cleans up after it. Answers `{ticket, nonce, bridge_slot, attach_bridge_id, expires_at}`, where `attach_bridge_id` is the record's `bridge_id` or `""` (first enrolment), `nonce` is the ticket's one-time nonce (the marker) and `expires_at` is the ticket expiry (RFC 3339) | `recovery_required`, `not_configured`, `already_enabled` (record sleeping, starting, connected or draining), `revoke_pending` (finish the revoke first), `enrolment_in_progress` (an unexpired marker, unless `{takeover: true}`), `rate_limited` (5 per hour), **`paused`, `limit_reached`** (admission; panel copy "Cloud bridges are paused on this hub" / "You have used this month's hours") |
| `POST /remote-bridge/enable/cancel {nonce}` | CAS-clears the marker **only if it still holds that nonce**, then `worker_destroy` and cancels the pending device grant (existing `/bridges/*/enrollment/cancel`) | `not_current` (the marker moved on) |
| `POST /remote-bridge/start` | 6.1: `ensure_started(retry = .Now)` (C4.1; admission applies). **6.5** adds `clear_hold(.User_Stop)` before it, once C5 makes holds real | `Refused(reason)` is passed through |
| `POST /remote-bridge/stop` (**6.5**) | **Stop now:** `remote_bridge.drain(owner, .User_Stop)`, with hold `user_stop`. When connected, that is `connected → draining` first, then `worker_stop`. When sleeping or starting, it sets the hold only, and a starting container is drained by C5's monitor when it connects (shared rules §2) | disabled, needs_reenroll |
| `POST /remote-bridge/disable` | `remote_bridge_disable` (destroy, disabled, revoke tokens, retire hint, hub half deleted), then deletes the sealed provider credential. The answer carries `revoke_pending: true` until the browser's signed revoke lands | — |
| `GET`/`PUT /remote-bridge/settings` (**6.5**) | C5's `remote_bridge_settings` (idle stop, monthly limit, concurrency cap, alert percent), validated | out of range |
| `PUT`/`DELETE /remote-bridge/provider-credential` | C3.3's table and AAD; ciphertext only; audited | AAD owner or provider mismatch, provider ≠ `claude` |
| Claude login routes | per shared rules §4 | per §3.4 |

**Enrol ticket:**
- Signed with the hub's P-256 key from `HEIMDALL_REMOTE_TICKET_KEY_FILE` (PKCS#8). The hub refuses to start with a malformed key; an unset key means Enable answers `not_configured`.
- Payload `{v:1, aud, owner, bridge_slot: "default", exp: now + 9 min, nonce}`, checked against the Worker's fixture. **9 minutes, not 10:** the Worker refuses a ticket whose `exp` is more than 600 s ahead of *its* clock (`TICKET_MAX_AHEAD_S`), so a hub clock even a second ahead would make a 10-minute ticket invalid on arrival; the minute is skew margin (C6.1, `service/remote_bridge/ticket.odin`).
- **Rotation** is documented in 6.1's scope (`deploy/cloudflare/README.md`). It is one key: put the new public key on the Worker, then restart the hub with the new private key. A ticket in flight fails with 401, and the UI starts again.

**REQ-CLD-13 for the whole life of the bridge:**
- `vault_directory.has_current_recovery_wrap(owner)`: the signed directory lists an approved `recovery` device with a wrap at the current epoch.
- Checked at Enable (ticket minting), **and again in the approval commit for a `remote_bridge` device**, so a recovery device revoked after the ticket was minted fails the approval.
- **While a remote bridge is active**, the hub refuses a signed revoke of the last current recovery device (`recovery_required_for_remote_bridge`; the user turns the bridge off first or adds another recovery key).
- 6.1 tests that the existing wrap-coverage check refuses a rotation that omits the recovery device's wrap; if it does not, 6.1 adds that refusal.

**Remote approval binding:**
- The hub refuses a `remote_bridge` device approval whose target is not the record's `bridge_id` when the record names one (new or attached alike).
- **The approval is tied to the marker.** The browser sends the enrol `nonce` it got from `/enable` with the approval (device-approval commit, `bridge_enroll_commit`, `bridge_handlers.odin:545-557`). The commit requires the record's `enrol_nonce` to equal it and be unexpired, and **clears the marker in the same unit of work**. A late, expired or taken-over approval is refused (`enrolment_not_current`).
- **The expiry pass and takeover** first clear or replace the marker by CAS (`WHERE enrol_nonce = <old>`), and destroy the container only if they won. So an approval that committed first is never followed by a destroy of its container state, and a first Enable (record naming no bridge) is covered the same way.

**Claude only:** `placement.launchable` refuses a provider other than `claude` on a `kind = remote` bridge (`remote_claude_only`). The provider-profile relay `PUT /bridges/*/provider-profiles/*` refuses non-`claude` profiles for a remote bridge, and allows `claude` ones.

### 3.2 Enable, re-enable and Set up again (browser)
1. If `revoke_pending`, finish the revoke first (§3.3).
2. `POST /remote-bridge/enable` → `{ticket, attach_bridge_id}`. The hub has already destroyed any container for the owner.
3. `drawRemoteBridgePairing(hubOrigin)` → S, salt, armed keys.
4. `POST <Worker origin>/v1/enrol {ticket, code: S, pair_salt}`. The Worker origin comes from the UI build (`VITE_REMOTE_WORKER_ORIGIN`), never from the hub.

   | Worker answer | UI |
   |---|---|
   | 200 | continue |
   | 409 `container_active` | "A previous attempt is still stopping"; the UI calls `/enable` again once (which destroys) and retries |
   | 401 `invalid_ticket` | "This attempt expired; start again" |
   | 400 `bad_request` | "Something went wrong; start again" (logged with the request id, never S) |
   | 500 `internal` | one automatic retry with a new ticket, then "Your cloud bridge service failed; try later" |
   | network error, including a CORS refusal (the Worker answers **403** when the page's origin is not in `UI_ORIGINS`; the browser reports it as a network failure) | "Could not reach your cloud bridge service. If this keeps happening, the service may not allow this site." Retry. The setup docs and 6.2's test-hub setup list "the hub UI origin is in the Worker's `UI_ORIGINS`" as the first check |

5. `approveRemoteBridgeEnrollment(pairing, label, onProgress, waitSignal, { targetBridgeId: attach_bridge_id })`. C6.2 extends the C11.5 helper (`remoteBridgeApproval.ts` and `remoteBridgePairing.ts` in scope) to pass `target_bridge_id`, so **re-enable and Set up again attach to the same `bridge_id`**. Fleet rows and task pins stay valid, and tasks blocked on `needs_reenroll` resume.
6. **Cancel** or an error → `POST /enable/cancel` destroys the container and cancels the grant. **A closed tab:** the **enrolment expiry pass** (C6.1, run on each reaper sweep) finds a marker past `enrol_expires_at` while the record is still `disabled` or `needs_reenroll`. It CAS-clears the marker (by nonce), and only if it won calls `worker_destroy` and cancels the pending grant. S lives only in that tab's memory and is dropped.

**Two tabs:** the second gets `enrolment_in_progress` and offers **Take over**, which calls `/enable {takeover: true}`: destroy, new ticket, the old grant cancelled. Only one device approval can commit (the binding in §3.1).

**Set up again** (`needs_reenroll`):
1. Revoke the old device (signed, with a rotation), resumable as in §3.3.
2. Run steps 2–6 with `attach_bridge_id`.

### 3.3 Disable, Stop now
**Disable:**
1. A confirmation names what is deleted.
2. `POST /remote-bridge/disable` (hub part).
3. The browser signs the revoke of the remote device (a rotation).

If step 3 does not happen (tab closed, vault locked, or this browser is not an approver), `GET /remote-bridge` reports `revoke_pending`: the record is disabled or `needs_reenroll` while the signed directory still lists an approved `remote_bridge` device for that bridge. The panel prompts "Finish turning off: approve on an unlocked device", and Enable completes it first. Until then the device cannot unlock (its hub half is deleted and its tokens are revoked), but rotations must still wrap to it; the prompt says so.

**Destroy failure on Disable:** `remote_bridge.disable` still moves to `disabled` and keeps `last_error` (`lifecycle.odin:192-199`). `GET` reports `destroy_pending` and the panel shows "Turning off: removing the container". **C6.1's expiry pass** also retries `worker_destroy` on each sweep while `destroy_pending` (disabled with a destroy `last_error`), and clears it on success. No cross-plan dependency. The container cannot unlock meanwhile (tokens revoked, hub half deleted), so the copy's "cuts it off at once" holds for access.

**Stop now (6.5):** `POST /remote-bridge/stop` → C5's `drain(owner, .User_Stop)`, which sets hold `user_stop` (also from sleeping or starting). New placements are refused through admission (`remote_user_stop`), and nothing restarts the bridge until the owner starts it:
- **Start** in the panel;
- **Retry** or **Start** on a card;
- a launch the owner makes in the UI.

Tasks wait with that reason and its card ("Your cloud bridge is stopped. **Start**").

### 3.4 Claude login
- **API key:** typed into a password field, sealed in the browser with `sealVaultEnvelope` and C3.3's AAD, then `PUT /provider-credential`. Replace is the same route; remove is `DELETE`.
- **Subscription:** the **shared rules §4 contract** (frames, statuses, routes; C3.3 owns the fixture `docs/fixtures/claude_login_frames.json`). C6.3 adds:
  - **Callers:** the owner's session only. One login at a time (a second `POST` answers `login_in_progress` with its `login_id`).
  - **Sealed code binding:** per shared rules §5. `claude_login_start` carries `expires_at`, and the browser seals with AAD `heimdall-claude-login-code-v1|<owner>|<bridge_id>|<login_id>|<expires_at>`. The bridge rebuilds it from its own owner and bridge_id plus the start frame, and refuses a code for another login, bridge or owner, or after `expires_at`.
  - **Relay:** the hub relays only a `url` matching the contract's pattern, and fixed statuses.
  - **Ending:** a 10-minute timeout, cancel, or the bridge draining mid-login ends the login. The bridge kills its private PTY and deletes the setup home (C3.3); no credential is written.
  - **Starting:** the login is an owner UI action. It **clears `user_stop`** first (shared rules §2), then starts the bridge if needed (`ensure_started(.Now)`; other admission refusals answer `refused` with the reason).
  - **Fallback:** if C3.3 hits its headless blocker, the option is hidden and the fallback copy shown.
- **Status** shows `kind` and `updated_at`, never the value.

### 3.5 Limits, usage and alerts
- The form edits C5's `remote_bridge_settings`. **No limit exists only in the UI:** every limit is enforced by C5 through admission.
- Usage and alerts come from C5's `GET /remote-bridge/usage`. "Limit reached" comes from C5 and shows C4's `remote_limit_reached` card with C5's **Raise limit** / **Wait**.
- **Size** is shown read-only (`standard-1`). This is a decision for the user to confirm (asked); a per-user size is not in this milestone.

### 3.6 Onboarding
- **Getting Started:** the bridge step offers "Use a cloud bridge" → Settings (when the build has a Worker origin), and is done once enabled.
- **No bridge online:** with an enabled remote bridge, the primary action is **Start remote bridge** (`POST /remote-bridge/start`, then wait for connected). With none, the action is "Use a cloud bridge".
- **New Project:** **repo-URL mode whenever the user has no local bridge, or the chosen bridge is remote** (connected or not). The folder picker is hidden for a remote bridge, because its disk is not kept. With a local bridge chosen, the folder picker stays as today.

### 3.7 Copy (P-cloud3 §4.2)
Plain words:
- The bridge runs in our Cloudflare account and unlocks without your browser.
- A dump of Cloudflare storage alone, or of the hub database alone, cannot open your vault.
- Code we run inside our Cloudflare account could; the same is true of the web app's code today.
- Turning it off cuts it off at once.

## 4. Increments
| # | Task | Scope | Tests (named) | Depends · stop |
|---|---|---|---|---|
| **6.1** | **Hub API, enrol ticket, REQ-CLD-13, Claude only** | **Hub files:** `transport/http/remote_bridge_handlers.odin` (new) + `app/wiring.odin` routes; `service/remote_bridge/enable.odin` (new: marker CAS, ticket, expiry pass, destroy retry); `service/vault_directory/service.odin` (`has_current_recovery_wrap`, last-recovery guard); the device-approval commit (`transport/http/bridge_handlers.odin` `bridge_enroll_commit`, nonce check); `placement/eligibility.odin` (`remote_claude_only`) and the provider-profile relay; migration `remote_bridge_007_enrol_marker.sql`. Routes in §3.1 except login, stop and settings; enrolment expiry pass; ticket signer, config, README rotation; enrolment marker, takeover and cancel; `has_current_recovery_wrap` at Enable and in the remote approval commit; last-recovery revoke guard; remote approval binding to the record's `bridge_id`; `remote_claude_only` in `launchable` and the profile relay; `revoke_pending` detection | `enable refused without an approved recovery device at the current epoch` · `a recovery device wrapped at an older epoch does not count` · `remote approval refused when the recovery device was revoked after the ticket was minted` · `revoking the last current recovery device is refused while a remote bridge is active` · `a rotation that omits the recovery wrap is refused` · `ticket verifies against the Worker fixture` · `enable destroys any running container first` · `enable after a cancelled attempt succeeds` · `a second enable while one is pending answers enrolment_in_progress; takeover destroys and re-mints` · `a remote approval for a bridge other than the record's is refused` · `disable destroys, revokes, retires and deletes the credential; GET shows revoke_pending until the signed revoke` · `a failed destroy shows destroy_pending` · `the first enable for an owner with no record creates it and mints` · `a closed tab: after the marker expires the expiry pass destroys the container and cancels the grant` · `a hub restart during a ceremony keeps the marker; expiry still cleans up` · `an approval after the marker expired is refused` · `an approval racing the expiry pass never leaves an enrolled record without its container state` · `the first tab's approval after a takeover is refused` · `enable on an active bridge is refused and destroys nothing` · `enable is refused while admission says paused or limit_reached (fake hook) and destroys nothing` · `the expiry pass retries a failed destroy and clears destroy_pending` · `start runs ensure_started(.Now)` · `credential PUT stores ciphertext only; wrong AAD or non-claude refused` · `non-claude refused on a remote bridge in launch and the profile relay; claude allowed; local bridges unchanged` · `all routes refuse another owner` | C1.3, C7a, **C4.1** (admission, `ensure_started(retry)`), C3.3 (table 398). Stop and ask if the hub has no safe place for a signing key outside the database. |
| **6.2** | **Settings panel: status, Enable / re-enable / Set up again, Disable, copy** | `RemoteBridgePanel.tsx`, `SETTINGS_CATEGORIES`, API slice, `VITE_REMOTE_WORKER_ORIGIN`; the C11.5 helper extended with the target bridge (`remoteBridgeApproval.ts`, `remoteBridgePairing.ts`); Worker answer mapping; takeover; resumable revoke prompts; §3.7 copy | `enable ceremony end to end (test hub + C3.5 harness)` · `re-enable gives sleeping with the same bridge_id` · `set up again keeps the bridge_id and the blocked tasks resume` · `set up again stops the old container first` · `a cancelled ceremony leaves no container running` · `S is never sent to the hub (request log)` · `Worker origin comes from the build` · `409 container_active, 401 invalid_ticket, 400, 500 and a CORS refusal map to their states` · `two tabs: the second takes over and only one device is approved` · `disable interrupted after the hub call shows revoke pending and finishes on return` · `enable with a stale approved remote device revokes it first` · screenshots of each state and the copy | 6.1, C3.2 (a bridge that can enrol), C3.5 (harness). Stop and ask if the harness cannot run the Worker enrol path. |
| **6.3** | **Claude login: API key and subscription** | **Hub files:** `transport/http/remote_bridge_handlers.odin` (login routes), `service/remote_bridge/claude_login.odin` (new: login state, one per owner, timeout), the bridge frame relay in `bridge_handlers.odin`. API-key form; hub login routes and relay per shared rules §5; sealed-code binding; subscription panel | `API key sealed in the browser; the hub stores only the envelope; remove deletes it` · `the hub relays only a URL that matches the fixed pattern` · `a code sealed for another attempt or bridge is refused` (hub side here; the bridge side is C3.3's test `a code past expires_at or for another login is refused`) · `login abandoned or timed out leaves no PTY and no credential` · `a second login answers login_in_progress` · `a bridge draining mid-login ends it cleanly` · `subscription login stores an envelope; the token is never on screen or in hub logs` · `with the C3.3 blocker the option is hidden` | 6.2, C3.3. Stop if C3.3's headless check fails (user decision). |
| **6.4** | **Onboarding and the recorded run** | Getting Started option; No bridge online Start; New Project repo-URL rule; GitHub App connection in the panel; recorded run | `Getting Started offers Use a cloud bridge and marks the step done once enabled` · `No bridge online starts the remote bridge and continues when it connects` · `New Project with only a connected remote bridge creates a repo-URL project` · `New Project with a local bridge chosen keeps the folder picker` · **recorded run:** a fresh account, browser only, from sign-up to an enabled remote bridge with a Claude login and GitHub connected, then a chain launched on it, against a test hub and the C3.5 harness. **If C4.4 or C12.2 is late,** the run is recorded up to the Claude login, and the chain and GitHub steps are recorded when they land (C10 repeats the whole flow) | 6.3, C4.4, C12.2. Stop and ask before any run against real Cloudflare (C7.2/C10, with the user). |
| **6.5** | **Stop now, holds, limits, usage and alerts** | **Hub files:** `transport/http/remote_bridge_handlers.odin` (stop, settings; `hold`/`settings` in GET; `clear_hold` in start and the login start). `POST /remote-bridge/stop` (drain with `user_stop`, also from sleeping and starting); `GET`/`PUT /remote-bridge/settings`; the Stop button and the settings form; usage and alerts from C5 | `stop now calls drain (draining before worker_stop) and sets user_stop` · `stop while starting sets the hold; the container is drained when it connects` · `no new placement is accepted after stop now` · `stop now with a waiting task does not restart by itself; Start does` · `start clears user_stop` · `starting a login clears user_stop` · `settings out of range refused` · `settings saved and shown` · `usage and the 80% alert shown from C5` · `limit reached shows C4's card with Raise limit / Wait` | 6.2, C5.2, C5.3. |

**Dependencies:** 6.1 → 6.2 → 6.3 → 6.4, and 6.2 + C5.2 + C5.3 → 6.5. 6.1 and 6.2 need C1.3, C7a, C4.1 and C3.3 (plus C3.2/C3.5 for the end-to-end run), not C5. Everything that needs real holds or settings is in 6.5 (C5.2, C5.3). C6 creates only migration 402 (shared rules §1).

**C6's acceptance mapping:**

| Acceptance item | Increments |
|---|---|
| UI and API with tests and screenshots | 6.1–6.5 |
| enable/disable ceremony end to end against a test hub | 6.2 |
| fresh browser-only account, no installer (recorded) | 6.4 |
| enable refused without a current recovery device | 6.1 |
| Claude only on the remote bridge | 6.1 |
| key or token sealed in the browser, hub stores the envelope, remove and disable delete it | 6.1, 6.3 |
| Cloudflare exposure copy (screenshot) | 6.2 |

## 5. Risks
- **End-to-end runs need C3.5's harness;** there are stop conditions, and real Cloudflare stays with the user.
- **Subscription login depends on C3.3's headless check;** there is a fallback.
- **Revoke needs an approving browser:** until it happens the device is inert (no hub half, tokens revoked), but still wrapped on rotations. The panel keeps prompting.

## 6. For the user (via the coordinator)
- Container size is read-only (`standard-1`) in this milestone (asked).
- Removing the last recovery key is refused while the cloud bridge is on.
