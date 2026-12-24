// remote-approver.mjs: the BROWSER side of a remote (cloud) bridge enrolment for the
// C3.5 local harness (scripts/remote-bridge/local-run.sh), with no person and no
// browser. It is the UI's own code path (src/ui/components/devices/remoteBridgeApproval.ts):
// drawRemoteBridgePairing and approveRemoteBridge from src/ui/utils/remoteBridgePairing.ts,
// with the local hub's SEED APPROVER device (scripts/local-runtime/approver.mjs, a key
// file of a throwaway local hub) as the approving device.
//
//   node --import <checkout>/tests/helpers/vaultEndpointHarness.ts remote-approver.mjs draw \
//     --hub-origin http://host.containers.internal:18381 --out <pairing.json>
//       draws the pairing code S and pair_salt exactly as the settings page does; writes
//       {code, pairSalt, hubOrigin} 0600 (the harness hands S to the container as the
//       Worker would, as HEIMDALL_PAIR_CODE / HEIMDALL_PAIR_SALT)
//   node --import ... remote-approver.mjs approve --api <dev proxy url> --key <approver key> \
//     --pairing <pairing.json> [--label NAME]
//       resolves the pending grant by S's lookup, checks key_mac, approves with the
//       standing wrap, waits for the bridge to connect, delivers the keyring with pair_mac
//       (the bridge's first pin), prints the bridge id
//   node --import ... remote-approver.mjs recovery --api <dev proxy url> --key <approver key>
//       ensures the owner has a current recovery key (C6.1 refuses a cloud bridge approval
//       without one, REQ-CLD-13); local-run.sh up runs it
//   node --import ... remote-approver.mjs enable --api <dev proxy url>
//       the hub's Enable (C6.1): records the enrolment marker the approval needs;
//       local-run.sh enrol runs it before starting the container
//
// approvePairing (exported) is the same approval for an in-memory pairing, with the
// Enable answer's target bridge and nonce: the C6.2 ceremony test drives it.
import fs from 'node:fs';
import { realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

import { openSeedApprover } from '../local-runtime/approver.mjs';
import { approveRemoteBridge, drawRemoteBridgePairing, waitForRemoteGrant } from '../../src/ui/utils/remoteBridgePairing.ts';
import { derivePairKeys } from '../../src/ui/utils/vaultPairing.ts';
import { deliverKeyringToBridge } from '../../src/ui/utils/vaultBridgeDelivery.ts';
import { bridgeUnsealTargetFromRecord } from '../../src/ui/utils/vaultBridgeUnseal.ts';
import { verifyDirectory } from '../../src/ui/utils/vaultDirectoryVerify.ts';
import { buildRecoveryKey } from '../../src/ui/utils/vaultRecovery.ts';
import { hubLogin, sessionHeaders } from '../../tests/e2e/hubOidc.mjs';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function parse(argv) {
  const [verb, ...rest] = argv;
  const out = { verb, label: 'cloud-bridge' };
  for (let i = 0; i < rest.length; i += 2) out[rest[i].replace(/^--/, '')] = rest[i + 1];
  return out;
}

let session = null;
async function http(api, method, p, body, extraHeaders = {}) {
  session ??= await hubLogin(api, '');
  const text = body === undefined ? undefined : JSON.stringify(body);
  const headers = { ...sessionHeaders(session, process.env.HEIMDALL_LOCAL_UI_ORIGIN || api), ...extraHeaders, ...(text === undefined ? {} : { 'Content-Type': 'application/json' }) };
  const res = await fetch(`${api}${p}`, { method, headers, body: text });
  const raw = await res.text();
  let json = null;
  try { json = JSON.parse(raw); } catch { /* not JSON */ }
  return { status: res.status, data: json?.data, error: json?.error, raw };
}

async function draw({ 'hub-origin': hubOrigin, out }) {
  const p = await drawRemoteBridgePairing(hubOrigin);
  fs.writeFileSync(out, JSON.stringify({ code: p.code, pairSalt: p.pairSalt, hubOrigin: p.hubOrigin }), { mode: 0o600 });
  return `drew a pairing for ${hubOrigin} (${out})`;
}

async function approve({ api, key, pairing: file, label }) {
  const saved = JSON.parse(fs.readFileSync(file, 'utf8'));
  const keys = await derivePairKeys(saved.code, { kind: 'remote_bridge', userId: '', hubOrigin: saved.hubOrigin, pairSalt: saved.pairSalt });
  const outcome = await approvePairing({ api, key, label, pairing: { code: saved.code, pairSalt: saved.pairSalt, hubOrigin: saved.hubOrigin, keys } });
  return `approved and pinned ${outcome.bridgeId}`;
}

/**
 * The browser's approval of a drawn pairing, as the seed approver device: the UI's own
 * approveRemoteBridge, waiting for the grant with the UI's waitForRemoteGrant. `target`
 * is the Enable answer's {targetBridgeId, enrolNonce} (C6.2); `signal` ends the waits.
 * Also used by ceremony-e2e.mjs.
 */
export async function approvePairing({ api, key, pairing, label = 'cloud-bridge', target = {}, signal }) {
  const ap = await openSeedApprover({ api, key });
  const chain = async () => verifyDirectory((await http(api, 'GET', '/api/v1/vault/directory')).data, ap.userId, null);
  const withBytes = async (fn) => { const b = Uint8Array.from(ap.keyringBytes); try { return await fn(b); } finally { b.fill(0); } };
  let target_ = null;
  try {
    // The grant appears once the bridge has authorised (it polls from boot).
    const verify = async (lookups) => {
      const v = await http(api, 'POST', '/api/v1/device/verify', { pair_lookups: lookups });
      if (v.status === 200 && v.data?.kind) return v.data;
      throw Object.assign(new Error(`no pending remote bridge for this pairing (${v.status})`), { status: v.status });
    };
    return await approveRemoteBridge(pairing, label, {
      identity: ap.identity,
      verifyLookups: ([lookup]) => waitForRemoteGrant(verify, lookup, { signal, timeoutMs: 120_000 }),
      chainForApproval: chain,
      withKeyringBytes: (_c, fn) => withBytes(fn),
      approve: async (body) => {
        const r = await http(api, 'POST', '/api/v1/device/approve', body);
        if (r.status !== 200) throw Object.assign(new Error(`approve refused (${r.status} ${r.raw})`), { status: r.status, details: r.error?.details, errorCause: r.error?.cause });
        return String(r.data?.hub_observed?.bridge_id || '');
      },
      waitForBridge: async (bridgeId) => {
        for (const deadline = Date.now() + 120_000; !target_; await sleep(250)) {
          signal?.throwIfAborted();
          const pk = await http(api, 'GET', `/api/v1/bridges/${bridgeId}/public-key?enrollment=1`);
          if (pk.status === 200 && pk.data?.unseal_key_signature) target_ = bridgeUnsealTargetFromRecord(bridgeId, pk.data);
          else if (Date.now() > deadline) throw new Error(`bridge ${bridgeId} was approved but never connected for its keyring`);
        }
      },
      chainAfter: chain,
      deliver: async (bridgeId, c, opts) => {
        await deliverKeyringToBridge(bridgeId, c, {
          fetchTarget: async () => target_,
          dispatch: async (id, payload) => {
            const r = await http(api, 'POST', `/api/v1/bridges/${id}/unseal`, payload);
            if (r.status !== 200 || r.data?.ok === false) throw new Error(`unseal refused (${r.status} ${r.raw})`);
            return r.data;
          },
          withKeyringBytes: withBytes,
        }, { enrollment: true, identityPublicKey: opts.identityPublicKey, expectedPublicKey: opts.expectedPublicKey, extra: { enrollment: true, expected_public_key: opts.expectedPublicKey.trim().toLowerCase(), pair_mac: opts.pairMac } });
      },
    }, target);
  } finally {
    ap.keyringBytes.fill(0);
  }
}

/**
 * REQ-CLD-13 (C6.1): the hub approves a cloud bridge only while the owner has an approved
 * recovery key wrapped at the current epoch. Ensures one exists, created by the seed
 * approver as the UI's createRecoveryKey does (buildRecoveryKey, signed POST
 * /vault/devices/recovery). The 12-word entropy is random and discarded: this is a
 * throwaway local hub. Idempotent (GET /remote-bridge reports recovery_ok).
 */
export async function ensureRecoveryKey({ api, key }) {
  const before = await http(api, 'GET', '/api/v1/remote-bridge');
  if (before.status !== 200) throw new Error(`cannot read the cloud bridge status (${before.status} ${before.raw})`);
  if (before.data?.recovery_ok === true) return 'recovery key: already current';
  const ap = await openSeedApprover({ api, key });
  try {
    const chain = await verifyDirectory((await http(api, 'GET', '/api/v1/vault/directory')).data, ap.userId, null);
    const entropy = crypto.getRandomValues(new Uint8Array(16));
    const { body, deviceId } = await buildRecoveryKey(ap.identity, chain, Uint8Array.from(ap.keyringBytes), entropy);
    entropy.fill(0);
    const p = '/api/v1/vault/devices/recovery';
    const r = await http(api, 'POST', p, body, await ap.signed('POST', p, JSON.stringify(body)));
    if (r.status !== 200 && r.status !== 201) throw new Error(`recovery key refused (${r.status} ${r.raw})`);
    const after = await http(api, 'GET', '/api/v1/remote-bridge');
    if (after.data?.recovery_ok !== true) throw new Error('the hub still reports no current recovery key');
    return `recovery key: created ${deviceId}`;
  } finally {
    ap.keyringBytes.fill(0);
  }
}

/**
 * POST /api/v1/remote-bridge/enable: the hub's half of an Enable (C6.1), which records the
 * enrolment marker the remote approval commit requires. The ticket is not used: this
 * harness hands S to the container itself, as the Worker would. Never printed.
 */
async function enable({ api }) {
  const r = await http(api, 'POST', '/api/v1/remote-bridge/enable', {});
  if (r.status !== 200 || !r.data?.nonce) throw new Error(`enable refused (${r.status} ${r.error?.cause ?? ''})`);
  return `enable: marker recorded, expires ${r.data.expires_at}`;
}

// models: the UI's "refresh models" on the remote bridge (POST .../providers/discover
// {stage: "models"}), which sends provider_models_discover to the bridge. Prints the
// HTTP status and each provider's models_state (C3.5b: the container must not run a
// provider CLI as the bridge for it).
async function models({ api }) {
  const list = await http(api, 'GET', '/api/v1/bridges');
  const rows = Array.isArray(list.data) ? list.data : (list.data?.bridges ?? []);
  const bridge = rows.find((b) => b.kind === 'remote') ?? rows[0];
  if (!bridge?.bridge_id) throw new Error(`no bridge (${list.status})`);
  const r = await http(api, 'POST', `/api/v1/bridges/${bridge.bridge_id}/providers/discover`, { stage: 'models' });
  const states = (r.data?.providers ?? []).map((p) => `${p.provider}=${p.models_state}`).join(' ');
  return `models ${r.status} ${states || '(no providers)'}`;
}

async function owner({ api }) {
  const me = await http(api, 'GET', '/api/v1/me');
  if (!me.data?.user_id) throw new Error(`cannot resolve the hub user (${me.status})`);
  return me.data.user_id;
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  try {
    const a = parse(process.argv.slice(2));
    const run = { draw, approve, owner, recovery: ensureRecoveryKey, enable, models }[a.verb];
    if (!run) throw new Error(`unknown verb ${a.verb} (draw | approve | owner | recovery | enable | models)`);
    console.log(await run(a));
  } catch (err) {
    console.error(`remote-approver: ${err?.message || err}`);
    process.exitCode = 1;
  }
}
