// Conversation freshness after instance reconfiguration is driven by RTK Query tag
// invalidation, not by views calling refetch().
//
// WHY THIS FILE EXISTS (task_18de650b59bc111e): opening a conversation sometimes
// crashed the Conversation boundary with "Minified Redux Toolkit error #38" (Cannot
// refetch a query that has not been started yet). AgentChatPane refetched the
// conversation/messages/instance queries from an effect whenever the instance's latest
// reconfiguration was `ready`. When the operations list loaded before the conversation,
// that effect called refetch() on the still-skipped messages query. The manual refetches
// also papered over tags that never matched (instance-keyed conversation lookups,
// stop/restart invalidating by agent id).
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_reconfiguration_refresh_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';

const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
const agents = await import('../src/ui/api/endpoints/agents.ts');
const chats = await import('../src/ui/api/endpoints/chats.ts');
const { reconfigurationSettled } = agents;

const config = { bridge_id: 'brg_a', bridge_label: '', project_id: '', project_label: '', project_path: '', provider: 'claude', model: 'opus' };
function op(id: string, phase: string, extra: Record<string, unknown> = {}): any {
  return {
    operation_id: id, agent_instance_id: 'inst_a', conversation_id: 'chat_a', idempotency_key: id,
    phase, source: config, destination: config, source_stopped: true, destination_committed: phase === 'ready',
    failure_code: '', failure_message: '', revision: 1, ...extra,
  };
}

function jsonResponse(body: any) {
  return {
    ok: true,
    status: 200,
    headers: { get: (h: string) => (h.toLowerCase() === 'content-type' ? 'application/json' : null) },
    text: async () => JSON.stringify(body),
    json: async () => body,
  } as any;
}

/** Routes requests by path; `delays` holds a response back per path fragment. */
function installRoutedFetch(routes: Record<string, () => any>, delays: Record<string, number> = {}) {
  const hits: string[] = [];
  const previous = (globalThis as any).fetch;
  (globalThis as any).fetch = async (input: any, init: any = {}) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    const method = String(init?.method || 'GET').toUpperCase();
    const key = `${method} ${url.pathname}`;
    hits.push(key);
    const route = Object.keys(routes).find((fragment) => key.includes(fragment));
    const delay = Object.entries(delays).find(([fragment]) => key.includes(fragment))?.[1] || 0;
    if (delay) await new Promise((resolve) => setTimeout(resolve, delay));
    return jsonResponse({ data: route ? routes[route]() : {} });
  };
  return {
    count: (match: string | RegExp) =>
      hits.filter((hit) => (typeof match === 'string' ? hit.includes(match) : match.test(hit))).length,
    restore: () => { (globalThis as any).fetch = previous; },
  };
}

const INSTANCE_GET = /^GET \S*\/agent-instances\/inst_a$/;
const settle = (ms = 30) => new Promise((resolve) => setTimeout(resolve, ms));

test('reconfigurationSettled fires only on a transition observed by the caller', () => {
  assert.equal(reconfigurationSettled(undefined, op('op1', 'ready')), false, 'first observation is history');
  assert.equal(reconfigurationSettled(op('op1', 'launching'), op('op1', 'ready')), true);
  assert.equal(reconfigurationSettled(op('op1', 'ready'), op('op1', 'ready')), false, 'already settled');
  assert.equal(reconfigurationSettled(op('op0', 'ready'), op('op1', 'ready')), true, 'a newer operation settled');
  assert.equal(reconfigurationSettled(op('op1', 'launching'), op('op1', 'failed', { failure_code: 'recovery_stopped' })), true);
  assert.equal(reconfigurationSettled(op('op1', 'launching'), op('op1', 'failed', { failure_code: 'launch_failed' })), false);
  assert.equal(reconfigurationSettled(op('op1', 'prepared'), op('op1', 'launching')), false);
});

test('an instance-keyed conversation lookup is reached by its resolved conversation id', async () => {
  const fetch = installRoutedFetch({ '/chats/by-instance/inst_a': () => ({ conversation_id: 'chat_a', agent_instance_id: 'inst_a' }) });
  const store = await makeVaultStore();
  const sub = store.dispatch(chats.chatEndpoints.endpoints.fetchConversation.initiate({ conversationId: '', agentInstanceId: 'inst_a' }));
  try {
    await settle();
    assert.equal(fetch.count('/chats/by-instance/inst_a'), 1);
    store.dispatch(heimdallApi.util.invalidateTags([{ type: 'ConversationSummaries', id: 'chat_a' }]));
    await settle();
    assert.equal(fetch.count('/chats/by-instance/inst_a'), 2, 'rename/settle invalidation must refetch the header');
  } finally {
    sub.unsubscribe();
    store.dispatch(heimdallApi.util.resetApiState());
    fetch.restore();
  }
});

