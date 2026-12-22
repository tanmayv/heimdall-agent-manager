# C6 delivery plan: Settings › Remote bridge and browser-only onboarding

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · plan task `task_18f38e1dd052d5c9` · C6 `task_18f344717cdb32a0` · REQ-CLD-5/9/10/13 · P-cloud3 §3 G9/G10/G12, §4.1–§4.3, §5 · D1 = GitHub App only (user decision) · reviewed increments, each verified by Spec Reviewer (Fable).*

## 1. What C6 delivers
- **Settings › Remote bridge:**
  - status;
  - **Enable** through the C11 browser-drawn pairing (no code typed);
  - **Disable** (revoke, delete state and credentials);
  - **Stop now**;
  - **Set up again** for `needs_reenroll`;
  - limits, idle stop and alerts (values stored here, enforced by C5), and usage (from C5);
  - copy stating the Cloudflare exposure (P-cloud3 §4.2).

  The MCP toggle stays hidden until C7.
- **The hub refuses Enable** unless the signed directory has an approved Recovery device with a wrap at the current epoch (REQ-CLD-13).
- **Claude only on remote bridges:**
  - login by subscription (the in-bridge `setup-token` flow from C3.3), or by an API key sealed in the browser;
  - status, replace and remove;
  - the hub refuses other providers on a remote bridge.
- **Git:** the GitHub App connection (C12, D1 = GitHub App only), shown in the Remote bridge section. **There is no pasted-token form** (the user chose the App only).
- **Onboarding:**
  - Getting Started offers "Use a cloud bridge";
  - "No bridge online" offers **Start remote bridge**;
  - New Project accepts a repo URL with no folder when no bridge is online.

  Launch and Create Chain listing the remote bridge are C4.4; C6 links to them and does not redo them.

## 2. Facts from the code
- **Settings:**
  - Sections are `SETTINGS_CATEGORIES` (`SettingsModal.tsx:34-110`), rendered by `renderTabContent` (:260-301) and routed by `resolveSettingsTab` (`settingsRouting.ts:14-20`).
  - Models to follow: `BotsPanel.tsx` (status pill, empty state, sub-cards, delete confirmation, 10 s polling) and `GitHubConnection.tsx`.
- **Pairing (C11.5):** built but not called by any UI.
  - `drawRemoteBridgePairing(hubOrigin)` and `approveRemoteBridgeEnrollment(pairing, label, onProgress, waitSignal)` are in `components/devices/remoteBridgeApproval.ts:15-17`. The comment there says "(C6)".
  - The approval steps are verify → key_mac check → standing wrap → approve → wait for the bridge → `pair_mac` → deliver (`remoteBridgePairing.ts:63-77`).
- **Enrol ticket:**
  - The Worker side exists: `POST /v1/enrol {ticket, code, pair_salt}` → `{accepted:true}`, with CORS for pinned UI origins (`deploy/cloudflare/src/core/enrol.ts:40-54`).
  - The ticket is ECDSA P-256 over `heimdall-enrol-ticket-v1.<b64url payload>`, where the payload is `{v:1, aud, owner, bridge_slot, exp ≤ 10 min, nonce}` (`ticket.ts:1-16`). The fixture is `deploy/cloudflare/test/fixtures/enrol_ticket.json`.
  - **The hub cannot mint tickets yet, and the UI never asks for one.**
- **Hub remote-bridge routes:** only `GET /api/v1/bridge/self/vault-wrap` exists. There is no enable, disable, status or stop route. `remote_bridge_disable` (`app/remote_bridge_lifecycle.odin:36-42`) is called only from a test. Service API: `get`, `transition`, `disable`, `ensure_started` (C7a); Worker client operations `start`, `stop`, `status`, `destroy`.
- **Recovery:**
  - Device kinds are browser, bridge, recovery and remote_bridge (`statement.odin:50-68`); recovery can approve and receives a wrap (:91-99).
  - The UI check `hasRecoveryKey` is only "a chain-trusted recovery device exists" (`deviceVault.ts:236`). It does not check the wrap or the epoch.
  - Wraps are in `vault_wrapped_keyrings(user_id, device_id, directory_version, current_epoch, …)` (`vault_get_wrap`, `service.odin:483`). **No hub helper answers "an approved recovery device has a wrap at the current epoch".**
