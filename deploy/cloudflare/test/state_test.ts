// C2.2: the encrypted, chunked, generation-safe state store, against in-memory fakes.
// RUN: (cd deploy/cloudflare && node --test test/state_test.ts)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { RemoteBridgeCore } from '../src/core/bridge.ts';
import { deriveOwnerKeys, open, seal } from '../src/core/crypto.ts';
import { handleRequest } from '../src/core/router.ts';
import { CHUNK_BYTES, STATE_CAP_BYTES, StateStore } from '../src/core/state.ts';
import type { ContainerControl, WorkerConfig } from '../src/core/types.ts';
import { memStorage, TEST_STATE_KEY, type MemStorage } from './helpers.ts';

const HUB_KEY = 'k'.repeat(48);
const config: WorkerConfig = {
  hubKey: HUB_KEY, hubUrl: 'https://hub.example.test', workerOrigin: 'https://rb.example.workers.dev',
  drainDeadlineMs: 30_000, hubSilenceLimitMs: 6 * 3600_000, stateKey: TEST_STATE_KEY,
};
const random = { bytes: (n: number) => crypto.getRandomValues(new Uint8Array(n)) };

function fakeContainer() {
  const f = { running: false, env: null as Record<string, string> | null };
  const c: ContainerControl = {
    async running() { return f.running; },
    async start(env) { f.running = true; f.env = env; },
    async signalStop() {},
    async scheduleCheck() {},
    async destroy() { f.running = false; },
  };
  return { f, c };
}

async function setup(owner = 'usr_a') {
  const s = memStorage();
  const { f, c } = fakeContainer();
  const clock = { t: 1_000_000 };
  const core = new RemoteBridgeCore(owner, s, c, config, random, () => clock.t);
  await core.start();
  const token = f.env!.HEIMDALL_STATE_TOKEN;
  const store = new StateStore(owner, s, await deriveOwnerKeys(TEST_STATE_KEY, owner), random);
  return { s, f, core, token, store, clock, owner };
}

function blob(n: number, seed = 1): Uint8Array<ArrayBuffer> {
  const b = new Uint8Array(n);
  for (let i = 0; i < n; i++) b[i] = (i * 31 + seed) & 0xff;
  return b;
}

function contains(hay: Uint8Array, needle: Uint8Array): boolean {
  outer: for (let i = 0; i + needle.length <= hay.length; i++) {
    for (let j = 0; j < needle.length; j++) if (hay[i + j] !== needle[j]) continue outer;
    return true;
  }
  return false;
}

/** Every stored value as bytes (Uint8Array values) or UTF-8 text (everything else). */
function storedBytes(s: MemStorage): Uint8Array[] {
  const enc = new TextEncoder();
  return [...s.map.values()].map((v) => (v instanceof Uint8Array ? v : enc.encode(JSON.stringify(v))));
}

test('plaintext is never in storage', async () => {
  const { s, core, token } = await setup();
  const marker = new TextEncoder().encode('DEVICE-IDENTITY-PRIVATE-KEY-0123456789');
  const body = new Uint8Array(CHUNK_BYTES + 1000);
  body.set(marker, 10);
  body.set(marker, CHUNK_BYTES + 100);
  assert.equal((await core.statePut(token, 1, body)).status, 200);
  for (const v of storedBytes(s)) assert.ok(!contains(v, marker), 'plaintext marker found in storage');
});

test('restore returns the exact bytes, device identity intact', async () => {
  const { core, token } = await setup();
  for (const size of [0, 1, CHUNK_BYTES - 1, CHUNK_BYTES, CHUNK_BYTES + 1, 3 * CHUNK_BYTES + 17]) {
    const { core: c2, token: t2 } = await setup();
    const body = blob(size, size);
    assert.equal((await c2.statePut(t2, 1, body)).status, 200, `size ${size}`);
    const r = await c2.stateGet(t2);
    assert.equal(r.status, 200);
    assert.deepEqual(r.bytes, body, `size ${size}`);
    assert.equal(r.headers!['X-Heimdall-Generation'], '1');
    assert.equal(r.headers!['X-Heimdall-Next-Generation'], '2');
  }
  void core; void token;
});

