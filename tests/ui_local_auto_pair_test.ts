// DEV-ONLY browser auto-pair with a local hub's seed approver:
//   - src/ui/services/deviceVault.ts hands a fresh pairing code to `autoPair` (only
//     when it is configured; production builds leave it null),
//   - scripts/lib/dev-auto-pair.mjs serves POST /_dev/auto-pair for a local dev server.
// Hermetic: memory device store, fake vault API, fake approver; no hub, no browser.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_local_auto_pair_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { EventEmitter } from 'node:events';

const dv = await import('../src/ui/services/deviceVault.ts');
const ident = await import('../src/ui/utils/deviceIdentity.ts');
const { localAutoPair } = await import('../src/ui/services/localAutoPair.ts');
const { createDevAutoPairHandler, approverKeys, isLoopback } = await import('../scripts/lib/dev-auto-pair.mjs');

const USER = 'alice';

function fakeApi(kv: any): any {
  const overrides: Record<string, any> = {
    pairingHubOrigin: () => 'https://hub.example.test:443',
    fetchVaultDirectory: async () => ({ version: 4 }),
    fetchVaultSelf: async () => null,
    postVaultRegister: async () => {
      const id = await ident.loadDeviceIdentity(kv, USER);
      return { device_id: id!.deviceId, fingerprint: id!.fingerprint };
    },
  };
  const refuse = async () => { throw new Error('unexpected API call in test'); };
  return new Proxy(overrides, { get: (t, k: string) => t[k] ?? refuse });
}

function recorder() {
  const actions: Array<{ type: string; payload?: any }> = [];
  return {
    dispatch: (a: any) => { actions.push(a); return a; },
    last: (type: string) => [...actions].reverse().find((a) => a.type === type)?.payload,
  };
}

async function bootPending(autoPair: ((code: string) => Promise<void>) | null) {
  const kv = ident.memoryDeviceStore();
  dv.configureDeviceVault({ kv, api: fakeApi(kv), autoPair, pollIntervalMs: 60_000 });
  const rec = recorder();
  dv.stopDeviceVault();
  await dv.bootDeviceVault(USER, rec.dispatch);
  return rec;
}

test('production default: the auto-pair hook is compiled out (null)', () => {
  assert.equal(localAutoPair, null);
});

test('flag off: a new browser waits for approval and sends its code nowhere', async () => {
  const rec = await bootPending(null);
  assert.equal(rec.last('deviceVault/deviceVaultStatusChanged')?.status, 'pending-approval');
  dv.stopDeviceVault();
});

test('flag on: the fresh pairing code is handed to the local dev server', async () => {
  const sent: string[] = [];
  const rec = await bootPending(async (code) => { sent.push(code); });
  const status = rec.last('deviceVault/deviceVaultStatusChanged');
  assert.equal(status?.status, 'pending-approval');
  assert.deepEqual(sent, [status.userCode], 'exactly the code the browser shows, once');
  dv.stopDeviceVault();
});

test('flag on: a failing dev server leaves the browser pending (manual approval still works)', async () => {
  const rec = await bootPending(async () => { throw new Error('dev server down'); });
  assert.equal(rec.last('deviceVault/deviceVaultStatusChanged')?.status, 'pending-approval');
  dv.stopDeviceVault();
});

// ── dev server handler ────────────────────────────────────────────────────────

function hubDir() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'autopair-'));
  fs.mkdirSync(path.join(dir, 'approver', 'users', 'paid'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'approver', 'device.json'), '{}');
  fs.writeFileSync(path.join(dir, 'approver', 'users', 'paid', 'device.json'), '{}');
  fs.writeFileSync(path.join(dir, 'instance.env'), [
    'PROXY_URL=http://127.0.0.1:18080', `APPROVER_KEY=${path.join(dir, 'approver', 'device.json')}`, 'UI_ORIGIN=http://127.0.0.1:15173',
  ].join('\n') + '\n');
  return dir;
}

function call(handler: any, { method = 'POST', url = '/_dev/auto-pair', peer = '127.0.0.1', type = 'application/json', body = '' } = {}) {
  return new Promise<{ status: number; body: any; nexted: boolean }>((resolve) => {
    const req: any = new EventEmitter();
    Object.assign(req, { method, url, headers: { 'content-type': type }, socket: { remoteAddress: peer }, destroy() {} });
    const res: any = { statusCode: 0, setHeader() {}, end(text: string) { resolve({ status: res.statusCode, body: JSON.parse(text), nexted: false }); } };
    handler(req, res, () => resolve({ status: 0, body: null, nexted: true }));
    queueMicrotask(() => { if (body) req.emit('data', body); req.emit('end'); });
  });
}

const CODE = 'ABCD-EFGH-JKLM-NP';

test('handler: off unless a local hub instance directory is configured', () => {
  assert.equal(createDevAutoPairHandler({ hubDir: '' }), null);
});

test('handler: approves with the seed approver and falls through to seeded accounts', async () => {
  const dir = hubDir();
  const tried: string[] = [];
  const handler = createDevAutoPairHandler({ hubDir: dir, log: () => {}, approve: async (_env: any, k: any, code: string) => {
    tried.push(`${k.user || 'default'}:${code}`);
    return { ok: k.user === 'paid', out: k.user === 'paid' ? 'approved' : 'approver: the pairing code matches no pending browser' };
  } });
  const r = await call(handler, { body: JSON.stringify({ code: CODE }) });
  assert.equal(r.status, 200);
  assert.deepEqual(tried, [`default:${CODE}`, `paid:${CODE}`]);
});

test('handler: refuses non-loopback peers, non-JSON bodies, malformed codes; passes other paths on', async () => {
  const dir = hubDir();
  let approvals = 0;
  const handler = createDevAutoPairHandler({ hubDir: dir, log: () => {}, approve: async () => { approvals += 1; return { ok: true, out: '' }; } });
  assert.equal((await call(handler, { peer: '192.168.0.9', body: JSON.stringify({ code: CODE }) })).status, 403);
  assert.equal((await call(handler, { type: 'text/plain', body: JSON.stringify({ code: CODE }) })).status, 415);
  assert.equal((await call(handler, { body: JSON.stringify({ code: 'not-a-code' }) })).status, 400);
  assert.equal((await call(handler, { method: 'GET' })).status, 405);
  assert.equal((await call(handler, { url: '/api/v1/me' })).nexted, true);
  assert.equal(approvals, 0);
  // Under a preview path prefix it is the same endpoint.
  assert.equal((await call(handler, { url: '/api/v1/preview/sh_1/_dev/auto-pair', body: JSON.stringify({ code: CODE }) })).status, 200);
});

test('handler helpers: approver keys and loopback detection', () => {
  const dir = hubDir();
  assert.deepEqual(approverKeys(dir).map((k: any) => k.user), ['', 'paid']);
  for (const a of ['127.0.0.1', '::1', '::ffff:127.0.0.1']) assert.ok(isLoopback(a), a);
  for (const a of ['10.0.0.1', '::ffff:192.168.1.2', '']) assert.ok(!isLoopback(a), a);
});
