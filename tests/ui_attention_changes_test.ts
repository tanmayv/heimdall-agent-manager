// Attention deck: a changed card costs one small read; any doubt about
// continuity refetches fully. Runs the real store, endpoints and WebSocket
// handler against a hub model that keeps versions like the hub does.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_attention_changes_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';

const { attentionApi } = await import('../src/ui/api/endpoints/attention.ts');
const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
const { handleUserWsEvent, resyncAfterReconnect } = await import('../src/ui/api/wsInvalidation.ts');
const { ATTENTION_REFETCH_COALESCE_MS, patchAttentionList, resetAttentionChanges } = await import('../src/ui/api/attentionChanges.ts');

type Card = { card_id: string; kind: string; chain?: string; rank?: number; at?: string; headline?: string };

class Hub {
  epoch = 'e1';
  version = 0;
  announced = 0;
  cards = new Map<string, Card>();
  dirty = new Map<string, number>();
  hits: string[] = [];
  bytes: number[] = [];
  pageSize = 20;
  failChanges = false;
  gate: Promise<void> | null = null;

  put(...cards: Card[]) { for (const c of cards) { this.cards.set(c.card_id, c); this.dirty.set(c.card_id, ++this.version); } }
  drop(id: string) { this.cards.delete(id); this.dirty.set(id, ++this.version); }
  /** The event for everything since the last one. */
  event(extra: any = {}): any {
    const cards = [...this.dirty].map(([card_id, version]) => ({ card_id, kind: this.cards.get(card_id)?.kind ?? 'task', version }));
    const out = { type: 'attention_changed', kinds: [...new Set(cards.map((c) => c.kind))], epoch: this.epoch, from: this.announced, version: this.version, cards, ...extra };
    this.announced = this.version;
    this.dirty.clear();
    return out;
  }
  row(c: Card) {
    return { card_id: c.card_id, kind: c.kind, provider: 'x', reason: '', urgency: 'warn', status: 'pending', order: [c.rank ?? 1, c.at ?? '2026-10-01T00:00:00Z'], type: 'approve', headline: c.headline ?? c.card_id, action_refs: { chain_id: c.chain ?? 'chain_a' }, context: { chain_title: '', agent_name: '', project_name: '' } };
  }
  scope(chain: string) {
    return [...this.cards.values()].filter((c) => !chain || (c.chain ?? 'chain_a') === chain)
      .sort((a, b) => JSON.stringify(this.key(a)) < JSON.stringify(this.key(b)) ? -1 : 1);
  }
  key(c: Card) { return [c.rank ?? 1, c.at ?? '2026-10-01T00:00:00Z', c.card_id]; }
  counts(chain: string) {
    const live = this.scope(chain);
    const of = (kind: string) => live.filter((c) => c.kind === kind).length;
    return { total: live.length, older: 0, message: of('message'), task: of('task'), memory: of('memory'), approval: of('approval'), agent_blocker: of('agent_blocker'), snoozed: 0 };
  }
  fetch = async (input: any) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    const q = url.searchParams;
    const path = url.pathname.replace(/^.*\/attention/, '/attention');
    this.hits.push(path + url.search);
    const answer = this.answer(path, q);
    if (this.gate) await this.gate;
    if (path === '/attention/changes' && this.failChanges) return { ok: false, status: 500, headers: { get: () => 'application/json' }, text: async () => '{"error":{"message":"down"}}' } as any;
    const text = JSON.stringify({ data: answer });
    this.bytes.push(text.length);
    return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => text, json: async () => JSON.parse(text) } as any;
  };
  answer(path: string, q: URLSearchParams) {
    const version = { epoch: this.epoch, version: this.version };
    if (path === '/attention/changes') {
      const ids = (q.get('card_ids') || '').split(',').filter(Boolean);
      const items = new Map<string, any>();
      const views = (q.get('scopes') || '').split(',').map((scope) => {
        const [, chain] = scope.split('~');
        const rows = this.scope(chain).filter((c) => ids.includes(c.card_id));
        for (const c of rows) items.set(c.card_id, this.row(c));
        return { counts: this.counts(chain), card_ids: rows.map((c) => c.card_id) };
      });
      return { items: [...items.values()], views, revision: 1000 + this.version, ...version };
    }
    const chain = q.get('chain_id') || '';
    const head = { since: q.get('since'), counts: this.counts(chain), ...version };
    if (path === '/attention/summary') return head;
    const all = this.scope(chain).filter((c) => !q.get('kind') || c.kind === q.get('kind'));
    const start = q.get('cursor') ? all.findIndex((c) => JSON.stringify(this.key(c)) > q.get('cursor')!) : 0;
    const page = all.slice(start, start + this.pageSize);
    return { ...head, items: page.map((c) => this.row(c)), next_cursor: start + this.pageSize < all.length ? JSON.stringify(this.key(page.at(-1)!)) : '', restart_required: false };
  }
}

