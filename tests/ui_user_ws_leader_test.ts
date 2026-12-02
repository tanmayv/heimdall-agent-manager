// Q2b (Q0 design section 5): one user event socket per browser. Several "tabs"
// (startUserWsBrowserConnection instances) share a fake Web Lock manager and a fake
// BroadcastChannel bus in one jsdom window: only the leader opens a socket, followers
// get every event through the relay, a leader that closes or freezes is replaced, the
// per-tab fallback works without Web Locks, close 4409 does not reconnect, and a 1013
// retry_ms hint is honoured.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_user_ws_leader_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test, mock } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';

const dom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'http://hub.test/' });
const win: any = dom.window;
// The loop uses window timers; route them to Node's so mock.timers controls them.
win.setTimeout = (fn: any, ms: number) => globalThis.setTimeout(fn, ms);
win.clearTimeout = (t: any) => globalThis.clearTimeout(t);
win.setInterval = (fn: any, ms: number) => globalThis.setInterval(fn, ms);
win.clearInterval = (t: any) => globalThis.clearInterval(t);
let visibility: 'visible' | 'hidden' = 'visible';
Object.defineProperty(win.document, 'visibilityState', { configurable: true, get: () => visibility });
(globalThis as any).window = win;
(globalThis as any).document = win.document;
(globalThis as any).CustomEvent = win.CustomEvent;
(globalThis as any).Event = win.Event;

const { startUserWsBrowserConnection, LEADER_SILENCE_MS } = await import('../src/ui/api/useUserWebSocket.ts');
const { classifyClose, retryHintMs, MAX_RETRY_HINT_MS } = await import('../src/ui/api/userWsRecovery.ts');

class FakeSocket {
  readyState = 0;
  onopen: any = null;
  onmessage: any = null;
  onclose: any = null;
  onerror: any = null;
  sent: string[] = [];
  tab: string;
  url: string;
  constructor(tab: string, url: string) { this.tab = tab; this.url = url; }
  send(data: string) { this.sent.push(data); }
  close() { this.readyState = 3; }
  open() { this.readyState = 1; this.onopen?.({}); }
  frame(payload: any) { this.onmessage?.({ data: JSON.stringify(payload) }); }
  drop(code = 1006, reason = '') { this.readyState = 3; this.onclose?.({ code, reason }); }
}

// FakeLocks follows the Web Locks rules this code relies on: one holder per name, FIFO
// queue, a queued request leaves on abort (its promise rejects), the lock is released
// when the callback's promise settles, and steal releases the holder at once and
// rejects the holder's request promise with AbortError.
class FakeLocks {
  private held = new Map<string, any>();
  private queues = new Map<string, any[]>();
  request(name: string, options: { signal?: AbortSignal; steal?: boolean }, cb: (lock: unknown) => any): Promise<unknown> {
    return new Promise((resolve, reject) => {
      const req = { name, cb, resolve, reject };
      const queue = this.queues.get(name) ?? [];
      this.queues.set(name, queue);
      if (options.steal) {
        const holder = this.held.get(name);
        if (holder) {
          this.held.delete(name);
          holder.reject(Object.assign(new Error('stolen'), { name: 'AbortError' }));
        }
        this.grant(req);
        return;
      }
      options.signal?.addEventListener('abort', () => {
        const i = queue.indexOf(req);
        if (i >= 0) { queue.splice(i, 1); reject(Object.assign(new Error('aborted'), { name: 'AbortError' })); }
      });
      if (!this.held.has(name)) this.grant(req);
      else queue.push(req);
    });
  }
  private grant(req: any) {
    this.held.set(req.name, req);
    Promise.resolve()
      .then(() => req.cb({ name: req.name }))
      .then((v) => {
        if (this.held.get(req.name) === req) {
          this.held.delete(req.name);
          req.resolve(v);
          const next = this.queues.get(req.name)?.shift();
          if (next) this.grant(next);
        }
      });
  }
}

