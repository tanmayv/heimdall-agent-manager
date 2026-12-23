// C2.1: the hub control plane of the remote-bridge Worker, against in-memory fakes.
// RUN: (cd deploy/cloudflare && node --test test/control_test.ts)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { handleControl, routeControl } from '../src/core/router.ts';
import { constantTimeEqual, isHub, sha256Hex } from '../src/core/auth.ts';
import { ACTIVITY_CHECK_MAX_MS, baseSleepAfter, CONTROL_KEYS, OWNER_KEY, RemoteBridgeCore, resolveOwner } from '../src/core/bridge.ts';
import type { ContainerControl, WorkerConfig } from '../src/core/types.ts';
import { memStorage, TEST_STATE_KEY } from './helpers.ts';

const HUB_KEY = 'k'.repeat(48);
const AUTH = `Bearer ${HUB_KEY}`;

/** Models @cloudflare/containers 0.3.7: a start on a running container is ignored. */
function fakeContainer(opts: { failStart?: boolean; failDestroy?: boolean; failSignal?: boolean } = {}) {
  const calls: Array<{ op: string; env?: Record<string, string> }> = [];
  const f = {
    calls,
    isRunning: false,
    env: null as Record<string, string> | null,
    exit() { f.isRunning = false; f.env = null; },
    starts() { return calls.filter((c) => c.op === 'start' && !('ignored' in c)).length; },
  };
  const c: ContainerControl = {
    async running() { return f.isRunning; },
    async start(env) {
      if (f.isRunning) { calls.push({ op: 'start', ignored: true } as never); return; }
      calls.push({ op: 'start', env });
      if (opts.failStart) throw new Error(`boom ${JSON.stringify(env)}`);
      f.isRunning = true;
      f.env = env;
    },
    async signalStop() { calls.push({ op: 'signal' }); if (opts.failSignal) throw new Error('signal failed'); },
    async scheduleCheck(afterMs: number) { calls.push({ op: `schedule ${afterMs}` }); },
    async destroy() { calls.push({ op: 'destroy' }); if (opts.failDestroy) throw new Error('destroy failed'); f.isRunning = false; },
  };
  return Object.assign(f, { c });
}

let seq = 0;
const random = { bytes: (n: number) => { seq++; return new Uint8Array(n).fill(seq % 256); } };
const config: WorkerConfig = {
  hubKey: HUB_KEY,
  hubUrl: 'https://hub.example.test',
  workerOrigin: 'https://rb.example.workers.dev',
  drainDeadlineMs: 30_000,
  hubSilenceLimitMs: 6 * 3600_000,
  stateKey: TEST_STATE_KEY,
};

function setup(opts: Parameters<typeof fakeContainer>[0] = {}) {
  const s = memStorage();
  const fc = fakeContainer(opts);
  const clock = { t: 1_000_000 };
  const core = new RemoteBridgeCore('usr_a', s, fc.c, config, random, () => clock.t);
  return { s, fc, clock, core };
}

/** Capture console output during fn. */
async function captureLogs(fn: () => Promise<void>): Promise<string> {
  const out: string[] = [];
  const saved = { log: console.log, warn: console.warn, error: console.error, info: console.info, debug: console.debug };
  for (const k of Object.keys(saved) as Array<keyof typeof saved>) console[k] = (...a: unknown[]) => { out.push(a.map(String).join(' ')); };
  try { await fn(); } finally { Object.assign(console, saved); }
  return out.join('\n');
}

