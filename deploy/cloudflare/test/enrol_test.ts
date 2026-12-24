// C2.3: browser enrolment with a hub-signed one-time ticket, against in-memory fakes.
// RUN: (cd deploy/cloudflare && node --test test/enrol_test.ts)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { RemoteBridgeCore } from '../src/core/bridge.ts';
import { handleRequest } from '../src/core/router.ts';
import { b64urlEncode, importTicketKey, TICKET_DOMAIN, verifyTicket, type Ticket } from '../src/core/ticket.ts';
import { toResponse } from '../src/core/respond.ts';
import type { EnrolConfig } from '../src/core/enrol.ts';
import type { ContainerControl, WorkerConfig } from '../src/core/types.ts';
import { memStorage, TEST_STATE_KEY, type MemStorage } from './helpers.ts';

const fixture = JSON.parse(readFileSync(new URL('../../../tests/fixtures/enrol_ticket.json', import.meta.url), 'utf8'));
const HUB_KEY = 'k'.repeat(48);
const AUD = fixture.payload.aud as string;
const UI = 'https://app.example.test';
const CODE = 'ABCD-EFGH-JKLM-NP';
const SALT = '0123456789abcdef0123456789abcdef';
const config: WorkerConfig = {
  hubKey: HUB_KEY, hubUrl: 'https://hub.example.test', workerOrigin: AUD,
  drainDeadlineMs: 30_000, hubSilenceLimitMs: 6 * 3600_000, stateKey: TEST_STATE_KEY,
};
const random = { bytes: (n: number) => crypto.getRandomValues(new Uint8Array(n)) };
const privateKey = await crypto.subtle.importKey('jwk', fixture.private_key_jwk, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
const publicKey = (await importTicketKey(fixture.public_key))!;

async function mint(p: Record<string, unknown>, key: CryptoKey = privateKey): Promise<string> {
  const p64 = b64urlEncode(new TextEncoder().encode(JSON.stringify(p)));
  const sig = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, new TextEncoder().encode(`${TICKET_DOMAIN}.${p64}`)));
  return `${p64}.${b64urlEncode(sig)}`;
}

let nonceSeq = 0;
function payload(owner: string, nowMs: number, over: Record<string, unknown> = {}) {
  nonceSeq++;
  return { v: 1, aud: AUD, owner, bridge_slot: 'default', exp: Math.floor(nowMs / 1000) + 300, nonce: `nonce_test_${String(nonceSeq).padStart(6, '0')}`, ...over };
}

function fakeContainer(opts: { failStart?: boolean } = {}) {
  const f = { running: false, starts: [] as Record<string, string>[] };
  const c: ContainerControl = {
    async running() { return f.running; },
    async start(env) {
      f.starts.push(env);
      if (opts.failStart) throw new Error(`start failed ${JSON.stringify(env)}`);
      f.running = true;
    },
    async signalStop() {},
    async scheduleCheck() {},
    async destroy() { f.running = false; },
  };
  return { f, c };
}

function world(opts: { failStart?: boolean } = {}) {
  const s = memStorage();
  const { f, c } = fakeContainer(opts);
  const clock = { t: fixture.now_ms as number };
  const core = new RemoteBridgeCore('usr_a', s, c, config, random, () => clock.t);
  const cfg: EnrolConfig = { hubKey: HUB_KEY, workerOrigin: AUD, uiOrigins: [UI], ticketKey: publicKey, now: () => clock.t };
  const enrol = (body: unknown, origin: string | null = UI, auth: string | null = null, method = 'POST') =>
    handleRequest(method, '/v1/enrol', auth, HUB_KEY, async (cap) => {
      const b = new TextEncoder().encode(typeof body === 'string' ? body : JSON.stringify(body));
      return b.length > cap ? null : b;
    }, async () => { throw new Error('unreachable'); }, async () => { throw new Error('unreachable'); },
    { origin, cfg, call: (t: Ticket, code: string, salt: string) => core.enrol(t.nonce, t.exp, code, salt) });
  return { s, f, core, clock, enrol };
}

function bytesOf(v: unknown): string {
  return v instanceof Uint8Array ? new TextDecoder('latin1').decode(v) : JSON.stringify(v);
}

