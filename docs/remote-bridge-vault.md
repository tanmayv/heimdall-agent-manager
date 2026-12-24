# Remote (cloud) bridges in the vault

A **remote bridge** is the normal `ham-bridge` binary running in a per-user cloud container, started on demand. It exists so that someone who only has a browser can run agents. It must **unlock with no device online**, and that is the one way it differs from a local bridge in the vault.

Design: plan P-cloud3 §4 (`task_18f37d1d3f21bde7`), delivered in increments C11.1–C11.5 (plan: `docs/plans/c11-remote-bridge-increments.md`).

## The device kind

| Kind | Approves | Is a root | Holds a standing keyring wrap |
|---|---|---|---|
| `browser` | yes | yes | yes |
| `recovery` | yes | no | yes |
| `bridge` (local) | no | no | **no**: it gets keys only when an approved browser sends them |
| `remote_bridge` | no | no | **yes**: sealed to its persistent wrap key |

- `kind_policy` in `src/lib/vault/statement.odin` is the single place this is decided. Its TypeScript twin is `kindPolicy` in `src/ui/utils/vaultStatements.ts`.
- Where a device acts as a bridge (it holds a hub bridge id, proves a bridge chain, runs jobs), the code checks `device_kind_is_bridge` / `isBridgeKind`. It never checks `kind == "bridge"` for that.
- A bridge never uses the browser pairing path (`register` / `approve`), whether local or remote. Remote bridges enrol through the device grant only.

## Pairing: hub-blind, browser-drawn code

1. **The browser draws the code and salt.** It calls `drawRemoteBridgePairing` (`src/ui/utils/remoteBridgePairing.ts`), which draws the code S and `pair_salt` and derives the pairing keys with kind `remote_bridge` and an empty user id.
2. **S goes only to the cloud Worker.** The browser sends it to the Worker at an origin pinned in the UI build (C2/C6), never to a hub endpoint or a URL a hub response named.
3. **The bridge registers.** It calls `/device/authorize` with `bridge_device_kind: "remote_bridge"` and `bridge_wrap_public_key`. Its `pair_key_mac` covers `identity | ECDH | wrap | challenge` (`pair_remote_bridge_payload` / `pairRemoteBridgePayload`). The hub checks only the shape: the wrap key must be distinct from the other two keys, and a local bridge may not send one.
4. **The browser verifies before acting.** `approveRemoteBridge` resolves the grant by lookup. `checkRemoteBridgeCodeInfo` then verifies `key_mac`, salt and origin **before anything is signed or sealed**, so a key the hub substituted is refused.
5. **The approval carries the wrap.** The approval (`buildRemoteBridgeApproval`) names `subject_kind = remote_bridge` and `subject_ecdh_pub` = the verified wrap key, and carries a keyring wrap sealed to that key at version + 1. The hub (`check_bridge_approval`) requires:
   - the subject kind matches the grant;
   - the wrap key is the grant's;
   - the wrap passes `check_wrap` and is named in `wrap_sha256`.
   
   It stores the device and the wrap in one commit.
6. **The first pin still needs `pair_mac`.** The browser delivers the keyring with `pair_mac`, and the bridge verifies it on its first pin against the kind it enrolled as: `bridge_chain_verify(..., .Remote_Bridge)`.

## Unlock at boot: standing wrap plus split key

- **Hub half.** When the approval commits, the hub stores a 32-byte **hub half** for the identity (`vault_remote_bridge_halves`, migration 394).
- **Sealing.** The bridge seals its persistent wrap private key under `KDF(its Cloudflare-side secret, hub half)` (C3).
- **At boot.** The bridge calls `GET /api/v1/bridge/self/vault-wrap` with its own bearer token. It receives `{device_id, directory_version, current_epoch, wrap, hub_half}` only when all of these hold:
  - the bridge row is not revoked or plan-suspended;
  - the bridge has **exactly one** live identity (none during a pending attach: the token names a bridge, not an identity);
  - that identity is an approved, unretired, unrevoked `remote_bridge`;
  - its wrap is at the directory's current epoch;
  - a half is stored.
- **Audit.** Every release writes a `vault_remote_bridge_releases` row **before** anything is returned. If it cannot be written, nothing is released. The audit survives a vault reset.
- **Key rotation.** A rotation or revoke must cover every approved `remote_bridge`. The hub's coverage checks and the browser's `wrapRecipients` both include it, so a bridge that was asleep fetches the new wrap at its next boot.
- **Removal.** Revoke and retirement delete the half. A plan suspension refuses release but keeps the half, because suspension is reversible. The user's "disable remote bridge" (C1) revokes the device.
- **No other copies.** The half is in no other table, response or log.

## Trust statement (stated plainly)

- The hub **process and database** cannot decrypt.
  - A dump of the hub database alone cannot open the vault: it holds only wraps and halves.
  - A dump of the bridge's Cloudflare-side saved state alone cannot either: the wrap private key is sealed under the hub half.
- **Whoever can run code inside our Cloudflare account can.** They can boot the bridge, present its token, take the half and open the vault until the device is revoked. Nothing that unlocks unattended in the cloud can stop its operator.
- **This is wider than a local bridge,** which needs an open browser for every unlock. The remote bridge is therefore opt-in and revocable, and the settings page says so.
- The hub and the Worker are run by the same operator, who also serves the web UI's JavaScript. The vault does not protect against that operator; this is true of the browser vault today (`docs/plans/passwordless-vault.md` §3).

## Code map and tests

| Part | Code | Tests |
|---|---|---|
| Kind, pairing payload, chain proof | `src/lib/vault/{statement,pairing,bridge_chain}.odin`, `src/ui/utils/{vaultStatements,vaultPairing,vaultDirectoryVerify}.ts` | `src/lib/vault` tests, `tests/ui_vault_remote_bridge_test.ts` |
| Grant and approval with wrap | `src/hub/service/device_auth/*`, `src/hub/service/vault_directory/service.odin` | `tests/device_auth_grant_store_test.odin`, `test_vault_remote_bridge_enrolment_with_standing_wrap` |
| Hub half and release | migration 394, `release_remote_unlock`, `src/hub/transport/http/bridge_vault_unlock.odin` | `test_vault_remote_bridge_unlock_release`, `test_bridge_vault_unlock_*` |
| Browser flow | `src/ui/utils/remoteBridgePairing.ts`, `src/ui/components/devices/remoteBridgeApproval.ts` | `tests/ui_vault_remote_bridge_pairing_test.ts` |
