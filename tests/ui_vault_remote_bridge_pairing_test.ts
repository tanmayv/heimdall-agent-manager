// C11.5: hub-blind pairing of a remote (cloud) bridge from the browser. The browser
// draws the code; the code never goes to the hub; key_mac over identity | ECDH | wrap
// key | challenge is verified before anything is signed or sealed; the approval carries
// a standing wrap sealed to the verified wrap key; rotations then cover the bridge.
// Hermetic: FakeHub (signed directory), fake bridge keys, recorded hub calls.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_vault_remote_bridge_pairing_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { FakeHub, FIXTURE_HUB_ORIGIN, USER, newBrowser } from './helpers/vaultDirectoryFixture.ts';

const { drawRemoteBridgePairing, approveRemoteBridge } = await import('../src/ui/utils/remoteBridgePairing.ts');
const { FlowRefused, buildRotation } = await import('../src/ui/utils/vaultDeviceFlows.ts');
const { pairKeyMac, pairRemoteBridgePayload, pairApproveMac, derivePairKeys } = await import('../src/ui/utils/vaultPairing.ts');
const { openVerifiedWrap } = await import('../src/ui/utils/vaultKeyringWrap.ts');
const { wrapRecipients } = await import('../src/ui/utils/vaultDirectoryVerify.ts');
const { parseStatement } = await import('../src/ui/utils/vaultDirectoryVerify.ts');

const hex = (b: ArrayBuffer) => Buffer.from(b).toString('hex');

async function bridgeKeys() {
  const id = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']) as CryptoKeyPair;
  const ecdh = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']) as CryptoKeyPair;
  const wrap = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']) as CryptoKeyPair;
  return {
    identityPub: hex(await crypto.subtle.exportKey('raw', id.publicKey)),
    ecdhPub: hex(await crypto.subtle.exportKey('raw', ecdh.publicKey)),
    wrapPub: hex(await crypto.subtle.exportKey('raw', wrap.publicKey)),
    wrapPrivate: wrap.privateKey,
  };
}

/** What the hub's /device/verify serves for the remote bridge's grant (honest by default). */
async function grantInfo(pairing: any, k: Awaited<ReturnType<typeof bridgeKeys>>, challenge = 'pkce-challenge_remote') {
  // The bridge derived the same keys from the code the Worker gave it.
  const bridgeSide = await derivePairKeys(pairing.code, { kind: 'remote_bridge', userId: '', hubOrigin: pairing.hubOrigin, pairSalt: pairing.pairSalt });
  return {
    kind: 'bridge', is_bridge_enrollment: true, bridge_device_kind: 'remote_bridge',
    bridge_identity_public_key: k.identityPub, bridge_public_key: k.ecdhPub, bridge_wrap_public_key: k.wrapPub,
    hub_observed: { bridge_public_key_on_record: k.ecdhPub }, code_challenge: challenge,
    pair_key_mac: await pairKeyMac(bridgeSide, 'remote_bridge', pairRemoteBridgePayload(k.identityPub, k.ecdhPub, k.wrapPub, challenge)),
    pair_salt: pairing.pairSalt, pair_hub_origin: pairing.hubOrigin,
  } as any;
}