test('hub key gets 403 on every non-hub route and method', () => {
  assert.deepEqual(routeControl('POST', '/v1/u/usr_a/start', AUTH, HUB_KEY), { kind: 'control', owner: 'usr_a', op: 'start' });
  assert.deepEqual(routeControl('POST', '/v1/u/usr_a/stop', AUTH, HUB_KEY), { kind: 'control', owner: 'usr_a', op: 'stop' });
  assert.deepEqual(routeControl('POST', '/v1/u/usr_a/destroy', AUTH, HUB_KEY), { kind: 'control', owner: 'usr_a', op: 'destroy' });
  assert.deepEqual(routeControl('GET', '/v1/u/usr_a/status', AUTH, HUB_KEY), { kind: 'control', owner: 'usr_a', op: 'status' });
  for (const [m, p] of [
    ['GET', '/v1/u/usr_a/start'], ['POST', '/v1/u/usr_a/status'], ['PUT', '/v1/u/usr_a/start'], ['DELETE', '/v1/u/usr_a/destroy'],
    ['GET', '/v1/u/usr_a/state'], ['PUT', '/v1/u/usr_a/state'], ['POST', '/v1/u/usr_a/wipe'], ['POST', '/v1/u/usr_a/pin'],
    ['POST', '/v1/u/usr_a/env'], ['POST', '/v1/u/usr_a/image'], ['POST', '/v1/u/usr_a/export'], ['GET', '/v1/u/usr_a'],
    ['POST', '/v1/u/usr_a/start/extra'], ['GET', '/'], ['POST', '/b/usr_a/start'], ['POST', '/v1/u/bad|owner/start'],
    ['POST', '//v1//u/usr_a/start'], ['POST', '/v1/u/usr_a/start/'], ['POST', '/v1/u/usr%2Fa/start'], ['POST', '/v1/u/%E0%A4%A/start'],
  ] as const) {
    const r = routeControl(m, p, AUTH, HUB_KEY);
    assert.equal(r.kind === 'refuse' && r.status, 403, `${m} ${p}`);
  }
});

test('hub key on /v1/c and /v1/enrol gets 403', () => {
  for (const [m, p] of [
    ['GET', '/v1/c/usr_a/state'], ['PUT', '/v1/c/usr_a/state/1'], ['POST', '/v1/enrol'], ['OPTIONS', '/v1/enrol'],
  ] as const) {
    const r = routeControl(m, p, AUTH, HUB_KEY);
    assert.equal(r.kind === 'refuse' && r.status, 403, `${m} ${p}`);
  }
});

test('missing or wrong key gets 401', () => {
  for (const h of [null, '', 'Bearer', `Bearer ${HUB_KEY}x`, `bearer ${HUB_KEY}`, `Basic ${HUB_KEY}`, `Bearer ${'k'.repeat(47)}`, `Bearer  ${HUB_KEY}`]) {
    for (const [m, p] of [['POST', '/v1/u/usr_a/start'], ['GET', '/v1/c/usr_a/state'], ['GET', '/nope']] as const) {
      const r = routeControl(m, p, h, HUB_KEY);
      assert.equal(r.kind === 'refuse' && r.status, 401, `${String(h)} ${p}`);
    }
  }
});

test('an unset, short or non-string configured hub key never authenticates (401, no throw)', () => {
  for (const k of [undefined, null, '', 'short', 42]) {
    const r = routeControl('POST', '/v1/u/usr_a/start', 'Bearer short', k);
    assert.equal(r.kind === 'refuse' && r.status, 401, String(k));
    assert.equal(isHub(`Bearer ${String(k)}`, k), false);
  }
});

test('state token on hub routes gets 401', async () => {
  const { fc, core } = setup();
  await core.start();
  const r = routeControl('POST', '/v1/u/usr_a/stop', `Bearer ${fc.env!.HEIMDALL_STATE_TOKEN}`, HUB_KEY);
  assert.equal(r.kind === 'refuse' && r.status, 401);
});

test('owner ids outside the allowed alphabet are refused', () => {
  for (const o of ['.', '..', 'a:b', 'a.b', 'a%2Fb', 'a b', 'x'.repeat(129), 'é']) {
    const r = routeControl('POST', `/v1/u/${o}/start`, AUTH, HUB_KEY);
    assert.equal(r.kind === 'refuse' && r.status, 403, o);
  }
  assert.equal(routeControl('POST', `/v1/u/${'x'.repeat(128)}/start`, AUTH, HUB_KEY).kind, 'control');
  assert.equal(routeControl('POST', '/v1/u/tanmay/start', AUTH, HUB_KEY).kind, 'control');
});

