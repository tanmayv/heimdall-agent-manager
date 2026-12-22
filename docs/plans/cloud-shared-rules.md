# Cloud bridges: rules shared by the C3, C4, C5, C6 and C7b plans

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · settles three points Spec Reviewer raised across the plans. Each plan cites this file instead of restating it. A change here is a plan change, re-reviewed.*

## 1. Migrations and table ownership
One owner per table, and one reserved number. The owner creates the table; every other increment depends on it and never creates it. If another migration lands on feat first, the owner takes the next free number and updates this list in the same commit.

| No. | Owner (increment) | Creates |
|---|---|---|
| 397 | C3.2 | `remote_bridges.start_id`, `remote_bridges.boot_verifier` |
| 398 | C3.3 | `provider_credentials` (C6.1 and C6.3 use it) |
| 399 | C4.2a | `agent_instances.pending_start_reason` |
| 400 | C5.1 | `remote_bridge_runs` (metered container runs, indexed by owner and time), `remote_bridge_settings`, `remote_bridges.last_busy_at`, `remote_bridges.hold_reason`, `remote_bridges.stop_requested_at`, `remote_bridges.stop_failed_at` (C6.5's settings routes call C5's `settings_put`). One open run per owner (unique partial index) |
| 401 | C5.4 | `hub_remote_bridge_switch` (the operator pause row) |
| 402 | C6.1 | `remote_bridges.enrol_nonce`, `remote_bridges.enrol_expires_at` (the Enable ceremony marker) |

C6.1 creates only the marker columns. Its other tables come from C3.3 (398) and C5.1 (400).

## 2. Stopping and restarting
**One owner for stops.** `remote_bridge.drain(svc, owner, reason, actor)` in `service/remote_bridge` (built in C5.2) is the only path that moves `connected → draining` and calls `worker_stop`. Reasons: `idle`, `max_uptime`, `limit_reached`, `paused`, `user_stop`.
- C5's sweep calls it for idle, max uptime, limit and pause.
- C6's **Stop now** route calls it with `user_stop`.
- C1's allowed table is unchanged.

**Stopping a container with no connection.** `remote_bridge.stop_unconnected(svc, owner, reason)` (C5.2) is the second and only other stop path. It is for a container that still runs while its record is `sleeping`, is held while `starting` past the start deadline, or is `needs_reenroll`. It calls `worker_stop` with **no state transition**, writes an audit row (`reason = stop:<reason>`), and sets `stop_requested_at`. C5's monitor retries it and closes the run (C5 plan §3.1). Reasons: `orphan` (running with no connection for 10 min), `held` (a hold is set), `paused`, `limit_reached`, `reenroll` (the record is `needs_reenroll`).
- Only C5's monitor calls it, and never for a record with an unexpired enrol marker: C6.1's cancel, takeover and expiry pass own a ceremony's container.

**One owner for the destroy retry: C6.1's expiry pass** (C6 plan §3.3). It retries `worker_destroy` on each sweep while `destroy_pending` (`disabled` with a destroy `last_error`), and clears it on success. C5's monitor makes no Worker call for a `disabled` record. It only meters the container and closes its run (C5 plan §3.2).

**Stop while not connected.** `drain` also accepts a `sleeping`, `starting` or `draining` record: it sets the hold only.
- **Audited:** with no transition to carry it, the hold write adds its own audit row (`reason = hold:<kind>`, actor), inserted by C5.2's `set_hold` alongside the column (C5.1 adds the column).
- **`draining`:** the hold is set, and the drain already under way finishes. Nothing restarts it, because the hold blocks `ensure_started`.
- **`starting`, or a `sleeping` record whose container still runs** (a lost connection): C5's monitor stops it. A `sleeping` one gets `stop_unconnected`. A `starting` one is drained when it connects, or gets `stop_unconnected` once C7a's start deadline moves it back to `sleeping`.

**Holds.** A stop that must not be undone by start on demand sets `remote_bridges.hold_reason` in the same transition:

| Stop reason | Hold | Hold ends when |
|---|---|---|
| `idle`, `max_uptime` | none | — |
| `user_stop` | `user_stop` | the owner starts it: the Start button, Retry, or a launch the owner makes in the UI |
| `limit_reached` | `limit` | usage is under the limit again (a raise, or a new month) |
| `paused` | `paused` | the operator unpauses |

**Who clears each hold** (each clear is a CAS on the record, audited, and re-runs placement through `on_changed`):

| Hold | Cleared by | Where |
|---|---|---|
| `user_stop` | an owner UI action (owner browser session only, never a bridge, instance or MCP token): `POST /remote-bridge/start` (C6), Retry (C4.2b), an instance or chain launch from the UI (C4.2a), or starting a Claude login (C6.3). Order: clear, then admit | `remote_bridge.clear_hold(owner, .User_Stop)`, then `ensure_started(.Now)` |
| `limit` | C5.3: a settings change that raises the limit above usage, and the month rollover in C5's sweep | `clear_hold(owner, .Limit)` |
| `paused` | C5.4: the operator's unpause, for every owner holding `paused` | `clear_hold(owner, .Paused)` |

**Before C5.2:** C4.1 ships `clear_hold` as a no-op and `admission` allowing everything.
- **C5.2** makes holds real: `drain`, `set_hold`, `clear_hold`, and the hold check in `admission`, all in one increment, so no hold is ever set without being read.
- **C5.3** adds the usage limit to `admission`.
- **C5.4** adds the operator pause.

