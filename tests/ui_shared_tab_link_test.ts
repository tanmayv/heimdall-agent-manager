// Shared-tab links (#/streams/<session_id>): an agent's session opens the
// agent's conversation with the session in a Browser tab; a person's own
// session opens in the current workspace's side panel. Also the
// frame assembler and input pacing the Browser tab uses.
import './helpers/vaultEndpointHarness.ts';
import assert from 'node:assert/strict';
import test from 'node:test';
import React from 'react';
import { createFramePieceAssembler } from '../src/ui/components/browser/browserFrames.ts';
import { BROWSER_WIRE_KIND_FRAME } from '../src/ui/components/browser/browserProtocol.ts';
import { createStreamInputPacer, isContinuousInput, type StreamInputEvent } from '../src/ui/components/streams/streamInput.ts';
import { resolveShellRoute } from '../src/ui/components/shell/shellRouting.ts';

const id = '0123456789abcdef0123456789abcdef';
const encoder = new TextEncoder();

function piece(seq: bigint, index: number, count: number, payload: string, sessionId = id, kind = BROWSER_WIRE_KIND_FRAME) {
  const data = encoder.encode(payload);
  const wire = new ArrayBuffer(59 + data.length);
  const bytes = new Uint8Array(wire);
  const header = new DataView(wire);
  bytes.set([kind, 0, 0, 32]);
  bytes.set(encoder.encode(sessionId), 4);
  header.setBigUint64(36, seq);
  header.setUint16(44, index);
  header.setUint16(46, count);
  bytes[48] = 10;
  bytes.set(encoder.encode('image/jpeg'), 49);
  bytes.set(data, 59);
  return wire;
}

test('reassembles complete matching pieces and never displays an older frame', async () => {
  const assemble = createFramePieceAssembler(id);
  const push = (wire: ArrayBuffer) => assemble(wire)?.frame;
  const high = (1n << 60n) + 1n;
  assert.equal(push(piece(high, 0, 2, 'a')), undefined);
  assert.equal(push(piece(high, 1, 2, 'wrong', '0'.repeat(32))), undefined);
  assert.equal(push(piece(high, 1, 2, 'old wire kind', id, 4)), undefined, 'only browser frame pieces');
  const complete = push(piece(high, 1, 2, 'b'));
  assert.equal(complete?.type, 'image/jpeg');
  assert.equal(await complete?.text(), 'ab');
  assert.equal(push(piece(high - 1n, 0, 1, 'older')), undefined);
  assert.equal(await push(piece(high + 1n, 0, 1, 'new'))?.text(), 'new');
});

test('discards a partial frame with missing or out-of-order pieces', async () => {
  const assemble = createFramePieceAssembler(id);
  const push = (wire: ArrayBuffer) => assemble(wire)?.frame;
  assert.equal(push(piece(1n, 1, 3, 'middle first')), undefined);
  assert.equal(push(piece(1n, 0, 3, 'a')), undefined);
  assert.equal(push(piece(1n, 2, 3, 'c')), undefined);
  assert.equal(push(piece(1n, 1, 3, 'b')), undefined);
  assert.equal(push(piece(2n, 0, 2, 'unfinished')), undefined);
  assert.equal(await push(piece(3n, 0, 1, 'replacement'))?.text(), 'replacement');
  assert.equal(push(piece(2n, 1, 2, 'late tail')), undefined);
});

test('secure forms of a shared tab come from its browser session', async () => {
  const { browserSecureFormsPath } = await import('../src/ui/components/browser/browserApi.ts');
  assert.equal(browserSecureFormsPath(id), `/api/v1/browser/sessions/${id}/secure-forms`);
});

test('shell routing preserves shared-tab deep links', () => {
  assert.equal(resolveShellRoute('/streams/' + id, ''), '/streams/' + id);
});

test('a shared tab leads to the sharing agent; a person\'s own session leads to the given side panel', async () => {
  const { sharedTabTarget } = await import('../src/ui/components/browser/SharedTabLink.tsx');
  const session = { sessionId: id, bridgeId: 'brg_1', instance: 'inst_a', url: 'https://docs.test/a', title: '',
    loading: false, canGoBack: false, canGoForward: false, control: 'none', viewers: 0 };
  assert.deepEqual(sharedTabTarget(session), {
    hash: '#/conversations/inst_a',
    treeId: { kind: 'agent', agentInstanceId: 'inst_a' },
    content: { type: 'browser', sessionId: id, bridgeId: 'brg_1' },
    title: 'docs.test',
  });
  // A person's own session opens in the given side panel, or nowhere.
  assert.equal(sharedTabTarget({ ...session, instance: '' }), undefined);
  const place = { hash: '#/conversations/inst_b', treeId: { kind: 'agent' as const, agentInstanceId: 'inst_b' } };
  assert.deepEqual(sharedTabTarget({ ...session, instance: '' }, place), {
    ...place, content: { type: 'browser', sessionId: id, bridgeId: 'brg_1' }, title: 'docs.test',
  });
  assert.equal(sharedTabTarget(session, place)?.hash, '#/conversations/inst_a', 'an agent session ignores the place');
});