test('start mints both tokens and rotates them on the next start', async () => {
  const { s, fc, core } = setup();
  const r1 = await core.start();
  assert.equal(r1.status, 200);
  const e1 = fc.env!;
  assert.match(e1.HEIMDALL_STATE_TOKEN, /^[0-9a-f]{64}$/);
  assert.match(e1.HEIMDALL_BOOT_TOKEN, /^[0-9a-f]{64}$/);
  assert.notEqual(e1.HEIMDALL_STATE_TOKEN, e1.HEIMDALL_BOOT_TOKEN);
  assert.equal(r1.body.start_id, e1.HEIMDALL_START_ID);
  assert.equal(r1.body.boot_verifier, await sha256Hex(e1.HEIMDALL_BOOT_TOKEN));
  assert.equal(s.map.get('state_token_sha256'), await sha256Hex(e1.HEIMDALL_STATE_TOKEN), 'storage keeps only the hash');
  assert.ok(![...s.map.values()].some((v) => String(v).includes(e1.HEIMDALL_STATE_TOKEN) || String(v).includes(e1.HEIMDALL_BOOT_TOKEN)), 'no token in storage');
  assert.equal(s.map.get('boot_verifier'), r1.body.boot_verifier, 'the verifier is kept for the life of the start');
  assert.ok(await core.stateTokenOk(e1.HEIMDALL_STATE_TOKEN));
  // Stop, exit, start again: new tokens and start id; the old state token is dead.
  await core.stop();
  fc.exit();
  core.onContainerExit();
  await core.settle();
  const r2 = await core.start();
  const e2 = fc.env!;
  assert.notEqual(e2.HEIMDALL_STATE_TOKEN, e1.HEIMDALL_STATE_TOKEN);
  assert.notEqual(e2.HEIMDALL_BOOT_TOKEN, e1.HEIMDALL_BOOT_TOKEN);
  assert.notEqual(r2.body.start_id, r1.body.start_id);
  assert.equal(await core.stateTokenOk(e1.HEIMDALL_STATE_TOKEN), false);
  assert.ok(await core.stateTokenOk(e2.HEIMDALL_STATE_TOKEN));
  assert.equal(fc.starts(), 2);
});

test('start while running returns the same start_id and verifier', async () => {
  const { fc, core } = setup();
  const r1 = await core.start();
  const env = fc.env!;
  const r2 = await core.start();
  assert.deepEqual(r2, { status: 200, body: { state: 'running', start_id: r1.body.start_id, boot_verifier: r1.body.boot_verifier } });
  assert.equal(fc.starts(), 1, 'one container start');
  assert.equal(fc.calls.filter((c) => c.op === 'start').length, 1, 'the library is not even asked again');
  assert.equal(fc.env, env, 'same env');
  assert.ok(await core.stateTokenOk(env.HEIMDALL_STATE_TOKEN), 'the running bridge keeps its token');
  // Concurrent starts (a retried start racing the first): still one container start.
  const { fc: fc2, core: core2 } = setup();
  const [a, b] = await Promise.all([core2.start(), core2.start()]);
  assert.equal(fc2.starts(), 1);
  assert.equal(a.body.start_id, b.body.start_id);
  assert.equal(a.body.boot_verifier, b.body.boot_verifier, 'both responses carry the same verifier');
  assert.equal(typeof a.body.boot_verifier, 'string');
});

test('start while draining returns 503', async () => {
  const { fc, clock, core } = setup();
  await core.start();
  await core.stop();
  assert.deepEqual(await core.start(), { status: 503, body: { error: 'draining' } });
  fc.exit();
  const r = await core.start();
  assert.equal(r.status, 200);
  assert.equal(fc.starts(), 2);
});

test('start after a hung drain succeeds once the deadline has passed', async () => {
  const { fc, clock, core } = setup();
  await core.start();
  await core.stop();
  clock.t += 31_000; // the container ignored SIGTERM
  const r = await core.start();
  assert.equal(r.status, 200);
  assert.deepEqual(fc.calls.map((c) => c.op), ['start', 'schedule 31000', 'signal', 'destroy', 'start'], 'hard-stopped, then started fresh');
  assert.equal(fc.starts(), 2);
});

test('start response has a verifier, and no value in it opens a state route', async () => {
  const { core } = setup();
  const r = await core.start();
  for (const v of Object.values(r.body)) {
    if (typeof v === 'string') assert.equal(await core.stateTokenOk(v), false, v);
  }
  const st = await core.status();
  for (const v of Object.values(st.body)) {
    if (typeof v === 'string') assert.equal(await core.stateTokenOk(v), false, v);
  }
});

test('start failure leaves no live token', async () => {
  const { s, core } = setup({ failStart: true });
  await assert.rejects(core.start());
  assert.equal(s.map.has('state_token_sha256'), false);
  assert.equal(s.map.has('start_id'), false);
  assert.equal(s.map.get('phase'), 'stopped');
  assert.equal((await core.status()).body.state, 'stopped');
});