const tasks = (n: number): Card[] => Array.from({ length: n }, (_, i) => ({ card_id: `crd_${String(i).padStart(3, '0')}`, kind: 'task' }));
const settle = (ms = ATTENTION_REFETCH_COALESCE_MS + 60) => new Promise((r) => setTimeout(r, ms));

const DECK = { since: 'all', view: 'light', kind: 'task' } as const;
const TRAY = { since: 'all', view: 'light', chainId: 'chain_a' } as const;
const BAR = { since: '24h' } as const;

async function withHub(run: (h: { hub: Hub; store: any; ids: (args?: any) => string[]; list: (args?: any) => any; bar: () => any; send: (event: any) => void }) => Promise<void>, subscribe: Array<'deck' | 'tray' | 'bar'> = ['deck', 'tray', 'bar'], seed: Card[] = tasks(3)) {
  const hub = new Hub();
  hub.put(...seed);
  hub.event();
  const saved = (globalThis as any).fetch;
  (globalThis as any).fetch = hub.fetch;
  resetAttentionChanges();
  const store = await makeVaultStore();
  const subs = subscribe.map((what) => store.dispatch(
    what === 'bar' ? attentionApi.endpoints.getAttentionSummary.initiate(BAR) : attentionApi.endpoints.getAttention.initiate(what === 'deck' ? DECK : TRAY)));
  await Promise.all(subs);
  const list = (args: any = DECK) => attentionApi.endpoints.getAttention.select(args)(store.getState() as any).data;
  hub.hits = [];
  hub.bytes = [];
  try {
    await run({ hub, store, list, ids: (args) => list(args).items.map((i: any) => i.card_id), bar: () => attentionApi.endpoints.getAttentionSummary.select(BAR)(store.getState() as any).data, send: (event) => handleUserWsEvent(store.dispatch, event) });
  } finally {
    for (const sub of subs) sub.unsubscribe();
    store.dispatch(heimdallApi.util.resetApiState());
    await settle(30);
    (globalThis as any).fetch = saved;
  }
}

const isFull = (hits: string[]) => hits.filter((h) => !h.startsWith('/attention/changes')).length;

test('one changed card is one small read, whatever is on screen', async () => {
  await withHub(async ({ hub, list, ids, bar, send }) => {
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'Changed' });
    send(hub.event());
    await settle();
    assert.equal(hub.hits.length, 1, hub.hits.join('\n'));
    assert.match(hub.hits[0], /^\/attention\/changes\?card_ids=crd_001&scopes=/);
    assert.ok(hub.bytes[0] < 2048, `${hub.bytes[0]} bytes`);
    assert.equal(list().items[1].headline, 'Changed');
    assert.equal(list(TRAY).items[1].headline, 'Changed');
    // A new card and a settled one in one burst: still one read.
    hub.put({ card_id: 'crd_new', kind: 'task', rank: 0 });
    hub.drop('crd_000');
    send(hub.event());
    hub.put({ card_id: 'crd_msg', kind: 'message' });
    send(hub.event());
    await settle();
    assert.equal(hub.hits.length, 2);
    assert.deepEqual(ids(), ['crd_new', 'crd_001', 'crd_002'], 'placed by urgency, the settled card gone, another kind left out');
    assert.deepEqual(ids(TRAY), ['crd_new', 'crd_001', 'crd_002', 'crd_msg']);
    assert.equal(bar().counts.total, 4);
    assert.equal(list().counts.task, 3);
    assert.equal(list().version, hub.version);
    console.log(`fetches per change: 1 (bytes: ${hub.bytes.join(', ')})`);
  });
});

test('with only the bar on screen a change reads counts, no cards', async () => {
  await withHub(async ({ hub, bar, send }) => {
    hub.drop('crd_000');
    send(hub.event());
    await settle();
    assert.equal(hub.hits.length, 1);
    assert.match(hub.hits[0], /card_ids=&scopes=24h/);
    assert.equal(bar().counts.total, 2);
  }, ['bar']);
});