test('stop and restart refresh the instance they act on', async () => {
  const fetch = installRoutedFetch({ '/agent-instances/inst_a': () => ({ agent_instance_id: 'inst_a' }) });
  const store = await makeVaultStore();
  const sub = store.dispatch(agents.agentsApi.endpoints.fetchAgentInstance.initiate({ instanceId: 'inst_a' }));
  try {
    await settle();
    const before = fetch.count(INSTANCE_GET);
    await store.dispatch(agents.agentsApi.endpoints.stopAgentInstance.initiate({ agentId: 'agt_a', instanceId: 'inst_a' }));
    await settle();
    assert.equal(fetch.count(INSTANCE_GET), before + 1, 'stop must invalidate the instance');
    await store.dispatch(agents.agentsApi.endpoints.restartAgentInstance.initiate({ agentId: 'agt_a', instanceId: 'inst_a' }));
    await settle();
    assert.equal(fetch.count(INSTANCE_GET), before + 2, 'restart must invalidate the instance');
  } finally {
    sub.unsubscribe();
    store.dispatch(heimdallApi.util.resetApiState());
    fetch.restore();
  }
});

test('a reconfiguration settling invalidates instance, header and messages; history does not', async () => {
  let operations = [op('op1', 'ready')];
  const fetch = installRoutedFetch({
    '/reconfigurations': () => ({ operations }),
    '/chats/chat_a/messages': () => ({ messages: [] }),
    '/chats/by-instance/inst_a': () => ({ conversation_id: 'chat_a', agent_instance_id: 'inst_a' }),
    '/agent-instances/inst_a': () => ({ agent_instance_id: 'inst_a' }),
  });
  const store = await makeVaultStore();
  const subs = [
    store.dispatch(chats.chatEndpoints.endpoints.fetchConversation.initiate({ conversationId: '', agentInstanceId: 'inst_a' })),
    store.dispatch(chats.chatEndpoints.endpoints.fetchConversationMessages.initiate({ conversationId: 'chat_a' })),
    store.dispatch(agents.agentsApi.endpoints.fetchAgentInstance.initiate({ instanceId: 'inst_a' })),
    store.dispatch(agents.agentsApi.endpoints.listInstanceReconfigurations.initiate({ instanceId: 'inst_a' })),
  ];
  const counts = () => [
    fetch.count('/chats/by-instance/inst_a'),
    fetch.count('/chats/chat_a/messages'),
    fetch.count(INSTANCE_GET),
  ];
  const refetchOps = async () => {
    await store.dispatch(agents.agentsApi.endpoints.listInstanceReconfigurations.initiate({ instanceId: 'inst_a' }, { forceRefetch: true }));
    await settle();
  };
  try {
    await settle();
    const initial = counts();
    assert.deepEqual(initial, [1, 1, 1], 'first load of an already-ready operation must not refresh anything');

    operations = [op('op2', 'launching')];
    await refetchOps();
    assert.deepEqual(counts(), initial, 'an in-flight operation must not refresh dependents');

    operations = [op('op2', 'ready')];
    await refetchOps();
    assert.deepEqual(counts(), initial.map((n) => n + 1), 'settling must refresh instance, header and messages once');
  } finally {
    for (const sub of subs) sub.unsubscribe();
    store.dispatch(heimdallApi.util.resetApiState());
    fetch.restore();
  }
});