/** S and the salt appear nowhere in storage (as text, in any value). */
function assertNoSecretInStorage(s: MemStorage, where: string) {
  for (const [k, v] of s.map) {
    const t = `${k}=${bytesOf(v)}`;
    assert.ok(!t.includes(CODE) && !t.includes(CODE.replace(/-/g, '')) && !t.includes(SALT), `${where}: secret in storage key ${k}`);
  }
}

test('the shared fixture ticket verifies at its time and audience', async () => {
  const t = await verifyTicket(fixture.ticket, publicKey, AUD, fixture.now_ms);
  assert.deepEqual(t, { owner: fixture.payload.owner, bridge_slot: 'default', nonce: fixture.payload.nonce, exp: fixture.payload.exp });
});

test('valid ticket gives exactly {accepted:true}', async () => {
  const w = world();
  const r = await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  assert.equal(r.status, 200);
  assert.deepEqual(r.body, { accepted: true });
  assert.equal(r.headers!['Access-Control-Allow-Origin'], UI);
  const env = w.f.starts[0];
  assert.equal(env.HEIMDALL_PAIR_CODE, CODE);
  assert.equal(env.HEIMDALL_PAIR_SALT, SALT);
  assert.equal(env.HEIMDALL_HUB_URL, 'https://hub.example.test', 'the hub URL is the deploy var');
  for (const k of Object.keys(env)) assert.ok(k.startsWith('HEIMDALL_'), k);
});

