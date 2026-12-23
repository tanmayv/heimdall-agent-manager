// Ticket token-usage refresh pacing (REQ-TTU-5): no refetch per token event.
//   - taskTokenUsageRefresh: a ticket's usage refreshes only while its card is
//     viewed, at most once per window (leading + one trailing), keyed by the
//     event's task_id; without task_id, the viewed tickets of the event's chain;
//     tickets hidden at the time are stale when shown again.
//   - wsInvalidation + RTK: a burst of token events costs one
//     GET /tasks/{id}/token-usage per viewed ticket, none for unviewed tickets,
//     and the ?include=tasks chain read shares the chain's paced tag.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test src/ui/api/taskTokenUsageRefresh.test.ts

import { test, mock } from 'node:test';
import assert from 'node:assert/strict';
// tests/helpers is outside the renderer tsconfig (src/ui): a runtime path keeps
// `tsc -b` from pulling it into that project (TS6307).
const HARNESS = '../../../tests/helpers/vaultEndpointHarness.ts';
const { makeVaultStore } = await import(HARNESS);

const refresh = await import('./taskTokenUsageRefresh.ts');
const chainRefresh = await import('./chainTokenUsageRefresh.ts');

test('task refresh: viewed only, keyed by task_id, leading + one trailing per window', () => {
  mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 1_000_000 });
  try {
    refresh.resetTaskTokenUsageRefresh();
    const calls: string[] = [];
    const invalidate = (id: string) => calls.push(id);
    const W = refresh.TASK_TOKEN_USAGE_REFRESH_MS;

    // Not viewed: nothing is fetched; it is stale when shown.
    for (let i = 0; i < 5; i++) refresh.requestTaskTokenUsageRefresh({ taskId: 'task_hidden', chainId: 'chain_1' }, invalidate);
    mock.timers.tick(W * 3);
    assert.deepEqual(calls, []);
    const shown = refresh.retainTaskTokenUsageView('task_hidden', 'chain_1');
    assert.equal(shown.stale, true);
    shown.release();

    const a = refresh.retainTaskTokenUsageView('task_a', 'chain_1');
    const b = refresh.retainTaskTokenUsageView('task_b', 'chain_1');
    assert.equal(a.stale, false);
    // 30 events for task_a over 6 s: one at once, one trailing.
    for (let i = 0; i < 30; i++) {
      refresh.requestTaskTokenUsageRefresh({ taskId: 'task_a', chainId: 'chain_1' }, invalidate);
      mock.timers.tick(200);
    }
    assert.deepEqual(calls, ['task_a'], 'task_b is not refreshed by task_a events');
    mock.timers.tick(W);
    assert.deepEqual(calls, ['task_a', 'task_a']);
    mock.timers.tick(W * 4);
    assert.equal(calls.length, 2, 'no refresh without events');

    // No task_id: each viewed ticket of that chain, paced per ticket; other chains untouched.
    calls.length = 0;
    const other = refresh.retainTaskTokenUsageView('task_c', 'chain_2');
    for (let i = 0; i < 10; i++) {
      refresh.requestTaskTokenUsageRefresh({ chainId: 'chain_1' }, invalidate);
      mock.timers.tick(100);
    }
    assert.deepEqual(calls.sort(), ['task_a', 'task_b']);
    mock.timers.tick(W);
    assert.deepEqual(calls.sort(), ['task_a', 'task_a', 'task_b', 'task_b'], 'one trailing each');
    refresh.requestTaskTokenUsageRefresh({}, invalidate);
    assert.equal(calls.length, 4, 'no task and no chain: nothing');

    // A ticket hidden during a chain-wide event is stale on its next view; one that saw none is not.
    calls.length = 0;
    b.release();
    other.release();
    refresh.requestTaskTokenUsageRefresh({ chainId: 'chain_1' }, invalidate);
    assert.equal(refresh.retainTaskTokenUsageView('task_b', 'chain_1').stale, true);
    assert.equal(refresh.retainTaskTokenUsageView('task_c', 'chain_2').stale, false);

    // Unmount with a trailing refresh pending: dropped, stale on the next view.
    // (Two ticks: the mocked Date inside a timer callback is the tick's end.)
    mock.timers.tick(W * 2);
    mock.timers.tick(W * 2);
    calls.length = 0;
    refresh.requestTaskTokenUsageRefresh({ taskId: 'task_a' }, invalidate);
    refresh.requestTaskTokenUsageRefresh({ taskId: 'task_a' }, invalidate);
    assert.equal(calls.length, 1);
    a.release();
    mock.timers.tick(W * 2);
    assert.equal(calls.length, 1, 'no refresh for a ticket nobody views');
    assert.equal(refresh.retainTaskTokenUsageView('task_a', 'chain_1').stale, true);
  } finally {
    refresh.resetTaskTokenUsageRefresh();
    mock.timers.reset();
  }
});