// Mounting the whole AgentChatPane under jsdom drags in unrelated chrome (command
// palette, chain selector) that does not render headless, so the crash is pinned at
// its two halves instead: the RTK behaviour that produced #38, and the pane no longer
// calling refetch() outside a user gesture.
test('refetchIfStarted is a no-op on a skipped query that raw refetch() crashes on (RTK #38)', async () => {
  const { JSDOM } = await import('jsdom');
  const { Provider } = await import('react-redux');
  const { createRoot } = await import('react-dom/client');
  const { act } = await import('react');
  const { refetchIfStarted } = await import('../src/ui/components/workbench/AgentChatPane.tsx');

  const dom = new JSDOM('<!DOCTYPE html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/' });
  const saved = { window: (globalThis as any).window, document: (globalThis as any).document };
  (globalThis as any).window = dom.window;
  (globalThis as any).document = dom.window.document;
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  const fetch = installRoutedFetch({});
  const store = await makeVaultStore();
  const root = createRoot(dom.window.document.getElementById('root')!);
  let query: any = null;
  function Probe() {
    // Same shape as AgentChatPane's messages query before the conversation resolves.
    query = chats.chatEndpoints.useFetchConversationMessagesQuery({ conversationId: '' }, { skip: true });
    return null;
  }
  try {
    await act(async () => {
      root.render(React.createElement(Provider, { store }, React.createElement(Probe)));
    });
    assert.equal(query.isUninitialized, true);
    assert.throws(() => query.refetch(), /#38|not been started/, 'raw refetch on a skipped query is the crash');
    assert.doesNotThrow(() => refetchIfStarted(query));
    assert.equal(fetch.count('/messages'), 0);
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    dom.window.close();
    (globalThis as any).window = saved.window;
    (globalThis as any).document = saved.document;
    fetch.restore();
  }
});

test('AgentChatPane only refetches through the started-query guard', async () => {
  const fs = await import('node:fs');
  const source = fs.readFileSync(new URL('../src/ui/components/workbench/AgentChatPane.tsx', import.meta.url), 'utf8');
  const rawRefetches = source.split('\n').filter((line) => /\.refetch\(\)/.test(line) && !/function refetchIfStarted|query\.refetch\(\)/.test(line));
  assert.deepEqual(rawRefetches, [], 'freshness comes from tag invalidation; user refreshes use refetchIfStarted');
});