// FakeBus delivers each post to every other channel of the same name, in order, after a
// microtask (structured clone, as BroadcastChannel does). A frozen tab neither sends nor
// receives.
class FakeBus {
  channels: Array<{ name: string; tab: string; onmessage: any; closed: boolean }> = [];
  frozen = new Set<string>();
  posts: any[] = [];
  create(name: string, tab: string) {
    const ch: any = { name, tab, onmessage: null, closed: false };
    ch.postMessage = (message: any) => {
      if (ch.closed) throw new Error('closed');
      if (this.frozen.has(tab)) return;
      const copy = structuredClone(message);
      this.posts.push(copy);
      for (const other of this.channels) {
        if (other === ch || other.name !== name || other.closed) continue;
        queueMicrotask(() => {
          if (other.closed || this.frozen.has(other.tab)) return;
          other.onmessage?.({ data: structuredClone(copy) });
        });
      }
    };
    ch.close = () => { ch.closed = true; };
    this.channels.push(ch);
    return ch;
  }
}

type World = { locks: FakeLocks; bus: FakeBus; sockets: FakeSocket[] };
const world = (): World => ({ locks: new FakeLocks(), bus: new FakeBus(), sockets: [] });

function openTab(w: World, name: string, opts: { noLocks?: boolean; noChannel?: boolean; userId?: string } = {}) {
  const delivered: any[] = [];
  const statuses: string[] = [];
  const roles: string[] = [];
  let fullResyncs = 0;
  let initialResyncs = 0;
  const dispatch = (a: any) => {
    if (typeof a === 'function') { initialResyncs += 1; return a(dispatch, () => ({})); }
    if (typeof a?.type === 'string' && a.type.startsWith('chat/userWs')) statuses.push(a.type.slice('chat/'.length));
    return a;
  };
  const stop = startUserWsBrowserConnection({
    dispatch,
    userId: opts.userId ?? 'usr_1',
    tabId: name,
    locks: opts.noLocks ? null : (w.locks as any),
    createChannel: opts.noChannel ? null : ((n: string) => w.bus.create(n, name) as any),
    createSocket: (url: string) => { const s = new FakeSocket(name, url); w.sockets.push(s); return s as any; },
    resolveUrl: async () => 'ws://hub.test/api/v1/user-ws',
    probeAuth: async () => 'unavailable',
    handleEvent: (_d: any, payload: any) => { delivered.push(payload); },
    fullResync: () => { fullResyncs += 1; },
    onRole: (r: string) => roles.push(r),
  });
  return {
    name, delivered, statuses, roles, stop,
    get role() { return roles.at(-1); },
    get fullResyncs() { return fullResyncs; },
    get initialResyncs() { return initialResyncs; },
    get lastStatus() { return statuses.at(-1); },
  };
}

const flush = async () => { for (let i = 0; i < 20; i++) await Promise.resolve(); };
// Step the clock in slices so relayed messages (microtasks) land between timer runs, as
// they would in a browser; one big tick would run every interval before any delivery.
async function advance(ms: number) {
  for (let left = ms; left > 0; left -= 1000) { mock.timers.tick(Math.min(1000, left)); await flush(); }
}
const ready = (epoch: string) => ({ type: 'user_ws_ready', protocol_version: 2, stream_epoch: epoch, stream_seq: 0 });
const ev = (epoch: string, seq: number) => ({ type: 'task_event', stream_epoch: epoch, stream_seq: seq });
const openSockets = (w: World) => w.sockets.filter((s) => s.readyState !== 3);

function withTimers(fn: () => Promise<void>) {
  return async () => {
    visibility = 'visible';
    mock.timers.enable({ apis: ['setTimeout', 'setInterval', 'Date'] });
    try { await fn(); } finally { mock.timers.reset(); }
  };
}

