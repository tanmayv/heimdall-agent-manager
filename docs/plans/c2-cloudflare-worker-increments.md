# C2 delivery plan: Cloudflare Worker + Durable Object, in reviewed increments

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · task C2 (`task_18f34470d55b8a9c`) · REQ-CLD-1/2, P-cloud3 §4.1 items 4–6 and §4.3, C0 changes 3, 5, 7 and 10 · each increment is verified by Spec Reviewer (Fable), following the user's increment approach.*

## 1. What C2 delivers
Product code for the per-user cloud side, in **`deploy/cloudflare/`**: one Worker and one Durable Object per user, which owns that user's Container. It covers:
- **Hub control.** `start`, `stop`, `status` and `destroy` only, authenticated by a hub-only key.
- **Container boot.** Image, command and environment are fixed in the deploy. Only `HEIMDALL_*` variables are injected, among them a per-start token.
- **Bridge state.** Encrypted at rest, chunked and bounded, with monotonic generations and the previous snapshot kept. `state_lost` is reported.
- **Browser enrolment.** The browser posts a hub-signed one-time ticket plus the pairing code S. S goes only to the container's first boot. Nothing is read back.
- **Deploy and teardown** scripts and docs. **No deploy in this task.**

**Not in C2:**
- the hub's Worker client (**C1.2**) and minting enrol tickets (**C6**);
- the bridge's use of state and the split key (**C3**);
- the undecryptable-state report endpoint (**C3**);
- the real Cloudflare run (**C7.2/C10**).

## 2. Design decisions
- **Testable core.** The logic (routing, auth, tickets, state store) is plain TypeScript modules over small interfaces: `Storage` and a `ContainerControl`.
  - Tests run with `node --test` against in-memory fakes, the same harness the repo's UI tests use, so no Cloudflare login is needed.
  - The Workers/Containers adapter is a thin file, checked by `wrangler deploy --dry-run` (a build only).
  - This is the "equivalent" the brief allows instead of miniflare. Containers can't run under miniflare anyway.
- **Hub authentication.** `Authorization: Bearer <HUB_KEY>` (a Worker secret), compared in constant time. This matches C1.2.
  - Routes: `POST /v1/u/<owner>/{start,stop,destroy}` and `GET /v1/u/<owner>/status`.
  - Any other path or method with the hub key returns **403**.
  - There is no route that exports state, sets the image or command, or passes arbitrary environment variables.
- **Per-start token.** `start` mints a random token stored in the DO. The container receives it as `HEIMDALL_START_TOKEN`, and the state routes require it. It is rotated on every start and cleared on stop.
- **State at rest.**
  - The bridge's blob is wrapped with `STATE_KEY` (a Worker secret) using AES-256-GCM. The AAD binds the owner and the generation.
  - It is stored in chunks of at most 512 KiB, with a total cap of 8 MiB (over the cap is refused with 413).
  - Generations are monotonic. A PUT must be `current + 1`; anything older is refused. The DO keeps the **current and the previous** generation.
  - Restore serves the newest one that decrypts and is complete. If neither does, `status` reports **`state_lost: true`**, and the hub moves the record to `needs_reenroll`, as wired in C4/C5.
  - The bridge PUTs immediately after every bridge-token refresh and on drain; that behaviour is C3. The DO side guarantees an older snapshot is never served while a newer valid one exists. A forced fallback, after corruption, can only replay a spent refresh token, which the hub's reuse detection turns into family revocation and then `needs_reenroll`. That is a safe failure, recorded as such.
- **Cloudflare-side secret for the split key.** On first start the DO draws a random 32-byte **state secret**, stores it wrapped with `STATE_KEY`, and gives it to the container as `HEIMDALL_STATE_SECRET`. C3 seals the wrap key under KDF(state secret, hub half).
- **Enrol ticket.**
  - The hub signs `{v, owner, bridge_slot, exp ≤ 10 min, nonce}` with ECDSA P-256. The Worker holds the hub's **public** key as a var.
  - `POST /v1/enrol` takes `{ticket, code, pair_salt, hub_origin}`, verifies the signature, expiry and owner, and records the nonce in the owner's DO (single use).
  - It starts the container with `HEIMDALL_PAIR_CODE`, `HEIMDALL_PAIR_SALT` and `HEIMDALL_HUB_ORIGIN`.
  - It answers only `{accepted: true}`. The DO forgets the code once the container has started.
  - CORS allows only the pinned UI origin(s) (a var).
- **The `HEIMDALL_` prefix only** (C0 change 7): the bridge strips these from agent environments.
- **Storage hygiene.** No `storage.deleteAll()` on a live Container DO (C0 change 5). `destroy` deletes our keys only.
- **Keep-alive.** `onActivityExpired` does not stop on its own; the hub decides idleness (C0 change 4). `destroy` is a hard stop.

## 3. Increments

| # | Task | Scope | Tests | Stop |
|---|---|---|---|---|
| **1** | **C2.1 Control plane** (`task_18f34470d55b8a9c`, narrowed) | `deploy/cloudflare/` package: router, hub auth, owner-id validation, the DO with `ContainerControl` (start/stop/destroy/status), per-start token, fixed image/command, `HEIMDALL_` env builder, `onActivityExpired` policy | The hub key gets 403 on every other route and method; no key or a wrong key gets 401; start mints and rotates the token; the env holds only `HEIMDALL_*` names and nothing from the request body; stop clears the token; destroy deletes our keys only; constant-time compare | Approved |
| 2 | **C2.2 State store** (`task_18f38523f0e8561c`) | Chunked, encrypted state with monotonic generations, current + previous, restore with fallback, `state_lost`, cap, the state secret | Plaintext never stored (storage inspection); restore keeps the device identity bytes intact; a PUT that is stale or skips a generation is refused; the previous generation survives one PUT; corruption falls back, and both corrupt gives `state_lost`; 413 over the cap; the per-start token is required, and an old token is refused after restart | Approved. If DO value limits force a different chunk size, record it |
| 3 | **C2.3 Browser enrolment** (`task_18f385240c86ca6d`) | Ticket format and verification (shared fixture for the hub side in C6), `POST /v1/enrol`, nonce single use, CORS, first-boot env, the code forgotten after start | Valid ticket → `{accepted:true}` only; an expired, wrong-owner, bad-signature or reused ticket is refused; the response and storage never contain the code after start; CORS refuses other origins | Approved. If the hub signing key format needs C6 input, stop and ask |
| 4 | **C2.4 Deploy and teardown** (`task_18f3852428773702`) | `wrangler.jsonc` (class, `standard-1`, the image tag variable), `deploy.sh` (the podman shim from C0 change 11; refuses to run without an explicit account and confirmation), `teardown.sh`, `README.md` (secrets: `HUB_KEY`, `STATE_KEY`, the hub ticket public key; origins), `wrangler deploy --dry-run` build check | The dry-run build passes; the scripts refuse to run without explicit arguments; docs reviewed | Approved. **No deploy** |

**Dependencies:** 1 → 2 → 3 → 4. C3 depends on C2.4, and C7.2 on C2.4 (and C3).

## 4. Review and risks
- C2.2–C2.4 are reviewed by Spec Reviewer (Fable). C2.1 keeps its existing reviewers (you and Spec Reviewer).
- **Risk: Cloudflare Containers APIs change** (`@cloudflare/containers` is pre-1.0). The adapter is one thin file, pinned to the version C0 used (0.3.7).
- **Risk: secrets in logs.** No route logs request bodies, and tests assert that keys, tokens and the code are absent from responses and logs.