test('expired, too-far exp, wrong owner, wrong aud, bad signature and reused nonce are refused', async () => {
  const w = world();
  const now = w.clock.t;
  const other = (await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify'])).privateKey;
  const bad: Array<[string, string]> = [
    ['expired', await mint(payload('usr_a', now, { exp: Math.floor(now / 1000) - 1 }))],
    ['too far', await mint(payload('usr_a', now, { exp: Math.floor(now / 1000) + 601 }))],
    ['wrong aud', await mint(payload('usr_a', now, { aud: 'https://other.workers.dev' }))],
    ['bad signature', await mint(payload('usr_a', now), other)],
    ['tampered payload', (await mint(payload('usr_a', now))).replace(/^./, 'X')],
    ['wrong version', await mint(payload('usr_a', now, { v: 2 }))],
    ['bad owner', await mint(payload('../x', now))],
    ['short nonce', await mint(payload('usr_a', now, { nonce: 'short' }))],
    ['garbage', 'not-a-ticket'],
  ];
  for (const [name, ticket] of bad) {
    const r = await w.enrol({ ticket, code: CODE, pair_salt: SALT });
    assert.equal(r.status, 401, name);
    assert.deepEqual(r.body, { error: 'invalid_ticket' }, name);
  }
  assert.equal(w.f.starts.length, 0);
  // exactly 10 min ahead is fine
  assert.equal((await w.enrol({ ticket: await mint(payload('usr_a', now, { exp: Math.floor(now / 1000) + 600 })), code: CODE, pair_salt: SALT })).status, 200);
  // Reused nonce: refused, after the container stopped.
  const w2 = world();
  const ticket = await mint(payload('usr_a', w2.clock.t));
  assert.equal((await w2.enrol({ ticket, code: CODE, pair_salt: SALT })).status, 200);
  w2.f.running = false;
  w2.core.onContainerExit();
  await w2.core.settle();
  const again = await w2.enrol({ ticket, code: CODE, pair_salt: SALT });
  assert.equal(again.status, 409);
  assert.deepEqual(again.body, { error: 'ticket_used' });
  assert.equal(w2.f.starts.length, 1);
});

test('wrong owner: the ticket names the DO it enrols, never another', async () => {
  // The Worker routes by the ticket's owner; a ticket for usr_b reaches usr_b's DO.
  const w = world();
  const seen: string[] = [];
  const cfg: EnrolConfig = { hubKey: HUB_KEY, workerOrigin: AUD, uiOrigins: [UI], ticketKey: publicKey, now: () => w.clock.t };
  const body = new TextEncoder().encode(JSON.stringify({ ticket: await mint(payload('usr_b', w.clock.t)), code: CODE, pair_salt: SALT }));
  await handleRequest('POST', '/v1/enrol', null, HUB_KEY, async () => body, async () => { throw new Error('x'); }, async () => { throw new Error('x'); },
    { origin: UI, cfg, call: async (t) => { seen.push(t.owner); return { status: 200, body: {} }; } });
  assert.deepEqual(seen, ['usr_b']);
});

test('hub_origin or any extra body field is refused; HEIMDALL_HUB_URL comes from the deploy var', async () => {
  const w = world();
  const t = await mint(payload('usr_a', w.clock.t));
  for (const body of [
    { ticket: t, code: CODE, pair_salt: SALT, hub_origin: 'https://evil.example' },
    { ticket: t, code: CODE, pair_salt: SALT, extra: 1 },
    { ticket: t, code: CODE },
    { ticket: t, code: 'abcd-efgh-jklm-np', pair_salt: SALT },
    { ticket: t, code: CODE, pair_salt: 'XYZ' },
    [t, CODE, SALT],
    'not json',
  ]) {
    const r = await w.enrol(body);
    assert.equal(r.status, 400, JSON.stringify(body));
    assert.ok(!JSON.stringify(r).includes(CODE));
  }
  assert.equal(w.f.starts.length, 0);
});

test('S and pair_salt are never in storage, at every step, including failed start and failed verification', async () => {
  // Success path: inspect after the enrol and after a later stop/start.
  const w = world();
  assertNoSecretInStorage(w.s, 'before');
  await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  assertNoSecretInStorage(w.s, 'after enrol');
  // Failed verification.
  const v = world();
  await v.enrol({ ticket: 'x.y', code: CODE, pair_salt: SALT });
  assertNoSecretInStorage(v.s, 'after failed verification');
  // Failed start: fail closed, generic error, nothing stored.
  const f = world({ failStart: true });
  const r = await f.enrol({ ticket: await mint(payload('usr_a', f.clock.t)), code: CODE, pair_salt: SALT });
  assert.equal(r.status, 502);
  assert.deepEqual(r.body, { error: 'start_failed' });
  assertNoSecretInStorage(f.s, 'after failed start');
  // Storage writes inside the transaction too (a write-recording wrapper).
  const writes: string[] = [];
  const s2 = memStorage();
  const put = s2.put.bind(s2);
  s2.put = async (k, val) => { writes.push(`${k}=${bytesOf(val)}`); return put(k, val); };
  const { c } = fakeContainer();
  const core2 = new RemoteBridgeCore('usr_a', s2, c, config, random, () => fixture.now_ms);
  await core2.enrol('nonce_test_writes_01', Math.floor(fixture.now_ms / 1000) + 300, CODE, SALT);
  assert.ok(writes.length > 0);
  for (const wr of writes) assert.ok(!wr.includes(CODE) && !wr.includes(SALT), `written: ${wr}`);
});

test('S is absent from responses, error bodies and logs', async () => {
  const out: string[] = [];
  const saved = { log: console.log, warn: console.warn, error: console.error, info: console.info, debug: console.debug };
  for (const k of Object.keys(saved) as Array<keyof typeof saved>) console[k] = (...a: unknown[]) => { out.push(a.map(String).join(' ')); };
  const responses: unknown[] = [];
  try {
    const w = world();
    responses.push(await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT }));
    responses.push(await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT })); // 409 active
    responses.push(await w.enrol({ ticket: 'bad', code: CODE, pair_salt: SALT }));
    const f = world({ failStart: true });
    responses.push(await f.enrol({ ticket: await mint(payload('usr_a', f.clock.t)), code: CODE, pair_salt: SALT }));
    // An exception inside the DO call: generic 500, no text.
    const cfg: EnrolConfig = { hubKey: HUB_KEY, workerOrigin: AUD, uiOrigins: [UI], ticketKey: publicKey, now: () => fixture.now_ms };
    const body = new TextEncoder().encode(JSON.stringify({ ticket: await mint(payload('usr_a', fixture.now_ms)), code: CODE, pair_salt: SALT }));
    responses.push(await handleRequest('POST', '/v1/enrol', null, HUB_KEY, async () => body, async () => { throw new Error('x'); }, async () => { throw new Error('x'); },
      { origin: UI, cfg, call: async () => { throw new Error(`boom ${CODE} ${SALT}`); } }));
  } finally {
    Object.assign(console, saved);
  }
  const text = JSON.stringify(responses) + out.join('\n');
  assert.ok(!text.includes(CODE) && !text.includes(SALT) && !text.includes('boom'));
  assert.ok(JSON.stringify(responses).includes('"internal"'));
});