test('without the STATE_KEY secret a start fails and no container runs (deploy before secrets)', async () => {
  const s = memStorage();
  const fc = fakeContainer();
  const core = new RemoteBridgeCore('usr_a', s, fc.c, { ...config, stateKey: null }, random, () => 1_000_000);
  await assert.rejects(core.start(), /STATE_KEY is not configured/);
  assert.equal(fc.starts(), 0);
  assert.equal(s.map.has('state_token_sha256'), false);
  assert.equal((await core.status()).body.state, 'stopped');
});

test('stop keeps the state token until exit, then clears it', async () => {
  const { s, fc, core } = setup();
  await core.start();
  const tok = fc.env!.HEIMDALL_STATE_TOKEN;
  assert.deepEqual(await core.stop(), { status: 200, body: { state: 'draining' } });
  assert.deepEqual(fc.calls.map((c) => c.op), ['start', 'schedule 31000', 'signal'], 'stop signals and schedules the deadline check');
  assert.ok(await core.stateTokenOk(tok), 'the drain save can still authenticate');
  assert.equal((await core.status()).body.state, 'draining');
  fc.exit();
  core.onContainerExit();
  await core.settle();
  assert.equal(await core.stateTokenOk(tok), false);
  assert.equal(s.map.has('state_token_sha256'), false);
  assert.equal((await core.status()).body.state, 'stopped');
  assert.deepEqual(await core.stop(), { status: 200, body: { state: 'stopped' } }, 'stop when stopped is a no-op');
});

test('at the drain deadline the container is hard-stopped, then the token is cleared', async () => {
  const { s, fc, clock, core } = setup();
  await core.start();
  const tok = fc.env!.HEIMDALL_STATE_TOKEN;
  await core.stop();
  clock.t += 29_999;
  assert.ok(await core.stateTokenOk(tok));
  assert.equal(fc.isRunning, true);
  clock.t += 1;
  assert.equal(await core.stateTokenOk(tok), false);
  assert.equal(fc.calls.at(-1)!.op, 'destroy', 'drain deadline hard-stops a container that did not exit');
  assert.equal(fc.isRunning, false);
  assert.equal(s.map.has('state_token_sha256'), false);
  assert.equal((await core.status()).body.state, 'stopped');
});

test('stop on a stopped-but-running container kills it', async () => {
  const { s, fc, core } = setup();
  await core.start();
  await s.put('phase', 'stopped'); // e.g. storage lost track of it
  assert.deepEqual(await core.stop(), { status: 200, body: { state: 'stopped' } });
  assert.equal(fc.calls.at(-1)!.op, 'destroy');
  assert.equal(fc.isRunning, false);
});

test('a start that fails after the container came up hard-stops it', async () => {
  const s = memStorage();
  const fc = fakeContainer();
  let failures = 1;
  const failing = { ...fc.c, async start(env: Record<string, string>) { await fc.c.start(env); if (failures-- > 0) throw new Error('port check failed'); } };
  const core = new RemoteBridgeCore('usr_a', s, failing, config, random, () => 1);
  await assert.rejects(core.start());
  assert.equal(fc.isRunning, false);
  assert.equal(fc.calls.at(-1)!.op, 'destroy');
  assert.equal(s.map.has('state_token_sha256'), false);
  assert.equal((await core.start()).status, 200, 'a retry can start it');
});

test('status carries the verifier until the start ends', async () => {
  const { fc, core } = setup();
  const r = await core.start();
  assert.equal((await core.status()).body.boot_verifier, r.body.boot_verifier);
  await core.stop();
  assert.equal((await core.status()).body.boot_verifier, r.body.boot_verifier, 'still during drain');
  fc.exit();
  core.onContainerExit();
  await core.settle();
  assert.equal((await core.status()).body.boot_verifier, null);
});

test('an error while the container is up keeps its token; after exit it is cleared', async () => {
  const { fc, core } = setup();
  await core.start();
  const tok = fc.env!.HEIMDALL_STATE_TOKEN;
  core.onContainerError();
  await core.settle();
  assert.ok(await core.stateTokenOk(tok));
  fc.exit();
  core.onContainerError();
  await core.settle();
  assert.equal(await core.stateTokenOk(tok), false);
});