test('put must be hi+1; older, skipped and different-mac repeats get 409 with current', async () => {
  const { core, token } = await setup();
  assert.equal((await core.statePut(token, 2, blob(10))).status, 409, 'skipping from 0');
  assert.equal((await core.statePut(token, 1, blob(10))).status, 200);
  assert.equal((await core.statePut(token, 2, blob(10, 2))).status, 200);
  for (const g of [1, 4]) {
    const r = await core.statePut(token, g, blob(10, 9));
    assert.deepEqual(r, { status: 409, body: { error: 'generation_conflict', current: 2 } }, `gen ${g}`);
  }
  const diff = await core.statePut(token, 2, blob(10, 99));
  assert.deepEqual(diff, { status: 409, body: { error: 'generation_conflict', current: 2 } }, 'same gen, other content');
});

test('same gen and mac repeat gets 200 repeated', async () => {
  const { core, token, s } = await setup();
  const body = blob(5000, 3);
  assert.deepEqual((await core.statePut(token, 1, body)).body, { generation: 1, repeated: false });
  const before = new Map(s.map);
  assert.deepEqual(await core.statePut(token, 1, body), { status: 200, body: { generation: 1, repeated: true } });
  assert.deepEqual([...s.map.keys()].sort(), [...before.keys()].sort(), 'a repeat writes nothing');
});

test('failure injected mid-write keeps current and previous', async () => {
  const { core, token, s } = await setup();
  await core.statePut(token, 1, blob(100, 1));
  await core.statePut(token, 2, blob(100, 2));
  const before = new Map(s.map);
  s.failPutsAfter = s.puts + 2; // fails while writing generation 3's chunks
  await assert.rejects(core.statePut(token, 3, blob(3 * CHUNK_BYTES, 3)));
  s.failPutsAfter = null;
  assert.deepEqual([...s.map.keys()].sort(), [...before.keys()].sort(), 'nothing of the failed put remains');
  for (const [k, v] of before) assert.deepEqual(s.map.get(k), v, k);
  const r = await core.stateGet(token);
  assert.deepEqual(r.bytes, blob(100, 2));
  assert.equal((await core.statePut(token, 3, blob(10, 3))).status, 200, 'the generation was not consumed');
});

test('413 over the cap writes nothing', async () => {
  const { core, token, s } = await setup();
  const before = s.puts;
  const r = await core.statePut(token, 1, new Uint8Array(STATE_CAP_BYTES + 1));
  assert.equal(r.status, 413);
  assert.equal(s.puts, before);
  assert.equal((await core.statePut(token, 1, new Uint8Array(STATE_CAP_BYTES))).status, 200, 'exactly the cap is fine');
  // The router refuses an oversized body before reading it into the DO.
  const routed = await handleRequest('PUT', '/v1/c/usr_a/state/2', `Bearer ${token}`, HUB_KEY, async () => null,
    async () => { throw new Error('unreachable'); }, async () => { throw new Error('unreachable'); });
  assert.equal(routed.status, 413);
});

test('previous survives one put', async () => {
  const { core, token, s } = await setup();
  await core.statePut(token, 1, blob(10, 1));
  await core.statePut(token, 2, blob(10, 2));
  await core.statePut(token, 3, blob(10, 3));
  const gens = new Set((await s.list('g/')).map((k) => k.split('/')[1]));
  assert.deepEqual([...gens].sort(), ['2', '3'], 'current and previous only');
  assert.equal(s.map.get('cur'), 3);
  assert.equal(s.map.get('prev'), 2);
});

