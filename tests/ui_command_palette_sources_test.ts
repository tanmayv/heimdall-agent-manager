// REQ-SEARCH-PALETTE-UI-2: the Cmd+K palette's commands, Hub search and bridge recall.
//
// RUN:  node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_command_palette_sources_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';

import {
  ALL_TAB_LIMITS,
  RECALL_MIN_CHARS,
  createRecallScheduler,
  cleanRecallExcerpt,
  filterPaletteCommands,
  highlightParts,
  nextCategory,
  parseSearchGroups,
  recallErrorMessage,
  recallItemRoute,
  recallKindLabel,
  recallWarningText,
  searchHitRoute,
  searchTypeCounts,
} from '../src/ui/components/ui/patterns/paletteSources.ts';
import { DEFAULT_NAV } from '../src/ui/components/ui/patterns/commandPaletteLogic.ts';

const SEARCH_BODY = {
  data: {
    groups: [
      { type: 'project', hits: [{ id: 'proj_ham', label: 'heimdall', sublabel: 'heimdall · git', score: 0.9, route: '/settings/projects/proj_ham', parent: null, preview: 'heimdall', matched_field: 'name' }] },
      { type: 'message', hits: [{ id: 'msg_1', label: 'the project card should show the path', sublabel: 'Coordinator', score: 0.4, route: '/conversations/inst_1', parent: null, preview: 'the project card should show the path', matched_field: 'body', conversation_position: 41, conversation_total: 120 }] },
      { type: 'nonsense', hits: [{ id: 'x' }] },
      { type: 'memory', hits: [{ id: 'mem_1', label: 'Project paths', sublabel: 'fact · active', route: '/settings/memory?memory_id=mem_1', parent: null, preview: '', matched_field: 'title' }] },
    ],
  },
  page: { limit: 20, next_cursor: null, has_more: false },
};

test('commands: nav then actions, filtered by label and hint; empty query keeps all', () => {
  const actions = [
    { id: 'new-project', label: 'New project', hint: 'Grouping + paths', icon: 'grid' as const, route: '/projects' },
    { id: 'theme', label: 'Theme: Dark', hint: 'Switch theme' },
  ];
  assert.equal(filterPaletteCommands('', DEFAULT_NAV, actions).length, DEFAULT_NAV.length + actions.length);
  const hits = filterPaletteCommands('project', DEFAULT_NAV, actions);
  assert.deepEqual(hits.map((c) => [c.kind, c.label]), [['navigate', 'Projects'], ['action', 'New project']]);
  assert.deepEqual(filterPaletteCommands('switch', DEFAULT_NAV, actions).map((c) => c.actionId), ['theme'], 'hint matches');
  assert.deepEqual(filterPaletteCommands('vault:v2:abc', DEFAULT_NAV, actions), [], 'armored text never matches');
});

test('categories cycle both ways', () => {
  assert.equal(nextCategory('all', 1), 'commands');
  assert.equal(nextCategory('recall', 1), 'all');
  assert.equal(nextCategory('all', -1), 'recall');
});

test('search groups flatten in the Hub order and keep only fields the API sends', () => {
  const hits = parseSearchGroups(SEARCH_BODY);
  assert.deepEqual(hits.map((h) => h.type), ['message', 'project', 'memory'], 'Hub order, unknown type dropped');
  const message = hits[0];
  assert.equal(message.position, 41);
  assert.equal(message.total, 120);
  assert.equal(hits[1].position, undefined, 'position is for messages only');
  assert.deepEqual(searchTypeCounts(hits), [{ type: 'message', count: 1 }, { type: 'project', count: 1 }, { type: 'memory', count: 1 }]);
});

test('search routes: projects and memory use the current pages; a message opens at itself', () => {
  const [message, project, memory] = parseSearchGroups(SEARCH_BODY);
  assert.equal(searchHitRoute(project), '/projects/proj_ham');
  assert.equal(searchHitRoute(memory), '/memory/mem_1');
  assert.equal(searchHitRoute(message), '/conversations/inst_1?msg=msg_1');
});