test('hooks work on a fresh core over existing storage, with no hub call', async () => {
  // A DO restart: memory is gone, storage and the container remain.
  const { s, fc, clock, core } = setup();
  await s.put(OWNER_KEY, 'usr_a');
  await core.start();
  assert.equal(await resolveOwner(undefined, s), 'usr_a', 'owner from storage');
  assert.equal(await resolveOwner('usr_b', s), 'usr_b', 'the DO name wins when present');
  assert.equal(await resolveOwner(undefined, memStorage()), null);
  const fresh = () => new RemoteBridgeCore('usr_a', s, fc.c, config, random, () => clock.t);
  clock.t += config.hubSilenceLimitMs + 1;
  assert.equal(await fresh().onActivityExpired(), 'stop', 'the backstop runs while the hub is silent');
  assert.equal(fc.calls.at(-1)!.op, 'signal');
  const tok = fc.env!.HEIMDALL_STATE_TOKEN;
  fc.exit();
  { const c = fresh(); c.onContainerExit(); await c.settle(); }
  assert.equal(s.map.has('state_token_sha256'), false);
  assert.equal(await fresh().stateTokenOk(tok), false);
});

test('a container that exits on its own loses its token', async () => {
  // Crash, OOM or rollout restart: the exit hook clears it...
  const a = setup();
  await a.core.start();
  const t1 = a.fc.env!.HEIMDALL_STATE_TOKEN;
  a.fc.exit();
  a.core.onContainerExit();
  await a.core.settle();
  assert.equal(await a.core.stateTokenOk(t1), false);
  assert.equal((await a.core.status()).body.state, 'stopped');
  // ...and if the hook never reaches us (evicted DO), the next check settles it.
  const b = setup();
  await b.core.start();
  const t2 = b.fc.env!.HEIMDALL_STATE_TOKEN;
  b.fc.exit();
  assert.equal(await b.core.stateTokenOk(t2), false);
  assert.equal(b.s.map.has('state_token_sha256'), false);
});

test('env holds only HEIMDALL_ names and nothing from the request body', async () => {
  const { fc, core } = setup();
  await core.start();
  const env = fc.env!;
  assert.deepEqual(Object.keys(env).sort(), [
    'HEIMDALL_BOOT_TOKEN', 'HEIMDALL_HUB_URL', 'HEIMDALL_REMOTE_OWNER', 'HEIMDALL_START_ID', 'HEIMDALL_STATE_SECRET', 'HEIMDALL_STATE_TOKEN', 'HEIMDALL_STATE_URL',
  ]);
  assert.equal(env.HEIMDALL_HUB_URL, 'https://hub.example.test');
  assert.equal(env.HEIMDALL_STATE_URL, 'https://rb.example.workers.dev/v1/c/usr_a/state');
  assert.ok(!Object.values(env).some((v) => v.includes(HUB_KEY)), 'the hub key never reaches the container');
  // There is no parameter through which a request could flow: start() takes none, and
  // the handler passes only (owner, op) from the matched path.
  assert.equal(core.start.length, 0);
  const seen: unknown[][] = [];
  await handleControl('POST', '/v1/u/usr_a/start', AUTH, HUB_KEY, async (...args) => { seen.push(args); return { status: 200, body: {} }; });
  assert.deepEqual(seen, [['usr_a', 'start']]);
});

test('env is passed per call, never set on the class', async () => {
  // The adapter hands envVars to this.start({ envVars }) per call; the library keeps
  // class-level envVars only when set via the constructor options (0.3.7, container.js:381).
  const src = await import('node:fs').then((fs) => fs.readFileSync(new URL('../src/index.ts', import.meta.url), 'utf8'));
  assert.match(src, /start: \(envVars\) => this\.start\(\{ envVars \}\)/);
  assert.doesNotMatch(src, /this\.envVars\s*=/);
  assert.doesNotMatch(src, /^\s*envVars\s*=/m);
});