test('the second start has no HEIMDALL_PAIR_ env', async () => {
  const w = world();
  await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  await w.core.stop();
  w.f.running = false;
  w.core.onContainerExit();
  await w.core.settle();
  await w.core.start(); // a hub start
  assert.equal(w.f.starts.length, 2);
  assert.ok(!Object.keys(w.f.starts[1]).some((k) => k.startsWith('HEIMDALL_PAIR_')));
});

test('enrol while a container is active gets 409', async () => {
  const w = world();
  await w.core.start(); // the hub started it
  const r = await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  assert.equal(r.status, 409);
  assert.deepEqual(r.body, { error: 'container_active' });
  await w.core.stop(); // draining is active too
  assert.equal((await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT })).status, 409);
});

test('re-enrol replaces generations and the state secret, keeps hi, clears state_lost', async () => {
  const w = world();
  await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  const firstSecret = w.f.starts[0].HEIMDALL_STATE_SECRET;
  const token = w.f.starts[0].HEIMDALL_STATE_TOKEN;
  await w.core.statePut(token, 1, new Uint8Array([1, 2, 3]));
  await w.core.statePut(token, 2, new Uint8Array([4, 5, 6]));
  w.s.map.set('state_lost', true);
  await w.core.stop();
  w.f.running = false;
  w.core.onContainerExit();
  await w.core.settle();
  assert.equal((await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT })).status, 200);
  assert.deepEqual(await w.s.list('g/'), [], 'old generations deleted');
  assert.equal(w.s.map.get('hi'), 2);
  assert.equal(w.s.map.get('hi_at_enrol'), 2);
  assert.equal(w.s.map.has('state_lost'), false);
  assert.notEqual(w.f.starts[1].HEIMDALL_STATE_SECRET, firstSecret, 'state secret redrawn');
});

test('re-enrolled owner with hi > 0 and no put is not state_lost', async () => {
  const w = world();
  w.s.map.set('hi', 5);
  await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  const st = await w.core.status();
  assert.equal(st.body.state_lost, false);
  assert.equal(st.body.enrolled, true);
  const token = w.f.starts[0].HEIMDALL_STATE_TOKEN;
  const r = await w.core.stateGet(token);
  assert.equal(r.status, 404);
  assert.equal(r.headers!['X-Heimdall-Next-Generation'], '6');
});

test('after enrol, hub start and status return the verifier of the enrol-started container', async () => {
  const w = world();
  await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  const boot = w.f.starts[0].HEIMDALL_BOOT_TOKEN;
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(boot)));
  const verifier = Array.from(digest, (x) => x.toString(16).padStart(2, '0')).join('');
  assert.equal((await w.core.status()).body.boot_verifier, verifier);
  const r = await w.core.start();
  assert.equal(r.body.boot_verifier, verifier);
  assert.equal(r.body.start_id, w.f.starts[0].HEIMDALL_START_ID);
  assert.equal(w.f.starts.length, 1, 'no second container');
});

test('nonces are pruned after exp', async () => {
  const w = world();
  const p1 = payload('usr_a', w.clock.t, { exp: Math.floor(w.clock.t / 1000) + 60 });
  await w.enrol({ ticket: await mint(p1), code: CODE, pair_salt: SALT });
  assert.equal(w.s.map.has(`nonce/${p1.nonce}`), true);
  w.f.running = false;
  w.core.onContainerExit();
  await w.core.settle();
  w.clock.t += 61_000;
  await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  assert.equal(w.s.map.has(`nonce/${p1.nonce}`), false, 'expired nonce pruned');
});

test('a used, unexpired ticket is still refused after destroy', async () => {
  const w = world();
  const ticket = await mint(payload('usr_a', w.clock.t));
  assert.equal((await w.enrol({ ticket, code: CODE, pair_salt: SALT })).status, 200);
  await w.core.destroy();
  w.clock.t += 5_000;
  const again = await w.enrol({ ticket, code: 'ZZZZ-ZZZZ-ZZZZ-ZZ', pair_salt: SALT });
  assert.equal(again.status, 409);
  assert.deepEqual(again.body, { error: 'ticket_used' });
  assert.equal(w.f.starts.length, 1, 'no second container');
});