test('two tabs: one socket; the follower gets every event and the status', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A');
  await flush();
  const b = openTab(w, 'B');
  await flush();
  assert.equal(a.role, 'leader');
  assert.equal(b.role, 'follower');
  assert.equal(w.sockets.length, 1, 'only the leader opens a socket');
  const s = w.sockets[0];
  s.open();
  s.frame(ready('e-1'));
  s.frame(ev('e-1', 1));
  s.frame(ev('e-1', 2));
  await flush();
  assert.equal(a.delivered.length, 2);
  assert.equal(b.delivered.length, 2, 'the follower handles relayed events with the same handler');
  assert.equal(b.lastStatus, 'userWsConnected');
  assert.equal(b.initialResyncs, 1, 'the follower ran its initial resync once, at the relayed ready');
  assert.equal(b.fullResyncs, 0);
  a.stop(); b.stop();
}));

test('a tab that joins after ready syncs from the leader state without a false gap', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A');
  await flush();
  const s = w.sockets[0];
  s.open();
  s.frame(ready('e-1'));
  s.frame(ev('e-1', 1));
  s.frame(ev('e-1', 2));
  const b = openTab(w, 'B');
  await flush();
  assert.equal(b.lastStatus, 'userWsConnected', 'state reply carries the status');
  assert.equal(b.initialResyncs, 1, 'joining resyncs once (scoped)');
  s.frame(ev('e-1', 3));
  await flush();
  assert.deepEqual(b.delivered.map((p) => p.stream_seq), [3]);
  assert.equal(b.fullResyncs, 0, 'seq 3 follows the handed-over position: no gap resync');
  assert.equal(w.sockets.length, 1);
  a.stop(); b.stop();
}));

test('three tabs: the leader closes, a follower takes over with the cursor and every tab resyncs', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A');
  await flush();
  const b = openTab(w, 'B');
  const c = openTab(w, 'C');
  await flush();
  assert.equal(w.sockets.length, 1);
  const s1 = w.sockets[0];
  s1.open();
  s1.frame(ready('e-1'));
  s1.frame({ ...ev('e-1', 1), type: 'catalog_watermark', catalog_cursor: '77', events: [] });
  await flush();
  a.stop();
  assert.equal(s1.readyState, 3, 'the closing leader closes its socket');
  await flush();
  assert.equal(b.role, 'leader', 'the first queued tab gets the lock');
  assert.equal(c.role, 'follower');
  assert.equal(openSockets(w).length, 1);
  const s2 = w.sockets[1];
  assert.equal(s2.tab, 'B');
  assert.match(s2.url, /catalog_cursor=77/, 'the new leader resumes from the last relayed cursor');
  assert.equal(c.lastStatus, 'userWsConnecting', 'followers see the new leader connecting');
  s2.open();
  s2.frame(ready('e-2'));
  await advance(1000); // past the resync coalescing window of the joins' initial resyncs
  assert.equal(b.fullResyncs, 1, 'new leader: reconnect resync');
  assert.equal(c.fullResyncs, 1, 'follower: reconnect resync');
  s2.frame(ev('e-2', 1));
  await flush();
  assert.equal(c.delivered.length, 1);
  b.stop(); c.stop();
}));

test('a frozen leader is replaced by a visible follower, not a hidden one', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A');
  await flush();
  const b = openTab(w, 'B');
  await flush();
  const s1 = w.sockets[0];
  s1.open();
  s1.frame(ready('e-1'));
  await flush();
  // Ticks keep a live (background) leader in place.
  await advance(LEADER_SILENCE_MS * 2);
  assert.equal(b.role, 'follower', 'a ticking leader is not replaced');
  w.bus.frozen.add('A');
  visibility = 'hidden';
  await advance(LEADER_SILENCE_MS + 10000);
  assert.equal(b.role, 'follower', 'a hidden follower does not steal');
  assert.equal(w.sockets.length, 1);
  visibility = 'visible';
  await advance(10000);
  assert.equal(b.role, 'leader', 'the visible follower stole the lock');
  assert.equal(a.role, 'follower', 'the old leader stepped down when its lock request was rejected');
  assert.equal(s1.readyState, 3, 'the old leader closed its socket');
  assert.equal(openSockets(w).length, 1);
  assert.equal(w.sockets[1].tab, 'B');
  // Thawed, the old leader follows the new one.
  w.bus.frozen.delete('A');
  const s2 = w.sockets[1];
  s2.open();
  s2.frame(ready('e-2'));
  s2.frame(ev('e-2', 1));
  await flush();
  assert.deepEqual(a.delivered.map((p) => p.stream_epoch), ['e-2']);
  assert.equal(w.sockets.length, 2, 'no further sockets');
  a.stop(); b.stop();
}));