test('a person\'s session opens in the current workspace, else where its tab is stored, else nowhere', async () => {
  const { configureStore } = await import('@reduxjs/toolkit');
  const { default: auxPanes } = await import('../src/ui/store/auxPanesSlice.ts');
  const { default: workspaceLayout, setLayoutFromUrl } = await import('../src/ui/store/workspaceLayoutSlice.ts');
  const { personTabPlace } = await import('../src/ui/components/browser/SharedTabLink.tsx');
  const store = configureStore({ reducer: { auxPanes, workspaceLayout } });
  const stored = { isOpen: false, agentPanes: {
    inst_files: { tabs: [{ id: 'files', content: { type: 'files' } }] },
    'chain:ch_1': { tabs: [{ id: `browser__${id}`, content: { type: 'browser', sessionId: id, bridgeId: 'brg_1' } }] },
  } } as any;
  assert.equal(personTabPlace(store.getState(), null, id), undefined, 'no workspace, nothing stored');
  assert.deepEqual(personTabPlace(store.getState(), stored, id), { treeId: { kind: 'chain', chainId: 'ch_1' }, hash: '#/conversations/chain:ch_1' });
  assert.equal(personTabPlace(store.getState(), stored, 'f'.repeat(32)), undefined, 'only a strip holding this tab');
  store.dispatch(setLayoutFromUrl({ ids: ['inst_b', 'inst_c'], focusedId: 'inst_c' }));
  assert.deepEqual(personTabPlace(store.getState(), stored, id), {
    treeId: { kind: 'agent', agentInstanceId: 'inst_c' }, hash: '#/conversations/inst_b+inst_c?focused=inst_c',
  }, 'the open workspace wins and keeps its split');
});

// ---- The link page ------------------------------------------------------------

async function withDom<T>(fn: (dom: any) => Promise<T>): Promise<T> {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!DOCTYPE html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/#/streams/' + id });
  const keys = ['window', 'document', 'HTMLElement', 'fetch', 'localStorage'] as const;
  const prev = Object.fromEntries(keys.map((key) => [key, (globalThis as any)[key]]));
  const prevNavigator = (globalThis as any).navigator;
  (globalThis as any).window = dom.window;
  (globalThis as any).document = dom.window.document;
  (globalThis as any).HTMLElement = dom.window.HTMLElement;
  (globalThis as any).localStorage = dom.window.localStorage;
  Object.defineProperty(globalThis, 'navigator', { value: dom.window.navigator, configurable: true });
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  try {
    return await fn(dom);
  } finally {
    dom.window.close();
    for (const key of keys) (globalThis as any)[key] = prev[key];
    Object.defineProperty(globalThis, 'navigator', { value: prevNavigator, configurable: true });
  }
}

const json = (data: unknown, status = 200) => new Response(JSON.stringify(status < 400 ? { data } : { error: data }), {
  status, headers: { 'Content-Type': 'application/json' },
});

const settle = () => React.act(async () => { for (let i = 0; i < 5; i++) await new Promise<void>((resolve) => setImmediate(resolve)); });

async function renderLink(dom: any, sessionId: string, workspaceIds: string[] = []) {
  const { createRoot } = await import('react-dom/client');
  const { Provider } = await import('react-redux');
  const { configureStore } = await import('@reduxjs/toolkit');
  const { default: auxPanes } = await import('../src/ui/store/auxPanesSlice.ts');
  const { default: workspaceLayout, setLayoutFromUrl } = await import('../src/ui/store/workspaceLayoutSlice.ts');
  const { default: SharedTabLinkPage } = await import('../src/ui/components/browser/SharedTabLink.tsx');
  const store = configureStore({ reducer: { auxPanes, workspaceLayout } });
  // The workspace the person had open before following the link.
  if (workspaceIds.length > 0) store.dispatch(setLayoutFromUrl({ ids: workspaceIds }));
  const root = createRoot(dom.window.document.getElementById('root')!);
  await React.act(async () => root.render(React.createElement(Provider, { store }, React.createElement(SharedTabLinkPage, { sessionId }))));
  await settle();
  const q = (debugId: string) => dom.window.document.querySelector(`[data-debug-id="${debugId}"]`) as any;
  return { store, root, q };
}