test('lifecycle acceptance refreshes scoped lists and chain without agentId; WS supplies readiness', async () => {
  const { tasksApi } = await import('../src/ui/api/endpoints/tasks.ts');
  const { handleUserWsEvent, INVALIDATION_COALESCE_MS, resetQueuedInvalidations } = await import('../src/ui/api/wsInvalidation.ts');
  const instance = { agent_instance_id: 'inst_a', agent_id: 'agt_a', project_id: 'proj_a', chain_id: 'chain_a', runtime_status: 'starting' };
  const hits: string[] = [];
  const previous = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = new URL(String(input), 'http://localhost');
    hits.push(`${init.method || 'GET'} ${url.pathname}${url.search}`);
    let data: any = {};
    if (url.pathname.endsWith('/agent-instances')) data = url.searchParams.get('agent_id') === 'agt_b' ? [] : [instance];
    else if (url.pathname.endsWith('/inst_a')) data = instance;
    else if (url.pathname.includes('/task-chains/')) data = { chain_id: url.pathname.split('/').pop(), members: [] };
    return jsonResponse({ data });
  }) as any;
  const store = await makeVaultStore();
  const subs = [
    store.dispatch(agents.agentsApi.endpoints.fetchAgentInstance.initiate({ instanceId: 'inst_a' })),
    ...[undefined, { agentId: 'agt_a' }, { agentId: 'agt_b' }, { projectId: 'proj_a' }].map(arg => store.dispatch(agents.agentsApi.endpoints.listAgentInstances.initiate(arg))),
    ...['chain_a', 'chain_b'].map(chainId => store.dispatch(tasksApi.endpoints.fetchTaskChainSummary.initiate({ chainId }))),
  ];
  try {
    await Promise.all(subs);
    for (const action of ['startAgentInstance', 'stopAgentInstance', 'restartAgentInstance'] as const) {
      hits.length = 0;
      await store.dispatch(agents.agentsApi.endpoints[action].initiate({ instanceId: 'inst_a', agentId: '' }));
      await settle();
      const gets = hits.filter(h => h.startsWith('GET'));
      assert.equal(gets.length, 5, gets.join(', '));
      assert.equal(gets.filter(h => h.endsWith('/agent-instances')).length, 1, 'one global list refresh');
      assert.ok(gets.some(h => h.endsWith('agent_id=agt_a')));
      assert.ok(gets.some(h => h.endsWith('project_id=proj_a')));
      assert.ok(gets.some(h => h.endsWith('/task-chains/chain_a?view=summary')));
      assert.ok(!gets.some(h => h.includes('agt_b') || h.includes('chain_b')));
      assert.equal(agents.agentsApi.endpoints.fetchAgentInstance.select({ instanceId: 'inst_a' })(store.getState()).data?.instance?.runtime_status, 'starting', '202 acceptance does not imply readiness');
    }
    hits.length = 0;
    handleUserWsEvent(store.dispatch, { type: 'resource_changed', resource: 'agent_instance', resource_id: 'inst_a', change: 'status_changed', summary: { ...instance, runtime_status: 'running', startup_status: 'ready', updated_at: '2026-11-26T00:00:00Z' } });
    await settle(INVALIDATION_COALESCE_MS + 60);
    assert.equal(agents.agentsApi.endpoints.listAgentInstances.select(undefined)(store.getState()).data?.instances[0].runtime_status, 'running');
    assert.deepEqual(hits, ['GET /api/v1/task-chains/chain_a?view=summary'], 'status patches lists; only affected chain projection refetches');
    const largeLists = [
      store.dispatch(agents.agentsApi.endpoints.listAgentInstances.initiate({ agentId: 'agt_a', limit: 1000 })),
      store.dispatch(agents.agentsApi.endpoints.listAgentInstances.initiate({ projectId: 'proj_a', limit: 1000 })),
    ];
    subs.push(...largeLists);
    await Promise.all(largeLists);
    hits.length = 0;
    for (let i = 0; i < 20; i++) {
      handleUserWsEvent(store.dispatch, { type: 'resource_changed', resource: 'agent_instance', resource_id: 'inst_a', change: 'status_changed', summary: { ...instance, runtime_status: 'running', activity_status: i % 2 ? 'idle' : 'busy', updated_at: `2026-11-26T00:01:${String(i).padStart(2, '0')}Z` } });
    }
    await settle(INVALIDATION_COALESCE_MS + 60);
    assert.deepEqual(hits, [], 'activity-only transitions patch caches without any chain or large-list requests');
    hits.length = 0;
    handleUserWsEvent(store.dispatch, { type: 'resource_changed', resource: 'agent_instance', resource_id: 'inst_a', change: 'status_changed', summary: { ...instance, runtime_status: 'failed', updated_at: '2026-11-26T00:02:00Z' } });
    await settle(INVALIDATION_COALESCE_MS + 60);
    assert.deepEqual(hits.sort(), ['GET /api/v1/agent-instances/inst_a', 'GET /api/v1/task-chains/chain_a?view=summary'], 'failure refreshes detail and runtime projection, never large lists');
    for (const arg of [{ agentId: 'agt_a', limit: 1000 }, { projectId: 'proj_a', limit: 1000 }]) {
      assert.equal(agents.agentsApi.endpoints.listAgentInstances.select(arg)(store.getState()).data?.instances[0].runtime_status, 'failed', 'large-list runtime is patched without refetch');
    }

  } finally {
    resetQueuedInvalidations();
    subs.forEach(sub => sub.unsubscribe());
    store.dispatch(heimdallApi.util.resetApiState());
    globalThis.fetch = previous;
  }
});