**Readers:** holds are read only through `admission` (§3). C4's pending-start sweep and its matcher grant path both call `ensure_started`, which calls `admission` first, so both honour every hold. C4.2a and C4.2b each test it.

**Restart after a drain.** With no hold, the record's move `draining → sleeping` runs C1.3's `on_changed` hook. That re-runs placement, so:
- C4's matcher grant path starts the bridge for a waiting task;
- C4's pending-start sweep starts it for a pending instance.

C4 owns both triggers. Nothing else restarts a bridge.

## 3. Admission: limit, pause and holds live in one place
`remote_bridge.admission(svc, owner) -> Admission{ok, reason}` is the single check. Reasons: `limit_reached`, `paused`, `user_stop`.
- C4 ships it with the default answer "ok", and C5 fills it: the hold, the operator pause, and usage against the limit.
- **`ensure_started` calls it first.** When it says no, `ensure_started` makes no transition and no Worker call, and answers `Start_Status{kind = .Refused, failure = <reason>}`. Every caller (C4, C6's start route and Claude login, C7b, Enable's first start) gets it without its own check.
- **Every new remote placement calls it too, whatever the bridge's state** (connected included):
  - C4's `choose_bridge`, the preview, `start_begin`, and the matcher grant path on a remote bridge;
  - C7b's routing.
- Running work is never affected by admission. Stopping running work is a `drain` (§2), not a refusal.

**Start retries** (an `ensure_started` parameter, default `.After_Backoff`, which is C7a's tested rule in `test_start_worker_error_backs_off_then_kicks_again`):
- `.After_Backoff`: C7a's 60 s backoff. MCP routing (C7b) uses it.
- `.Never_After_Failure`: no kick while `last_error` is set, at any age. Automatic task dispatch and the pending-start sweep (C4) use it, so a failing Worker is never retried in a loop without the user.
- `.Now`: ignore `last_error`. Used for the owner's Retry, the Start button, and a launch the owner makes in the UI.

## 4. Worker status reads
- **One reader:** `remote_bridge.read_status(svc, owner, worker, purpose)`, built in **C3.2**. It is the only caller of `worker_status`, with one per-owner rate limit: at most 1 read per 10 s and 6 per minute, shared by every purpose.
- **Users:**
  - C3.2's report path (an unknown `start_id`);
  - C5.2's monitor (a keepalive inside the Worker's silence limit, `state_lost`, and runs the hub did not start).
- **Over the limit** the caller gets `rate_limited` and uses its last answer.

## 5. Claude login contract (C3.3 ↔ C6.3)
- **Owner:** C3.3 defines the bridge side and the fixture `docs/fixtures/claude_login_frames.json`; C6.3 builds the hub routes and the UI to it. Neither changes the frames without the other's plan being updated.
- **Frames** (hub ↔ bridge, over the existing bridge socket; JSON, no prose):

  | Frame | Direction | Fields |
  |---|---|---|
  | `claude_login_start` | hub → bridge | `login_id`, `expires_at` (hub clock, now + 10 min; the bridge also caps it at its own now + 10 min) |
  | `claude_login_url` | bridge → hub | `login_id`, `url` (must match `^https://claude\.ai/oauth/authorize\?`) |
  | `claude_login_code` | hub → bridge | `login_id`, `sealed_code` (sealed by the browser to the bridge's device key with AAD `heimdall-claude-login-code-v1|<owner>|<bridge_id>|<login_id>|<expires_at>`; the bridge rebuilds the AAD from its own owner and bridge_id and the start frame's `login_id` and `expires_at`, and refuses after `expires_at`) |
  | `claude_login_status` | bridge → hub | `login_id`, `status` ∈ `waiting_for_code`, `exchanging`, `stored`, `failed`, `cancelled`, plus `failure` ∈ `timeout`, `bad_code`, `cli_error`, `not_headless` |

**Hub-side states** (in `GET .../claude-login/<login_id>`, never sent to the bridge):
- `waking_bridge`: `ensure_started` answered Starting, or the bridge has not connected yet;
- `refused` with the `Start_Status` reason (`off`, `reenroll`, `not_configured`, `start_failed`, or an admission reason);
- `failed` with `bridge_disconnected` when the bridge disconnects or drains during a login. The hub ends the login, and the bridge kills its PTY on drain (C3.3).

- **Hub routes (C6.3):**
  - `POST /api/v1/remote-bridge/claude-login` → `{login_id}`;
  - `GET /api/v1/remote-bridge/claude-login/<login_id>` → `{status, url?}`;
  - `POST /api/v1/remote-bridge/claude-login/<login_id>/code {sealed_code}`;
  - `DELETE /api/v1/remote-bridge/claude-login/<login_id>` (cancel).
- **URL pattern check (C3.3):** C3.3 confirms the pattern against the real `claude setup-token` output in the image, records it in the fixture, and fails closed with `cli_error` on a mismatch.
- **Limits:** one login at a time per owner, a 10-minute timeout, and the token never appears in any frame. On `stored`, the credential is already in `provider_credentials` (C3.3's PUT).

## 6. Open for the user
- **"Account-wide kill switch" (C5):** the plans assume the hub operator's switch for all accounts. A per-account switch would be a hold (`paused` per owner) with the same mechanics.
- **Container size (C6):** read-only `standard-1` in this milestone.
