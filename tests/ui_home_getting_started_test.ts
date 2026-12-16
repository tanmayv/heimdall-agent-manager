// Overview first run (FTF W01/W02): the Getting-started checklist, its live step
// state and visibility rule, the de-emphasised "New conversation" header action and
// the toned-down empty Activity stats. Existing users with a bridge see none of it.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_home_getting_started_test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import { gettingStartedSteps, gettingStartedStorageKey, shouldShowGettingStarted } from '../src/ui/components/home/GettingStarted.tsx';
import { summarizeActivity } from '../src/ui/components/home/widgetData.ts';

const RIVER = { bridge_id: 'b_river', label: 'riverwood', status: 'online', runtime_connected: true };
const REVOKED = { bridge_id: 'b_old', label: 'oldbox', status: 'revoked', runtime_connected: false };

test('steps: each reflects real state and links to the right place', () => {
  const fresh = gettingStartedSteps({ hasRecoveryKey: false, bridges: [], conversationCount: 0 });
  assert.deepEqual(fresh.map((s) => [s.id, s.done]), [['recovery_key', false], ['bridge', false], ['conversation', false]]);
  assert.deepEqual(fresh.map((s) => s.href), ['#/settings/devices?recovery=create', '#/settings/bridges', '#/new?intent=agent']);
  assert.equal(fresh[1].extra?.href, 'https://www.ninjy.ai/download', 'desktop app offered on the bridge step');
  assert.deepEqual(gettingStartedSteps({ hasRecoveryKey: true, bridges: [REVOKED], conversationCount: 0 }).map((s) => s.done), [true, false, false], 'a revoked bridge does not count');
  assert.deepEqual(gettingStartedSteps({ hasRecoveryKey: true, bridges: [RIVER], conversationCount: 2 }).map((s) => s.done), [true, true, true]);
});

test('visibility: never while loading or dismissed; always with no usable bridge; otherwise only once started', () => {
  assert.equal(shouldShowGettingStarted({ bridgesLoaded: false, bridges: undefined, mark: '' }), false, 'no flash while the list loads');
  assert.equal(shouldShowGettingStarted({ bridgesLoaded: true, bridges: [], mark: '' }), true);
  assert.equal(shouldShowGettingStarted({ bridgesLoaded: true, bridges: [REVOKED], mark: '' }), true);
  assert.equal(shouldShowGettingStarted({ bridgesLoaded: true, bridges: [RIVER], mark: '' }), false, 'existing users with a bridge: unchanged');
  assert.equal(shouldShowGettingStarted({ bridgesLoaded: true, bridges: [RIVER], mark: 'active' }), true, 'stays after the first bridge connects');
  assert.equal(shouldShowGettingStarted({ bridgesLoaded: true, bridges: [], mark: 'dismissed' }), false);
  assert.equal(gettingStartedStorageKey('u1'), 'heimdall.home.getting-started.u1');
});