test('destroy deletes only our keys and keeps hi', async () => {
  const { s, fc, core } = setup();
  await s.put('someone_elses_key', 'keep');
  await s.put('hi', 7);
  await core.start();
  assert.deepEqual(await core.destroy(), { status: 200, body: { state: 'stopped' } });
  assert.deepEqual(fc.calls.map((c) => c.op), ['start', 'destroy']);
  for (const k of CONTROL_KEYS) assert.equal(s.map.has(k), false, k);
  assert.equal(s.map.get('someone_elses_key'), 'keep', 'never deleteAll');
  assert.equal(s.map.get('hi'), 7);
  // A failing destroy still deletes our keys.
  const f = setup({ failDestroy: true });
  await f.core.start();
  await assert.rejects(f.core.destroy());
  for (const k of CONTROL_KEYS) assert.equal(f.s.map.has(k), false, k);
});

test('activity expiry renews while the hub is active and stops after HUB_SILENCE_LIMIT', async () => {
  const { fc, clock, core } = setup();
  await core.start();
  clock.t += config.hubSilenceLimitMs;
  assert.equal(await core.onActivityExpired(), 'renew');
  await core.status(); // the hub polls: activity
  clock.t += config.hubSilenceLimitMs - 1;
  assert.equal(await core.onActivityExpired(), 'renew');
  clock.t += 2;
  assert.equal(await core.onActivityExpired(), 'stop');
  assert.equal(fc.calls.at(-1)!.op, 'signal', 'stops through the normal drain path');
  assert.equal((await core.status()).body.state, 'draining');
});

/**
 * Drives activity checks the way index.ts and @cloudflare/containers 0.3.7 do: a check
 * runs when its time comes, and after a renew the next one is nextActivityCheckMs away.
 * hubEveryMs: the hub's status reads (its keepalive) until hubUntil; 0 = none.
 * Returns when the backstop stopped the container, or null if it never did by `end`.
 */
async function runActivity(core: RemoteBridgeCore, clock: { t: number }, opts: { end: number; hubEveryMs: number; hubUntil: number; restartAt?: number }): Promise<number | null> {
  // The library renews with sleepAfter in start() and again in a restarted DO's constructor.
  const base = () => clock.t + Number(baseSleepAfter(core.config.hubSilenceLimitMs).slice(0, -1)) * 1000;
  let nextCheck = base();
  let restartAt = opts.restartAt ?? Infinity;
  let nextHub = opts.hubEveryMs > 0 ? clock.t + opts.hubEveryMs : Infinity;
  while (clock.t < opts.end) {
    const hubDue = nextHub <= opts.hubUntil ? nextHub : Infinity;
    clock.t = Math.min(nextCheck, hubDue, restartAt, opts.end);
    if (clock.t === restartAt) {
      // A DO restart (rollout, eviction) loses the in-memory timer; index.ts re-times it
      // from the stored hub_seen_at in its constructor.
      nextCheck = clock.t + (await core.nextActivityCheckMs());
      restartAt = Infinity;
    }
    if (clock.t === hubDue) {
      await core.status();
      nextHub += opts.hubEveryMs;
    }
    if (clock.t === nextCheck) {
      if ((await core.onActivityExpired()) === 'stop') return clock.t;
      nextCheck = clock.t + (await core.nextActivityCheckMs());
    }
  }
  return null;
}

// E8-F1: a connected bridge makes no control calls, so before the hub's keepalive it
// was stopped one limit after its last control call (30 min in E8, 08:27:50 -> 08:57:49).
test('a hub reading status every 5 min keeps a bridge up far past a short silence limit', async () => {
  const s = memStorage();
  const fc = fakeContainer();
  const clock = { t: 1_000_000 };
  const short = { ...config, hubSilenceLimitMs: 15 * 60_000 };
  const core = new RemoteBridgeCore('usr_a', s, fc.c, short, random, () => clock.t);
  await core.start();
  const t0 = clock.t;
  const stoppedAt = await runActivity(core, clock, { end: t0 + 8 * 3600_000, hubEveryMs: 5 * 60_000, hubUntil: Infinity });
  assert.equal(stoppedAt, null, 'eight hours connected with a 15 min limit: never stopped');
  assert.equal((await core.status()).body.state, 'running');
  assert.ok(!fc.calls.some((c) => c.op === 'signal'), 'no stop signal');
});