test('a version gap, another hub process, or an event without cards refetches fully', async () => {
  for (const [what, event] of [
    ['a lost event', (hub: Hub) => { hub.put({ card_id: 'crd_lost', kind: 'task' }); hub.event(); hub.put({ card_id: 'crd_001', kind: 'task', headline: 'x' }); return [hub.event()]; }],
    ['a gap inside one burst', (hub: Hub) => { hub.put({ card_id: 'crd_001', kind: 'task' }); const a = hub.event(); hub.put({ card_id: 'crd_lost', kind: 'task' }); hub.event(); hub.put({ card_id: 'crd_002', kind: 'task' }); return [a, hub.event()]; }],
    ['a restarted hub', (hub: Hub) => { hub.epoch = 'e2'; hub.version = 0; hub.announced = 0; hub.dirty.clear(); hub.put({ card_id: 'crd_lost', kind: 'task' }); return [hub.event()]; }],
    ['too many changes', (hub: Hub) => { hub.put({ card_id: 'crd_lost', kind: 'task' }); return [hub.event({ cards: undefined })]; }],
    ['an older hub', (hub: Hub) => { hub.put({ card_id: 'crd_lost', kind: 'task' }); hub.event(); return [{ type: 'attention_changed', kinds: ['task'] }]; }],
  ] as Array<[string, (hub: Hub) => any[]]>) {
    await withHub(async ({ hub, ids, bar, send }) => {
      for (const e of event(hub)) send(e);
      await settle();
      assert.equal(hub.hits.filter((h) => h.startsWith('/attention/changes')).length, 0, what);
      assert.equal(isFull(hub.hits), 3, `${what}: deck, tray and bar refetched\n${hub.hits.join('\n')}`);
      assert.ok(ids().includes('crd_lost'), `${what}: nothing is lost`);
      assert.equal(bar().counts.total, 4, what);
    });
  }
});

test('a failed changes read falls back to a full refetch', async () => {
  await withHub(async ({ hub, ids, send }) => {
    hub.failChanges = true;
    hub.put({ card_id: 'crd_new', kind: 'task' });
    send(hub.event());
    await settle();
    assert.equal(isFull(hub.hits), 3);
    assert.ok(ids().includes('crd_new'));
  });
});

test('an event the lists already include costs nothing', async () => {
  await withHub(async ({ hub, store, send }) => {
    hub.put({ card_id: 'crd_new', kind: 'task' });
    const event = hub.event();
    store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }]));
    await settle(30);
    hub.hits = [];
    send(event);
    await settle();
    assert.deepEqual(hub.hits, []);
  });
});

test('a list read older than an announced change never replaces it', async () => {
  await withHub(async ({ hub, store, ids, send }) => {
    // A refetch starts and is answered before the change, but arrives after it.
    let open!: () => void;
    hub.gate = new Promise<void>((r) => { open = r; });
    store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }]));
    await settle(10);
    hub.gate = null;
    hub.put({ card_id: 'crd_new', kind: 'task' });
    send(hub.event());
    await settle();
    assert.ok(ids().includes('crd_new'), 'patched while the refetch is out');
    open();
    await settle(40);
    assert.ok(ids().includes('crd_new'), 'the late answer is read again, not shown');
    assert.ok(ids(TRAY).includes('crd_new'));
  });
});

test('a card changed after the event but before the read is not lost', async () => {
  await withHub(async ({ hub, list, bar, send }) => {
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'first' });
    const first = hub.event();
    send(first);
    hub.put({ card_id: 'crd_002', kind: 'task', headline: 'second' });
    await settle();
    assert.equal(list().version, first.version, 'only what the event proves');
    assert.equal(bar().version, first.version);
    send(hub.event());
    await settle();
    assert.equal(list().items[2].headline, 'second');
    assert.equal(list(TRAY).items[2].headline, 'second');
    assert.equal(hub.hits.filter((h) => h.startsWith('/attention/changes')).length, 2);
    assert.equal(isFull(hub.hits), 0);
  });
});

test('a card settled between the event and the read leaves a partly loaded list', async () => {
  await withHub(async ({ hub, ids, send }) => {
    hub.put({ card_id: 'crd_001', kind: 'task' });
    send(hub.event());
    hub.drop('crd_002');
    await settle();
    send(hub.event());
    await settle();
    assert.ok(!ids().includes('crd_002'));
    assert.equal(isFull(hub.hits), 0);
  }, ['deck'], tasks(45));
});

test('a removal between the event and the read costs no full refetch', async () => {
  await withHub(async ({ hub, ids, send }) => {
    hub.put({ card_id: 'crd_001', kind: 'task' });
    send(hub.event());
    hub.drop('crd_002');
    await settle();
    send(hub.event());
    await settle();
    assert.deepEqual(ids(), ['crd_000', 'crd_001']);
    assert.equal(isFull(hub.hits), 0);
  });
});

