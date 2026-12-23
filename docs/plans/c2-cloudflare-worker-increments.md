# C2 delivery plan: Cloudflare Worker + Durable Object, in reviewed increments

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 3** · task C2 (`task_18f34470d55b8a9c`) · REQ-CLD-1/2, P-cloud3 §4.1 items 4–6 and §4.3, C0 changes 3, 4, 5, 7 and 10 · each increment is verified by Spec Reviewer (Fable), following the user's increment approach.*

**Rev 2** answers Spec Reviewer round 1: the route and credential contract is closed (§2.1); S is never stored (§2.4); the hub origin is a deploy var and the ticket has an audience (§2.4); the generation rules cover atomic commit, retry, numbering after fallback and chunk binding (§2.3); drain ordering (§2.2); `state_lost` is defined (§2.3); the state secret has tests; tests are named per increment, with real stop conditions (§3); a per-owner key and a run-time backstop.

**Rev 3** answers round 2: `state_lost` is a stored flag scoped to the current enrolment, so a re-enrolment never trips it (§2.3); the DO keeps the boot verifier for the life of the start and returns it on every start and in status (§2.1–§2.2); the silence-limit contract for C5, a numeric drain deadline with a hard stop (§2.2); GET with no state yet (§2.3).

## 1. What C2 delivers
Product code for the per-user cloud side, in **`deploy/cloudflare/`**: one Worker and one Durable Object (DO) per user, which owns that user's Container.
- **Hub control:** `start`, `stop`, `status`, `destroy` only, with a hub-only key.
- **Container boot:** image, command and environment fixed in the deploy; only `HEIMDALL_*` variables, built by the DO.
- **Bridge state:** encrypted, chunked, bounded, monotonic generations, last good snapshot kept, `state_lost` reported.
- **Browser enrolment:** a hub-signed one-time ticket plus the pairing code S; S goes only into the first container start.
- **Deploy and teardown** scripts and docs. **No deploy in this task.**

**Not in C2:** the hub's Worker client (**C1.2**); minting enrol tickets and the Settings flow (**C6**); the bridge's use of state, the split key and keeping the blob under the cap (**C3**); the undecryptable-state report endpoint (**C3**); idle policy (**C5**); the real Cloudflare run (**C7.2/C10**).

## 2. Design

### 2.1 Routes and credentials (closed list)
| Route | Caller | Credential | Response (complete schema) |
|---|---|---|---|
| `POST /v1/u/<owner>/start` | hub | `Bearer HUB_KEY` | `{state, start_id, boot_verifier}` |
| `POST /v1/u/<owner>/stop` | hub | `Bearer HUB_KEY` | `{state}` |
| `POST /v1/u/<owner>/destroy` | hub | `Bearer HUB_KEY` | `{state}` |
| `GET /v1/u/<owner>/status` | hub | `Bearer HUB_KEY` | `{state, start_id, boot_verifier, enrolled, state_lost, last_restore, generation}` |
| `GET /v1/c/<owner>/state` | container | `Bearer <state token>` | encrypted-at-rest blob, decrypted for the container + `X-Heimdall-Generation`, `X-Heimdall-Next-Generation` |
| `PUT /v1/c/<owner>/state/<gen>` | container | `Bearer <state token>` | `{generation, repeated}` |
| `POST /v1/enrol` (+ `OPTIONS`) | browser | signed ticket | `{accepted: true}` |

- `state` is `stopped | starting | running | draining`. `last_restore` is `none | normal | fallback`. `generation` is a number. `start_id` is a random, non-secret id of the current container start.
- Anything else returns **403 with the hub key** and **401 without a valid credential**. The hub key on `/v1/c/...` or `/v1/enrol` returns 403. A state token on `/v1/u/...` returns 401. There is no route that exports state to the hub, sets the image or command, or passes arbitrary environment variables.
- **Two independent tokens per start**, both 32 random bytes, both minted by the DO:
  - **state token** → `HEIMDALL_STATE_TOKEN`. It gates the state routes only. It never appears in any response, log or error. In DO storage it is kept only as `SHA-256(token)`.
  - **boot token** → `HEIMDALL_BOOT_TOKEN`. It is for C3's undecryptable-state report to the hub. The hub receives only `boot_verifier = SHA-256(boot token)`. The DO never stores the boot token. It **keeps the verifier for the life of that start** and returns it on every `start` and in `status`, next to `start_id`; it is cleared with the tokens. So the hub always gets it, even when the first start response was lost or the container was started by enrolment (§2.4). The verifier is not a secret towards the hub and opens no Worker route.