test('a container whose hub goes silent is stopped at the silence limit, not one check interval later', async () => {
  for (const limitMin of [15, 30, 45, 360]) {
    const limit = limitMin * 60_000;
    // The hub disappears right after the start, or after keeping the bridge up for
    // 2 h 3 min, optionally with a DO restart (rollout) after it went silent.
    for (const [hubAfterMin, restartMin] of [[0, null], [123, null], [123, 125], [0, 7]] as const) {
      const s = memStorage();
      const fc = fakeContainer();
      const clock = { t: 1_000_000 };
      const core = new RemoteBridgeCore('usr_a', s, fc.c, { ...config, hubSilenceLimitMs: limit }, random, () => clock.t);
      await core.start();
      const hubUntil = clock.t + hubAfterMin * 60_000;
      const restartAt = restartMin === null ? undefined : clock.t + restartMin * 60_000;
      const stoppedAt = await runActivity(core, clock, { end: clock.t + 24 * 3600_000, hubEveryMs: 5 * 60_000, hubUntil, restartAt });
      const lastRead = hubUntil - (hubUntil - 1_000_000) % (5 * 60_000);
      const what = `${limitMin} min limit, hub gone after ${hubAfterMin} min${restartMin === null ? '' : `, DO restart at ${restartMin} min`}`;
      assert.ok(stoppedAt !== null, `${what}: stopped`);
      assert.ok(stoppedAt! > lastRead + limit, `${what}: not before the limit`);
      assert.ok(stoppedAt! <= lastRead + limit + 1000, `${what}: within 1 s of the limit (stopped ${(stoppedAt! - lastRead - limit)} ms after)`);
      assert.equal(fc.calls.at(-1)!.op, 'signal', 'stops through the normal drain path');
    }
  }
});

test('baseSleepAfter is the silence limit, at most 30 min and at least 1 s', () => {
  assert.equal(baseSleepAfter(15 * 60_000), '900s');
  assert.equal(baseSleepAfter(6 * 3600_000), `${ACTIVITY_CHECK_MAX_MS / 1000}s`);
  assert.equal(baseSleepAfter(10), '1s');
});

test('nextActivityCheckMs is due when the silence limit passes, between 1 s and 30 min away', async () => {
  const { clock, core } = setup(); // 6 h limit
  await core.start();
  assert.equal(await core.nextActivityCheckMs(), ACTIVITY_CHECK_MAX_MS, 'capped at 30 min');
  clock.t += config.hubSilenceLimitMs - 10 * 60_000;
  assert.equal(await core.nextActivityCheckMs(), 10 * 60_000 + 1, 'just past the limit');
  clock.t += 10 * 60_000 + 5;
  assert.equal(await core.nextActivityCheckMs(), 1000, 'never sooner than 1 s');
});

test('status returns the full schema and no secret', async () => {
  const { fc, core } = setup();
  assert.deepEqual((await core.status()).body, { state: 'stopped', start_id: null, boot_verifier: null, enrolled: false, state_lost: false, last_restore: 'none', generation: 0 });
  const r = await core.start();
  const st = await core.status();
  assert.deepEqual(Object.keys(st.body).sort(), ['boot_verifier', 'enrolled', 'generation', 'last_restore', 'start_id', 'state', 'state_lost']);
  assert.equal(st.body.start_id, r.body.start_id);
  const text = JSON.stringify(st);
  assert.ok(!text.includes(fc.env!.HEIMDALL_STATE_TOKEN) && !text.includes(fc.env!.HEIMDALL_BOOT_TOKEN));
});