/** Holds full list reads; each step lets out those held now and holds what follows. */
function holdReads(hub: Hub) {
  const answer = hub.fetch;
  let open!: () => void;
  let held = new Promise<void>((r) => { open = r; });
  let on = true;
  (globalThis as any).fetch = async (input: any) => {
    const wait = on && !String(input?.url ?? input).includes('/attention/changes') ? held : null;
    const response = await answer(input);
    if (wait) await wait;
    return response;
  };
  return {
    step: async () => { const release = open; held = new Promise<void>((r) => { open = r; }); release(); await settle(20); },
    release: async () => { on = false; open(); await settle(20); },
  };
}

test('a read overtaken twice by changes still does not replace them', async () => {
  await withHub(async ({ hub, store, list, send }) => {
    const reads = holdReads(hub);
    store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }]));
    await settle(10);
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'one' });
    send(hub.event());
    await settle();
    await reads.step(); // the first answer is behind: read again, answered now, held
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'two' });
    send(hub.event());
    await settle();
    assert.equal(list().items[1].headline, 'two');
    await reads.step(); // behind again
    await reads.release();
    assert.equal(list().items[1].headline, 'two');
    assert.equal(list().version, hub.version);
  }, ['deck']);
});

test('a read overtaken every time ends in a full refetch', async () => {
  await withHub(async ({ hub, store, list, send }) => {
    const reads = holdReads(hub);
    store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }]));
    await settle(10);
    for (let i = 1; i <= 4; i += 1) {
      hub.put({ card_id: 'crd_001', kind: 'task', headline: `v${i}` });
      send(hub.event());
      await settle();
      await reads.step();
    }
    await reads.release();
    await settle();
    assert.equal(hub.hits.filter((h) => !h.startsWith('/attention/changes')).length, 5, 'four bounded reads, then the refetch');
    assert.equal(list().items[1].headline, 'v4');
    assert.equal(list().version, hub.version);
  }, ['deck']);
});

test('changes during a read are applied next, in order', async () => {
  await withHub(async ({ hub, list, send }) => {
    let open!: () => void;
    hub.gate = new Promise<void>((r) => { open = r; });
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'first' });
    send(hub.event());
    await settle();
    assert.equal(hub.hits.length, 1);
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'second' });
    send(hub.event());
    await settle();
    assert.equal(hub.hits.length, 1, 'one read at a time');
    hub.gate = null;
    open();
    await settle();
    assert.equal(list().items[1].headline, 'second');
    assert.equal(isFull(hub.hits), 0);
  });
});

test('a reconnect refetches fully and drops a patch still in flight', async () => {
  await withHub(async ({ hub, store, list, send }) => {
    let open!: () => void;
    hub.gate = new Promise<void>((r) => { open = r; });
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'stale answer' });
    send(hub.event());
    await settle();
    hub.gate = null;
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'current' });
    hub.event(); // lost while disconnected
    resyncAfterReconnect(store.dispatch);
    await settle(40);
    assert.equal(list().items[1].headline, 'current');
    open();
    await settle(40);
    assert.equal(list().items[1].headline, 'current');
    assert.equal(isFull(hub.hits), 3);
  });
});

test('a loaded list that stops matching its counts is refetched', async () => {
  await withHub(async ({ hub, ids, send }) => {
    // Left the range by time alone: no event names it.
    hub.cards.delete('crd_000');
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'x' });
    send(hub.event());
    await settle();
    assert.equal(isFull(hub.hits), 3);
    assert.deepEqual(ids(), ['crd_001', 'crd_002']);
  });
});

test('a card beyond the loaded pages waits for its page', async () => {
  await withHub(async ({ hub, list, ids, send }) => {
    assert.equal(list().items.length, 20);
    assert.deepEqual(list().after, [1, '2026-10-01T00:00:00Z', 'crd_019']);
    hub.put({ card_id: 'crd_0195', kind: 'task' }, { card_id: 'crd_0105', kind: 'task' });
    hub.drop('crd_019');
    send(hub.event());
    await settle();
    assert.equal(hub.hits.length, 1, hub.hits.join('\n'));
    assert.equal(ids().length, 20);
    assert.ok(ids().includes('crd_0105') && !ids().includes('crd_019') && !ids().includes('crd_0195'));
    assert.ok(list().nextCursor, 'the rest is still to come');
  }, ['deck'], tasks(45));
});