- **Agreement with C1.2 and C3** (recorded on both tasks): C1.2 parses exactly the schemas above, including `boot_verifier` in status. C3 presents the boot token to the hub, and the hub checks it against the verifier of the current `start_id`.
- The state secret (§2.3) and S never appear in any response.

### 2.2 Start, stop, drain, keep-alive
- **start**: if the container is `running` or `starting`, start is idempotent. It returns the current `start_id` and the same `boot_verifier`. If `draining`, start returns **503 `draining`** (retryable; C1.2 retries 5xx). If `stopped`, the DO mints both tokens and starts the container with the env passed per call (`startAndWaitForPorts({startOptions: {envVars}})`). It never sets the class-level `envVars`, so nothing from a start lingers on the instance.
- **stop**: sends SIGTERM and moves to `draining`. The state token **stays valid while draining**, so the bridge's drain save (C0 change 3) lands. It is cleared when the DO observes the exit (`onStop`) or at the drain deadline, whichever comes first. The deadline is `DRAIN_DEADLINE_MS` (a var, default 30 000 ms; C0 measured a 3.0–3.4 s stop). **At the deadline the DO hard-stops the container (SIGKILL) and then clears the tokens.** Operations on one DO are serialized, so a save is either committed whole before that point or refused; it is never half-accepted. Then the state is `stopped`.
- **Cloudflare rollout restarts** stop the old container through the same `onStop` path. A new start waits until that exit is observed (503 `draining` until then), so the old container's drain save is accepted before the token rotates.
- **destroy**: a hard stop (SIGKILL), then it deletes **our keys only**, never `storage.deleteAll()` (C0 change 5). It deletes the state, the state secret, the token hashes, the enrolment flags and the nonces, and **keeps `hi`** so generation numbers are never reused. The record returns to never-enrolled.
- **Keep-alive (C0 change 4):** the hub decides idleness (C5). `onActivityExpired` renews unless the hub has been silent (no `start`/`status`) for longer than `HUB_SILENCE_LIMIT` (a var, default 6 h). In that case it stops the container. This is a backstop against a hub outage leaving containers running and billing. **Contract for C5:** while the hub wants a bridge running, it calls `status` at least once per `HUB_SILENCE_LIMIT`. The container's own state requests deliberately do not count, or a hub outage would never trip the backstop. **E8-F1:** until C5.2 lands, `service/remote_bridge/keepalive.odin` meets this contract (a status read every 5 min for each starting or connected record), the next activity check is set for when the limit would pass, and `deploy.sh` refuses a limit under 15 min.

### 2.3 State store
- **Encryption:** per-owner key `K_owner = HKDF-SHA256(STATE_KEY, salt = "heimdall-cf-state-v1", info = owner)`. AES-256-GCM, a fresh random 96-bit nonce per chunk. Each key encrypts at most `16 chunks × saves`, far below the random-nonce bound. `STATE_KEY` is a Worker secret.
- **Chunk binding:** chunk *i* of generation *g* has AAD `owner ‖ g ‖ i ‖ n` (n = chunk count). The manifest `{g, n, length, mac}` is itself sealed with AAD `owner ‖ g ‖ "manifest"`, where `mac = HMAC(K_owner, plaintext)`. A generation is **complete** when the manifest opens, all n chunks open, and the joined plaintext matches `length` and `mac`. Reordered, missing, extra or cross-generation chunks fail.
- **Size:** chunks are at most 512 KiB. Values must fit the DO value limit; Containers use SQLite-backed DOs (2 MiB per value), so 512 KiB fits. The total cap is 8 MiB, and over the cap is **413 before anything is written**. C3 owns keeping the blob under the cap (C0 change 10 exclusions). A 413 is a bridge bug that C3's tests must rule out.
- **One PUT = one request** carrying the whole blob. All chunks, the manifest and the pointers are written in **one storage transaction** (`ctx.storage.transaction`), with the pointer update last. An interrupted or failed PUT, including 413, leaves `current` and `previous` untouched.
- **Generations:** the DO keeps `hi`, the highest generation ever committed. It never decreases, even across destroy (destroy keeps `hi`, so numbers are never reused), and a generation number is never reused.
  - A PUT must be `gen = hi + 1`. It commits and becomes `current`. `previous` becomes the **last good** generation (the last committed or last served one), and every other generation is deleted in the same transaction.
  - **Idempotent repeat:** `gen = hi` with the same `mac` as the stored current gives `200 {generation, repeated: true}`. This covers a retried PUT whose response was lost.
  - Anything else gives `409 {current: hi}`: an older generation, a skipped one, or `gen = hi` with a different `mac`.