test('keys and tokens never appear in responses or logs', async () => {
  const bodies: string[] = [];
  const secrets: string[] = [HUB_KEY];
  const logs = await captureLogs(async () => {
    for (const opts of [{}, { failStart: true }, { failSignal: true }, { failDestroy: true }]) {
      const { fc, core } = setup(opts);
      const call = async (owner: string, op: 'start' | 'stop' | 'destroy' | 'status') => {
        const r = await (core as unknown as Record<string, () => Promise<{ status: number; body: Record<string, unknown> }>>)[op]();
        if (fc.env) secrets.push(fc.env.HEIMDALL_STATE_TOKEN, fc.env.HEIMDALL_BOOT_TOKEN, fc.env.HEIMDALL_STATE_SECRET);
        for (const c of fc.calls) if (c.env) secrets.push(c.env.HEIMDALL_STATE_TOKEN, c.env.HEIMDALL_BOOT_TOKEN, c.env.HEIMDALL_STATE_SECRET);
        void owner;
        return r;
      };
      for (const [m, op] of [['POST', 'start'], ['GET', 'status'], ['POST', 'start'], ['POST', 'stop'], ['POST', 'destroy']] as const) {
        const r = await handleControl(m, `/v1/u/usr_a/${op}`, AUTH, HUB_KEY, call);
        bodies.push(JSON.stringify(r));
      }
    }
    // Refusals do not echo the Authorization header.
    for (const h of [`Bearer ${HUB_KEY}x`, `Basic ${HUB_KEY}`]) bodies.push(JSON.stringify(await handleControl('POST', '/v1/u/usr_a/start', h, HUB_KEY, async () => { throw new Error('unreachable'); })));
    bodies.push(JSON.stringify(await handleControl('POST', '/v1/u/usr_a/wipe', AUTH, HUB_KEY, async () => { throw new Error('unreachable'); })));
  });
  assert.ok(secrets.length > 4);
  for (const sec of new Set(secrets)) {
    for (const b of bodies) assert.ok(!b.includes(sec), `secret in response ${b}`);
    assert.ok(!logs.includes(sec), 'secret in logs');
  }
  assert.ok(!logs.includes('boom'), 'exception text is not logged');
  assert.ok(bodies.some((b) => b.includes('"status":500') && b.includes('"internal"')), 'errors map to a generic 500');
});

test('constant-time compare', () => {
  assert.ok(constantTimeEqual('abc', 'abc'));
  assert.ok(!constantTimeEqual('abc', 'abd') && !constantTimeEqual('abc', 'abcd') && !constantTimeEqual('', 'a'));
});

test('a container that dies during start-up does not deadlock the owner (hook called inside start)', async () => {
  const s = memStorage();
  const fc = fakeContainer();
  let core!: RemoteBridgeCore;
  // Models 0.3.7: start() awaits onError when the container exits during start-up.
  const dying = { ...fc.c, async start(env: Record<string, string>) { fc.calls.push({ op: 'start', env }); await (core.onContainerError() as unknown); throw new Error('container exited during start-up'); } };
  core = new RemoteBridgeCore('usr_a', s, dying, config, random, () => 1);
  const within = <T>(p: Promise<T>) => Promise.race([p, new Promise<T>((_, rej) => setTimeout(() => rej(new Error('deadlock')), 1000))]);
  const r = await within(handleControl('POST', '/v1/u/usr_a/start', AUTH, HUB_KEY, () => core.start()));
  assert.equal(r.status, 500);
  assert.equal((await within(core.status())).body.state, 'stopped');
  assert.equal((await within(core.destroy())).status, 200);
  assert.equal(s.map.has('state_token_sha256'), false);
});

test('an exit hook called inside stop does not deadlock', async () => {
  const s = memStorage();
  const fc = fakeContainer();
  let core!: RemoteBridgeCore;
  const exiting = { ...fc.c, async signalStop() { fc.calls.push({ op: 'signal' }); fc.exit(); await (core.onContainerExit() as unknown); } };
  core = new RemoteBridgeCore('usr_a', s, exiting, config, random, () => 1);
  await core.start();
  const within = <T>(p: Promise<T>) => Promise.race([p, new Promise<T>((_, rej) => setTimeout(() => rej(new Error('deadlock')), 1000))]);
  assert.equal((await within(core.stop())).status, 200);
  assert.equal(await within(core.settle()), 'stopped');
  assert.equal(s.map.has('state_token_sha256'), false);
});

test('a late exit event never wipes a live start', async () => {
  const { fc, core } = setup();
  await core.start();
  const tok = fc.env!.HEIMDALL_STATE_TOKEN;
  core.onContainerExit(); // delivered while the container is running
  await core.settle();
  assert.ok(await core.stateTokenOk(tok), 'the running bridge keeps its token');
});

test('the drain deadline is enforced by a scheduled check with no hub call', async () => {
  const { fc, clock, core } = setup();
  await core.start();
  clock.t += config.hubSilenceLimitMs + 1;
  assert.equal(await core.onActivityExpired(), 'stop'); // the silence backstop
  assert.ok(fc.calls.some((c) => c.op === `schedule ${config.drainDeadlineMs + 1000}`), 'a check is scheduled');
  clock.t += config.drainDeadlineMs + 1000;
  assert.equal(await core.settle(), 'stopped', 'the scheduled check hard-stops the hung container');
  assert.equal(fc.isRunning, false);
});