test('corrupt current falls back to previous and reports fallback', async () => {
  const { core, token, s } = await setup();
  await core.statePut(token, 1, blob(10, 1));
  await core.statePut(token, 2, blob(10, 2));
  const c = s.map.get('g/2/c/0') as Uint8Array;
  c[c.length - 1] ^= 1;
  const r = await core.stateGet(token);
  assert.equal(r.status, 200);
  assert.deepEqual(r.bytes, blob(10, 1));
  assert.equal(r.headers!['X-Heimdall-Generation'], '1');
  assert.equal(r.headers!['X-Heimdall-Next-Generation'], '3');
  assert.equal((await core.status()).body.last_restore, 'fallback');
});

test('next put after a fallback is hi+1', async () => {
  const { core, token, s } = await setup();
  await core.statePut(token, 1, blob(10, 1));
  await core.statePut(token, 2, blob(10, 2));
  (s.map.get('g/2/m') as Uint8Array)[20] ^= 1;
  await core.stateGet(token); // serves 1
  assert.equal((await core.statePut(token, 2, blob(10, 5))).status, 409, 'a used number is never reused');
  assert.equal((await core.statePut(token, 3, blob(10, 5))).status, 200);
  assert.equal(s.map.get('prev'), 1, 'previous is the last good generation');
  assert.deepEqual((await core.stateGet(token)).bytes, blob(10, 5));
});

test('reordered, missing, extra or cross-generation chunks are rejected', async () => {
  const mk = async () => {
    const x = await setup();
    await x.core.statePut(x.token, 1, blob(2 * CHUNK_BYTES + 5, 1));
    await x.core.statePut(x.token, 2, blob(3 * CHUNK_BYTES, 2));
    return x;
  };
  // Reordered within generation 2.
  let x = await mk();
  const a = x.s.map.get('g/2/c/0'); x.s.map.set('g/2/c/0', x.s.map.get('g/2/c/1')); x.s.map.set('g/2/c/1', a);
  assert.equal((await x.core.stateGet(x.token)).headers!['X-Heimdall-Generation'], '1', 'reordered falls back');
  // Missing chunk.
  x = await mk();
  x.s.map.delete('g/2/c/2');
  assert.equal((await x.core.stateGet(x.token)).headers!['X-Heimdall-Generation'], '1', 'missing falls back');
  // Extra chunk (a valid-looking one copied in).
  x = await mk();
  x.s.map.set('g/2/c/3', x.s.map.get('g/2/c/2'));
  assert.equal((await x.core.stateGet(x.token)).headers!['X-Heimdall-Generation'], '1', 'extra falls back');
  // Cross-generation: generation 1's chunk 0 under generation 2.
  x = await mk();
  x.s.map.set('g/2/c/0', x.s.map.get('g/1/c/0'));
  assert.equal((await x.core.stateGet(x.token)).headers!['X-Heimdall-Generation'], '1', 'cross-generation falls back');
  // Truncated chunk (sealed shorter content with the right AAD is still a mac mismatch).
  x = await mk();
  const keys = await deriveOwnerKeys(TEST_STATE_KEY, 'usr_a');
  x.s.map.set('g/2/c/2', await seal(keys, blob(10), 'usr_a|2|2|3', random.bytes(12)));
  assert.equal((await x.core.stateGet(x.token)).headers!['X-Heimdall-Generation'], '1', 'tampered content falls back');
});

test('never enrolled is not state_lost', async () => {
  const { core, token, s } = await setup();
  await core.statePut(token, 1, blob(10));
  (s.map.get('g/1/m') as Uint8Array)[20] ^= 1;
  assert.equal((await core.stateGet(token)).status, 410);
  assert.equal((await core.status()).body.state_lost, false);
});

test('enrolled without a put is not state_lost', async () => {
  const { core, token, s } = await setup();
  s.map.set('enrolled', true);
  s.map.set('hi', 7); // a re-enrolment keeps hi
  s.map.set('hi_at_enrol', 7);
  const r = await core.stateGet(token);
  assert.equal(r.status, 404);
  assert.deepEqual(r.body, { error: 'no_state' });
  assert.equal(r.headers!['X-Heimdall-Next-Generation'], '8');
  assert.equal((await core.status()).body.state_lost, false);
});

