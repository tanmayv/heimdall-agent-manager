// C11.2: the TS twin of the remote_bridge vault kind (Odin: src/lib/vault, C11.1).
// Pinned by the shared vectors: pairing.remote_bridge and bridge_chain.remote_proof_json.
//
// RUN: node --test tests/ui_vault_remote_bridge_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  derivePairKeys,
  pairApproveMac,
  pairBridgePayload,
  pairKeyMac,
  pairRemoteBridgePayload,
  pairStretchSalt,
  verifyPairKeyMac,
  type PairContext,
} from '../src/ui/utils/vaultPairing.ts';
import { deviceKindFromId, isBridgeKind, kindPolicy } from '../src/ui/utils/vaultStatements.ts';
import { splitDeviceRows } from '../src/ui/utils/devicesPanelModel.ts';

const { verifyBridgeChainProof, wrapRecipients } = await import('../src/ui/utils/vaultDirectoryVerify.ts');
const { vaultIdFor } = await import('../src/ui/utils/vaultKeyring.ts');

const here = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(here, 'fixtures/vault_v2_vectors.json'), 'utf8'));
const p = V.pairing;
const r = p.remote_bridge;
const remoteCtx: PairContext = { kind: 'remote_bridge', userId: '', hubOrigin: p.hub_origin, pairSalt: r.pair_salt };

test('remote_bridge policy: receives a wrap, never approves; a local bridge receives none', () => {
  assert.equal(deviceKindFromId('remote_bridge'), 'remote_bridge');
  assert.deepEqual({ ...kindPolicy('remote_bridge') }, { canApprove: false, countsAsApprover: false, receivesWrap: true });
  assert.equal(kindPolicy('bridge').receivesWrap, false);
  assert.ok(isBridgeKind('bridge') && isBridgeKind('remote_bridge'));
  assert.ok(!isBridgeKind('browser') && !isBridgeKind('recovery') && !isBridgeKind(undefined));
});

test('remote_bridge pairing vectors match the Odin vectors', async () => {
  assert.equal(pairStretchSalt(remoteCtx), r.stretch_salt);
  const keys = await derivePairKeys(p.code, remoteCtx);
  assert.equal(keys.lookup, r.lookup);
  const payload = pairRemoteBridgePayload(r.identity_public_key, r.ecdh_public_key, r.wrap_public_key, r.code_challenge);
  assert.equal(await pairKeyMac(keys, 'remote_bridge', payload), r.key_mac);
  assert.ok(await verifyPairKeyMac(keys, 'remote_bridge', payload, r.key_mac));
  assert.equal(await pairApproveMac(keys, r.approval_statement, r.root_sign_pub), r.approve_mac);
});

test('remote_bridge key_mac binds the wrap key, the kind and the payload shape', async () => {
  const keys = await derivePairKeys(p.code, remoteCtx);
  // A relaying hub substitutes the wrap key: the approver refuses.
  const swapped = pairRemoteBridgePayload(r.identity_public_key, r.ecdh_public_key, r.ecdh_public_key, r.code_challenge);
  assert.equal(await verifyPairKeyMac(keys, 'remote_bridge', swapped, r.key_mac), false);
  // A plain-bridge payload or kind never passes as a remote one.
  const plain = pairBridgePayload(r.identity_public_key, r.ecdh_public_key, r.code_challenge);
  assert.equal(await verifyPairKeyMac(keys, 'bridge', plain, r.key_mac), false);
  const payload = pairRemoteBridgePayload(r.identity_public_key, r.ecdh_public_key, r.wrap_public_key, r.code_challenge);
  assert.equal(await verifyPairKeyMac(keys, 'bridge', payload, r.key_mac), false);
  assert.throws(() => pairRemoteBridgePayload(r.identity_public_key, r.ecdh_public_key, '04zz', r.code_challenge));
  // A remote bridge has no account before approval, like a local one.
  assert.throws(() => pairStretchSalt({ ...remoteCtx, userId: V.user_id }));
});

test('wrapRecipients includes an approved remote_bridge and never a local bridge', () => {
  const dev = (id: string, kind: string) => [id, { device_id: id, kind }] as const;
  const chain = { trusted: new Map([dev('b', 'browser'), dev('r', 'recovery'), dev('l', 'bridge'), dev('rb', 'remote_bridge')]) };
  assert.deepEqual(wrapRecipients(chain as any).map((d: any) => d.device_id).sort(), ['b', 'r', 'rb']);
});

test('devices panel lists a remote bridge with the bridges', () => {
  const row = (device_id: string, kind: string) => ({ device_id, kind, status: 'approved' }) as any;
  const { bridges, devices } = splitDeviceRows([row('l', 'bridge'), row('rb', 'remote_bridge'), row('b', 'browser')]);
  assert.deepEqual(bridges.map((d) => d.device_id), ['l', 'rb']);
  assert.deepEqual(devices.map((d) => d.device_id), ['b']);
});

// The epoch commits the bridge would compute from its keyring; for this kind-binding
// test they are read from the proof's own epoch carriers.
function commitsOf(proof: any): Array<{ epoch: number; commit: string }> {
  return proof.epochs.map((c: any) => ({ epoch: c.epoch, commit: /\nepoch_commit=([0-9a-f]{64})/.exec(c.statement)![1] }));
}

test('chain proof: the subject approval must name exactly the kind the bridge enrolled as', async () => {
  const bc = V.bridge_chain;
  const remote = JSON.parse(bc.remote_proof_json);
  const local = JSON.parse(bc.proof_json);
  const remoteId = bc.remote_bridge_identity_public_key;
  const keyringVaultId = await vaultIdFor(remote.root_sign_pub);
  const ctx = (bridgeIdentityPub: string, expectedKind?: any) => ({ ownerUserId: bc.user_id, bridgeIdentityPub, pinnedRootSignPub: null, keyringVaultId, expectedKind });
  assert.equal(await verifyBridgeChainProof(remote, commitsOf(remote), ctx(remoteId, 'remote_bridge')), remote.root_sign_pub);
  // The default (a local bridge) refuses a remote_bridge approval, and the reverse.
  await assert.rejects(verifyBridgeChainProof(remote, commitsOf(remote), ctx(remoteId)), /bridge approval/);
  await assert.rejects(verifyBridgeChainProof(local, commitsOf(local), ctx(bc.bridge_identity_public_key, 'remote_bridge')), /bridge approval/);
  // Another identity key, or a non-bridge expected kind, is refused.
  await assert.rejects(verifyBridgeChainProof(remote, commitsOf(remote), ctx(bc.bridge_identity_public_key, 'remote_bridge')), /bridge approval/);
  await assert.rejects(verifyBridgeChainProof(remote, commitsOf(remote), ctx(remoteId, 'browser')), /expected kind/);
});