test('a share link opens the agent conversation with the session in a Browser tab, keeping stored tabs', async () => {
  await withDom(async (dom) => {
    const { AUX_PANES_STORAGE_KEY } = await import('../src/ui/utils/clientPersistence.ts');
    // Another agent's strip, stored by an earlier visit, must survive.
    dom.window.localStorage.setItem(AUX_PANES_STORAGE_KEY, JSON.stringify({
      agentPanes: { inst_other: { tabs: [{ id: 'files', content: { type: 'files' } }], activeTabId: 'files' } }, isOpen: false,
    }));
    const requests: string[] = [];
    (globalThis as any).fetch = async (input: string) => {
      const url = new URL(String(input), 'http://localhost');
      requests.push(url.pathname);
      if (url.pathname === `/api/v1/browser/sessions/${id}`) {
        return json({ session_id: id, bridge_id: 'brg_1', instance: 'inst_a', url: 'https://docs.test/', title: 'Docs',
          loading: false, can_go_back: false, can_go_forward: false, control: 'none', viewers: 1 });
      }
      throw new Error(`unexpected fetch ${url.pathname}`);
    };
    const { selectAuxPane, selectAuxOpen } = await import('../src/ui/store/auxPanesSlice.ts');
    const { store, root } = await renderLink(dom, id);
    try {
      assert.deepEqual(requests, [`/api/v1/browser/sessions/${id}`]);
      assert.equal(dom.window.location.hash, '#/conversations/inst_a');
      const pane = selectAuxPane(store.getState(), { kind: 'agent', agentInstanceId: 'inst_a' });
      assert.equal(pane?.activeTabId, `browser__${id}`);
      assert.deepEqual(pane?.tabs.find((tab: any) => tab.id === `browser__${id}`)?.content, { type: 'browser', sessionId: id, bridgeId: 'brg_1' });
      assert.equal(selectAuxOpen(store.getState()), true);
      const stored = JSON.parse(dom.window.localStorage.getItem(AUX_PANES_STORAGE_KEY)!);
      assert.equal(stored.agentPanes.inst_a.activeTabId, `browser__${id}`, 'the workspace hydrates the new tab from storage');
      assert.ok(stored.agentPanes.inst_other, 'other strips are kept');
      assert.equal(stored.isOpen, true);
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

const personSession = { session_id: id, bridge_id: 'brg_1', instance: '', url: 'https://docs.test/', title: 'Docs',
  loading: false, can_go_back: false, can_go_forward: false, control: 'none', viewers: 1 };

test('a link to a person\'s own tab opens it in the current workspace\'s side panel', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async () => json(personSession);
    const { selectAuxPane } = await import('../src/ui/store/auxPanesSlice.ts');
    const { AUX_PANES_STORAGE_KEY } = await import('../src/ui/utils/clientPersistence.ts');
    const { store, root } = await renderLink(dom, id, ['inst_b']);
    try {
      assert.equal(dom.window.location.hash, '#/conversations/inst_b');
      const pane = selectAuxPane(store.getState(), { kind: 'agent', agentInstanceId: 'inst_b' });
      assert.equal(pane?.activeTabId, `browser__${id}`);
      assert.deepEqual(pane?.tabs.find((tab: any) => tab.id === `browser__${id}`)?.content, { type: 'browser', sessionId: id, bridgeId: 'brg_1' });
      const stored = JSON.parse(dom.window.localStorage.getItem(AUX_PANES_STORAGE_KEY)!);
      assert.equal(stored.agentPanes.inst_b.activeTabId, `browser__${id}`);
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

test('a link to a person\'s tab with no conversation open asks for one', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async () => json(personSession);
    const view = await renderLink(dom, id);
    try {
      assert.equal(dom.window.location.hash, '#/streams/' + id, 'stays on the link');
      assert.match(view.q('shared-tab-link').textContent, /Open a conversation first/);
      assert.doesNotMatch(view.q('shared-tab-link').textContent, /no longer open/);
      assert.ok(view.q('shared-tab-home'));
    } finally {
      await React.act(async () => view.root.unmount());
    }
  });
});

test('a link to an ended, foreign or malformed session explains itself and offers Home', async () => {
  await withDom(async (dom) => {
    let calls = 0;
    (globalThis as any).fetch = async () => {
      calls++;
      return json({ code: 'not_found', message: 'not_found: browser session not found' }, 404);
    };
    let view = await renderLink(dom, id);
    try {
      assert.match(view.q('shared-tab-link').textContent, /no longer open/);
      assert.equal(view.q('shared-tab-retry'), null);
      await React.act(async () => view.q('shared-tab-home').click());
      assert.equal(dom.window.location.hash, '#/home');
    } finally {
      await React.act(async () => view.root.unmount());
    }
    view = await renderLink(dom, 'not-a-session');
    try {
      assert.match(view.q('shared-tab-link').textContent, /no longer open/);
      assert.equal(calls, 1, 'a malformed ID is not looked up');
    } finally {
      await React.act(async () => view.root.unmount());
    }
    // Ended or foreign reads the same with a workspace open, so a link to a
    // person's tab reveals nothing either.
    for (const status of [404, 403]) {
      (globalThis as any).fetch = async () => json({ code: status === 404 ? 'not_found' : 'forbidden', message: 'x' }, status);
      dom.window.location.hash = '#/streams/' + id;
      view = await renderLink(dom, id, ['inst_b']);
      try {
        assert.match(view.q('shared-tab-link').textContent, /no longer open/, `HTTP ${status}`);
        assert.equal(dom.window.location.hash, '#/streams/' + id);
      } finally {
        await React.act(async () => view.root.unmount());
      }
    }
  });
});

test('a failed lookup can be retried', async () => {
  await withDom(async (dom) => {
    let calls = 0;
    (globalThis as any).fetch = async () => {
      calls++;
      return calls === 1
        ? json({ code: 'internal', message: 'boom' }, 500)
        : json({ session_id: id, bridge_id: 'brg_1', instance: 'inst_a', url: '', title: 'T', loading: false,
          can_go_back: false, can_go_forward: false, control: 'none', viewers: 0 });
    };
    const view = await renderLink(dom, id);
    try {
      assert.match(view.q('shared-tab-link').textContent, /Could not open/);
      await React.act(async () => view.q('shared-tab-retry').click());
      await settle();
      assert.equal(calls, 2);
      assert.equal(dom.window.location.hash, '#/conversations/inst_a');
    } finally {
      await React.act(async () => view.root.unmount());
    }
  });
});

test('120 Hz hover and wheel traffic leave room for clicks and keys in Hub rolling admission', () => {
  let now = 0;
  const timers = new Map<ReturnType<typeof setTimeout>, { fire: () => void; at: number }>();
  let timerId = 0;
  const buckets = new Map<number, number>();
  const accepted: StreamInputEvent[] = [];
  const pacer = createStreamInputPacer(batch => {
    const index = Math.floor(now / 100);
    const live = [...buckets].filter(([bucket]) => index - bucket < 11);
    const total = live.reduce((count, [, value]) => count + value, 0);
    assert.ok(total + batch.length <= 60, 'Hub would reject the entire batch');
    buckets.set(index, (buckets.get(index) ?? 0) + batch.length);
    accepted.push(...batch);
  }, () => now, (fire, delay) => {
    const id = ++timerId as unknown as ReturnType<typeof setTimeout>;
    timers.set(id, { fire, at: now + delay });
    return id;
  }, id => { timers.delete(id); });
  function advance(until: number) {
    for (;;) {
      const next = [...timers].sort((a, b) => a[1].at - b[1].at)[0];
      if (!next || next[1].at > until) break;
      const [id, { fire, at }] = next;
      timers.delete(id);
      now = at;
      fire();
    }
    now = until;
  }
  const move = (x: number, buttons: number): StreamInputEvent =>
    ({ kind: 'pointer', action: 'move', x, y: 0.5, button: -1, buttons });
  const down: StreamInputEvent = { kind: 'pointer', action: 'down', x: 0.5, y: 0.5, button: 0, buttons: 1 };
  const up: StreamInputEvent = { ...down, action: 'up', buttons: 0 };
  const key: StreamInputEvent = { kind: 'key', action: 'down', key: 'a', code: 'KeyA', modifiers: 0 };
  for (let i = 0; i < 300; i++) {
    advance(i * 1000 / 120);
    if (i < 150) pacer.push(move(i / 300, 0));
    else pacer.push({ kind: 'wheel', x: 0.5, y: 0.5, dx: 0, dy: 1 });
    if (i === 125 || i === 275) {
      pacer.push(down);
      pacer.push(move(0.75, 1));
      pacer.push(up);
      pacer.push(key);
      pacer.push({ ...key, action: 'up' });
    }
  }
  advance(2600);
  const discrete = accepted.filter(event => !isContinuousInput(event));
  assert.deepEqual(discrete, [down, up, key, { ...key, action: 'up' }, down, up, key, { ...key, action: 'up' }]);
  assert.equal(accepted.filter(e => e.kind === 'wheel').reduce((sum, e) => sum + e.dy, 0), 150);
  assert.ok(accepted.filter(isContinuousInput).length < 60, 'continuous traffic is paced');
  const firstDown = accepted.indexOf(down);
  assert.deepEqual(accepted.slice(firstDown, firstDown + 3), [down, move(0.75, 1), up]);
});