test('enrolled with both generations corrupt is state_lost (stored flag)', async () => {
  const { core, token, s } = await setup();
  s.map.set('enrolled', true);
  s.map.set('hi_at_enrol', 0);
  await core.statePut(token, 1, blob(10, 1));
  await core.statePut(token, 2, blob(10, 2));
  (s.map.get('g/1/m') as Uint8Array)[20] ^= 1;
  (s.map.get('g/2/m') as Uint8Array)[20] ^= 1;
  // Status alone detects it (no restore needed).
  assert.equal((await core.status()).body.state_lost, true);
  assert.equal(s.map.get('state_lost'), true);
  assert.equal((await core.stateGet(token)).status, 410);
});

test('state_lost is sticky across start and stop', async () => {
  const { core, token, s, f } = await setup();
  s.map.set('enrolled', true);
  await core.statePut(token, 1, blob(10, 1));
  (s.map.get('g/1/m') as Uint8Array)[20] ^= 1;
  assert.equal((await core.status()).body.state_lost, true);
  // Even if storage is "repaired", only destroy or enrolment clears it.
  await core.stop();
  f.running = false;
  core.onContainerExit();
  await core.settle();
  await core.start();
  assert.equal((await core.status()).body.state_lost, true);
});

test('destroy clears state_lost and keeps hi', async () => {
  const { core, token, s } = await setup();
  s.map.set('enrolled', true);
  await core.statePut(token, 1, blob(10, 1));
  await core.statePut(token, 2, blob(10, 2));
  s.map.set('state_lost', true);
  await core.destroy();
  assert.equal(s.map.get('hi'), 2);
  assert.equal(s.map.has('state_lost'), false);
  assert.equal(s.map.has('enrolled'), false);
  assert.equal(s.map.has('secret'), false);
  assert.deepEqual(await s.list('g/'), []);
  assert.equal((await core.status()).body.generation, 2);
});

test('state secret is drawn once, stable across restarts, stored only sealed, never in any response or the blob, deleted by destroy', async () => {
  const { core, token, s, f } = await setup();
  const secret = f.env!.HEIMDALL_STATE_SECRET;
  assert.match(secret, /^[0-9a-f]{64}$/);
  const secretBytes = Uint8Array.from(secret.match(/../g)!.map((h) => parseInt(h, 16)));
  // Stored only sealed.
  for (const v of storedBytes(s)) assert.ok(!contains(v, secretBytes) && !contains(v, new TextEncoder().encode(secret)), 'secret in storage');
  const keys = await deriveOwnerKeys(TEST_STATE_KEY, 'usr_a');
  assert.deepEqual(await open(keys, s.map.get('secret'), 'usr_a|secret'), secretBytes);
  // Stable across a restart.
  await core.stop();
  f.running = false;
  core.onContainerExit();
  await core.settle();
  await core.start();
  assert.equal(f.env!.HEIMDALL_STATE_SECRET, secret);
  // Never in a response, and not part of the blob.
  const tok2 = f.env!.HEIMDALL_STATE_TOKEN;
  await core.statePut(tok2, 1, blob(100));
  const responses: Array<{ body: Record<string, unknown>; bytes?: Uint8Array }> = [await core.status(), await core.stateGet(tok2), await core.start(), await core.statePut(tok2, 2, blob(5))];
  for (const r of responses) {
    assert.ok(!JSON.stringify(r.body).includes(secret));
    assert.ok(!r.bytes || !contains(r.bytes, secretBytes));
  }
  // Deleted by destroy; a later start draws a new one.
  await core.destroy();
  assert.equal(s.map.has('secret'), false);
  await core.start();
  assert.notEqual(f.env!.HEIMDALL_STATE_SECRET, secret);
  void token;
});