/** Deps that record every hub call; approve() commits like the hub (log + row + wrap). */
function deps(hub: FakeHub, approver: any, info: any) {
  const calls: Array<{ op: string; arg: unknown }> = [];
  let sealed = 0;
  return {
    calls, sealedCount: () => sealed,
    d: {
      identity: approver,
      verifyLookups: async (lookups: string[]) => { calls.push({ op: 'verify', arg: lookups }); return info; },
      chainForApproval: () => hub.chain(),
      withKeyringBytes: async (_chain: any, fn: (b: Uint8Array) => Promise<any>) => {
        sealed++;
        const kr = await hub.keyringBytes(approver);
        try { return await fn(kr); } finally { kr.fill(0); }
      },
      approve: async (body: any) => {
        calls.push({ op: 'approve', arg: body });
        const va = body.vault_approval;
        await hub.append(va.statement, va.signature);
        const st = parseStatement(va.statement)!;
        hub.rows.set(st.subject_device_id, {
          device_id: st.subject_device_id, kind: 'remote_bridge', label: 'cloud', status: 'approved', sign_alg: st.subject_sign_alg, wrap_alg: st.subject_wrap_alg,
          sign_public_key: st.subject_sign_pub, ecdh_public_key: st.subject_ecdh_pub, bridge_id: 'brg_cloud', approved_by_device_id: approver.deviceId,
        } as any);
        hub.wraps.set(st.subject_device_id, va.wrap);
        return 'brg_cloud';
      },
      waitForBridge: async (id: string) => { calls.push({ op: 'wait', arg: id }); },
      chainAfter: () => hub.chain(),
      deliver: async (bridgeId: string, _chain: any, opts: any) => { calls.push({ op: 'deliver', arg: { bridgeId, ...opts } }); },
    },
  };
}

async function setup() {
  const hub = new FakeHub();
  const a = await newBrowser();
  await hub.genesis(a);
  const pairing = await drawRemoteBridgePairing(FIXTURE_HUB_ORIGIN);
  const k = await bridgeKeys();
  return { hub, a, pairing, k };
}

test('drawRemoteBridgePairing derives remote_bridge keys and refuses a malformed origin', async () => {
  const p = await drawRemoteBridgePairing(FIXTURE_HUB_ORIGIN);
  const again = await derivePairKeys(p.code, { kind: 'remote_bridge', userId: '', hubOrigin: FIXTURE_HUB_ORIGIN, pairSalt: p.pairSalt });
  assert.equal(p.keys.lookup, again.lookup);
  await assert.rejects(drawRemoteBridgePairing('https://hub.example.test'));
});

test('approval: verified keys, standing wrap to the wrap key, pair_mac delivered, code never sent to the hub', async () => {
  const { hub, a, pairing, k } = await setup();
  const info = await grantInfo(pairing, k);
  const r = deps(hub, a, info);
  const out = await approveRemoteBridge(pairing, 'Cloud bridge', r.d);
  assert.equal(out.bridgeId, 'brg_cloud');
  assert.deepEqual(r.calls.map((c) => c.op), ['verify', 'approve', 'wait', 'deliver']);
  // The hub saw only the lookup, never the code (in any spelling).
  const sent = JSON.stringify(r.calls);
  for (const spelling of [pairing.code, pairing.code.replace(/-/g, ''), pairing.code.toLowerCase()]) assert.ok(!sent.includes(spelling), `code leaked as ${spelling}`);
  assert.deepEqual(r.calls[0].arg, [pairing.keys.lookup]);
  // The approval names the remote bridge and its wrap key, and the wrap opens with it.
  const body = r.calls[1].arg as any;
  const st = parseStatement(body.vault_approval.statement)!;
  assert.equal(st.subject_kind, 'remote_bridge');
  assert.equal(st.subject_ecdh_pub, k.wrapPub);
  assert.ok(st.wrap_sha256);
  const chain = await hub.chain();
  const opened = await openVerifiedWrap(body.vault_approval.wrap, { userId: USER, recipientDeviceId: out.deviceId, recipientEcdhPrivate: k.wrapPrivate, chain });
  assert.equal(opened.entries.length, 1);
  for (const e of opened.entries) e.key.fill(0);
  // pair_mac for the bridge's first pin is bound to this approval and root.
  const del = r.calls[3].arg as any;
  assert.equal(del.pairMac, await pairApproveMac(pairing.keys, body.vault_approval.statement, chain.rootSignPub));
  assert.equal(del.identityPublicKey, k.identityPub);
  assert.equal(del.expectedPublicKey, k.ecdhPub);
});

