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
import fs from 'node:fs';
import { realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

import { openSeedApprover } from '../local-runtime/approver.mjs';
import { approveRemoteBridge, drawRemoteBridgePairing } from '../../src/ui/utils/remoteBridgePairing.ts';
import { derivePairKeys } from '../../src/ui/utils/vaultPairing.ts';
import { deliverKeyringToBridge } from '../../src/ui/utils/vaultBridgeDelivery.ts';
import { bridgeUnsealTargetFromRecord } from '../../src/ui/utils/vaultBridgeUnseal.ts';
import { verifyDirectory } from '../../src/ui/utils/vaultDirectoryVerify.ts';
import { hubLogin, sessionHeaders } from '../../tests/e2e/hubOidc.mjs';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function parse(argv) {
  const [verb, ...rest] = argv;
  const out = { verb, label: 'cloud-bridge' };
  for (let i = 0; i < rest.length; i += 2) out[rest[i].replace(/^--/, '')] = rest[i + 1];
  return out;
}

let session = null;
async function http(api, method, p, body) {
  session ??= await hubLogin(api, '');
  const text = body === undefined ? undefined : JSON.stringify(body);
  const headers = { ...sessionHeaders(session, process.env.HEIMDALL_LOCAL_UI_ORIGIN || api), ...(text === undefined ? {} : { 'Content-Type': 'application/json' }) };
  const res = await fetch(`${api}${p}`, { method, headers, body: text });
  const raw = await res.text();
  let json = null;
  try { json = JSON.parse(raw); } catch { /* not JSON */ }
  return { status: res.status, data: json?.data, raw };
}

async function draw({ 'hub-origin': hubOrigin, out }) {
  const p = await drawRemoteBridgePairing(hubOrigin);
  fs.writeFileSync(out, JSON.stringify({ code: p.code, pairSalt: p.pairSalt, hubOrigin: p.hubOrigin }), { mode: 0o600 });
  return `drew a pairing for ${hubOrigin} (${out})`;
}

async function approve({ api, key, pairing: file, label }) {
  const saved = JSON.parse(fs.readFileSync(file, 'utf8'));
  const keys = await derivePairKeys(saved.code, { kind: 'remote_bridge', userId: '', hubOrigin: saved.hubOrigin, pairSalt: saved.pairSalt });
  const pairing = { code: saved.code, pairSalt: saved.pairSalt, hubOrigin: saved.hubOrigin, keys };
  const ap = await openSeedApprover({ api, key });
  const chain = async () => verifyDirectory((await http(api, 'GET', '/api/v1/vault/directory')).data, ap.userId, null);
  const withBytes = async (fn) => { const b = Uint8Array.from(ap.keyringBytes); try { return await fn(b); } finally { b.fill(0); } };
  let target = null;
  try {
    // The grant appears once the bridge has authorised (it polls from boot).
    let info = null;
    for (const deadline = Date.now() + 120_000; !info; await sleep(500)) {
      const v = await http(api, 'POST', '/api/v1/device/verify', { pair_lookups: [keys.lookup] });
      if (v.status === 200 && v.data?.kind) info = v.data;
      else if (Date.now() > deadline) throw new Error(`no pending remote bridge for this pairing (${v.status} ${v.raw})`);
    }
    const outcome = await approveRemoteBridge(pairing, label, {
      identity: ap.identity,
      verifyLookups: async () => info,
      chainForApproval: chain,
      withKeyringBytes: (_c, fn) => withBytes(fn),
      approve: async (body) => {
        const r = await http(api, 'POST', '/api/v1/device/approve', body);
        if (r.status !== 200) throw new Error(`approve refused (${r.status} ${r.raw})`);
        return String(r.data?.hub_observed?.bridge_id || '');
      },
      waitForBridge: async (bridgeId) => {
        for (const deadline = Date.now() + 120_000; !target; await sleep(250)) {
          const pk = await http(api, 'GET', `/api/v1/bridges/${bridgeId}/public-key?enrollment=1`);
          if (pk.status === 200 && pk.data?.unseal_key_signature) target = bridgeUnsealTargetFromRecord(bridgeId, pk.data);
          else if (Date.now() > deadline) throw new Error(`bridge ${bridgeId} was approved but never connected for its keyring`);
        }
      },
      chainAfter: chain,
      deliver: async (bridgeId, c, opts) => {
        await deliverKeyringToBridge(bridgeId, c, {
          fetchTarget: async () => target,
          dispatch: async (id, payload) => {
            const r = await http(api, 'POST', `/api/v1/bridges/${id}/unseal`, payload);
            if (r.status !== 200 || r.data?.ok === false) throw new Error(`unseal refused (${r.status} ${r.raw})`);
            return r.data;
          },
          withKeyringBytes: withBytes,
        }, { enrollment: true, identityPublicKey: opts.identityPublicKey, expectedPublicKey: opts.expectedPublicKey, extra: { enrollment: true, expected_public_key: opts.expectedPublicKey.trim().toLowerCase(), pair_mac: opts.pairMac } });
      },
    });
    return `approved and pinned ${outcome.bridgeId}`;
  } finally {
    ap.keyringBytes.fill(0);
  }
}

async function owner({ api }) {
  const me = await http(api, 'GET', '/api/v1/me');
  if (!me.data?.user_id) throw new Error(`cannot resolve the hub user (${me.status})`);
  return me.data.user_id;
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  try {
    const a = parse(process.argv.slice(2));
    const run = { draw, approve, owner }[a.verb];
    if (!run) throw new Error(`unknown verb ${a.verb} (draw | approve | owner)`);
    console.log(await run(a));
  } catch (err) {
    console.error(`remote-approver: ${err?.message || err}`);
    process.exitCode = 1;
  }
}
