// Q2b (Q0 section 9): the cookie API helpers retry a 429 rate refusal quietly when the
// hub names a short wait (retry_after_ms in the body, or Retry-After), at most twice;
// a long wait, no hint or a third refusal reach the caller as before. A 402
// plan_limit_reached is never retried and still opens the upgrade prompt.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_api_rate_limit_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';

const dom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'http://hub.test/' });
(globalThis as any).window = dom.window;

const { cookieJsonFetch, cookieJsonFetchEnvelope, cookieMutation, ApiError, RATE_LIMIT_MAX_RETRIES, rateLimitRetryDelayMs } = await import('../src/ui/api/cookieFetch.ts');
const { PLAN_LIMIT_EVENT } = await import('../src/ui/utils/planLimit.ts');

const realFetch = globalThis.fetch;
afterEach(() => { globalThis.fetch = realFetch; });

const json = (body: unknown, status = 200, headers: Record<string, string> = {}) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json', ...headers } });
const rateLimited = (retryAfterMs?: number, headers: Record<string, string> = {}) => json({
  error: {
    code: 'rate_limited', class: 'retriable', message: 'Too many requests.',
    ...(retryAfterMs === undefined ? {} : { retry_after_ms: retryAfterMs }),
    details: { limit: 'http.user.write', allowed: 10, current: 10, unit: 'request/s', ...(retryAfterMs === undefined ? {} : { retry_after_ms: retryAfterMs }) },
  },
}, 429, headers);

// stubFetch answers each call with the next response and records the requests.
function stubFetch(responses: Array<() => Response>) {
  const calls: Array<{ url: string; init: RequestInit }> = [];
  globalThis.fetch = (async (url: string, init: RequestInit) => {
    calls.push({ url, init });
    const next = responses[Math.min(calls.length - 1, responses.length - 1)];
    return next();
  }) as any;
  return calls;
}

test('a 429 with a short retry_after_ms is retried quietly and succeeds', async () => {
  const calls = stubFetch([() => rateLimited(20), () => json({ data: [1, 2] })]);
  const started = Date.now();
  assert.deepEqual(await cookieJsonFetch('/tasks'), [1, 2]);
  assert.equal(calls.length, 2);
  assert.ok(Date.now() - started >= 15, 'waited for the hinted delay');
});

test('Retry-After alone is honoured (seconds)', async () => {
  const calls = stubFetch([() => new Response('slow down', { status: 429, headers: { 'Retry-After': '0' } }), () => json({ data: { ok: true } })]);
  assert.deepEqual(await cookieJsonFetchEnvelope('/x'), { data: { ok: true } });
  assert.equal(calls.length, 2);
  assert.equal(await rateLimitRetryDelayMs(new Response('', { status: 429, headers: { 'Retry-After': '2' } })), 2000);
});

test('the retry is bounded: a persistent 429 reaches the caller as ApiError', async () => {
  const calls = stubFetch([() => rateLimited(5)]);
  await assert.rejects(cookieJsonFetch('/tasks'), (err: any) => {
    assert.ok(err instanceof ApiError);
    assert.equal(err.status, 429);
    assert.equal(err.code, 'rate_limited');
    assert.equal(err.details.retry_after_ms, 5);
    return true;
  });
  assert.equal(calls.length, RATE_LIMIT_MAX_RETRIES + 1);
});

test('a long wait or a 429 without a hint is not retried', async () => {
  let calls = stubFetch([() => rateLimited(60_000), () => json({ data: 1 })]);
  await assert.rejects(cookieJsonFetch('/tasks'), (err: any) => err.status === 429);
  assert.equal(calls.length, 1, 'too long to wait quietly');
  calls = stubFetch([() => json({ error: { code: 'rate_limited', message: 'pending cap' } }, 429), () => json({ data: 1 })]);
  await assert.rejects(cookieJsonFetch('/tasks'), (err: any) => err.status === 429);
  assert.equal(calls.length, 1, 'no hint: unchanged behaviour');
});

test('mutations are retried with the same body; keepalive requests are not', async () => {
  let calls = stubFetch([() => rateLimited(1), () => json({ data: { id: 'c1' } })]);
  assert.deepEqual(await cookieMutation('/comments', 'POST', { body: 'hi' }), { id: 'c1' });
  assert.equal(calls.length, 2);
  assert.equal(calls[0].init.body, calls[1].init.body);
  assert.equal(calls[1].init.method, 'POST');
  calls = stubFetch([() => rateLimited(1), () => json({ data: {} })]);
  await assert.rejects(cookieMutation('/presence', 'POST', { a: 1 }, { keepalive: true }), (err: any) => err.status === 429);
  assert.equal(calls.length, 1);
});

test('an abort during the wait stops the retry', async () => {
  const calls = stubFetch([() => rateLimited(5000), () => json({ data: 1 })]);
  const ctl = new AbortController();
  const pending = cookieJsonFetch('/tasks', { signal: ctl.signal });
  setTimeout(() => ctl.abort(), 10);
  await assert.rejects(pending, (err: any) => err?.name === 'AbortError');
  assert.equal(calls.length, 1);
});

test('402 plan_limit_reached is not retried and still opens the upgrade prompt', async () => {
  const details = { limit: 'ws.tool', allowed: 2, current: 2, plan_label: 'Free', upgrade_path: '/settings/account' };
  const calls = stubFetch([() => json({ error: { code: 'plan_limit_reached', message: 'Plan limit reached', details } }, 402, { 'Retry-After': '1' })]);
  const seen: any[] = [];
  const onLimit = (e: any) => seen.push(e.detail);
  dom.window.addEventListener(PLAN_LIMIT_EVENT, onLimit);
  try {
    await assert.rejects(cookieMutation('/tool-activity', 'POST', {}), (err: any) => err.status === 402 && err.code === 'plan_limit_reached');
  } finally { dom.window.removeEventListener(PLAN_LIMIT_EVENT, onLimit); }
  assert.equal(calls.length, 1);
  assert.deepEqual(seen, [details]);
});

test('a 429 does not open the upgrade prompt', async () => {
  stubFetch([() => rateLimited(60_000)]);
  const seen: any[] = [];
  const onLimit = (e: any) => seen.push(e.detail);
  dom.window.addEventListener(PLAN_LIMIT_EVENT, onLimit);
  try {
    await assert.rejects(cookieJsonFetch('/tasks'));
  } finally { dom.window.removeEventListener(PLAN_LIMIT_EVENT, onLimit); }
  assert.deepEqual(seen, []);
});