test('a ticket verified just before exp but run by the DO after exp is refused (separate clocks)', async () => {
  const w = world();
  const exp = Math.floor(w.clock.t / 1000) + 60;
  const ticket = await mint(payload('usr_a', w.clock.t, { exp }));
  assert.equal((await w.enrol({ ticket, code: CODE, pair_salt: SALT })).status, 200);
  w.f.running = false;
  w.core.onContainerExit();
  await w.core.settle();
  // The Worker verifies at exp-0.5 s; the DO runs the call at exp+0.5 s.
  const doClock = { t: exp * 1000 + 500 };
  const core = new RemoteBridgeCore('usr_a', w.s, (w as unknown as { c?: ContainerControl }).c ?? fakeContainer().c, config, random, () => doClock.t);
  const cfg: EnrolConfig = { hubKey: HUB_KEY, workerOrigin: AUD, uiOrigins: [UI], ticketKey: publicKey, now: () => exp * 1000 - 500 };
  const body = new TextEncoder().encode(JSON.stringify({ ticket, code: 'ZZZZ-ZZZZ-ZZZZ-ZZ', pair_salt: SALT }));
  const r = await handleRequest('POST', '/v1/enrol', null, HUB_KEY, async () => body, async () => { throw new Error('x'); }, async () => { throw new Error('x'); },
    { origin: UI, cfg, call: (t, code, salt) => core.enrol(t.nonce, t.exp, code, salt) });
  assert.equal(r.status, 401);
  assert.deepEqual(r.body, { error: 'invalid_ticket' });
  assert.equal(w.s.map.has(`nonce/${(JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(ticket.split('.')[0].replace(/-/g, '+').replace(/_/g, '/') + '=='.slice(0, (4 - ticket.split('.')[0].length % 4) % 4)), (c) => c.charCodeAt(0)))).nonce)}`), true, 'the used nonce was not pruned');
});

test('reuse after a failed start is refused (the ticket stays used)', async () => {
  const w = world({ failStart: true });
  const ticket = await mint(payload('usr_a', w.clock.t));
  assert.equal((await w.enrol({ ticket, code: CODE, pair_salt: SALT })).status, 502);
  const again = await w.enrol({ ticket, code: CODE, pair_salt: SALT });
  assert.equal(again.status, 409);
  assert.deepEqual(again.body, { error: 'ticket_used' });
});

test('UI_ORIGINS accepts https origins, and http only for localhost', async () => {
  const { parseOrigins } = await import('../src/core/enrol.ts');
  assert.deepEqual(parseOrigins('https://app.example, http://app.example, http://localhost:5173, http://127.0.0.1, https://x/y, ftp://a'),
    ['https://app.example', 'http://localhost:5173', 'http://127.0.0.1']);
});

test('hub_seen_at is set at enrol, so the silence backstop does not stop the new bridge', async () => {
  const w = world();
  await w.enrol({ ticket: await mint(payload('usr_a', w.clock.t)), code: CODE, pair_salt: SALT });
  assert.equal(w.s.map.get('hub_seen_at'), w.clock.t);
  w.clock.t += 30 * 60_000; // the first activity expiry
  assert.equal(await w.core.onActivityExpired(), 'renew');
});

test('CORS: a pinned origin is allowed, others get no CORS headers and are refused', async () => {
  const w = world();
  const t = await mint(payload('usr_a', w.clock.t));
  const pre = await w.enrol(null, UI, null, 'OPTIONS');
  assert.equal(pre.status, 204);
  assert.equal(pre.headers!['Access-Control-Allow-Origin'], UI);
  assert.equal(pre.headers!['Access-Control-Allow-Methods'], 'POST');
  // E8: as a real Response too. Response.json with a 204 throws, and the browser saw a 500.
  const preflight = toResponse(pre);
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers.get('Access-Control-Allow-Origin'), UI);
  assert.equal(await preflight.text(), '');
  for (const origin of ['https://evil.example', null, 'https://app.example.test.evil.example']) {
    const o = await w.enrol(null, origin, null, 'OPTIONS');
    assert.equal(o.status, 403, String(origin));
    assert.equal(o.headers, undefined, 'no CORS headers');
    const p = await w.enrol({ ticket: t, code: CODE, pair_salt: SALT }, origin);
    assert.equal(p.status, 403, String(origin));
    assert.equal(p.headers, undefined);
  }
  assert.equal(w.f.starts.length, 0);
  // The hub key on /v1/enrol is 403.
  const hub = await w.enrol({ ticket: t, code: CODE, pair_salt: SALT }, UI, `Bearer ${HUB_KEY}`);
  assert.equal(hub.status, 403);
});