function tokenEvent(change: string, extra: Record<string, unknown> = {}) {
  return {
    type: 'resource_changed', resource: 'agent_instance', resource_id: 'inst_1', change,
    summary: { runtime_status: 'running', activity_status: 'busy', chain_id: 'chain_1', current_task_id: 'task_pointer', updated_at: '2026-12-23T10:00:00Z', ...extra },
  };
}

test('token events: one GET per viewed ticket per window, none per event or for unviewed tickets', async () => {
  refresh.resetTaskTokenUsageRefresh();
  chainRefresh.resetChainTokenUsageRefresh();
  const hits: string[] = [];
  const prevFetch = (globalThis as any).fetch;
  (globalThis as any).fetch = async (input: any) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    hits.push(url.pathname + url.search);
    let body: any = { data: {} };
    const m = url.pathname.match(/\/tasks\/([^/]+)\/token-usage$/);
    if (m) body = { data: { task_id: decodeURIComponent(m[1]), chain_id: 'chain_1', reviewers: [], attempts: [] } };
    else if (url.pathname.endsWith('/token-usage')) body = { data: { chain_id: 'chain_1', has_data: true, agents: [], by_task: { tasks: [] } } };
    return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(body), json: async () => body } as any;
  };
  try {
    const store = await makeVaultStore();
    const { taskChainsApi } = await import('./endpoints/taskChains.ts');
    const { handleUserWsEvent, flushQueuedInvalidations, resetQueuedInvalidations } = await import('./wsInvalidation.ts');
    resetQueuedInvalidations();
    await Promise.all([
      store.dispatch(taskChainsApi.endpoints.getTaskTokenUsage.initiate({ taskId: 'task_a' })),
      store.dispatch(taskChainsApi.endpoints.getTaskTokenUsage.initiate({ taskId: 'task_b' })),
      store.dispatch(taskChainsApi.endpoints.getTaskTokenUsage.initiate({ taskId: 'task_unviewed' })),
      store.dispatch(taskChainsApi.endpoints.getTaskChainTokenUsageByTask.initiate({ chainId: 'chain_1' })),
    ]);
    assert.ok(hits.some((h) => h.endsWith('/task-chains/chain_1/token-usage?include=tasks')), 'by-task read sends include=tasks');
    const a = refresh.retainTaskTokenUsageView('task_a', 'chain_1');
    const b = refresh.retainTaskTokenUsageView('task_b', 'chain_1');
    const chainView = chainRefresh.retainChainTokenUsageView('chain_1');
    hits.length = 0;
    const settle = async () => { flushQueuedInvalidations(); await new Promise((r) => setTimeout(r, 30)); };
    const taskGets = (id: string) => hits.filter((p) => p.includes(`/tasks/${id}/token-usage`)).length;
    const chainGets = () => hits.filter((p) => p.includes('/task-chains/chain_1/token-usage')).length;

    // Burst of 12 events for task_a (incl. coalesced status_changed + token_changed).
    for (let i = 0; i < 12; i++) {
      handleUserWsEvent(store.dispatch, tokenEvent(i % 2 ? 'status_changed' : 'token_usage_changed', { task_id: 'task_a', ...(i % 2 ? { token_changed: true } : {}) }));
    }
    await settle();
    assert.equal(taskGets('task_a'), 1, 'one GET for the burst (trailing folded into the window)');
    assert.equal(taskGets('task_b'), 0, 'other viewed ticket untouched by task_a events');
    assert.equal(taskGets('task_unviewed'), 0);
    assert.equal(taskGets('task_pointer'), 0, 'current_task_id is not used');
    assert.equal(chainGets(), 1, 'the by-task chain read refreshes once via the chain tag');

    // A status change without a token change refreshes nothing.
    hits.length = 0;
    handleUserWsEvent(store.dispatch, tokenEvent('status_changed', { task_id: 'task_b' }));
    await settle();
    assert.equal(taskGets('task_b'), 0);

    // Hub without task_id in the summary: the chain's viewed tickets, still paced.
    for (let i = 0; i < 6; i++) handleUserWsEvent(store.dispatch, tokenEvent('token_usage_changed'));
    await settle();
    assert.equal(taskGets('task_a'), 0, 'task_a is inside its window: folded into its trailing refresh');
    assert.equal(taskGets('task_b'), 1);
    assert.equal(taskGets('task_unviewed'), 0);

    a.release();
    b.release();
    chainView.release();
    // Subscriptions are left in place: unsubscribing arms RTK keepUnusedDataFor
    // timers that would keep the test process alive.
  } finally {
    refresh.resetTaskTokenUsageRefresh();
    chainRefresh.resetChainTokenUsageRefresh();
    (globalThis as any).fetch = prevFetch;
  }
});