test('fallback: without Web Locks or BroadcastChannel every tab opens its own socket', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A', { noLocks: true });
  const b = openTab(w, 'B', { noChannel: true });
  const c = openTab(w, 'C', { userId: '' });
  await flush();
  assert.deepEqual([a.role, b.role, c.role], ['fallback', 'fallback', 'fallback']);
  assert.equal(w.sockets.length, 3);
  for (const s of w.sockets) { s.open(); s.frame(ready('e-' + s.tab)); s.frame(ev('e-' + s.tab, 1)); }
  assert.deepEqual([a.delivered.length, b.delivered.length, c.delivered.length], [1, 1, 1]);
  a.stop(); b.stop(); c.stop();
}));

test('close 4409 (replaced): no reconnect loop, not on online; focus resumes', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A');
  await flush();
  const b = openTab(w, 'B');
  await flush();
  const s1 = w.sockets[0];
  s1.open();
  s1.frame(ready('e-1'));
  s1.drop(4409, 'replaced');
  await flush();
  assert.equal(b.lastStatus, 'userWsError', 'followers see the parked state');
  await advance(60 * 60 * 1000);
  assert.equal(w.sockets.length, 1, 'no reconnect after 4409');
  window.dispatchEvent(new win.Event('online'));
  await flush();
  assert.equal(w.sockets.length, 1, "'online' does not resume a replaced socket");
  window.dispatchEvent(new win.Event('focus'));
  await flush();
  assert.equal(w.sockets.length, 2, 'focus resumes, once');
  assert.equal(w.sockets[1].tab, 'A', 'the leader reconnects; the follower only asks it to');
  a.stop(); b.stop();
}));

test('4409 in a fallback tab also parks until focus', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A', { noLocks: true });
  await flush();
  w.sockets[0].open();
  w.sockets[0].frame(ready('e-1'));
  w.sockets[0].drop(4409);
  await advance(60 * 60 * 1000);
  assert.equal(w.sockets.length, 1);
  window.dispatchEvent(new win.Event('focus'));
  await flush();
  assert.equal(w.sockets.length, 2);
  a.stop();
}));

test('close 1013 with retry_ms waits at least that long', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A');
  await flush();
  const s1 = w.sockets[0];
  s1.open();
  s1.frame(ready('e-1'));
  s1.drop(1013, 'budget ws.user retry_ms=20000');
  await advance(19000);
  assert.equal(w.sockets.length, 1, 'not before the hinted delay (backoff alone would be <= 1 s)');
  await advance(1500);
  assert.equal(w.sockets.length, 2);
  a.stop();
}));

test('retry hints and close classes', () => {
  assert.equal(classifyClose(4409), 'replaced');
  assert.equal(classifyClose(1013), 'transient');
  assert.equal(retryHintMs('budget ws.user retry_ms=5000'), 5000);
  assert.equal(retryHintMs('budget ws.user retry_after_ms=1200'), 1200);
  assert.equal(retryHintMs('retry_ms=99999999'), MAX_RETRY_HINT_MS);
  assert.equal(retryHintMs('global table full'), undefined);
  assert.equal(retryHintMs('xretry_ms=5'), undefined);
  assert.equal(retryHintMs(undefined), undefined);
});

test('tabs of different users do not share a socket', withTimers(async () => {
  const w = world();
  const a = openTab(w, 'A', { userId: 'usr_1' });
  const b = openTab(w, 'B', { userId: 'usr_2' });
  await flush();
  assert.deepEqual([a.role, b.role], ['leader', 'leader']);
  assert.equal(w.sockets.length, 2);
  a.stop(); b.stop();
}));