test('agent_instance summaries patch the settings panel fields (project, profile, permission, transport)', async () => {
  const { handleUserWsEvent, INVALIDATION_COALESCE_MS, resetQueuedInvalidations } = await import('../src/ui/api/wsInvalidation.ts');
  const instance = { agent_instance_id: 'inst_a', agent_id: 'agt_a', project_id: 'proj_a', provider: 'claude', provider_profile: 'claude', permission_mode: '', effective_permission_mode: 'yolo', runtime_transport: 'pty', runtime_transport_override: '', runtime_status: 'running', updated_at: '2026-11-26T00:00:00Z' };
  const fetched = installRoutedFetch({ '/agent-instances/inst_a': () => instance, '/agent-instances': () => [instance] });
  const store = await makeVaultStore();
  const subs = [
    store.dispatch(agents.agentsApi.endpoints.fetchAgentInstance.initiate({ instanceId: 'inst_a' })),
    store.dispatch(agents.agentsApi.endpoints.listAgentInstances.initiate(undefined)),
  ];
  try {
    await Promise.all(subs);
    // Every agent_instance change carries the complete summary; status_changed patches
    // in place without a refetch (config_changed additionally refetches the instance).
    const before = fetched.count(/^GET /);
    const patch = { project_id: 'proj_b', provider_profile: 'work', permission_mode: 'ask', effective_permission_mode: 'ask', runtime_transport: 'acp', runtime_transport_override: 'acp' };
    handleUserWsEvent(store.dispatch, { type: 'resource_changed', resource: 'agent_instance', resource_id: 'inst_a', change: 'status_changed', summary: { ...instance, ...patch, updated_at: '2026-11-26T00:01:00Z' } });
    await settle(INVALIDATION_COALESCE_MS + 60);
    const detail = agents.agentsApi.endpoints.fetchAgentInstance.select({ instanceId: 'inst_a' })(store.getState()).data?.instance;
    const row = agents.agentsApi.endpoints.listAgentInstances.select(undefined)(store.getState()).data?.instances[0];
    for (const [field, value] of Object.entries(patch)) {
      assert.equal(detail?.[field], value, `detail ${field}`);
      assert.equal(row?.[field], value, `list ${field}`);
    }
    // A producer that lacks the agent's mode omits effective_permission_mode: the cached value stays.
    const { effective_permission_mode: _omitted, ...withoutEffective } = { ...instance, ...patch, permission_mode: '' };
    handleUserWsEvent(store.dispatch, { type: 'resource_changed', resource: 'agent_instance', resource_id: 'inst_a', change: 'status_changed', summary: { ...withoutEffective, updated_at: '2026-11-26T00:02:00Z' } });
    await settle(INVALIDATION_COALESCE_MS + 60);
    assert.equal(fetched.count(/^GET /), before, 'patched in place, no refetch');
    const after = agents.agentsApi.endpoints.fetchAgentInstance.select({ instanceId: 'inst_a' })(store.getState()).data?.instance;
    assert.equal(after?.permission_mode, '');
    assert.equal(after?.effective_permission_mode, 'ask');
  } finally {
    resetQueuedInvalidations();
    subs.forEach(sub => sub.unsubscribe());
    store.dispatch(heimdallApi.util.resetApiState());
    fetched.restore();
  }
});

// T4: a change queued after the current turn (waiting_for_idle) never blocks the
// conversation, mirroring the Hub's instance_reconfiguration_blocks_input.
test('waiting_for_idle does not block input; blocking phases still do', () => {
  const { reconfigurationBlocksInput, isCancelledReconfiguration } = agents;
  assert.equal(reconfigurationBlocksInput(undefined), false);
  assert.equal(reconfigurationBlocksInput(op('q', 'waiting_for_idle', { source_stopped: false })), false);
  for (const phase of ['prepared', 'stopping', 'source_stopped', 'launching', 'recovery_required']) {
    assert.equal(reconfigurationBlocksInput(op('b', phase)), true, phase);
  }
  assert.equal(reconfigurationBlocksInput(op('r', 'ready')), false);
  // A queued change that ended without running (cancel, Restart now, conflict) never stopped the source.
  const cancelled = op('c', 'failed', { source_stopped: false, failure_code: 'cancelled' });
  assert.equal(reconfigurationBlocksInput(cancelled), false);
  assert.equal(isCancelledReconfiguration(cancelled), true);
  assert.equal(isCancelledReconfiguration(op('s', 'failed', { source_stopped: false, failure_code: 'superseded' })), true);
  assert.equal(isCancelledReconfiguration(op('f', 'failed', { failure_code: 'launch_failed' })), false);
  assert.equal(reconfigurationBlocksInput(op('f', 'failed', { failure_code: 'launch_failed' })), true);
});

test('ordinal phase 7 normalizes to waiting_for_idle', async () => {
  const fetch = installRoutedFetch({ '/reconfigurations': () => ({ operations: [op('q', 7 as any)] }) });
  const store = await makeVaultStore();
  try {
    const result: any = await store.dispatch(agents.agentsApi.endpoints.listInstanceReconfigurations.initiate({ instanceId: 'inst_a' }) as any);
    store.dispatch(heimdallApi.util.resetApiState());
    assert.equal(result.data.operations[0].phase, 'waiting_for_idle');
  } finally { fetch.restore(); }
});

test('progress banner shows a queued change as queued, not as a failure', async () => {
  const { renderToStaticMarkup } = await import('react-dom/server');
  const { default: Progress } = await import('../src/ui/components/chat/InstanceReconfigurationProgress.tsx');
  const html = renderToStaticMarkup(React.createElement(Progress, { operation: op('q', 'waiting_for_idle', { source_stopped: false }) }));
  assert.match(html, /Restart queued after this turn/);
  assert.match(html, />Running</);
  assert.match(html, />Queued</);
  assert.doesNotMatch(html, /needs attention/i);
});