async function withDom(setup: { bridges: any[]; conversations?: any[]; hasRecoveryKey?: boolean; storage?: Record<string, string> },
  run: (ctx: { doc: Document; win: any; render: (el: React.ReactNode) => Promise<void>; setBridges: (rows: any[]) => Promise<void>; settle: () => Promise<void> }) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/' });
  const win = dom.window as any;
  win.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
  for (const [k, v] of Object.entries(setup.storage || {})) win.localStorage.setItem(k, v);
  const keys = ['window', 'document', 'HTMLElement', 'Node', 'KeyboardEvent', 'MouseEvent', 'localStorage'] as const;
  const saved = new Map(keys.map((key) => [key, (globalThis as any)[key]]));
  const savedFetch = globalThis.fetch;
  for (const key of keys) (globalThis as any)[key] = key === 'window' ? win : key === 'document' ? win.document : win[key];
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  let bridges = setup.bridges;
  globalThis.fetch = async (input: any) => {
    const path = new URL(String(input?.url ?? input), 'http://localhost').pathname;
    let data: any = {};
    if (path.endsWith('/bridges')) data = { bridges };
    else if (path.endsWith('/chats')) data = { conversations: setup.conversations || [] };
    const text = JSON.stringify({ data });
    return { ok: true, status: 200, headers: { get: () => 'application/json' }, json: async () => JSON.parse(text), text: async () => text } as any;
  };
  const { Provider } = await import('react-redux');
  const { createRoot } = await import('react-dom/client');
  const { act } = await import('react');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const store = await makeVaultStore(setup.hasRecoveryKey === undefined ? {} : { extraReducers: { deviceVault: (s: any = { hasRecoveryKey: setup.hasRecoveryKey }) => s } });
  const root = createRoot(win.document.getElementById('root'));
  const settle = async () => act(async () => { await new Promise((resolve) => setTimeout(resolve, 60)); });
  try {
    await run({
      doc: win.document, win, settle,
      render: async (el) => { await act(async () => root.render(React.createElement(Provider, { store }, el))); await settle(); },
      setBridges: async (rows) => { bridges = rows; await act(async () => { store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Bridges', id: 'LIST' }] as any)); }); await settle(); },
    });
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    dom.window.close();
    for (const key of keys) (globalThis as any)[key] = saved.get(key);
    globalThis.fetch = savedFetch;
  }
}

const q = (doc: Document, id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
const stepState = (doc: Document) => ['recovery_key', 'bridge', 'conversation'].map((id) => q(doc, `home-getting-started-step-${id}`)?.getAttribute('data-step-done'));

/** The live Overview wiring minus the widgets: checklist + header from the same hook. */
async function probe() {
  const { useGettingStarted, GettingStartedCard } = await import('../src/ui/components/home/GettingStarted.tsx');
  const { HomeHeader } = await import('../src/ui/components/home/HomePage.tsx');
  return function Probe() {
    const start = useGettingStarted('u1');
    return React.createElement(React.Fragment, null,
      React.createElement(HomeHeader, { editing: false, onEdit: () => {}, firstRun: start.firstRun }),
      start.show ? React.createElement(GettingStartedCard, { steps: start.steps, onDismiss: start.dismiss }) : null);
  };
}

test('fresh account: checklist shows 0 of 3, recovery key is next, "New conversation" is not primary', async () => {
  await withDom({ bridges: [] }, async ({ doc, win, render }) => {
    await render(React.createElement(await probe()));
    const card = q(doc, 'home-getting-started')!;
    assert.ok(card, 'checklist shown');
    assert.match(card.textContent!, /0 of 3 done/);
    assert.deepEqual(stepState(doc), ['false', 'false', 'false']);
    assert.equal(q(doc, 'home-getting-started-step-recovery_key')!.getAttribute('data-step-next'), 'true');
    assert.equal(q(doc, 'home-getting-started-recovery_key-action')!.getAttribute('href'), '#/settings/devices?recovery=create');
    assert.match(q(doc, 'home-getting-started-recovery_key-action')!.className, /bg-accent/, 'next step is the primary action');
    assert.equal(q(doc, 'home-getting-started-bridge-action')!.getAttribute('href'), '#/settings/bridges');
    assert.equal(q(doc, 'home-getting-started-bridge-extra')!.getAttribute('target'), '_blank');
    assert.doesNotMatch(q(doc, 'home-new-conversation')!.className, /bg-accent/, 'New conversation is not dominant without a bridge');
    assert.equal(win.localStorage.getItem('heimdall.home.getting-started.u1'), 'active', 'started mark stored');
  });
});

test('live completion: recovery key done, then the first bridge ticks step 2 and the checklist stays', async () => {
  await withDom({ bridges: [], hasRecoveryKey: true }, async ({ doc, render, setBridges }) => {
    await render(React.createElement(await probe()));
    assert.deepEqual(stepState(doc), ['true', 'false', 'false']);
    assert.equal(q(doc, 'home-getting-started-step-bridge')!.getAttribute('data-step-next'), 'true');
    assert.ok(!q(doc, 'home-getting-started-recovery_key-action'), 'done steps have no action');
    await setBridges([RIVER]);
    assert.deepEqual(stepState(doc), ['true', 'true', 'false']);
    assert.match(q(doc, 'home-getting-started')!.textContent!, /2 of 3 done/);
    assert.match(q(doc, 'home-getting-started-conversation-action')!.className, /bg-accent/);
    assert.match(q(doc, 'home-new-conversation')!.className, /bg-accent/, 'header action is primary again once a bridge exists');
  });
});

test('all done shows "You’re all set"; dismissing hides it for good', async () => {
  await withDom({ bridges: [RIVER], conversations: [{ conversation_id: 'c1', agent_instance_id: 'inst_1' }], hasRecoveryKey: true, storage: { 'heimdall.home.getting-started.u1': 'active' } }, async ({ doc, win, render }) => {
    await render(React.createElement(await probe()));
    assert.deepEqual(stepState(doc), ['true', 'true', 'true']);
    assert.match(q(doc, 'home-getting-started')!.textContent!, /You’re all set/);
    const { act } = await import('react');
    await act(async () => q(doc, 'home-getting-started-dismiss')!.click());
    assert.ok(!q(doc, 'home-getting-started'));
    assert.equal(win.localStorage.getItem('heimdall.home.getting-started.u1'), 'dismissed');
  });
});

test('existing user with a bridge: no checklist and the header is unchanged', async () => {
  await withDom({ bridges: [RIVER], hasRecoveryKey: true }, async ({ doc, win, render }) => {
    await render(React.createElement(await probe()));
    assert.ok(!q(doc, 'home-getting-started'));
    assert.match(q(doc, 'home-new-conversation')!.className, /bg-accent/);
    assert.equal(win.localStorage.getItem('heimdall.home.getting-started.u1'), null, 'no mark written');
  });
});

test('Activity: first run replaces the empty zero stats with one line; otherwise unchanged', async () => {
  const today = new Date();
  const date = `${today.getFullYear()}-${String(today.getMonth() + 1).padStart(2, '0')}-${String(today.getDate()).padStart(2, '0')}`;
  const days = [{ date, value: 0 }];
  const resource = { status: 'ready' as const, data: { metric: 'tasks_completed' as const, kind: 'counter' as const, days, levels: [0, 1, 2, 3, 4], summary: summarizeActivity(days, 'counter') } };
  const { ActivityWidget } = await import('../src/ui/components/home/ActivityWidget.tsx');
  const { HomeFirstRunContext } = await import('../src/ui/components/home/GettingStarted.tsx');
  await withDom({ bridges: [] }, async ({ doc, render }) => {
    await render(React.createElement(HomeFirstRunContext.Provider, { value: true }, React.createElement(ActivityWidget, { resource })));
    assert.ok(q(doc, 'home-activity-first-run'));
    assert.ok(!doc.querySelector('.home-activity-stats'), 'no zero stat tiles');
    await render(React.createElement(HomeFirstRunContext.Provider, { value: false }, React.createElement(ActivityWidget, { resource })));
    assert.ok(!q(doc, 'home-activity-first-run'));
    assert.ok(doc.querySelector('.home-activity-stats'), 'existing users keep the stats');
  });
});