test('recall items: labels, routes, excerpts and warnings', () => {
  const item = (kind: string, extra: Record<string, string> = {}) => ({
    source: { kind, id: `${kind}_1`, project_id: '', chain_id: 'chain_a', task_id: 'task_b', updated_at: '', ...extra },
    title: 't', excerpt: '', score: 1,
  });
  const messageRoute = (conversation: string, message: string) => (conversation === 'chat_known' ? `/conversations/inst_9?msg=${message}` : '');
  assert.equal(recallKindLabel('dead_end'), 'Dead end');
  assert.equal(recallKindLabel('topic-section'), 'Topic');
  assert.equal(recallItemRoute(item('decision'), messageRoute), '/chains/chain_a/tasks/task_b');
  assert.equal(recallItemRoute(item('memory', { id: 'mem_7' }), messageRoute), '/memory/mem_7');
  assert.equal(recallItemRoute(item('topic-section', { project_id: 'proj_x' }), messageRoute), '/projects/proj_x/knowledge');
  assert.equal(recallItemRoute(item('message', { id: 'msg_3', conversation_id: 'chat_known' }), messageRoute), '/conversations/inst_9?msg=msg_3');
  assert.equal(recallItemRoute(item('message', { id: 'msg_3', conversation_id: 'chat_unknown' }), messageRoute), '', 'caller looks it up');
  assert.equal(cleanRecallExcerpt('the [garnet]  rollout [plan]'), 'the garnet rollout plan');
  assert.equal(recallWarningText(['semantic_unavailable', 'index_warming']), 'Recall index is still building');
  assert.match(recallErrorMessage('vault_locked'), /vault is locked/i);
  assert.deepEqual(highlightParts('New Project', 'proj'), { before: 'New ', match: 'Proj', after: 'ect' });
});