test('loaded continuation pages are patched in place and paging goes on', async () => {
  const React = await import('react');
  const { act } = React;
  const { JSDOM } = await import('jsdom');
  const { createRoot } = await import('react-dom/client');
  const { Provider } = await import('react-redux');
  const { useAttentionPages } = await import('../src/ui/components/attention/useAttentionPages.ts');
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/' });
  const saved: any = {};
  const globals: any = { window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true, requestAnimationFrame: (cb: any) => setTimeout(() => cb(Date.now()), 0), cancelAnimationFrame: (id: any) => clearTimeout(id) };
  for (const key of Object.keys(globals)) saved[key] = (globalThis as any)[key];
  Object.assign(globalThis, globals);
  try {
    await withHub(async ({ hub, store, send }) => {
      let pages: any;
      const Probe = () => { pages = useAttentionPages({ kind: 'task' }, true); return null; };
      const root = createRoot(dom.window.document.getElementById('root')!);
      const wait = (ms?: number) => act(async () => { await settle(ms); });
      await act(async () => { root.render(React.createElement(Provider, { store, children: React.createElement(Probe) })); });
      await wait(30);
      await act(async () => { await pages.next(); });
      await wait(30);
      assert.equal(pages.items.length, 40);
      hub.hits = [];
      hub.put({ card_id: 'crd_030', kind: 'task', headline: 'On page two' });
      hub.drop('crd_005');
      send(hub.event());
      await wait();
      assert.equal(hub.hits.length, 1, hub.hits.join('\n'));
      assert.equal(pages.items.length, 39, 'the loaded pages stay');
      assert.equal(pages.items.find((i: any) => i.card_id === 'crd_030').headline, 'On page two');
      // Changes the patch's revision covers but its event did not name: one card
      // moves up into the loaded pages, one leaves, one only changes.
      hub.put({ card_id: 'crd_001', kind: 'task' });
      send(hub.event());
      hub.put({ card_id: 'crd_042', kind: 'task', rank: 0 }, { card_id: 'crd_043', kind: 'task', headline: 'late' });
      hub.drop('crd_002');
      await wait();
      await act(async () => { await pages.next(); });
      await wait(30);
      assert.match(hub.hits.at(-1)!, new RegExp(`revision=${1000 + hub.version}`), 'the next page continues from the patch');
      send(hub.event());
      await wait();
      const shown = pages.items.map((i: any) => i.card_id);
      assert.equal(shown.length, 43);
      assert.equal(new Set(shown).size, 43);
      assert.equal(shown[0], 'crd_042');
      assert.ok(!shown.includes('crd_002'));
      assert.equal(pages.items.find((i: any) => i.card_id === 'crd_043').headline, 'late');
      assert.equal(isFull(hub.hits), 1, 'only the continuation page');
      assert.equal(pages.next, undefined);
      await act(async () => root.unmount());
    }, [], tasks(45));
  } finally {
    // Left open: work React or RTK still has queued may read its location.
    await settle(60);
    Object.assign(globalThis, saved);
  }
});

test('a permission change refetches only the full-detail permission list', async () => {
  await withHub(async ({ hub, store, send }) => {
    const acp = store.dispatch(attentionApi.endpoints.getAttention.initiate({ since: 'all', kind: 'agent_blocker' }));
    await acp;
    hub.hits = [];
    hub.put({ card_id: 'crd_001', kind: 'task', headline: 'x' });
    send(hub.event());
    await settle();
    assert.equal(isFull(hub.hits), 0, 'a ticket change leaves it alone');
    hub.put({ card_id: 'blk:1', kind: 'agent_blocker', rank: 0 });
    send(hub.event());
    await settle();
    assert.equal(isFull(hub.hits), 1);
    assert.match(hub.hits.find((h) => !h.startsWith('/attention/changes'))!, /kind=agent_blocker/);
    acp.unsubscribe();
  });
});

test('list membership follows the hub: assigned cards leave the ordinary tabs', () => {
  const base: any = { since: 'all', counts: {}, items: [], nextCursor: '', restartRequired: false, readAt: 0 };
  const item: any = { card_id: 'c', kind: 'task', order: [4, 'a'] };
  const view: any = { counts: {}, ids: new Set(['c']) };
  const shown = (kind: any, rank: number) => patchAttentionList(base, kind, new Set(['c']), [{ ...item, order: [rank, 'a'] }], view).items.length;
  assert.deepEqual([shown('task', 4), shown(undefined, 4), shown('assigned', 4)], [0, 0, 1]);
  assert.deepEqual([shown('task', 1), shown(undefined, 1), shown('message', 1)], [1, 1, 0]);
});