- **Credentials:**
  - Provider profiles live on the bridge; the hub keeps metadata only (migration 169), with sealed relays via `PUT /bridges/*/provider-profiles/*`.
  - **There is no hub table of sealed provider credentials**; C3 rev 2 §3.5 defines `provider_credentials` (migration 398) and its envelope fixture, shared with C6.
  - Browser seal helpers exist: `encryptVaultText`, `sealVaultEnvelope` (`vaultCrypto.ts:391-453`).
- **GitHub:** only the App connection exists (`/api/v1/forge/github*`, `GitHubConnection.tsx`). C12.1 adds per-repo token minting.
- **Provider restriction:** the remote image catalogue is `["claude"]` (`bridge_handlers.odin:2118-2137`). **No hub code refuses other providers on a remote bridge**, and the first discovery replaces the seed.
- **Onboarding:**
  - `GettingStarted.tsx:41-68` has three steps; the bridge step links to Settings › Bridges and "Download the desktop app".
  - `NoBridgeOnline.tsx` has first-run and offline screens with download and setup buttons only. Its comment says there is no bridge start command anywhere.
  - `NewProjectModal.tsx:112-160` requires a folder on a bridge, while `/projects/new` already has a repos mode.
- **Browser terminal:** `POST /bridges/:id/shells` plus `/shells/*/stream`. C3.3 deliberately does **not** run `setup-token` there (no relay of the token).

## 3. Design

