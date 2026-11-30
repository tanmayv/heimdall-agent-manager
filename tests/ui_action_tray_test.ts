// Chat-pane action tray: the cards it renders and their in-place actions.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_action_tray_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';

function taskItem(id: string, details: any = {}, extra: any = {}): any {
  return {
    card_id: `crd_${id}`, kind: 'task', provider: 'task_validation', reason: '', urgency: 'warn', status: 'pending',
    snoozed: false, snooze_until: '', attention_since: '2026-10-20T06:00:00Z', title: `Task ${id}`, rationale: '',
    primary_op: null, operations: [],
    details: { priority: 'p2', status: 'in_review', bridge_id: '', assignee_name: 'worker #2', excerpt: null, attention: 'review', ...details },
    action_refs: { chain_id: 'chain_a', task_id: `task_${id}` },
    context: { chain_title: 'Chain A', agent_name: 'worker #2', project_name: '' },
    ...extra,
  };
}

test('review tray shows no verification surface, even for legacy verify records', async () => {
  const React = await import('react');
  const { Provider } = await import('react-redux');
  const { renderToStaticMarkup } = await import('react-dom/server');
  const { makeVaultStore } = await import('./helpers/vaultEndpointHarness.ts');
  const { tasksApi } = await import('../src/ui/api/endpoints/tasks.ts');
  const { ActionTray } = await import('../src/ui/components/attention/ActionTray.tsx');
  const { createHiddenCards } = await import('../src/ui/services/attention/hiddenCards.ts');
  const store = await makeVaultStore();
  const item = taskItem('legacy', { skip_verify_reason: 'Runner unavailable.' }, {
    type: 'approve', headline: 'Review the endpoint', gist: ['Implemented the endpoint.'],
  });
  const args = { chainId: 'chain_a', taskId: 'task_legacy', attemptNo: 1 };
  await store.dispatch(tasksApi.util.upsertQueryData('fetchTaskFacet', { ...args, kind: 'verify' }, { facet: { exit_code: 0, command: 'npm test' } }));
  const html = renderToStaticMarkup(React.createElement(Provider, { store, children: React.createElement(ActionTray, {
    items: [item], hiddenCards: createHiddenCards(), mobile: true, onCollapse: () => {},
  }) }));
  assert.match(html, /Implemented the endpoint\./);
  assert.doesNotMatch(html, /verif/i);
  assert.doesNotMatch(html, /npm test/);
  store.dispatch(tasksApi.util.resetApiState());
});

test('chat tray Start agent stays visible with an inline failure and retry', async () => {
  const React = await import('react');
  const { act } = React;
  const { JSDOM } = await import('jsdom');
  const { createRoot } = await import('react-dom/client');
  const { Provider } = await import('react-redux');
  const { makeVaultStore } = await import('./helpers/vaultEndpointHarness.ts');
  const { ActionTray } = await import('../src/ui/components/attention/ActionTray.tsx');
  const { createHiddenCards } = await import('../src/ui/services/attention/hiddenCards.ts');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/', pretendToBeVisual: true });
  const saved: any = {};
  for (const key of ['window', 'document', 'HTMLElement', 'Node', 'IS_REACT_ACT_ENVIRONMENT']) saved[key] = (globalThis as any)[key];
  Object.assign(globalThis, { window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true });
  const previousFetch = globalThis.fetch;
  let requests = 0;
  globalThis.fetch = (async () => {
    requests += 1;
    return requests === 1
      ? { ok: false, status: 409, text: async () => JSON.stringify({ error: { message: 'Launch refused: bridge offline' } }) }
      : { ok: true, text: async () => '' };
  }) as any;
  const store = await makeVaultStore();
  const root = createRoot(dom.window.document.getElementById('root')!);
  const item = taskItem('start', { attention: 'blocked', badge: 'agent_not_running', block_id: 'b1' }, {
    type: 'fix', headline: 'Start the agent', gist: ['The agent has stopped.'], primary_op: 'agent.start', operations: [{ op: 'agent.start', label: 'Start agent' }], rationale: 'worker on bridge b is stopped',
  });
  const hiddenCards = createHiddenCards({ guardMs: 0 });
  const q = (id: string) => dom.window.document.querySelector('[data-debug-id="' + id + '"]') as HTMLElement | null;
  try {
    await act(async () => { root.render(React.createElement(Provider, { store, children: React.createElement(ActionTray, {
      items: [item], hiddenCards, mobile: true, onCollapse: () => {},
    }) })); });
    assert.ok(q('attention-card-crd_start-start'));
    assert.equal(q('action-tray-answer'), null);
    assert.match(dom.window.document.body.textContent || '', /The agent has stopped/);
    await act(async () => { q('attention-card-crd_start-start')!.click(); });
    assert.match(dom.window.document.body.textContent || '', /Start agent failed: Launch refused: bridge offline/);
    assert.ok(q('attention-card-crd_start'));
    await act(async () => { q('attention-card-crd_start-start')!.click(); });
    assert.equal(hiddenCards.getSnapshot().hidden.size, 1, 'the started card is left out');
    assert.equal(requests, 2);
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    globalThis.fetch = previousFetch;
    for (const key of Object.keys(saved)) (globalThis as any)[key] = saved[key];
    dom.window.close();
  }
});