async function withPalette(run: (f: any) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!DOCTYPE html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/#/home' });
  (dom.window.HTMLElement.prototype as any).scrollIntoView = () => {};
  const g = globalThis as any;
  const prev = { window: g.window, document: g.document, HTMLElement: g.HTMLElement, navigator: g.navigator, fetch: g.fetch, localStorage: g.localStorage };
  g.window = dom.window;
  g.document = dom.window.document;
  g.HTMLElement = dom.window.HTMLElement;
  g.localStorage = dom.window.localStorage;
  Object.defineProperty(globalThis, 'navigator', { value: dom.window.navigator, configurable: true });
  g.IS_REACT_ACT_ENVIRONMENT = true;
  const requests: URL[] = [];
  g.fetch = async (input: any) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    requests.push(url);
    const body = url.pathname === '/api/v1/search' ? SEARCH_BODY : {};
    return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(body), json: async () => body };
  };
  try {
    const { createRoot } = await import('react-dom/client');
    const { Provider } = await import('react-redux');
    const { configureStore } = await import('@reduxjs/toolkit');
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    const { default: vaultReducer } = await import('../src/ui/store/vaultSlice.ts');
    const { AuthUserProvider } = await import('../src/ui/components/auth/AuthUserContext.tsx');
    const { CommandPalette } = await import('../src/ui/components/ui/patterns/CommandPalette.tsx');
    const store = configureStore({
      reducer: { vault: vaultReducer, [heimdallApi.reducerPath]: heimdallApi.reducer },
      middleware: (gdm: any) => gdm({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware),
    });
    const root = createRoot(dom.window.document.getElementById('root')!);
    const routes: string[] = [];
    await React.act(async () => {
      root.render(React.createElement(Provider, { store },
        React.createElement(AuthUserProvider, { value: { user_id: 'owner_1' } as any },
          React.createElement(CommandPalette, { open: true, onClose: () => {}, onNavigate: (r: string) => routes.push(r), actions: [{ id: 'new-project', label: 'New project', hint: 'Grouping + paths', route: '/projects' }] }))));
    });
    const doc = dom.window.document;
    const input = doc.querySelector('[data-debug-id="command-palette-input"]') as HTMLInputElement;
    const type = async (value: string) => {
      await React.act(async () => {
        const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!;
        setter.call(input, value);
        input.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
      });
    };
    const key = async (k: string, shiftKey = false) => {
      await React.act(async () => { input.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: k, shiftKey, bubbles: true })); });
    };
    const settle = async (ms = 700) => { await React.act(async () => { await new Promise((r) => setTimeout(r, ms)); }); };
    const options = () => Array.from(doc.querySelectorAll('[role="option"]')).map((el: any) => el.textContent.replace(/\s+/g, ' ').trim());
    const selectedTab = () => doc.querySelector('[role="tab"][aria-selected="true"]')?.getAttribute('data-debug-id');
    const text = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`)?.textContent || '';
    try {
      await run({ doc, type, key, settle, options, selectedTab, text, requests, routes });
    } finally {
      await React.act(async () => root.unmount());
    }
  } finally {
    dom.window.close();
    g.window = prev.window;
    g.document = prev.document;
    g.HTMLElement = prev.HTMLElement;
    g.localStorage = prev.localStorage;
    Object.defineProperty(globalThis, 'navigator', { value: prev.navigator, configurable: true });
    g.fetch = prev.fetch;
  }
}

test('rendered palette: a query fills commands, search and recall; Tab switches category', async () => {
  await withPalette(async (f) => {
    assert.equal(f.selectedTab(), 'command-palette-tab-all');
    await f.type('project');
    await f.settle();
    const search = f.requests.find((u: URL) => u.pathname === '/api/v1/search');
    assert.ok(search, 'Hub search ran');
    assert.equal(search.searchParams.get('q'), 'project');
    assert.equal(search.searchParams.get('types'), null, 'All searches every type');

    const all = f.options();
    assert.ok(all.some((o: string) => o.startsWith('Projects')), 'nav command listed');
    assert.ok(all.some((o: string) => o.startsWith('New project')), 'action listed');
    assert.ok(all.some((o: string) => o.includes('the project card should show the path') && o.includes('41 of 120')), 'message hit with position');
    assert.ok(all.length <= ALL_TAB_LIMITS.commands + ALL_TAB_LIMITS.search, 'All shows only the top of each source');
    assert.ok(!f.doc.querySelector('[data-debug-id="command-palette-recall-status"]'), 'All does not run recall');

    await f.key('Tab');
    assert.equal(f.selectedTab(), 'command-palette-tab-commands');
    const commands = f.options();
    assert.equal(commands.length, 2);
    assert.ok(commands[0].startsWith('Projects') && commands[1].startsWith('New project'));
    await f.key('Tab');
    assert.equal(f.selectedTab(), 'command-palette-tab-search');
    assert.ok(f.doc.querySelector('[data-debug-id="command-palette-search-type-message"]'), 'type chips listed');
    await React.act(async () => { (f.doc.querySelector('[data-debug-id="command-palette-search-type-memory"]') as any).click(); });
    await f.settle();
    assert.equal(f.requests.filter((u: URL) => u.pathname === '/api/v1/search').at(-1).searchParams.get('types'), 'memory', 'a chip narrows the request');
    assert.ok(f.doc.querySelector('[data-debug-id="command-palette-search-type-project"]'), 'other chips stay after picking one');
    await React.act(async () => { (f.doc.querySelector('[data-debug-id="command-palette-search-type-all"]') as any).click(); });
    await f.settle();
    await f.key('Tab', true);
    await f.key('Tab', true);
    await f.key('Tab', true);
    assert.equal(f.selectedTab(), 'command-palette-tab-recall');
    assert.ok(f.doc.querySelector('[data-debug-id="command-palette-recall-scope-message"]'), 'recall scope chips listed');
    await f.settle();
    assert.match(f.text('command-palette-recall-status'), /vault is locked/i, 'the Recall tab runs recall and says why it could not');

    // Open the message hit from the Search tab.
    await f.key('Tab');
    await f.key('Tab');
    await f.key('Tab');
    assert.equal(f.selectedTab(), 'command-palette-tab-search');
    await f.key('Enter');
    assert.deepEqual(f.routes, ['/conversations/inst_1?msg=msg_1']);
  });
});

test('recall type-ahead: debounced, superseded runs aborted, answers cached', async () => {
  assert.ok(RECALL_MIN_CHARS >= 3, 'recall waits for a few characters');
  let clock = 0;
  const timers: { at: number; fn: () => void; live: boolean }[] = [];
  const advance = async (ms: number) => {
    clock += ms;
    for (const t of timers) if (t.live && t.at <= clock) { t.live = false; t.fn(); }
    await new Promise((r) => setImmediate(r));
  };
  const runs: string[] = [];
  const aborted: string[] = [];
  const resolvers = new Map<string, { ok: (v: string) => void; fail: (e: unknown) => void }>();
  const scheduler = createRecallScheduler<string>({
    run: (key, signal) => {
      runs.push(key);
      signal.addEventListener('abort', () => aborted.push(key));
      return new Promise((ok, fail) => resolvers.set(key, { ok, fail }));
    },
    debounceMs: 500,
    ttlMs: 60_000,
    now: () => clock,
    setTimer: (fn, ms) => { const t = { at: clock + ms, fn, live: true }; timers.push(t); return t; },
    clearTimer: (t: any) => { t.live = false; },
  });
  const delivered: string[] = [];
  const ask = (key: string) => scheduler.request(key, (k, o) => delivered.push(`${k}=${o.ok ? o.value : 'error:' + o.error}`));

  // Typing quickly fires nothing until a pause, then only the last query.
  for (const key of ['dea', 'dead', 'dead ', 'dead e', 'dead end']) { ask(key); await advance(100); }
  assert.deepEqual(runs, []);
  await advance(500);
  assert.deepEqual(runs, ['dead end']);

  // A new query is due: the running one is aborted first, so only one runs.
  ask('dead ends'); await advance(200);
  assert.deepEqual(aborted, [], 'not aborted while the user is still typing');
  await advance(300);
  assert.deepEqual(runs, ['dead end', 'dead ends']);
  assert.deepEqual(aborted, ['dead end']);
  assert.equal(scheduler.inFlight, 'dead ends');
  resolvers.get('dead end')!.ok('stale');
  await advance(0);
  assert.deepEqual(delivered, [], 'an aborted answer is neither shown nor cached');
  resolvers.get('dead ends')!.ok('A');
  await advance(0);
  assert.deepEqual(delivered, ['dead ends=A']);

  // Asking again for the running key keeps it; a cached key costs nothing.
  ask('dead ends in auth'); await advance(500);
  ask('dead ends in auth');
  assert.equal(runs.filter((k) => k === 'dead ends in auth').length, 1);
  assert.equal(ask('dead ends'), 'A', 'backspacing reuses the cached answer');
  assert.deepEqual(aborted, ['dead end', 'dead ends in auth'], 'the cache hit drops the running recall');

  // Leaving the Recall tab ('' key) aborts at once; so does closing the palette.
  ask('memory paths'); await advance(500);
  ask('');
  assert.equal(aborted.at(-1), 'memory paths');
  ask('closing'); await advance(500);
  scheduler.cancel();
  assert.equal(aborted.at(-1), 'closing');
  ask('pending'); scheduler.cancel(); await advance(1000);
  assert.ok(!runs.includes('pending'), 'a debounced query dropped on close never runs');

  // Errors are delivered but not cached; the cache expires after the TTL.
  ask('flaky'); await advance(500);
  resolvers.get('flaky')!.fail({ code: 'deadline_exceeded' });
  await advance(0);
  assert.equal(delivered.at(-1), 'flaky=error:deadline_exceeded');
  ask('flaky'); await advance(500);
  assert.equal(runs.filter((k) => k === 'flaky').length, 2, 'an error is retried');
  await advance(61_000);
  assert.equal(ask('dead ends'), undefined, 'expired');
});