test('C6.2: the approval attaches to the Enable answer bridge and carries its nonce', async () => {
  const { hub, a, pairing, k } = await setup();
  const r = deps(hub, a, await grantInfo(pairing, k));
  await approveRemoteBridge(pairing, 'Cloud bridge', r.d, { targetBridgeId: 'brg_cloud', enrolNonce: 'nonce_abcdefghijklmnop' });
  const body = r.calls[1].arg as any;
  assert.equal(body.target_bridge_id, 'brg_cloud', 're-enable / Set up again attach to the same bridge_id');
  assert.equal(body.enrol_nonce, 'nonce_abcdefghijklmnop');
  assert.equal(body.new_bridge_label, undefined, 'an attach never also names a new bridge');
  // A first enrolment (no bridge on the record) registers under the label, still with the nonce.
  const first = await setup();
  const r2 = deps(first.hub, first.a, await grantInfo(first.pairing, first.k));
  await approveRemoteBridge(first.pairing, 'Cloud bridge', r2.d, { targetBridgeId: '', enrolNonce: 'nonce_abcdefghijklmnop' });
  const b2 = r2.calls[1].arg as any;
  assert.equal(b2.new_bridge_label, 'Cloud bridge');
  assert.equal(b2.target_bridge_id, undefined);
  assert.equal(b2.enrol_nonce, 'nonce_abcdefghijklmnop');
});

test('a hub-substituted identity or wrap key is refused before anything is signed or sealed', async () => {
  const { hub, a, pairing, k } = await setup();
  const other = await bridgeKeys();
  const honest = await grantInfo(pairing, k);
  for (const [name, swapped] of [
    ['wrap key', { ...honest, bridge_wrap_public_key: other.wrapPub }],
    ['identity key', { ...honest, bridge_identity_public_key: other.identityPub }],
    ['ECDH key', { ...honest, bridge_public_key: other.ecdhPub, hub_observed: { bridge_public_key_on_record: other.ecdhPub } }],
    ['another pairing', { ...honest, pair_salt: '0'.repeat(32) }],
    ['a local bridge request', { ...honest, bridge_device_kind: undefined }],
  ] as const) {
    const r = deps(hub, a, swapped);
    await assert.rejects(approveRemoteBridge(pairing, 'Cloud bridge', r.d), (err) => err instanceof FlowRefused, name);
    assert.deepEqual(r.calls.map((c) => c.op), ['verify'], `${name}: nothing approved`);
    assert.equal(r.sealedCount(), 0, `${name}: no keyring opened, nothing sealed`);
  }
});

test('after approval the remote bridge is a wrap recipient, and a rotation re-wraps it', async () => {
  const { hub, a, pairing, k } = await setup();
  const r = deps(hub, a, await grantInfo(pairing, k));
  const out = await approveRemoteBridge(pairing, 'Cloud bridge', r.d);
  const chain = await hub.chain();
  assert.ok(wrapRecipients(chain).some((d) => d.device_id === out.deviceId), 'remote bridge is a wrap recipient');
  const kr = await hub.keyringBytes(a);
  try {
    const { body, nextKeyring } = await buildRotation(a, chain, kr);
    nextKeyring.fill(0);
    const wrap = body.wraps.find((w: any) => w.recipient_device_id === out.deviceId);
    assert.ok(wrap, 'the rotation wraps the remote bridge');
    await hub.append(body.statement, body.signature);
    for (const w of body.wraps) hub.wraps.set(w.recipient_device_id, w);
    // It opens with the remote bridge's wrap key at the new epoch.
    const opened = await openVerifiedWrap(hub.wraps.get(out.deviceId), { userId: USER, recipientDeviceId: out.deviceId, recipientEcdhPrivate: k.wrapPrivate, chain: await hub.chain() });
    assert.equal(opened.entries.length, 2);
    for (const e of opened.entries) e.key.fill(0);
  } finally {
    kr.fill(0);
  }
});
