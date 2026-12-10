import { makeVaultStore, clearActiveKey, unlockVault, lockVaultFully } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';

const row = (id: string, extra: Record<string, unknown> = {}) => ({
  chain_id: id, title: `Chain ${id}`, status: 'active', updated_at: '2026-11-25T12:00:00Z',
  project_name: 'Project ' + id, coordinator_agent_instance_id: 'coord-' + id, coordinator_name: 'Coordinator ' + id,
  task_count: 3, completed_task_count: 1, task_counts_by_state: { done: 1, in_review: 1, in_progress: 1 }, ...extra,
});

async function withWidget(run: (h: any) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/' });
  const win = dom.window as any;
  win.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
  win.HTMLElement.prototype.scrollIntoView = () => {};
  const saved = new Map(['window', 'document', 'HTMLElement', 'Node', 'localStorage', 'IS_REACT_ACT_ENVIRONMENT', 'fetch'].map((key) => [key, (globalThis as any)[key]]));
  for (const key of ['window', 'document', 'HTMLElement', 'Node', 'localStorage']) (globalThis as any)[key] = key === 'window' ? win : win[key];
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  const { Provider } = await import('react-redux');
  const { createRoot } = await import('react-dom/client');
  const { act } = await import('react');
  const { TaskChainsWidget } = await import('../src/ui/components/home/TaskChainsWidget.tsx');
  const { tasksApi } = await import('../src/ui/api/endpoints/tasks.ts');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const ws = await import('../src/ui/api/wsInvalidation.ts');
  await clearActiveKey();
  const store = await makeVaultStore({ extraMiddleware: [ws.paneDeferralResetMiddleware] });
  const root = createRoot(win.document.getElementById('root'));
  const state = { rows: [row('a')], listStatus: 200 };
  const requests: { path: string; credentials: string }[] = [];
  globalThis.fetch = async (input: any, init: any = {}) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    requests.push({ path: url.pathname + url.search, credentials: init.credentials });
    const status = url.pathname === '/api/v1/task-chains' ? state.listStatus : 404;
    const body = status < 400 ? { data: state.rows } : { error: { message: 'Unavailable' } };
    return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
  };
  const get = (id: string) => win.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement;
  const text = () => get('home-widget-chains').textContent || '';
  const settle = async (complete: () => boolean = () => true) => {
    // List completion mounts card queries in the next React commit. Wait for
    // those actual query/render states, rather than one timed act boundary.
    let stable = 0;
    for (let i = 0; i < 200; i++) {
      await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
      const pending = Object.entries(hStoreQueries()).some(([key, value]: any) => /^(fetchHomeTaskChains)\(/.test(key) && value?.status === 'pending');
      const loading = !get('home-widget-chains') || /Loading task chains/.test(text());
      stable = !pending && !loading && complete() ? stable + 1 : 0;
      if (stable >= 2) return;
    }
    assert.fail('Widget queries did not settle: ' + text());
  };
  const hStoreQueries = () => store.getState()[heimdallApi.reducerPath]?.queries || {};
  const render = async () => { await act(async () => root.render(React.createElement(Provider, { store }, React.createElement(TaskChainsWidget)))); await settle(); };
  const click = async (id: string) => { assert.ok(get(id), id); await act(async () => get(id).click()); await settle(); };
  const invalidate = async () => { await act(async () => store.dispatch(heimdallApi.util.invalidateTags([{ type: 'ChainList', id: 'ALL' }]))); await settle(); };
  const event = async (payload: any) => { await act(async () => ws.handleUserWsEvent(store.dispatch, payload)); };
  try {
    await run({ state, store, requests, render, settle, get, text, click, invalidate, event, ws, tasksApi, heimdallApi, act, win });
  } finally {
    ws.resetQueuedInvalidations();
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    await clearActiveKey();
    win.close();
    for (const [key, value] of saved) (globalThis as any)[key] = value;
  }
}

test('Live widget: Home paginates one cookie-auth count snapshot with no per-card requests', async () => {
  await withWidget(async (h) => {
    h.state.rows = ['g', 'f', 'e', 'd', 'c', 'b', 'a'].map((id) => row(id));
    h.state.rows.push(row('archived', { status: 'archived' }));
    h.state.rows.find((r: any) => r.chain_id === 'a').task_count = 0;
    h.state.rows.find((r: any) => r.chain_id === 'a').task_counts_by_state = { done: 0, in_review: 0, in_progress: 0 };
    await h.render();
    assert.match(h.text(), /7 active/);
    assert.deepEqual([...h.win.document.querySelectorAll('.home-chain-title')].map((el: any) => el.textContent), ['Chain a', 'Chain b', 'Chain c']);
    assert.match(h.text(), /0 of 0 tickets done/);
    assert.match(h.text(), /Coordinator b/);
    assert.match(h.text(), /1 of 3 tickets done/);
    await h.click('home-chains-next'); await h.click('home-chains-next');
    assert.match(h.text(), /7 of 7/);
    assert.deepEqual(h.requests, [{ path: '/api/v1/task-chains?flat=1&delivery_rollup=1', credentials: 'include' }]);
    h.state.rows = [row('b'), row('a')]; await h.invalidate();
    assert.match(h.text(), /2 active/); assert.equal(h.get('home-chains-next'), null);
    assert.equal(h.win.document.querySelectorAll('.home-chain-card').length, 2);
    h.state.rows = []; await h.invalidate(); assert.match(h.text(), /No active task chains/);
  });
});