- **Restore (GET):** serves the newest complete generation of `current` and `previous`. It returns `X-Heimdall-Generation` (the one served) and `X-Heimdall-Next-Generation = hi + 1`, so after a fallback the bridge's next PUT is `hi + 1`, never the served number + 1. A fallback is recorded as `last_restore: fallback` in status. If the owner is enrolled and no generation exists yet, GET returns **404 `no_state`** with `X-Heimdall-Next-Generation`. **Note for C3:** a boot with no state and no `HEIMDALL_PAIR_*` env (a crash between enrolment and the first save) must be reported to the hub like undecryptable state. The DO alone cannot see that case, because it is not `state_lost`.
  - **Safety of fallback:** the DO never serves an older generation while a newer complete one exists. A fallback after corruption can only replay a spent refresh token, which the hub's reuse detection turns into a family revoke and `needs_reenroll`. That failure is safe and is documented.
- **state_lost** is a **stored flag**, scoped to the current enrolment. Enrolment records `hi_at_enrol = hi`. The flag is set when a restore or a status check finds `hi > hi_at_enrol` (a generation of this enrolment was committed) and neither `current` nor `previous` is complete. So a newly enrolled or re-enrolled owner with no PUT yet is **not** lost, whatever `hi` is. Once set it is **sticky** across start and stop. Only destroy or a new enrolment clears it. The hub also treats `enrolled: false` for a record it believes enrolled as lost (C4/C5), which covers a wiped DO.
- **State secret** (for C3's split key): 32 random bytes, drawn **once at enrolment**, stored only sealed under `K_owner`, and given to the container as `HEIMDALL_STATE_SECRET` on every start. It is not part of the state blob and never in any response. Destroy deletes it, and a re-enrolment redraws it.

### 2.4 Browser enrolment
- **Ticket:** the hub signs `{v: 1, aud, owner, bridge_slot, exp, nonce}` with ECDSA P-256 (the format is shared with C6 through a fixture). `aud` must equal this deployment's `WORKER_ORIGIN` var, so a ticket for a test deployment cannot be replayed on another one trusting the same key. The Worker refuses an `exp` more than 10 min ahead or in the past, and holds the hub's **public** key as a var.
- **Request:** `POST /v1/enrol {ticket, code, pair_salt}`. **There is no `hub_origin` in the body.** The hub URL is the deploy var `HUB_URL`, and any extra body field is refused (400).
- **Single use:** the nonce is recorded in the owner's DO with its `exp`. A reused nonce is refused, and used nonces are pruned after `exp`.
- **S and `pair_salt` are never written to DO storage, never logged, and never in any response or error, at any time.** They live in memory for that one request and go only into the container start env (`HEIMDALL_PAIR_CODE`, `HEIMDALL_PAIR_SALT`), passed per call.
- **Order:** verify the ticket → refuse if a container is `running`, `starting` or `draining` (**409 `container_active`**; for re-enrolment C6 has the hub stop it first) → one storage transaction: record the nonce, set `enrolled`, clear `state_lost`, delete the old generations, redraw the state secret (`hi` is kept) → start with the pair env → `{accepted: true}`.
- **Failure is fail-closed:** if the start fails, or the container restarts before pairing completes, S is gone. The browser needs a new ticket and a new S, and the response is a generic error without S. A later hub `start` never injects `HEIMDALL_PAIR_*`.
- **CORS:** only the pinned UI origin(s) (`UI_ORIGINS` var). A preflight from another origin gets no CORS headers, and the POST is refused.

### 2.5 Hygiene
- Only `HEIMDALL_*` names are injected (C0 change 7: the bridge strips them from agent environments).
- No route logs request bodies or headers. Tests capture `console` and assert that keys, tokens, S, the state secret and the plaintext are absent from logs and responses.

## 3. Increments
Each increment lists its files, test file and named cases, what it leaves out, and when to stop and ask. Tests run with `node --test` over in-memory fakes of `Storage` (with a transaction and failure injection) and `ContainerControl`. The thin adapter is checked by `wrangler deploy --dry-run` in C2.4. This is the "equivalent" the brief allows instead of miniflare; Containers can't run under miniflare anyway.

### C2.1 Control plane (`task_18f34470d55b8a9c`, narrowed)
- **Files:** `deploy/cloudflare/{package.json, tsconfig.json}`, `src/core/{types,auth,router,bridge,env}.ts`, `src/index.ts` (adapter), `test/control_test.ts`.
- **Scope:** the closed route table for the four hub ops (§2.1), hub auth, owner-id validation, start/stop/destroy/status with the two tokens and `start_id`, drain ordering, idempotent start, the env builder, the `onActivityExpired` backstop. The state routes exist only as 401/403 stubs.
- **Rev 3 delta:** C2.1 is in review at `3a46cf3f7`, which predates rev 3. The kept verifier (§2.1) and the hard stop at the drain deadline (§2.2) land in C2.1's next round, or as the first commit of C2.2 if C2.1 is approved as is. C1.2 (in review) reads `boot_verifier` from status in its next round, or in C1.3.
- **Tests (`test/control_test.ts`):**
  - `hub key gets 403 on every non-hub route and method`
  - `missing or wrong key gets 401`, `state token on hub routes gets 401`
  - `hub key on /v1/c and /v1/enrol gets 403`
  - `owner ids outside the allowed alphabet are refused`
  - `start mints both tokens and rotates them on the next start`, `start while running returns the same start_id and verifier`, `start while draining returns 503`
  - `start response has a verifier, and no value in it opens a state route`
  - `stop keeps the state token until exit, then clears it`, `at the drain deadline the container is hard-stopped, then the token is cleared`, `status carries the verifier until the start ends`
  - `env holds only HEIMDALL_ names and nothing from the request body`, `env is passed per call, never set on the class`
  - `destroy deletes only our keys and keeps hi`
  - `activity expiry renews while the hub is active and stops after HUB_SILENCE_LIMIT`
  - `keys and tokens never appear in responses or logs`, `constant-time compare`
- **Out of scope:** state contents (C2.2), enrolment (C2.3), wrangler (C2.4).
- **Stop and ask** if `@cloudflare/containers` 0.3.7 cannot take env per start without keeping it, or exposes no exit hook to end draining.

### C2.2 State store (`task_18f38523f0e8561c`)
- **Files:** `src/core/{state,crypto}.ts`, routes in `router.ts`, `test/state_test.ts`.
- **Scope:** §2.3 complete: the state routes with the state token, chunking, `K_owner`, chunk and manifest binding, the transactional commit, `hi`, the idempotent repeat, restore with fallback, `last_restore`, `state_lost`, the cap, the state secret store.
- **Tests (`test/state_test.ts`):**
  - `plaintext is never in storage`, `restore returns the exact bytes, device identity intact`
  - `put must be hi+1; older, skipped and different-mac repeats get 409 with current`, `same gen and mac repeat gets 200 repeated`
  - `failure injected mid-write keeps current and previous`, `413 over the cap writes nothing`
  - `previous survives one put`, `corrupt current falls back to previous and reports fallback`, `next put after a fallback is hi+1`
  - `reordered, missing, extra or cross-generation chunks are rejected`
  - `never enrolled is not state_lost`, `enrolled without a put is not state_lost`, `enrolled with both generations corrupt is state_lost` (stored flag), `state_lost is sticky across start and stop`, `destroy clears state_lost and keeps hi`, `get with no state yet returns 404 no_state with the next generation`
  - `state secret is drawn once, stable across restarts, stored only sealed, never in any response or the blob, deleted by destroy`
  - `state token required; an old token refused after a restart; a put during drain accepted; a put after exit refused`
  - `two owners' keys differ` (HKDF)
  - `no secrets in logs`
- **Out of scope:** the bridge side (C3).
- **Stop and ask** if the DO transaction API cannot write 16 × 512 KiB atomically; any change to the chunk size is recorded here.

### C2.3 Browser enrolment (`task_18f385240c86ca6d`)
- **Files:** `src/core/{ticket,enrol,cors}.ts`, `test/fixtures/enrol_ticket.json` (shared with C6), `test/enrol_test.ts`.
- **Scope:** §2.4 complete.
- **Tests (`test/enrol_test.ts`):**
  - `valid ticket gives exactly {accepted:true}`
  - `expired, too-far exp, wrong owner, wrong aud, bad signature and reused nonce are refused`
  - `hub_origin or any extra body field is refused; HEIMDALL_HUB_URL comes from the deploy var`
  - `S and pair_salt are never in storage, at every step, including failed start and failed verification`
  - `S is absent from responses, error bodies and logs`
  - `the second start has no HEIMDALL_PAIR_ env`
  - `enrol while a container is active gets 409`
  - `re-enrol replaces generations and the state secret, keeps hi, clears state_lost`, `re-enrolled owner with hi > 0 and no put is not state_lost`, `after enrol, hub start and status return the verifier of the enrol-started container`
  - `nonces are pruned after exp`
  - `CORS: a pinned origin is allowed, others get no CORS headers and are refused`
- **Out of scope:** minting tickets and the browser flow (C6).
- **Stop and ask** if the hub signing-key format needs C6 input beyond the fixture.

### C2.4 Deploy and teardown (`task_18f3852428773702`)
- **Files:** `deploy/cloudflare/{wrangler.jsonc, deploy.sh, teardown.sh, README.md}`.
- **Scope:** `wrangler.jsonc` (class, SQLite-backed DO, `standard-1`, an image tag var, the vars `HUB_URL`, `WORKER_ORIGIN`, `UI_ORIGINS`, `HUB_TICKET_PUBLIC_KEY`, `HUB_SILENCE_LIMIT`, `DRAIN_DEADLINE_MS`). `deploy.sh` uses the podman shim (C0 change 11) and refuses to run without an explicit account and a typed confirmation. `teardown.sh` does the same. `README.md` covers the secrets (`HUB_KEY`, `STATE_KEY`), the vars, the routes table and rotating `HUB_KEY`.
- **Tests:** `wrangler deploy --dry-run` builds; `test/scripts_test.ts`: `deploy.sh and teardown.sh refuse without --account and confirmation`; the docs are reviewed.
- **Out of scope:** any real deploy (C7.2/C10).
- **Stop and ask** if the dry run needs a Cloudflare login. **No deploy.**

**Dependencies:** C2.1 → C2.2 → C2.3 → C2.4. **C3, C6 and C7.2 depend on C2.4.** C1.2 builds against the §2.1 schemas.

## 4. Review and risks
- C2.2–C2.4 are reviewed by Spec Reviewer (Fable). C2.1 keeps its existing reviewers (you and Spec Reviewer).
- **Risk: the Containers API changes** (`@cloudflare/containers` is pre-1.0). The adapter is one thin file pinned to 0.3.7, the version C0 used. Checked in 0.3.7: per-call `startOptions.envVars` is used for that start only and not stored; the library persists only its status key.
- **Risk: secrets in logs.** Covered by the log-capture tests in every increment.
- **Risk: a hub outage keeps containers billing.** Covered by the `HUB_SILENCE_LIMIT` backstop. C5 owns the normal idle policy.