### 3.1 Hub API (`/api/v1/remote-bridge`, user session, owner-bound)
| Route | Does | Refuses |
|---|---|---|
| `GET /remote-bridge` | `{state, failure_kind, bridge_id, label, worker_configured, settings, credential: {kind, updated_at} \| null, recovery_ok}` | — |
| `POST /remote-bridge/enable` | mints a one-time enrol ticket (below); answers `{ticket, bridge_slot}` | `recovery_required`, `not_configured`, `already_enabled` (record active), `rate_limited` (5 per hour) |
| `POST /remote-bridge/start` | `ensure_started` (C7a); answers the status | — |
| `POST /remote-bridge/stop` | Stop now: `worker_stop`, then `connected → draining` (actor user) | not connected |
| `POST /remote-bridge/disable` | `remote_bridge_disable` (destroy, disabled, revoke, retire), then deletes the sealed provider credential | — |
| `GET`/`PUT /remote-bridge/settings` | idle stop minutes, monthly hour limit, concurrency cap, alert threshold (validated ranges; enforcement is C5) | out of range |
| `PUT`/`DELETE /remote-bridge/provider-credential` | stores or deletes the sealed envelope (C3's table and AAD; ciphertext only; audited) | wrong AAD owner or provider, `provider != claude` |

- **Enrol ticket:**
  - Signed with a hub P-256 key from `HEIMDALL_REMOTE_TICKET_KEY_FILE` (PKCS#8). The hub refuses to start with a malformed key, and an unset key means Enable answers `not_configured`.
  - Payload `{v:1, aud: <configured Worker origin>, owner, bridge_slot: "default", exp: now + 10 min, nonce: 16 random bytes}`.
  - It is checked against the Worker's fixture so the two sides cannot drift.
  - The hub never sees S.
- **Recovery check (REQ-CLD-13):** a new `vault_directory.has_current_recovery_wrap(owner)`. It is true when the **signed** directory lists an approved `recovery` device that has a wrap at the directory's current epoch. Enable calls it; the UI shows the result.
- **Claude only:** `placement.launchable` refuses a provider other than `claude` on a bridge with `kind = remote` (reason `remote_claude_only`). The provider-profile relay `PUT /bridges/*/provider-profiles/*` refuses one for a remote bridge.

### 3.2 Enable ceremony (browser)
1. `POST /remote-bridge/enable` → ticket.
2. `drawRemoteBridgePairing(hubOrigin)` → S, salt, armed keys.
3. `POST <Worker origin>/v1/enrol {ticket, code: S, pair_salt}`. The **Worker origin is pinned in the UI build config** (`VITE_REMOTE_WORKER_ORIGIN`), never taken from the hub (§4.1 item 4). Without it, the Enable button is hidden with "Cloud bridges are not available".
4. `approveRemoteBridgeEnrollment(pairing, label, onProgress, waitSignal)`: progress through each C11.5 step, cancelable while waiting.
5. Done: the record is sleeping (C1.3). The UI offers the Claude login next.

S lives only in that tab's memory and is dropped on completion, cancel or error. A refresh mid-ceremony starts again from a new ticket.

### 3.3 Disable, Stop now, Set up again
- **Disable:** a confirmation names what is deleted (the bridge, its saved state and the Claude login). Then `POST /disable`, and the browser revokes the remote bridge device from the vault directory, which rotates the epoch (the C11 rotation covers it).
- **Set up again** (`needs_reenroll`, P-cloud3 §4.3): revoke the old device (rotation), then run the Enable ceremony. Blocked tasks resume from their WIP branches (C3.6).
- **Stop now:** shown when connected. Tasks on the bridge wait and restart on the next start (C4).

### 3.4 Claude login
- **API key:** typed into a password field, sealed in the browser with `sealVaultEnvelope` and the C3 AAD, then `PUT /provider-credential`. The key is never sent in clear and never shown again. Replace and remove are the same route plus `DELETE`.
- **Subscription (C3.3's flow):** "Log in with your Claude subscription":
  1. `POST /remote-bridge/claude-login` starts it. The hub relays it to the connected bridge, starting the bridge if needed (`ensure_started`, with a spinner until it connects).
  2. The UI shows only the authorisation URL and fixed status words relayed from the bridge.
  3. The user pastes the code. The browser seals it to the bridge as a device message (like unseal) and sends `POST /remote-bridge/claude-login/code`.
  4. The bridge seals the token and PUTs the envelope (C3.3). The UI shows "Connected (subscription)".

  If C3.3 hits its headless blocker, this option is hidden and the copy says subscriptions need Claude Code on a computer (the P-cloud3 fallback, back to the user).
- **Status:** `kind` (`oauth_token` | `api_key`) and `updated_at`, never the value.

### 3.5 Limits, usage and alerts
- Settings are stored in C6's `remote_bridge_settings (owner_user_id PK, idle_stop_minutes, monthly_hour_limit, concurrency_cap, alert_percent, updated_at)` (migration: next free number).
- C5 reads and enforces them, meters usage, and serves `GET /remote-bridge/usage` (this month's hours, running count, alerts). C6 shows usage once C5's route exists and the settings form from 6.1 on.
- **Size** is shown read-only (`standard-1`, fixed by the Worker deploy); per-user sizes are not in this milestone.

### 3.6 Onboarding
- **Getting Started:** the bridge step gets a second option, "Use a cloud bridge" → Settings › Remote bridge, shown when the build has a Worker origin. When the cloud bridge is enabled, it marks the bridge step done.
- **No bridge online:** with an enabled remote bridge, the primary action is **Start remote bridge** (`POST /remote-bridge/start`, then wait for connected). With none, "Use a cloud bridge" links to Settings. This replaces the "no bridge start command" comment.
- **New Project:** with no bridge online, the modal switches to repo-URL mode (the existing `/projects/new` repos mode) instead of a disabled folder picker.
- **Recovery key first:** Enable is disabled with the `RecoveryKeyRequiredAlert` until the hub says `recovery_ok`.

### 3.7 Copy (P-cloud3 §4.2)
The Remote bridge section states, in plain words:
- The bridge runs in our Cloudflare account and unlocks without your browser.
- A dump of Cloudflare storage alone, or of the hub database alone, cannot open your vault.
- Code we run inside our Cloudflare account could; the same is true of the web app's code today.
- Turning it off cuts it off at once.

## 4. Increments
| # | Task | Scope | Tests (named) | Depends · stop |
|---|---|---|---|---|
| **6.1** | **Hub API, enrol ticket, recovery check, Claude only** | routes in §3.1 (except `claude-login`); ticket signer + config; `has_current_recovery_wrap`; `remote_bridge_settings` migration; `remote_claude_only` in `launchable` and the profile relay; disable deletes the credential | `enable refused without an approved recovery device at the current epoch` · `a recovery device with a wrap at an older epoch does not count` · `ticket verifies against the Worker's verifier fixture (aud, exp ≤ 10 min, owner, nonce)` · `enable refused when already enabled, not configured or over the rate limit` · `disable destroys, revokes, retires and deletes the sealed credential` · `stop now drains a connected bridge` · `settings out of range refused` · `credential PUT stores ciphertext only; wrong owner/provider in AAD or a non-claude provider refused` · `non-claude provider refused on a remote bridge (launch and profile relay); local bridges unchanged` · `all routes refuse another owner` | C1.3, C7a, C3.2 (migration 397 and the credential table from 3.3; if 3.3 is not merged, 6.1 creates the table from the shared fixture and 3.3 reuses it). Stop and ask if the hub has no safe place for a signing key outside the database. |
| **6.2** | **Settings › Remote bridge: status, Enable, Disable, Stop now, Set up again, copy** | `RemoteBridgePanel.tsx` (model: `BotsPanel`), `SETTINGS_CATEGORIES` entry, API slice, `VITE_REMOTE_WORKER_ORIGIN`, the ceremony with progress and cancel, revoke on disable and set-up-again, §3.7 copy | `enable ceremony: ticket, Worker enrol, approval, delivered (against a test hub and the local harness)` · `S is never sent to the hub (request log check)` · `Worker origin comes from the build, not from the hub` · `cancel mid-ceremony leaves the record disabled and no wrap written` · `disable asks for confirmation and revokes the device` · `needs_reenroll shows Set up again and completes it` · `enable disabled until recovery_ok` · screenshots of each state and of the copy | 6.1, C3.2 (a bridge that can enrol), C3.5 harness for the end-to-end case. Stop and ask if the local harness cannot run the Worker enrol path. |
| **6.3** | **Claude login: API key and subscription** | API-key form (seal, PUT, replace, remove); hub `claude-login` start/code relay to the bridge; subscription panel (URL, sealed code, status) | `API key sealed in the browser; the hub stores only the envelope; remove deletes it` · `subscription login: URL shown, code sealed to the bridge, credential stored as an envelope, token never on screen or in hub logs` · `login starts a sleeping bridge first` · `with the C3.3 blocker the subscription option is hidden and the fallback copy shown` | 6.2, C3.3. Stop if C3.3's headless check fails (user decision). |
| **6.4** | **Onboarding and the recorded run** | Getting Started option; No bridge online "Start remote bridge"; New Project repo-URL mode; GitHub App connection shown in the Remote bridge section (C12); recorded run of a fresh browser-only account | `Getting Started offers Use a cloud bridge and marks the step done once enabled` · `No bridge online starts the remote bridge and continues when it connects` · `New Project with no bridge online creates a repo-URL project` · **recorded run:** a fresh account, browser only, from sign-up to an enabled remote bridge with a Claude login and GitHub connected, against a test hub and the local harness, with no installer step | 6.3, C4.4, C12.2. Stop and ask before any run against real Cloudflare (that is C7.2/C10, with you). |
| **6.5** | **Limits, usage and alerts UI** | settings form (from 6.1's routes), usage and alert display from C5's `GET /remote-bridge/usage` | `settings saved and shown` · `usage and the 80% alert shown from C5` · `limit reached shows Raise limit / Wait` | 6.2, C5. |

**Dependencies:** 6.1 → 6.2 → 6.3 → 6.4, and 6.2 + C5 → 6.5.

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
- **The end-to-end runs need C3's harness** (3.5) to emulate the Worker's enrol and start. 6.2 and 6.4 have stop conditions; real Cloudflare stays with the user (C7.2/C10).
- **Subscription login depends on C3.3's headless check**; it has a fallback path.
- **Ticket key handling** is new hub config; 6.1 stops if no safe key storage exists.