test('Live widget: list failure is retryable and a chain with no coordinator links to tickets', async () => {
  await withWidget(async (h) => {
    h.state.rows = {} as any; await h.render();
    assert.match(h.text(), /Unable to load task chains/); assert.equal(h.win.document.querySelectorAll('article').length, 0);
    h.state.rows = [row('a', { coordinator_agent_instance_id: '', coordinator_name: '' })];
    h.state.listStatus = 503; await h.click('home-task-chains-retry');
    assert.match(h.text(), /Unable to load task chains/);
    h.state.listStatus = 200; await h.click('home-task-chains-retry');
    assert.equal(h.get('home-chain-open-a').getAttribute('href'), '#/chains/a');
    assert.match(h.text(), /1 of 3 tickets done/);
  });
});

test('Live widget: chain-addressed links keep their destination on coordinator replacement', async () => {
  await withWidget(async (h) => {
    await h.render();
    const href = '#/conversations/chain:a';
    assert.equal(h.get('home-chain-open-a').getAttribute('href'), href);
    const modified = new h.win.MouseEvent('click', { bubbles: true, cancelable: true, ctrlKey: true });
    h.get('home-chain-open-a').dispatchEvent(modified); assert.equal(modified.defaultPrevented, false);
    h.state.rows = [row('a', { coordinator_agent_instance_id: 'replacement', coordinator_name: 'Replacement' })];
    await h.event({ type: 'resource_changed', resource: 'task_chain', resource_id: 'a', change: 'coordinator_changed' });
    await h.act(async () => h.ws.flushQueuedInvalidations()); await h.settle();
    assert.match(h.text(), /Replacement/); assert.equal(h.get('home-chain-open-a').getAttribute('href'), href);
    assert.deepEqual(h.requests.map((r: any) => r.path), ['/api/v1/task-chains?flat=1&delivery_rollup=1', '/api/v1/task-chains?flat=1&delivery_rollup=1']);
  });
});

test('Live widget: task WS bursts refresh rollups without opening tasks', async () => {
  await withWidget(async (h) => {
    await h.render();
    h.state.rows = [row('a', { task_counts_by_state: { done: 2, in_review: 1 }, user_validation_count: 1 })];
    await h.event({ type: 'task_event', chain_id: 'a', task_id: 'a-1', task: { task_id: 'a-1', chain_id: 'a', state: 'done' } });
    for (let i = 0; i < 10; i++) await h.event({ type: 'resource_changed', resource: 'task', resource_id: 'a-2', change: 'updated', summary: { chain_id: 'a' } });
    await h.act(async () => h.ws.flushQueuedInvalidations()); await h.settle();
    assert.match(h.text(), /2 of 3 tickets done/);
    assert.match(h.text(), /Needs review/);
    assert.deepEqual(h.requests.map((r: any) => r.path), ['/api/v1/task-chains?flat=1&delivery_rollup=1', '/api/v1/task-chains?flat=1&delivery_rollup=1']);
  });
});

test('Live widget: vault-safe labels and account cache reset never expose old-owner rows', async () => {
  await withWidget(async (h) => {
    const { keyringFromHex } = await import('./helpers/vaultTestKeyring.ts');
    const { encryptVaultText } = await import('../src/ui/utils/vaultContent.ts');
    const hex = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
    const key = await keyringFromHex(hex);
    h.state.rows = [row('a', { title: await encryptVaultText('Private chain', key), project_name: await encryptVaultText('Private project', key), coordinator_name: await encryptVaultText('Private coordinator', key) })];
    await h.render(); assert.doesNotMatch(h.text(), /vault:v|Private/);
    await h.act(async () => { await unlockVault(h.store, hex); h.store.dispatch(h.heimdallApi.util.resetApiState()); }); await h.settle();
    assert.match(h.text(), /Private chain/); assert.match(h.text(), /Private project/); assert.match(h.text(), /Private coordinator/);
    h.state.rows = [row('new-owner')];
    await h.act(async () => { await lockVaultFully(h.store); });
    assert.doesNotMatch(h.text(), /Private/);
    await h.settle(); assert.match(h.text(), /Chain new-owner/); assert.doesNotMatch(h.text(), /Private|vault:v/);
  });
});

test('Home chain cards label delivery counts from the same snapshot without probing chains', async () => {
  await withWidget(async (h) => {
    h.state.rows = [
      row('a', { delivery_counts: [{ state: 'attention', tasks: 1 }, { state: 'in_pr', tasks: 2 }, { state: 'landed', tasks: 1 }] }),
      row('b', { delivery_counts: [{ state: 'landed', tasks: 3 }, { state: 'no_changes', tasks: 1 }] }),
      row('c'),
    ];
    await h.render();
    const widget = h.get('home-widget-chains');
    assert.equal(h.get('home-chain-delivery-a')?.textContent, '1 needs attention · 2 in PR · 1 of 4 landed');
    assert.equal(h.get('home-chain-delivery-b')?.textContent, 'All 3 landed');
    assert.equal(h.get('home-chain-delivery-c'), null, 'no repo tasks, no line');
    assert.equal(widget.querySelector('input[type=checkbox]'), null, 'no pending-work filter on Home');
    assert.equal(h.requests.length, 1);
  });
});