test('state token required; an old token refused after a restart; a put during drain accepted; a put after exit refused', async () => {
  const { core, token, f } = await setup();
  assert.equal((await core.stateGet(null)).status, 401);
  assert.equal((await core.stateGet('nope')).status, 401);
  assert.equal((await core.statePut(token, 1, blob(10))).status, 200);
  await core.stop(); // draining: the drain save must land
  assert.equal((await core.statePut(token, 2, blob(10, 2))).status, 200, 'drain save accepted');
  f.running = false;
  core.onContainerExit();
  await core.settle();
  assert.equal((await core.statePut(token, 3, blob(10, 3))).status, 401, 'after exit refused');
  await core.start();
  assert.equal((await core.stateGet(token)).status, 401, 'old token refused after restart');
  const fresh = f.env!.HEIMDALL_STATE_TOKEN;
  assert.deepEqual((await core.stateGet(fresh)).bytes, blob(10, 2));
});

test('state routes: the hub key gets 403, no token 401, wrong shapes 404', async () => {
  const unreachable = async () => { throw new Error('unreachable'); };
  const body = async () => new Uint8Array(1);
  const r = (m: string, p: string, h: string | null) => handleRequest(m, p, h, HUB_KEY, body, unreachable, unreachable);
  assert.equal((await r('GET', '/v1/c/usr_a/state', `Bearer ${HUB_KEY}`)).status, 403);
  assert.equal((await r('PUT', '/v1/c/usr_a/state/1', `Bearer ${HUB_KEY}`)).status, 403);
  assert.equal((await r('GET', '/v1/c/usr_a/state', null)).status, 401);
  for (const [m, p] of [['PUT', '/v1/c/usr_a/state'], ['GET', '/v1/c/usr_a/state/1'], ['DELETE', '/v1/c/usr_a/state/1'], ['GET', '/v1/c/a.b/state']]) {
    assert.equal((await r(m, p, 'Bearer sometoken')).status, 404, `${m} ${p}`);
  }
  // Routing passes the token and generation through.
  const seen: unknown[] = [];
  const got = await handleRequest('PUT', '/v1/c/usr_a/state/12', 'Bearer tok', HUB_KEY, body, unreachable, async (...a) => { seen.push(a.slice(0, 4)); return { status: 200, body: {} }; });
  assert.equal(got.status, 200);
  assert.deepEqual(seen, [['usr_a', 'put', 'tok', 12]]);
});

test('two owners keys differ', async () => {
  const a = await deriveOwnerKeys(TEST_STATE_KEY, 'usr_a');
  const b = await deriveOwnerKeys(TEST_STATE_KEY, 'usr_b');
  const sealed = await seal(a, blob(16), 'x', random.bytes(12));
  assert.ok(await open(a, sealed, 'x'));
  assert.equal(await open(b, sealed, 'x'), null, "owner b's key cannot open owner a's data");
  // And one owner's stored generation does not open for another owner's store.
  const x = await setup('usr_a');
  await x.core.statePut(x.token, 1, blob(10));
  const other = new StateStore('usr_b', x.s, b, random);
  assert.equal((await other.get()).status, 410);
});

test('no secrets in logs', async () => {
  const out: string[] = [];
  const saved = { log: console.log, warn: console.warn, error: console.error, info: console.info, debug: console.debug };
  for (const k of Object.keys(saved) as Array<keyof typeof saved>) console[k] = (...a: unknown[]) => { out.push(a.map(String).join(' ')); };
  let secret = '';
  let token = '';
  try {
    const x = await setup();
    token = x.token;
    secret = x.f.env!.HEIMDALL_STATE_SECRET;
    await x.core.statePut(token, 1, blob(10));
    await x.core.stateGet(token);
    await x.core.statePut(token, 5, blob(10));
    await x.core.statePut(token, 2, new Uint8Array(STATE_CAP_BYTES + 1));
    await handleRequest('PUT', '/v1/c/usr_a/state/2', `Bearer ${token}`, HUB_KEY, async () => blob(3),
      async () => ({ status: 200, body: {} }), async () => { throw new Error(`boom ${token} ${secret}`); });
  } finally {
    Object.assign(console, saved);
  }
  const logs = out.join('\n');
  assert.ok(!logs.includes(token) && !logs.includes(secret) && !logs.includes('boom'));
});
