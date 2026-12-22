// C2.1: the hub control plane of the remote-bridge Worker, against in-memory fakes.
// RUN: (cd deploy/cloudflare && node --test test/control_test.ts)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { routeControl } from '../src/core/router.ts';
import { constantTimeEqual, isHub } from '../src/core/auth.ts';
import { OWN_KEYS, RemoteBridgeCore } from '../src/core/bridge.ts';
import type { ContainerControl, Storage } from '../src/core/types.ts';

const HUB_KEY = 'k'.repeat(48);
const AUTH = `Bearer ${HUB_KEY}`;

function memStorage() {
  const m = new Map<string, unknown>();
  const s: Storage & { map: Map<string, unknown> } = {
    map: m,
    async get<T>(k: string) { return m.get(k) as T | undefined; },
    async put(k: string, v: unknown) { m.set(k, v); },
    async delete(k: string) { return m.delete(k); },
  };
  return s;
}

function fakeContainer() {
  const calls: Array<{ op: string; env?: Record<string, string> }> = [];
  let state = 'stopped';
  const c: ContainerControl & { calls: typeof calls } = {
    calls,
    async start(env) { calls.push({ op: 'start', env }); state = 'running'; },
    async stop() { calls.push({ op: 'stop' }); state = 'stopping'; },
    async destroy() { calls.push({ op: 'destroy' }); state = 'stopped'; },
    async state() { return state; },
  };
  return c;
}

let seq = 0;
const random = { bytes: (n: number) => { seq++; return new Uint8Array(n).fill(seq); } };
const config = { hubKey: HUB_KEY, hubUrl: 'https://hub.example.test', workerOrigin: 'https://rb.example.workers.dev' };

test('only the four operations are reachable, and only with the hub key', () => {
  assert.deepEqual(routeControl('POST', '/v1/u/usr_a/start', AUTH, HUB_KEY), { kind: 'control', owner: 'usr_a', op: 'start' });
  assert.deepEqual(routeControl('POST', '/v1/u/usr_a/stop', AUTH, HUB_KEY), { kind: 'control', owner: 'usr_a', op: 'stop' });
  assert.deepEqual(routeControl('POST', '/v1/u/usr_a/destroy', AUTH, HUB_KEY), { kind: 'control', owner: 'usr_a', op: 'destroy' });
  assert.deepEqual(routeControl('GET', '/v1/u/usr_a/status', AUTH, HUB_KEY), { kind: 'control', owner: 'usr_a', op: 'status' });
  // With the hub key: every other path or method is 403.
  for (const [m, p] of [
    ['GET', '/v1/u/usr_a/start'], ['POST', '/v1/u/usr_a/status'], ['PUT', '/v1/u/usr_a/start'],
    ['GET', '/v1/u/usr_a/state'], ['PUT', '/v1/u/usr_a/state'], ['POST', '/v1/u/usr_a/wipe'], ['POST', '/v1/u/usr_a/pin'],
    ['POST', '/v1/u/usr_a/env'], ['POST', '/v1/u/usr_a/image'], ['POST', '/v1/u/usr_a/export'], ['GET', '/v1/u/usr_a'],
    ['POST', '/v1/u/usr_a/start/extra'], ['GET', '/'], ['POST', '/b/usr_a/start'], ['POST', '/v1/u/bad|owner/start'],
    ['POST', '/v1/enrol'], ['POST', '/v1/u/%E0%A4%A/start'], ['POST', '/v1/u/usr%2Fa/start'],
  ] as const) {
    const r = routeControl(m, p, AUTH, HUB_KEY);
    assert.equal(r.kind === 'refuse' && r.status, 403, `${m} ${p}`);
  }
  // Without or with a wrong key: 401, whatever the path.
  for (const h of [null, '', 'Bearer', `Bearer ${HUB_KEY}x`, `bearer ${HUB_KEY}`, `Basic ${HUB_KEY}`, `Bearer ${'k'.repeat(47)}`]) {
    const r = routeControl('POST', '/v1/u/usr_a/start', h, HUB_KEY);
    assert.equal(r.kind === 'refuse' && r.status, 401, String(h));
  }
});

test('a short or empty configured hub key never authenticates', () => {
  assert.equal(isHub('Bearer short', 'short'), false);
  assert.equal(isHub('Bearer ', ''), false);
  assert.ok(constantTimeEqual('abc', 'abc'));
  assert.ok(!constantTimeEqual('abc', 'abd') && !constantTimeEqual('abc', 'abcd'));
});

test('start mints and rotates the per-start token; stop clears it; status shows no secret', async () => {
  const s = memStorage();
  const c = fakeContainer();
  const core = new RemoteBridgeCore('usr_a', s, c, config, random, () => 1000);
  await core.start();
  const t1 = s.map.get('start_token') as string;
  assert.match(t1, /^[0-9a-f]{64}$/);
  assert.ok(await core.startTokenOk(t1));
  await core.start();
  const t2 = s.map.get('start_token') as string;
  assert.notEqual(t1, t2, 'rotated on every start');
  assert.equal(await core.startTokenOk(t1), false, 'the old token is dead');
  const st = await core.status();
  assert.deepEqual(st, { state: 'running', start_token_live: true, started_at: 1000 });
  assert.ok(!JSON.stringify(st).includes(t2));
  await core.stop();
  assert.equal(s.map.has('start_token'), false);
  assert.equal(await core.startTokenOk(t2), false, 'a stopped container has no live token');
  assert.equal(await core.startTokenOk(null), false);
});

test('the container env holds only fixed HEIMDALL_* names and no hub key', async () => {
  const s = memStorage();
  const c = fakeContainer();
  const core = new RemoteBridgeCore('usr_a', s, c, config, random);
  await core.start();
  const env = c.calls.find((x) => x.op === 'start')!.env!;
  assert.deepEqual(Object.keys(env).sort(), ['HEIMDALL_HUB_URL', 'HEIMDALL_REMOTE_OWNER', 'HEIMDALL_START_TOKEN', 'HEIMDALL_STATE_URL']);
  for (const k of Object.keys(env)) assert.ok(k.startsWith('HEIMDALL_'), k);
  assert.ok(!Object.values(env).some((v) => v.includes(HUB_KEY)), 'the hub key never reaches the container');
  assert.equal(env.HEIMDALL_STATE_URL, 'https://rb.example.workers.dev/v1/c/usr_a/state');
  // start() takes no caller input: there is no parameter through which a request body could flow.
  assert.equal(core.start.length, 0);
});

test('destroy hard-stops and deletes only our keys', async () => {
  const s = memStorage();
  await s.put('someone_elses_key', 'keep');
  const c = fakeContainer();
  const core = new RemoteBridgeCore('usr_a', s, c, config, random);
  await core.start();
  await core.destroy();
  assert.deepEqual(c.calls.map((x) => x.op), ['start', 'destroy']);
  for (const k of OWN_KEYS) assert.equal(s.map.has(k), false, k);
  assert.equal(s.map.get('someone_elses_key'), 'keep', 'never deleteAll');
});

test('activity expiry never stops the container', () => {
  const core = new RemoteBridgeCore('usr_a', memStorage(), fakeContainer(), config, random);
  assert.equal(core.onActivityExpired(), 'renew');
});
