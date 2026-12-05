// Attention deck (UI): view model, hidden-card store, prefs,
// API normalisation, and the deck rendered under jsdom with a real store.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_attention_deck_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import { makeVaultStore, unlockVault, lockVaultFully } from './helpers/vaultEndpointHarness.ts';

const { createHiddenCards, ACTION_GUARD_MS } = await import('../src/ui/services/attention/hiddenCards.ts');
const model = await import('../src/ui/components/attention/attentionModel.ts');
const api = await import('../src/ui/api/endpoints/attention.ts');

const NOW = Date.parse('2026-10-16T12:00:00Z');

function taskItem(id: string, extra: any = {}): any {
  return {
    card_id: `crd_task_${id}`, kind: 'task', provider: 'task_validation', reason: 'awaiting_review', urgency: 'warn', status: 'pending',
    attention_since: '2026-10-16T10:00:00Z', type: 'approve', headline: `Review ${id}`, gist: ['All tests pass.'], title: `Review ${id}`, rationale: 'Waiting on your review', primary_op: 'task.vote',
    operations: [{ op: 'task.vote', label: 'Approve' }],
    details: { priority: 'p1', status: 'in_validation', bridge_id: 'brg_x', assignee_name: 'soloist #3', excerpt: { author_name: 'soloist #3', body: 'All tests pass.', at: '2026-10-16T11:00:00Z' } },
    action_refs: { chain_id: 'chain_secret_id', task_id: `task_secret_${id}`, attempt_no: 2 },
    context: { chain_title: 'Attention work', agent_name: 'soloist #3', project_name: '' },
    ...extra,
  };
}

function messageItem(id: string, extra: any = {}): any {
  return {
    card_id: `crd_msg_inst_${id}`, kind: 'message', provider: 'message_options', reason: 'question', urgency: 'info', status: 'pending',
    attention_since: '2026-10-16T11:30:00Z', type: 'answer', headline: 'Which approach?', gist: ['Choose between the two paths.'], title: 'Which approach?', rationale: 'Waiting on your reply', primary_op: null, operations: [],
    details: { excerpt: { author_name: 'soloist #7', body: 'Which approach should I take?', at: '2026-10-16T11:30:00Z' }, options: ['Keep it', 'Skip it'], other_unread: 2 },
    action_refs: { conversation_id: 'chat_secret_id', agent_instance_id: `inst_secret_${id}`, message_id: 'msg_secret_id' },
    context: { chain_title: 'Attention work', agent_name: 'soloist #7', project_name: '' },
    ...extra,
  };
}

function memoryItem(id: string, extra: any = {}): any {
  return {
    card_id: `crd_mem_mem_secret_${id}`, kind: 'memory', provider: 'memory_proposal', reason: 'memory_proposal', urgency: 'info', status: 'pending',
    attention_since: '2026-10-16T11:00:00Z', type: 'approve', headline: `Remember ${id}`, title: `Remember ${id}`, rationale: 'Waiting on your approval', primary_op: 'memory.approve',
    operations: [{ op: 'memory.approve', label: 'Approve' }],
    details: { type: 'expertise', title: `Remember ${id}`, description: '', body: '## Rule\n\nUse **CAS** writes.', expires_at: '2026-10-16T16:00:00Z', proposer_name: 'soloist #21', agent_ids: ['agt_secret'], project_ids: [], bridge_ids: [], template_ids: [] },
    action_refs: { memory_id: `mem_secret_${id}`, agent_instance_id: 'inst_secret', chain_id: 'chain_secret_id' },
    context: { chain_title: 'Attention deck rollout', agent_name: 'soloist #21', project_name: '', scope: { legacy: true, projects: [], templates: [] } },
    ...extra,
  };
}

/** As the hub serves an automation delivery alert in the light view (card_attention_display.odin). */
function automationItem(id: string, extra: any = {}): any {
  const startable = extra.startable ?? true;
  delete extra.startable;
  return {
    card_id: `crd_automation_act_secret_${id}_inst_secret`, kind: 'automation', provider: 'automation_delivery', reason: 'automation_failed', urgency: 'error', status: 'pending',
    attention_since: '2026-10-16T11:00:00Z', type: 'fix', headline: `Automation "Nightly ${id}" failed for Night bot #1`,
    gist: ['The target agent did not pick up the prompt', startable ? 'Start the agent, or open the automation to check its target.' : 'Open the automation to check its target.', 'This clears when a run is delivered.'],
    title: `Automation "Nightly ${id}" failed for Night bot #1`, rationale: 'The target agent did not pick up the prompt',
    primary_op: startable ? 'agent.start' : null, operations: startable ? [{ op: 'agent.start', label: 'Start agent' }] : [],
    details: { attention: 'automation_delivery', action_id: `act_secret_${id}`, action_name: `Nightly ${id}`, target_kind: 'bot', target_instance_id: 'inst_secret', target_name: 'Night bot #1', reason: 'no_answer', reason_text: 'The target agent did not pick up the prompt', since: '2026-10-16T11:00:00Z' },
    action_refs: { action_id: `act_secret_${id}`, agent_instance_id: 'inst_secret' },
    context: { chain_title: '', agent_name: 'Night bot #1', project_name: '' },
    ...extra,
  };
}

function jsonResponse(body: any) {
  return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(body), json: async () => body } as any;
}

type DeckHarness = { dom: any; store: any; hiddenCards: any; text: () => string; q: (sel: string) => any; act: any; closed: () => number; ranges: string[]; hits: string[]; /** As requested, before any origin is added. */ urls: string[]; writes: any[]; reveal: (cardId: string, ...visible: boolean[]) => void; setOpen: (open: boolean) => Promise<void>; serve: (items: any[]) => void; later: () => void; inits: any[]; release: () => void; hold: () => void; holdRoutes: () => void; releaseRoutes: () => void };

async function withDeck(initialItems: any[], run: (h: DeckHarness) => Promise<void>, opts: { unlocked?: boolean; routes?: Record<string, any>; acceptFailures?: number; refuse?: RegExp; page?: (url: URL, items: any[]) => any; tray?: boolean; range?: string; controlledVisibility?: boolean; gistOverflow?: boolean; brokenImages?: boolean; decide?: (verb: string) => { remaining: any[]; response: Response } } = {}) {
  let items = initialItems;
  // hold() makes /attention responses wait until release(), to observe the deck mid-refetch.
  let gate: Promise<void> | null = null;
  let openGate = () => {};
  let routeGate: Promise<void> | null = null;
  let openRouteGate = () => {};
  const { JSDOM } = await import('jsdom');
  const { Provider } = await import('react-redux');
  const { createRoot } = await import('react-dom/client');
  const { act } = await import('react');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const dom = new JSDOM('<!DOCTYPE html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/', pretendToBeVisual: true });
  const observed = new Map<string, (...visible: boolean[]) => void>();
  if (opts.controlledVisibility) {
    (dom.window as any).IntersectionObserver = class {
      key = '';
      notify: (entries: Array<{ isIntersecting: boolean }>) => void;
      constructor(notify: (entries: Array<{ isIntersecting: boolean }>) => void) { this.notify = notify; }
      observe(node: HTMLElement) {
        this.key = node.dataset.debugId || '';
        observed.set(this.key, (...visible) => this.notify(visible.map((isIntersecting) => ({ isIntersecting }))));
      }
      disconnect() { observed.delete(this.key); }
    };
  }
  if (opts.gistOverflow) {
    Object.defineProperty(dom.window.HTMLElement.prototype, 'scrollHeight', { get() { return this.parentElement?.id.endsWith('-gist') ? 180 : 0; } });
    Object.defineProperty(dom.window.HTMLElement.prototype, 'clientHeight', { get() { return this.id.endsWith('-gist') ? 144 : 0; } });
  }
  // jsdom draws no images.
  (dom.window.HTMLImageElement.prototype as any).decode = async () => { if (opts.brokenImages) throw new Error('decode'); };
  const saved: any = {};
  for (const k of ['window', 'document', 'HTMLElement', 'Node', 'KeyboardEvent', 'IS_REACT_ACT_ENVIRONMENT']) saved[k] = (globalThis as any)[k];
  (globalThis as any).window = dom.window;
  (globalThis as any).document = dom.window.document;
  (globalThis as any).HTMLElement = dom.window.HTMLElement;
  (globalThis as any).Node = dom.window.Node;
  (globalThis as any).KeyboardEvent = dom.window.KeyboardEvent;
  // RTK batches with rAF when a window exists. A timer-based shim (left in place
  // for the rest of this file's process) keeps it independent of the jsdom window,
  // which is closed per test.
  (globalThis as any).requestAnimationFrame = (cb: (t: number) => void) => setTimeout(() => cb(Date.now()), 0);
  (globalThis as any).cancelAnimationFrame = (h: any) => clearTimeout(h);
  dom.window.requestAnimationFrame = (globalThis as any).requestAnimationFrame;
  dom.window.cancelAnimationFrame = (globalThis as any).cancelAnimationFrame;
  // React's jsdom feature detection can retain the legacy input polyfill.
  (dom.window.HTMLElement.prototype as any).attachEvent = () => {};
  (dom.window.HTMLElement.prototype as any).detachEvent = () => {};
  (dom.window.HTMLElement.prototype as any).scrollIntoView = () => {};
  // jsdom has no CSS.escape (the Select list uses it).
  (globalThis as any).CSS ??= { escape: (value: string) => value.replace(/[^\w-]/g, '\\$&') };
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  const hits: string[] = [];
  const urls: string[] = [];
  const writes: any[] = [];
  const inits: any[] = [];
  const prevFetch = (globalThis as any).fetch;
  (globalThis as any).fetch = async (input: any, init: any = {}) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    urls.push(String(input?.url ?? input));
    hits.push(`${String(init?.method || 'GET').toUpperCase()} ${url.pathname}${url.search}`);
    if (init.body) writes.push(JSON.parse(init.body));
    if (init.method === 'POST') inits.push(init);
    const verb = url.pathname.match(/\/cards\/[^/]+\/(accept|reject)$/)?.[1];
    if (verb && init.method === 'POST' && opts.decide) {
      const { remaining, response } = opts.decide(verb);
      items = remaining;
      return response;
    }
    if (init.method === 'POST' && opts.refuse?.test(url.pathname)) {
      if (routeGate) await routeGate;
      return { ok: false, status: 409, text: async () => JSON.stringify({ error: { message: 'task_secret_gone changed' } }) };
    }
    if (url.pathname.endsWith('/accept') && (opts.acceptFailures || 0) > 0) {
      opts.acceptFailures! -= 1;
      return { ok: false, status: 409, text: async () => JSON.stringify({ error: { message: 'the task attempt changed; reload the card' } }) };
    }
    if (url.pathname.endsWith('/attention')) {
      if (gate) await gate;
      const live = items.filter((i) => !i.snoozed);
      const counts = { total: live.length, older: 1, message: live.filter((i) => i.kind === 'message').length, task: live.filter((i) => i.kind === 'task').length, memory: live.filter((i) => i.kind === 'memory').length, snoozed: items.length - live.length };
      const kind = url.searchParams.get('kind');
      (counts as any).agent_blocker = live.filter((i) => i.kind === 'agent_blocker').length;
      (counts as any).approval = live.filter((i) => i.kind === 'approval').length;
      (counts as any).automation = live.filter((i) => i.kind === 'automation').length;
      const page = opts.page?.(url, items) ?? { counts, items: kind ? live.filter((i) => i.kind === kind) : items };
      return jsonResponse({ data: page });
    }
    for (const [suffix, body] of Object.entries(opts.routes || {})) {
      if (url.pathname.endsWith(suffix)) {
        if (routeGate) await routeGate;
        return body instanceof Response ? body.clone() : jsonResponse({ data: body });
      }
    }
    if (url.pathname.endsWith('/chats/chat_secret_id/messages') && (!init.method || init.method === 'GET')) {
      const item = items.find((i) => i.kind === 'message');
      return jsonResponse({ data: item ? [{ message_id: item.action_refs.message_id, body: item.details.excerpt.body, is_latest_message: true, metadata: { options: item.details.options } }] : [] });
    }
    return jsonResponse({ data: {} });
  };
  const store = await makeVaultStore();
  if (opts.unlocked) await unlockVault(store, '00'.repeat(32));
  const { AttentionDeck } = await import('../src/ui/components/attention/AttentionDeck.tsx');
  const { ActionTray, useActionTrayItems } = await import('../src/ui/components/attention/ActionTray.tsx');
  const { AttentionErrorToast } = await import('../src/ui/components/attention/AttentionErrorToast.tsx');
  // later() lets the moment after an action pass, in which a repeat is ignored.
  let skew = 0;
  const hiddenCards = createHiddenCards({ timers: { setTimeout: (fn, ms) => setTimeout(fn, ms), now: () => Date.now() + skew } });
  let closedCount = 0;
  const ranges: string[] = [];
  const root = createRoot(dom.window.document.getElementById('root')!);
  function TrayFixture() {
    const page = useActionTrayItems({ chainId: 'chain_secret_id', agentInstanceId: 'inst_other' }, { hiddenCards });
    return React.createElement(React.Fragment, null, React.createElement(ActionTray, { ...page, mobile: true, onCollapse: () => {}, hiddenCards }), React.createElement(AttentionErrorToast, { hiddenCards }));
  }
  const render = (open: boolean) => root.render(React.createElement(Provider, { store }, opts.tray ? React.createElement(TrayFixture) : React.createElement(AttentionDeck, {
    open, onClose: () => { closedCount += 1; }, range: opts.range ?? 'all', onRangeChange: (next: string) => { ranges.push(next); }, hiddenCards,
  })));
  try {
    await act(async () => { render(true); });
    await act(async () => { await new Promise((r) => setTimeout(r, 30)); });
    // The source freshness query starts only after the attention response has
    // selected a message card; settle that second request before assertions.
    await act(async () => { await new Promise((r) => setTimeout(r, 30)); });
    await run({
      dom, store, hiddenCards, act, hits, urls, writes, inits,
      reveal: (cardId, ...visible) => observed.get(`attention-card-${cardId}`)?.(...visible),
      setOpen: async (open: boolean) => {
        await act(async () => { render(open); });
        await act(async () => { await new Promise((r) => setTimeout(r, 30)); });
      },
      later: () => { skew += ACTION_GUARD_MS; },
      serve: (next: any[]) => { items = next; },
      hold: () => { gate = new Promise<void>((r) => { openGate = r; }); },
      release: () => { gate = null; openGate(); },
      holdRoutes: () => { routeGate = new Promise<void>((r) => { openRouteGate = r; }); },
      releaseRoutes: () => { routeGate = null; openRouteGate(); },
      text: () => dom.window.document.body.textContent || '',
      q: (sel: string) => dom.window.document.querySelector(sel),
      closed: () => closedCount, ranges,
    });
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    if (opts.unlocked) await lockVaultFully(store);
    // Let RTK's batched notifications drain before the window goes away.
    await act(async () => { await new Promise((r) => setTimeout(r, 50)); });
    dom.window.close();
    for (const [k, v] of Object.entries(saved)) (globalThis as any)[k] = v;
    (globalThis as any).fetch = prevFetch;
  }
}

test('hidden cards: an action hides at once, sends once, and a refusal restores it with the error and draft', async () => {
  let now = 1000;
  const s = createHiddenCards({ timers: { setTimeout: () => 0, now: () => now } });
  let finish!: () => void;
  let calls = 0;
  const sent = s.send({ keys: ['c1'], label: 'Approve', run: () => { calls += 1; return new Promise<void>((r) => { finish = r; }); } });
  assert.equal(calls, 1, 'sent in the same turn as the press');
  assert.ok(s.getSnapshot().hidden.has('c1'));
  assert.equal(await s.send({ keys: ['c1'], label: 'Approve', run: async () => { calls += 1; } }), false);
  s.prune([]);
  assert.ok(s.getSnapshot().hidden.has('c1'), 'a card still sending stays hidden');
  finish();
  assert.equal(await sent, true);
  assert.equal(s.getSnapshot().hidden.get('c1'), 1000, 'stays hidden until the server drops it');
  assert.equal(await s.send({ keys: ['c1'], label: 'Approve', run: async () => { calls += 1; } }), false);
  assert.equal(calls, 1);
  s.prune(['other']);
  assert.equal(s.getSnapshot().hidden.has('c1'), false);

  assert.equal(s.guarded(), true);
  now += ACTION_GUARD_MS - 1;
  assert.equal(s.guarded(), true);
  now += 1;
  assert.equal(s.guarded(), false);

  const draft = { panel: 'changes' as const, text: 'typed', attachments: [] };
  assert.equal(await s.send({ keys: ['c2', 'c3'], label: 'Approve all', draft, failedKeys: () => ['c3'], run: async () => { throw new Error('task_0123456789ab said no'); } }), false);
  assert.deepEqual([...s.getSnapshot().hidden.keys()], ['c2'], 'only what failed comes back');
  assert.deepEqual(s.getSnapshot().failures.get('c3'), { message: 'Approve all failed: said no', draft });
  assert.equal(s.getSnapshot().error, 'Approve all failed: said no', 'and no id is shown');
  s.acknowledgeError();
  assert.equal(s.getSnapshot().error, '');
  assert.ok(s.getSnapshot().failures.has('c3'), 'the card keeps its own error');
  await s.send({ keys: ['c3'], label: 'Approve', run: async () => {} });
  assert.equal(s.getSnapshot().failures.size, 0, 'a new attempt clears it');

  s.settle('c6');
  assert.ok(s.getSnapshot().hidden.has('c6'));
  s.unsettle('c6');
  assert.equal(s.getSnapshot().hidden.has('c6'), false);
});

test('api: counts and items are normalised defensively', () => {
  assert.deepEqual(api.normalizeAttentionCounts({ total: 3, older: -1, message: '2', task: 1.7 }), { total: 3, older: 0, message: 0, task: 1, memory: 0, snoozed: 0, agent_blocker: 0 });
  assert.deepEqual(api.normalizeAttentionCounts(null), { total: 0, older: 0, message: 0, task: 0, memory: 0, snoozed: 0, agent_blocker: 0 });
  assert.equal(api.normalizeAttentionCounts({ total: 1, approval: 1 }).approval, 1);
  const approval = { card_id: 'crd_approve', kind: 'approval', details: {}, action_refs: { chain_id: 'chain_1' } };
  assert.equal(api.normalizeAttentionItems([approval], true)[0]?.kind, 'approval');
  assert.equal(api.normalizeAttentionCounts({ total: 1, automation: 1 }).automation, 1);
  assert.equal('automation' in api.normalizeAttentionCounts({ total: 1 }), false, 'an older hub sends no automation count');
  assert.equal(api.normalizeAttentionItems([automationItem('a')], true)[0]?.kind, 'automation');
  assert.deepEqual(api.normalizeAttentionItems([automationItem('a')]), [], 'legacy callers never get an alert they cannot render');
  const items = api.normalizeAttentionItems([taskItem('a'), { card_id: 'x', kind: 'shell', details: {}, action_refs: {} }, null, { kind: 'task' }]);
  assert.deepEqual(items.map((i: any) => i.card_id), ['crd_task_a']);
});

test('task detail: a legacy verify facet renders as a collapsed, read-only record (D2)', async () => {
  const { Provider } = await import('react-redux');
  const { renderToStaticMarkup } = await import('react-dom/server');
  const { TaskDetails } = await import('../src/ui/components/tasks/TaskDetails.tsx');
  const { tasksApi } = await import('../src/ui/api/endpoints/tasks.ts');
  const store = await makeVaultStore();
  const args = { chainId: 'chain_skip', taskId: 'task_skip', attemptNo: 2 };
  await store.dispatch(tasksApi.util.upsertQueryData('fetchTaskFacet', { ...args, kind: 'handoff' }, { facet: { summary: 'ready', skip_verify_reason: 'Suite could not run on this host.' } }));
  await store.dispatch(tasksApi.util.upsertQueryData('fetchTaskFacet', { ...args, kind: 'verify' }, { facet: { exit_code: 0, command: 'npm run check', summary: 'old pass' } }));
  await store.dispatch(tasksApi.util.upsertQueryData('fetchTaskEvents', { chainId: args.chainId, taskId: args.taskId }, {
    events: [{ event_id: 1, kind: 'submitted', actor_kind: 'agent', actor_id: 'inst_w', ts_ms: 1, payload: { attempt_no: 2, skip_verify_reason: 'Suite could not run on this host.' } }],
  }));
  const html = renderToStaticMarkup(React.createElement(Provider, { store, children: React.createElement(TaskDetails, {
    chainId: args.chainId,
    task: { task_id: args.taskId, chain_id: args.chainId, title: 'work', state: 'in_review', attempt_no: 2, brief: { goal: 'g', acceptance: ['a'], verify: 'make test' } as any },
    actions: { busy: false } as any,
  }) }));
  // Collapsed: a <details> without the open attribute, titled as legacy history.
  assert.match(html, /<details data-debug-id="task-details-legacy-verify"(?![^>]*\bopen\b)[^>]*>/);
  assert.match(html, /Legacy verification record/);
  assert.match(html, /npm run check/);
  assert.match(html, /Suite could not run on this host\./);
  // Never an active surface: no pass/fail badge, no warning banner, no re-run.
  assert.doesNotMatch(html, />Passed</);
  assert.doesNotMatch(html, /Verify skipped/);
  assert.doesNotMatch(html, /task-details-verify-skipped/);
  assert.doesNotMatch(html, /Re-run/);
  // A legacy brief.verify is not rendered as the task's command.
  assert.doesNotMatch(html, /make test/);
  // The legacy submit event is history inside the collapsed event details.
  assert.match(html, /data-debug-id="task-timeline-legacy-verify"/);
  store.dispatch(tasksApi.util.resetApiState());
});

test('ws: a burst of attention_changed hints becomes one invalidation', async () => {
  const { handleUserWsEvent } = await import('../src/ui/api/wsInvalidation.ts');
  const { ATTENTION_REFETCH_COALESCE_MS } = await import('../src/ui/api/attentionChanges.ts');
  const actions: any[] = [];
  const dispatch = (a: any) => { if (typeof a !== 'function') actions.push(a); return a; };
  for (let i = 0; i < 4; i += 1) handleUserWsEvent(dispatch, { type: 'attention_changed', kinds: ['task'] });
  const invalidations = () => actions.filter((a) => String(a?.type || '').endsWith('invalidateTags'));
  assert.equal(invalidations().length, 0, 'nothing until the burst settles');
  await new Promise((r) => setTimeout(r, ATTENTION_REFETCH_COALESCE_MS + 30));
  assert.equal(invalidations().length, 1, 'one invalidation for the whole burst');
  assert.deepEqual(invalidations()[0].payload, [{ type: 'Attention', id: 'ALL' }]);
  handleUserWsEvent(dispatch, { type: 'attention_changed', kinds: ['message'] });
  await new Promise((r) => setTimeout(r, ATTENTION_REFETCH_COALESCE_MS + 30));
  assert.equal(invalidations().length, 2, 'a later hint gets its own invalidation');
});

test('status bar: attention pill takes the left slot, rings for unseen items, reads as one number', async () => {
  const { attentionModule } = await import('../src/ui/components/shell/statusBar/modules.tsx');
  const { renderToStaticMarkup } = await import('react-dom/server');
  assert.equal(attentionModule.slot, 'left');
  const base: any = { runningInstances: 0, shells: { shells: 0, previews: 0, capped: false }, shortcutMode: 'normal', renderVaultToggle: () => null };
  assert.equal(attentionModule.render({ compact: false, data: base }), null);
  let opened = 0;
  const render = (attention: any, compact = false) => attentionModule.render({ compact, data: { ...base, attention } }) as any;
  const fresh = render({ total: 3, unseen: true, onOpen: () => { opened += 1; } });
  assert.equal(fresh.props['data-state'], 'waiting');
  assert.equal(fresh.props['data-ring'], 'spinning');
  const freshHtml = renderToStaticMarkup(fresh);
  assert.match(freshHtml, />3 need you</);
  assert.match(freshHtml, /animate-\[spin_2\.5s_linear_infinite\]/, 'the ring spins');
  assert.match(freshHtml, /motion-safe:/, 'only when motion is allowed');
  assert.match(freshHtml, /conic-gradient/);
  fresh.props.onClick();
  assert.equal(opened, 1);
  const seen = render({ total: 3, unseen: false, onOpen: () => {} });
  assert.equal(seen.props['data-ring'], 'static');
  assert.doesNotMatch(renderToStaticMarkup(seen), /animate-/, 'seen: a still ring');
  const clear = render({ total: 0, unseen: false, onOpen: () => {} });
  assert.equal(clear.props['data-state'], 'clear');
  assert.equal(clear.props['data-ring'], 'none');
  assert.match(renderToStaticMarkup(clear), />All clear</);
  assert.match(renderToStaticMarkup(render({ total: 12, unseen: true, onOpen: () => {} }, true)), />12</);
  assert.equal(render({ total: null, unseen: false, onOpen: () => {} }).props['data-state'], 'loading');
});

const button = (h: DeckHarness, label: string) =>
  Array.from(h.dom.window.document.querySelectorAll('button')).find((node: any) =>
    (node.querySelector('[aria-hidden]') ? Array.from(node.childNodes).filter((child: any) => child.getAttribute?.('aria-hidden') !== 'true').map((child: any) => child.textContent).join('') : node.textContent).trim() === label) as HTMLButtonElement | undefined;
const press = (h: DeckHarness, key: string, init: any = {}) => h.act(async () => {
  (h.dom.window.document.activeElement || h.dom.window.document.body).dispatchEvent(new h.dom.window.KeyboardEvent('keydown', { key, bubbles: true, cancelable: true, ...init }));
});
const menu = async (h: DeckHarness, label: string) => {
  const more = Array.from(h.dom.window.document.querySelectorAll('[aria-label="More actions"]')).find((node: any) => !node.closest('[inert]')) as HTMLElement;
  await h.act(async () => more.click());
  const entry = Array.from(h.dom.window.document.querySelectorAll('[role="menuitem"]')).find((node: any) => node.textContent.trim() === label) as HTMLElement | undefined;
  assert.ok(entry, `Expected menu item: ${label}`);
  await h.act(async () => entry.click());
};
/** A pointer gesture on the shown card; returns after the release. */
const swipe = async (h: DeckHarness, path: Array<[number, number]>, { pointerType = 'touch', on = '[data-attention-card]', end = 'pointerup' } = {}) => {
  const target = h.q(on);
  const fire = (type: string, [x, y]: [number, number]) => h.act(async () => {
    const event = new h.dom.window.MouseEvent(type, { bubbles: true, clientX: x, clientY: y, button: 0 });
    Object.defineProperties(event, { pointerId: { value: 7 }, pointerType: { value: pointerType } });
    target.dispatchEvent(event);
  });
  await fire('pointerdown', path[0]);
  for (const point of path.slice(1)) await fire('pointermove', point);
  await fire(end, path[path.length - 1]);
};
const settle = (h: DeckHarness) => h.act(async () => { await new Promise((r) => setTimeout(r, 20)); });
const posts = (h: DeckHarness) => h.hits.filter((hit) => !hit.startsWith('GET'));
const click = async (h: DeckHarness, label: string) => {
  const target = button(h, label);
  assert.ok(target, `Expected button: ${label}`);
  await h.act(async () => target.click());
};

test('the deck shows one card at a time in urgency order, with tabs, counts, range and no IDs', async () => {
  const items = [
    taskItem('calm', { urgency: 'info', attention_since: '2026-10-16T08:00:00Z' }),
    taskItem('launch', { urgency: 'error', headline: 'Review task_secret_launch', gist: ['Pilot first.', 'Rollback ready.', 'No expected downtime.', 'Do not render this fourth line.'] }),
    memoryItem('a', { memory_group: 'chain_secret_id' }), memoryItem('b', { memory_group: 'chain_secret_id' }),
  ].sort(model.compareUrgency);
  await withDeck(items, async (h) => {
    assert.deepEqual(Array.from(h.dom.window.document.querySelectorAll('[role="tab"]')).map((node: any) => node.textContent), ['Permissions0', 'Messages0', 'Tickets2', 'Memories2', 'Automations0', 'Assigned0']);
    assert.equal(h.q('[role="tab"][aria-selected="true"]').textContent, 'Tickets2', 'opens on the first tab with cards');
    assert.equal(h.q('[data-debug-id="attention-deck-card"]').querySelectorAll('article').length, 1);
    assert.match(h.text(), /Attention work · soloist #3/, 'the card names its chain');
    assert.match(h.text(), /Pilot first.*Rollback ready.*No expected downtime/);
    assert.doesNotMatch(h.text(), /fourth line|task_secret_launch|chain_secret_id|Snooze|Reviewer|Review calm/);
    assert.match(h.q('[data-debug-id="attention-deck-counter"]').textContent, /1 \/ 2/);
    assert.ok(h.hits.filter((hit) => hit.includes('/attention?')).every((hit) => /since=24h&kind=(message|approval|task)&view=light$/.test(hit)), h.hits.join('\n'));
    await h.act(async () => h.q('[data-debug-id="attention-deck-tab-memory"]').click());
    await h.act(async () => { await new Promise((r) => setTimeout(r, 20)); });
    assert.match(h.text(), /2 memory proposals/);
    assert.match(h.q('[data-debug-id="attention-deck-counter"]').textContent, /1 \/ 1/);
    await h.act(async () => h.q('[data-debug-id="attention-deck-range-7d"]').click());
    await h.act(async () => h.q('[data-debug-id="attention-deck-older"]').click());
    assert.deepEqual(h.ranges, ['7d', 'all']);
  }, { range: '24h' });
});

test('swipe, drag, arrow keys and the pager move between cards and never act', async () => {
  await withDeck([taskItem('one'), taskItem('two'), taskItem('three')], async (h) => {
    const shown = () => h.q('[data-debug-id="attention-deck-card"] h3').textContent;
    assert.equal(shown(), 'Review one');
    await swipe(h, [[200, 100], [150, 102], [100, 104]]);
    assert.equal(shown(), 'Review two', 'left swipe: next');
    await swipe(h, [[100, 100], [160, 98], [210, 98]]);
    assert.equal(shown(), 'Review one', 'right swipe: previous');
    await swipe(h, [[100, 100], [104, 160], [10, 170]]);
    assert.equal(shown(), 'Review one', 'a vertical start stays a scroll');
    await swipe(h, [[200, 100], [100, 100]], { end: 'pointercancel' });
    assert.equal(shown(), 'Review one', 'the browser took the gesture');
    await swipe(h, [[200, 100], [100, 100]], { pointerType: 'mouse', on: '[data-attention-card] [data-card-text]' });
    assert.equal(shown(), 'Review one', 'a mouse press on text selects it');
    await swipe(h, [[200, 100], [100, 100]], { pointerType: 'mouse' });
    assert.equal(shown(), 'Review two', 'a mouse drag on the card moves');
    await swipe(h, [[200, 100], [100, 100]], { on: '[data-attention-card] button' });
    assert.equal(shown(), 'Review two', 'a control is not a drag handle');
    await press(h, 'ArrowRight');
    assert.equal(shown(), 'Review three');
    await press(h, 'ArrowRight');
    assert.equal(shown(), 'Review one', 'wraps');
    await press(h, 'ArrowLeft');
    assert.equal(shown(), 'Review three');
    await h.act(async () => h.q('[data-debug-id="attention-deck-next"]').click());
    assert.equal(shown(), 'Review one');
    await h.act(async () => h.q('[data-debug-id="attention-deck-prev"]').click());
    assert.equal(shown(), 'Review three');
    assert.deepEqual(posts(h), []);
  });
});

test('reduced motion turns the deck animations off', async () => {
  await withDeck([taskItem('one')], async (h) => {
    assert.match(h.q('style').textContent, /prefers-reduced-motion: reduce\) \{ \[data-attention-slide\], \[data-attention-sheet\], \[data-attention-backdrop\] \{ animation: none !important/);
  });
});

test('letter keys run the action bar, once per press, and stay quiet while typing or under a dialog', async () => {
  await withDeck([taskItem('one'), taskItem('two'), taskItem('three')], async (h) => {
    const bar = () => Array.from(h.q('[data-debug-id="attention-deck-dock"]').querySelectorAll('button')).map((node: any) => node.title);
    assert.deepEqual(bar(), ['Approve (A)', 'Request changes (R)', 'Assign (S)', 'Comment (C)', 'Delete (D)', 'Cancel ticket (X)']);
    await press(h, 'a', { repeat: true });
    await press(h, 'd', { metaKey: true });
    assert.deepEqual(posts(h), []);
    await press(h, 'a');
    assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_task_one/accept'], 'sent at once');
    assert.match(h.text(), /Review two/);
    assert.match(h.text(), /Approved/);
    h.later();
    await press(h, 'x');
    assert.match(h.text(), /Cancel ticket\?/);
    await press(h, 'd');
    assert.equal(posts(h).length, 1, 'the dialog owns the keys');
    await press(h, 'Escape');
    assert.doesNotMatch(h.text(), /Cancel ticket\?/);
    assert.equal(h.closed(), 0);
    await press(h, 'c');
    const input = h.q('textarea');
    assert.ok(input);
    await h.act(async () => input.dispatchEvent(new h.dom.window.KeyboardEvent('keydown', { key: 'd', bubbles: true })));
    assert.equal(posts(h).length, 1);
    await press(h, 'Escape');
    assert.equal(h.q('textarea'), null, 'Escape closes the panel first');
    assert.equal(h.closed(), 0);
    await press(h, 'Escape');
    assert.equal(h.closed(), 1);
    assert.equal(posts(h).length, 1);
  });
});

test('number keys answer a live question and M marks it read', async () => {
  await withDeck([messageItem('m')], async (h) => {
    assert.deepEqual(Array.from(h.q('[data-debug-id="attention-deck-dock"]').querySelectorAll('button')).map((node: any) => node.title),
      ['Mark read (M)', 'Assign (S)', 'Delete (D)']);
    await press(h, '9');
    assert.deepEqual(posts(h), []);
    await press(h, '2');
    await settle(h);
    assert.ok(posts(h).some((hit) => hit.endsWith('/chats/chat_secret_id/messages')), posts(h).join('\n'));
    assert.equal(h.writes[0].body, 'Skip it');
  });
  await withDeck([messageItem('m')], async (h) => {
    await press(h, 'm');
    assert.deepEqual(posts(h), ['POST /api/v1/chats/chat_secret_id/read']);
    assert.equal(h.q('[data-attention-card]'), null);
  });
});

test('a number key sends only a choice that is on screen', async () => {
  const item = messageItem('ids', { details: { excerpt: { author_name: '', body: 'Pick', at: '' }, options: ['task_abc123', 'Yes'], other_unread: 0 } });
  await withDeck([item], async (h) => {
    assert.deepEqual(Array.from(h.dom.window.document.querySelectorAll('[data-attention-options] button')).map((node: any) => node.textContent), ['2Yes', 'Other…']);
    await press(h, '1');
    await settle(h);
    assert.deepEqual(posts(h), [], 'an option without a readable label is neither shown nor sent');
    await press(h, '2');
    await settle(h);
    assert.equal(h.writes[0].body, 'Yes', 'the number on the button is the number that sends it');
  });
});

test('Delete sends only the discard at once for every stored kind, without a message', async () => {
  const approval = { card_id: 'crd_approval', kind: 'approval', type: 'approve', headline: 'Save the rule', gist: [], urgency: 'info', attention_since: '2026-10-16T11:00:00Z', action_refs: {}, context: {} };
  const placement = taskItem('placement', { type: 'fix', reason: 'placement' });
  for (const item of [taskItem('t'), placement, messageItem('m'), memoryItem('x'), approval, automationItem('d')]) {
    await withDeck([item], async (h) => {
      await press(h, 'd');
      assert.equal(h.q('[data-attention-card]'), null);
      assert.deepEqual(posts(h), [`POST /api/v1/cards/${item.card_id}/discard`]);
      assert.equal(h.q('[data-debug-id="attention-deck-notice"]').textContent, 'Deleted');
      assert.equal(button(h, 'Undo'), undefined);
    });
    await withDeck([item], async (h) => {
      await press(h, 'd');
      assert.ok(h.q('[data-attention-card]'), 'a refused delete brings the card back');
      assert.match(h.q('[data-debug-id="attention-deck-error-notice"]').textContent, /Delete failed: changed/);
      assert.doesNotMatch(h.text(), /task_secret_gone/);
      assert.match(h.q('[data-debug-id$="-failure"]').textContent, /Delete failed/);
    }, { refuse: /\/discard$/ });
  }
  for (const reason of ['permission', 'terminal_prompt', 'startup']) {
    const blocker = { card_id: 'blk:x', kind: 'agent_blocker', type: 'allow', headline: 'Allow?', gist: [], reason, tool_input_preview: 'ls', action_refs: { agent_instance_id: 'inst_t', blocker_id: 'blk_t' }, context: {} };
    await withDeck([blocker], async (h) => {
      assert.equal(button(h, 'Delete'), undefined);
      await press(h, 'd');
      assert.deepEqual(posts(h), []);
    });
  }
});

test('a fix card shows its launch error as one plain line under the sentence, in deck and tray', async () => {
  const fix = (over: any = {}) => taskItem('fix', {
    type: 'fix', primary_op: 'agent.start', headline: 'Publish the release', gist: ['Its agent is not running.'], hub_options: true,
    options: [{ id: 'start', label: 'Start agent' }, { id: 'cancel', label: 'Cancel ticket' }], ...over,
  });
  const line = (h: DeckHarness) => h.q('[data-debug-id$="-launch-error"]');
  for (const tray of [false, true]) {
    await withDeck([fix({ launch_error: 'exec <b>claude</b>: **denied**\nby agt_secret_worker' })], async (h) => {
      assert.equal(line(h).textContent, 'exec <b>claude</b>: **denied** by');
      assert.ok(line(h).previousElementSibling.textContent.endsWith('Its agent is not running.'), 'right under the sentence');
    }, { tray });
    await withDeck([fix()], async (h) => {
      assert.match(h.text(), /Its agent is not running\./);
      assert.ok(line(h) === null, 'no error, no line');
    }, { tray });
  }
  await withDeck([fix({ launch_error: 'é'.repeat(200) })], async (h) => {
    assert.equal(Array.from(line(h).textContent).length, 160);
  });
});

test('a fix card shows one sentence and its buttons in deck and tray, and each does what it says', async () => {
  const fix = (over: any = {}) => taskItem('fix', {
    type: 'fix', primary_op: 'task.answer', headline: 'Publish the release', gist: ['It was recovered once and failed again: it is out of attempts.'],
    hub_options: true, options: [{ id: 'retry', label: 'Try again' }, { id: 'open', label: 'Open ticket' }, { id: 'cancel', label: 'Cancel ticket' }], ...over,
  });
  const labels = (h: DeckHarness) => Array.from(h.q('[data-attention-options]').querySelectorAll('button')).map((b: any) => b.textContent.replace(/^\d/, ''));
  for (const tray of [false, true]) {
    await withDeck([fix()], async (h) => {
      assert.match(h.text(), /It was recovered once and failed again/);
      assert.deepEqual(labels(h), ['Try again', 'Cancel ticket', 'Other…'], 'the Ticket link already opens it');
      await h.act(async () => h.q('[data-attention-options] button').click());
      const block = fix().action_refs.block_id;
      assert.deepEqual(h.writes.at(-1), block ? { option_id: 'retry', expected_block: block } : { option_id: 'retry' });
      assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_fix/accept'].map((hit) => hit.replace('crd_fix', fix().card_id)));
    }, { tray });
  }
  await withDeck([fix()], async (h) => {
    assert.equal(h.q('[data-debug-id="attention-action-cancel-task"]'), null, 'not twice: the bar leaves out what is a button');
    assert.ok(h.q('[data-debug-id="attention-action-delete"]'));
    await press(h, 'x');
    assert.deepEqual(posts(h), []);
    assert.ok(h.q('[data-debug-id$="-cancel-confirm"]'), 'its letter key stays');
  });
  await withDeck([fix()], async (h) => {
    await press(h, '2');
    assert.deepEqual(posts(h), [], 'Cancel ticket asks first');
    await h.act(async () => h.q('[data-debug-id$="-cancel-confirm"]').click());
    assert.equal(posts(h).filter((hit) => hit.endsWith('/cancel')).length, 1);
  });
  await withDeck([fix()], async (h) => {
    await press(h, 'o');
    assert.deepEqual(posts(h), [], 'Open only navigates');
    assert.equal(h.closed(), 1);
  });
  await withDeck([fix({ primary_op: 'agent.start', options: [{ id: 'start', label: 'Start agent' }, { id: 'open', label: 'Open ticket' }, { id: 'cancel', label: 'Cancel ticket' }] })], async (h) => {
    await press(h, '1');
    assert.equal(posts(h).length, 1);
    assert.equal('option_id' in h.writes.at(-1), false, 'Start runs the card operation, not an answer');
  });
  // A coordinator's own option is always its answer, whatever its id is.
  await withDeck([fix({ hub_options: undefined, options: [{ id: 'cancel', label: 'Use the laptop' }, { id: 'open', label: 'Wait' }] })], async (h) => {
    await press(h, '1');
    assert.equal(posts(h).length, 1);
    assert.equal(h.writes.at(-1).option_id, 'cancel');
  });
  // Offline machine: no answer exists, so nothing is sent.
  await withDeck([fix({ reason: 'placement', primary_op: null, gist: ['Its machine is offline.'], options: [{ id: 'open', label: 'Open ticket' }, { id: 'cancel', label: 'Cancel ticket' }] })], async (h) => {
    assert.deepEqual(labels(h), ['Cancel ticket']);
    await press(h, '1');
    assert.deepEqual(posts(h), []);
  });
  await withDeck([fix()], async (h) => {
    await h.act(async () => h.q('[data-attention-options] button').click());
    assert.ok(h.q('[data-attention-card]'), 'a refused fix comes back');
    assert.match(h.q('[data-debug-id$="-failure"]').textContent, /Try again failed/);
  }, { refuse: /accept/ });
});

test('a second press, a held key and a double tap never act on the next card', async () => {
  const cards = [taskItem('one'), taskItem('two'), taskItem('three')];
  const title = (h: DeckHarness) => h.q('[data-debug-id="attention-deck-card"] h3').textContent;
  await withDeck(cards, async (h) => {
    await press(h, 'd');
    await press(h, 'd', { repeat: true });
    await press(h, 'd');
    await press(h, 'a');
    await press(h, 'o');
    await h.act(async () => h.q('[data-debug-id="attention-action-delete"]').click());
    await h.act(async () => h.q('[aria-label="More actions"]').click());
    assert.equal(h.q('[role="menu"]'), null);
    assert.equal(h.dom.window.location.hash, '');
    assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_task_one/discard']);
    assert.equal(title(h), 'Review two');
    await press(h, 'ArrowRight');
    assert.equal(title(h), 'Review three', 'moving is never held back');
    h.later();
    await press(h, 'd', { repeat: true });
    assert.equal(posts(h).length, 1, 'a held key stays quiet for as long as it is held');
    await press(h, 'd');
    assert.equal(posts(h).at(-1), 'POST /api/v1/cards/crd_task_three/discard', 'a later press is a new decision');
  });
  await withDeck(cards, async (h) => {
    const shownDelete = () => Array.from(h.dom.window.document.querySelectorAll('[data-debug-id$="-approve"]')).find((node: any) => !node.closest('[inert]')) as HTMLElement;
    await h.act(async () => shownDelete().click());
    await h.act(async () => shownDelete().click());
    assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_task_one/accept']);
    h.later();
    await h.act(async () => shownDelete().click());
    assert.equal(posts(h).length, 2);
  }, { tray: true });
  const typed = async (h: DeckHarness) => {
    await press(h, 'c');
    const { Simulate } = await import('react-dom/test-utils');
    await h.act(async () => Simulate.change(h.q('textarea'), { target: { value: 'Looks close' } } as any));
    await click(h, 'Post comment');
    await settle(h);
  };
  await withDeck(cards, async (h) => {
    await typed(h);
    assert.equal(title(h), 'Review two');
    await press(h, 'a');
    assert.equal(posts(h).length, 1, 'nor after a comment moves on');
  });
});

test('every card action is sent so that it survives closing the page', async () => {
  const each: Array<[any, (h: DeckHarness) => Promise<void>]> = [
    [taskItem('t'), (h) => press(h, 'a')],
    [taskItem('t'), (h) => press(h, 'd')],
    [taskItem('t'), async (h) => { await press(h, 'r'); await click(h, 'Address the risks'); }],
    [taskItem('t'), async (h) => { await press(h, 'x'); await h.act(async () => h.q('[data-debug-id$="-cancel-confirm"]').click()); }],
    [messageItem('m'), (h) => press(h, '1')],
    [messageItem('m'), (h) => press(h, 'm')],
    [memoryItem('x'), (h) => press(h, 'x')],
    [{ card_id: 'blk:x', kind: 'agent_blocker', type: 'allow', headline: 'Allow?', gist: [], reason: 'permission', tool_input_preview: 'ls', action_refs: { agent_instance_id: 'inst_t', blocker_id: 'blk_t' }, context: {} }, (h) => press(h, 'a')],
  ];
  for (const [item, act] of each) {
    await withDeck([item], async (h) => {
      await act(h);
      await settle(h);
      assert.ok(h.inits.length > 0);
      assert.ok(h.inits.every((init) => init.keepalive === true), posts(h).join());
    });
  }
  const { cookieMutation } = await import('../src/ui/api/cookieFetch.ts');
  const prev = globalThis.fetch;
  let init: any;
  globalThis.fetch = (async (_url: any, next: any) => { init = next; return jsonResponse({}); }) as any;
  try {
    await cookieMutation('/x', 'POST', { note: 'x'.repeat(70_000) }, { keepalive: true });
    assert.equal(init.keepalive, undefined, 'browsers refuse a large keepalive body');
  } finally { globalThis.fetch = prev; }
});

test('a failure reaches the user after they moved to another card', async () => {
  const permission = (id: string) => ({ card_id: `blk:${id}`, kind: 'agent_blocker', type: 'allow', headline: `Allow ${id}?`, gist: [], reason: 'permission', tool_input_preview: 'ls', action_refs: { agent_instance_id: 'inst_t', blocker_id: `blk_${id}` }, context: {} });
  const cases: Array<[any[], string, RegExp, (h: DeckHarness) => Promise<void>]> = [
    [[messageItem('m'), messageItem('n', { headline: 'Other', action_refs: { conversation_id: 'chat_other', agent_instance_id: 'inst_n', message_id: 'msg_n' } })], 'Reply', /\/messages$/, (h) => press(h, '1')],
    [[permission('one'), permission('two')], 'Allow', /\/resolve$/, (h) => press(h, 'a')],
    [[taskItem('one'), taskItem('two')], 'Request changes', /\/reject$/, async (h) => { await press(h, 'r'); await click(h, 'Address the risks'); }],
  ];
  for (const [items, label, refuse, act] of cases) {
    await withDeck(items, async (h) => {
      const title = () => h.q('[data-debug-id="attention-deck-card"] h3').textContent;
      const first = title();
      h.holdRoutes();
      await act(h);
      await settle(h);
      assert.notEqual(title(), first, 'the card is gone while the request is on its way');
      assert.equal(h.q('[data-debug-id="attention-deck-error-notice"]'), null);
      await h.act(async () => h.releaseRoutes());
      await settle(h);
      assert.notEqual(title(), first, 'the user stays where they are');
      assert.match(h.q('[data-debug-id="attention-deck-error-notice"]').textContent, new RegExp(`^${label} failed: changed`));
      assert.match(h.q('[data-debug-id="attention-deck-counter"]').textContent, /\/ 2/, 'the card is back');
      await press(h, 'ArrowLeft');
      assert.match(h.q('[data-debug-id$="-failure"]').textContent, new RegExp(`^${label} failed`));
    }, { refuse });
  }
});

test('outside the deck a failure is reported by the app toast, even when the tray emptied', async () => {
  await withDeck([taskItem('only')], async (h) => {
    h.holdRoutes();
    await click(h, 'Approve');
    assert.equal(h.q('[data-debug-id="action-tray"]'), null);
    await h.act(async () => h.releaseRoutes());
    await settle(h);
    assert.ok(h.q('[data-debug-id="action-tray"]'));
    assert.match(h.q('[data-debug-id="attention-error-toast"] [role="alert"]').textContent, /^Approve failed: changed/);
    await click(h, 'Dismiss');
    assert.equal(h.q('[data-debug-id="attention-error-toast"]'), null);
  }, { tray: true, refuse: /\/accept$/ });
});

test('a refused typed answer comes back with its draft', async () => {
  await withDeck([taskItem('ask', { type: 'answer', primary_op: 'task.answer', action_refs: { chain_id: 'chain_secret_id', task_id: 'task_secret_ask', block_id: 'b1' } })], async (h) => {
    await press(h, 'a');
    const { Simulate } = await import('react-dom/test-utils');
    await h.act(async () => Simulate.change(h.q('textarea'), { target: { value: 'Second group' } } as any));
    await click(h, 'Send answer');
    await settle(h);
    assert.deepEqual(h.writes, [{ note: 'Second group', expected_block: 'b1' }]);
    assert.equal(h.q('textarea').value, 'Second group');
    assert.match(h.text(), /Answer failed/);
    await press(h, 'Escape');
    assert.equal(h.q('textarea'), null);
    assert.equal(h.q('[data-debug-id$="-failure"]'), null, 'closing the draft drops it');
  }, { refuse: /\/accept$/ });
});

test('Escape in the More actions menu closes only the menu and returns focus', async () => {
  await withDeck([taskItem('one')], async (h) => {
    const trigger = h.q('[aria-label="More actions"]');
    trigger.focus();
    await h.act(async () => trigger.click());
    assert.equal(h.dom.window.document.activeElement.getAttribute('role'), 'menuitem');
    await press(h, 'd');
    assert.deepEqual(posts(h), [], 'the menu owns the letter keys');
    await press(h, 'Escape');
    assert.equal(h.q('[role="menu"]'), null);
    assert.equal(h.dom.window.document.activeElement, trigger);
    assert.equal(h.closed(), 0);
    await press(h, 'Escape');
    assert.equal(h.closed(), 1);
  });
});

test('the card stays while the deck slides away, and on reopening until the new page arrives', async () => {
  await withDeck([taskItem('one'), taskItem('two')], async (h) => {
    await press(h, 'ArrowRight');
    const reads = () => h.hits.filter((hit) => hit.includes('/attention?')).length;
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    await h.setOpen(false);
    assert.equal(h.q('[data-debug-id="attention-deck-card"] h3').textContent, 'Review two');
    assert.ok(h.q('[data-debug-id="attention-action-approve"]'));
    assert.match(h.q('[data-debug-id="attention-deck-counter"]').textContent, /2 \/ 2/);
    assert.equal(h.q('[data-debug-id="attention-deck-loading"]'), null);
    const before = reads();
    await h.act(async () => { h.store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }])); });
    assert.equal(reads(), before, 'a closing deck keeps no subscription');
    await press(h, 'a');
    assert.ok(h.q('[data-debug-id="attention-deck"]').hasAttribute('inert'));
    assert.deepEqual(posts(h), [], 'and does not act');
    await h.act(async () => { await new Promise((r) => setTimeout(r, 260)); });
    assert.equal(h.q('[data-debug-id="attention-deck"]'), null);
    await h.act(async () => { h.store.dispatch(heimdallApi.util.resetApiState()); });
    h.hold();
    await h.setOpen(true);
    assert.equal(h.q('[data-debug-id="attention-deck-card"] h3').textContent, 'Review two', 'kept although its cache is gone');
    assert.match(h.text(), /Checking/);
    h.serve([taskItem('three')]);
    h.release();
    await settle(h);
    assert.equal(h.q('[data-debug-id="attention-deck-card"] h3').textContent, 'Review three');
  });
});

test('a newer request under a deleted card shows at once', () => {
  const card = taskItem('t');
  assert.notEqual(model.hideKey(card), model.hideKey({ ...card, action_refs: { ...card.action_refs, attempt_no: 3 } }));
  const question = messageItem('m');
  assert.notEqual(model.hideKey(question), model.hideKey({ ...question, action_refs: { ...question.action_refs, message_id: 'msg_next' } }));
  const memory = memoryItem('x');
  assert.notEqual(model.hideKey(memory), model.hideKey({ ...memory, attention_since: '2026-10-17T11:00:00Z' }));
});

test('Messages merges action cards by urgency without a later page landing before a shown row', () => {
  const row = (id: string, urgency: string, at: string) => ({ ...messageItem(id), card_id: id, urgency, attention_since: at });
  const a = row('a', 'warn', '1');
  const b = row('b', 'info', '2');
  const c = row('c', 'info', '1');
  const d = row('d', 'info', '9');
  assert.deepEqual(model.mergePagedItems([{ items: [a, b], more: false }, { items: [c], more: false }]).map((i: any) => i.card_id), ['a', 'c', 'b']);
  assert.deepEqual(model.mergePagedItems([{ items: [a, b], more: true }, { items: [c, d], more: false }]).map((i: any) => i.card_id), ['a', 'c', 'b']);
});

test('a comment posts without settling the card', async () => {
  await withDeck([taskItem('one')], async (h) => {
    await press(h, 'c');
    const { Simulate } = await import('react-dom/test-utils');
    await h.act(async () => Simulate.change(h.q('textarea'), { target: { value: 'Looks close' } } as any));
    await click(h, 'Post comment');
    await h.act(async () => { await new Promise((r) => setTimeout(r, 20)); });
    assert.deepEqual(posts(h), ['POST /api/v1/task-chains/chain_secret_id/tasks/task_secret_one/comments']);
    assert.match(h.text(), /Review one/);
  });
});

test('the tray shows one card per page with a pager, beside the same card actions', async () => {
  await withDeck([taskItem('one'), messageItem('m'), taskItem('two')], async (h) => {
    assert.match(h.text(), /3 need you/);
    assert.equal(h.q('[data-debug-id="action-tray-page"]').textContent, '1 / 3');
    const inert = () => Array.from(h.dom.window.document.querySelectorAll('[data-debug-id$="-page"][class*="snap-start"]')).map((node: any) => node.hasAttribute('inert'));
    assert.deepEqual(inert(), [false, true, true]);
    assert.equal(h.hits.some((hit) => hit.includes('/messages')), false, 'a page off screen loads no details');
    await h.act(async () => h.q('[data-debug-id="action-tray-next"]').click());
    await h.act(async () => { await new Promise((r) => setTimeout(r, 20)); });
    assert.deepEqual(inert(), [true, false, true]);
    assert.ok(h.hits.some((hit) => hit.includes('/chats/chat_secret_id/messages')));
    assert.deepEqual(posts(h), []);
    await menu(h, 'Delete');
    assert.match(posts(h).join(), /^POST \/api\/v1\/cards\/crd_msg_inst_m\/discard$/);
    assert.equal(h.q('[data-debug-id="action-tray-notice"]').textContent, 'Deleted');
  }, { tray: true });
});

test('desk and tray share the guarded plan actions and the tray scopes before paging', async () => {
  const review = taskItem('desk', {
    plan_refs: [{ label: 'Rollout plan', task_id: 'task_upstream', attempt_no: 4, kind: 'plan' }],
    plan_count: 4,
    plan_stale: true,
  });
  for (const tray of [false, true]) {
    await withDeck([review], async (h) => {
      assert.equal(button(h, 'Approve')?.disabled, true);
      assert.match(h.text(), /The plan changed/);
      assert.match(h.text(), /4 plans/);
      assert.ok(button(h, 'Request changes'));
      const listHit = h.hits.find((hit) => hit.includes('/attention?'));
      assert.match(listHit!, /view=light/);
      assert.equal(listHit!.includes('chain_id=chain_secret_id'), tray);
      assert.doesNotMatch(listHit!, /agent_instance_id=/);
      assert.ok(!h.hits.some((hit) => hit.includes('/facets/')));
      await click(h, 'Rollout plan');
      await settle(h);
      assert.ok(h.hits.some((hit) => hit.endsWith('/tasks/task_upstream/attempts/4/facets/plan')));
      assert.match(h.text(), /Review the pilot rollout/);
      assert.doesNotMatch(h.text(), /task_upstream/);
    }, { tray, routes: { '/facets/plan': { body: { content: 'Review the pilot rollout' } } } });
  }
});

test('request changes sends a preset without a typed comment', async () => {
  await withDeck([taskItem('review')], async (h) => {
    await click(h, 'Request changes');
    await click(h, 'Address the risks');
    assert.ok(h.hits.some((hit) => hit.endsWith('/reject')));
    assert.deepEqual(h.writes.at(-1), { summary: 'Address the risks', expected_attempt_no: 2 });
  });
});

test('Cancel only submits the ticket mutation after confirmation', async () => {
  await withDeck([taskItem('review')], async (h) => {
    await menu(h, 'Cancel ticket…');
    assert.equal(h.hits.some((hit) => hit.includes('/cancel')), false);
    await click(h, 'Keep ticket');
    assert.equal(h.hits.some((hit) => hit.includes('/cancel')), false);
    await menu(h, 'Cancel ticket…');
    await h.act(async () => h.q('[data-debug-id$="-cancel-confirm"]').click());
    assert.equal(h.hits.filter((hit) => hit.includes('/cancel')).length, 1);
  });
});

test('paging restarts after the revision fence instead of appending stale rows', async () => {
  let head = 0;
  const a = taskItem('first');
  const b = taskItem('second');
  await withDeck([a, b], async (h) => {
    await h.act(async () => { await new Promise((r) => setTimeout(r, 40)); });
    assert.equal(head, 2);
    assert.match(h.text(), /Review second/);
    assert.doesNotMatch(h.text(), /Review first|Do not append/);
  }, { page: (url) => {
    const counts = { total: 2, task: head < 2 ? 2 : 1 };
    if (url.searchParams.get('kind') !== 'task') return { counts, items: [] };
    return url.searchParams.has('cursor')
      ? { counts, items: [taskItem('stale', { headline: 'Do not append' })], restart_required: true }
      : ++head === 1 ? { counts, items: [a], next_cursor: 'cursor-a' } : { counts, items: [b] };
  } });
});

test('the next page loads as the user nears the end, not before', async () => {
  const pages = [[taskItem('p1'), taskItem('p2'), taskItem('p3')], [taskItem('p4')]];
  await withDeck(pages.flat(), async (h) => {
    const cursors = () => h.hits.filter((hit) => hit.includes('cursor=')).length;
    assert.equal(cursors(), 0);
    assert.match(h.q('[data-debug-id="attention-deck-counter"]').textContent, /1 \/ 3\+/);
    await press(h, 'ArrowRight');
    await h.act(async () => { await new Promise((r) => setTimeout(r, 30)); });
    assert.equal(cursors(), 1);
    assert.match(h.q('[data-debug-id="attention-deck-counter"]').textContent, /2 \/ 4$/);
  }, { page: (url) => {
    const counts = { total: 4, task: 4 };
    if (url.searchParams.get('kind') !== 'task') return { counts, items: [] };
    return url.searchParams.has('cursor') ? { counts, items: pages[1] } : { counts, items: pages[0], next_cursor: 'c1' };
  } });
});

test('locked screenshots are masked and never launch an artifact request', async () => {
  await withDeck([taskItem('preview', { shots: ['art_fixture'], sealed_title: 'vault:v2:0123456789abcdef:e1:AQID' })], async (h) => {
    assert.match(h.text(), /Encrypted · vault locked/);
    assert.match(h.text(), /Vault locked/);
    assert.equal(h.q('[aria-label="Enlarge screenshot 1"]').disabled, true);
    assert.doesNotMatch(h.text(), /art_fixture|vault:v2/);
    assert.equal(h.hits.some((hit) => hit.includes('/artifacts/')), false);
  });
});

test('permission preview does not fetch details and its scoped expansion preserves the command', async () => {
  const line = '  git reset --hard 1a2b3c4 -- task_runner  dir_name';
  const item = { card_id: 'blk:permission', kind: 'agent_blocker', type: 'allow',
    headline: 'Allow this action?', gist: ['Check the tool input if needed.'],
    reason: 'permission', tool_input_preview: line,
    tool_input_preview_incomplete: true, action_refs: { agent_instance_id: 'inst_test', blocker_id: 'blk_test' }, context: {} };
  await withDeck([item], async (h) => {
    assert.equal(h.hits.some((hit) => hit.endsWith('/blockers')), false);
    assert.equal(h.q('pre').textContent, line, 'first line preserves the hash, names and whitespace');
    assert.match(h.text(), /Preview only/);
    await click(h, 'Show tool input');
    assert.ok(h.hits.some((hit) => hit.endsWith('/agent-instances/inst_test/blockers')));
    assert.equal(h.q('pre').textContent, line + '\n  cmd --owner=[id]');
    assert.match(h.text(), /references are masked/);
    assert.ok(button(h, 'Open agent chat'));
    assert.doesNotMatch(h.text(), /inst_test|blk_test/);
  }, { routes: { '/blockers': { blockers: [{ blocker_id: 'blk_test', kind: 'permission', tool_name: 'Bash', input: { command: line + '\n  cmd --owner=inst_test' } }] } } });
});

test('a superseded message stops offering the old option before the list changes', async () => {
  const item = messageItem('recent');
  await withDeck([item], async (h) => {
    assert.ok(button(h, 'Keep it'));
    const { expireConversationOptions } = await import('../src/ui/api/conversationMessageEvents.ts');
    await h.act(async () => expireConversationOptions('chat_secret_id'));
    assert.equal(button(h, 'Keep it'), undefined);
    assert.equal(button(h, 'Other…'), undefined);
    assert.ok(button(h, 'Chat'), 'the link opens the chat');
    await press(h, 'r');
    assert.equal(h.dom.window.location.hash, '#/conversations/inst_secret_recent');
    assert.equal(h.hits.filter((hit) => hit.startsWith('POST')).length, 0);
  });
});

test('only the visible unlocked card loads thumbnails, which enlarge in an Escape dismissible dialog', async () => {
  const a = taskItem('top', { shots: ['art_visible'] });
  const b = taskItem('bottom', { shots: ['art_offscreen'] });
  await withDeck([a, b], async (h) => {
    assert.equal(h.hits.some((hit) => hit.includes('/artifacts/')), false);
    await h.act(async () => h.reveal(a.card_id, true));
    await h.act(async () => {});
    assert.ok(h.hits.some((hit) => hit.endsWith('/artifacts/art_visible/content')));
    assert.ok(!h.hits.some((hit) => hit.includes('art_offscreen')));
    // Same origin, although the store holds another hub URL.
    assert.match(h.store.getState().chat.session.daemonUrl, /^http:\/\/127\.0\.0\.1:\d+$/);
    assert.deepEqual(h.urls.filter((url) => url.includes('/artifacts/')), ['/api/v1/artifacts/art_visible', '/api/v1/artifacts/art_visible/content']);
    const open = h.q('[aria-label="Enlarge screenshot 1"]');
    assert.ok(open && !open.disabled);
    open.focus();
    await h.act(async () => open.click());
    assert.equal(h.q('[role="dialog"] img[alt="Screenshot 1"]')?.getAttribute('src')?.startsWith('blob:'), true);
    assert.equal(h.dom.window.document.querySelectorAll('[role="dialog"]').length, 2);
    await h.act(async () => h.dom.window.document.activeElement.dispatchEvent(new h.dom.window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true })));
    assert.equal(h.dom.window.document.querySelectorAll('[role="dialog"]').length, 1);
    assert.equal(h.closed(), 0);
    assert.equal(h.dom.window.document.activeElement, open);
    await h.act(async () => h.reveal(a.card_id, true, false));
    assert.equal(h.q('[aria-label="Enlarge screenshot 1"]'), null);
  }, { unlocked: true, controlledVisibility: true, routes: {
    '/artifacts/art_visible': { kind: 'image', content_type: 'image/svg+xml' },
    '/artifacts/art_visible/content': new Response('<svg xmlns="http://www.w3.org/2000/svg"/>', { headers: { 'content-type': 'image/svg+xml' } }),
  } });
});

test('named links route to an owned related ticket, artifact and chat without displaying IDs', async () => {
  const item = taskItem('links', { links: [
    { label: 'Related ticket', ref: 'task:task_related' },
    { label: 'Report', ref: 'artifact://art_report' },
    { label: 'Coordination', ref: 'chat:chat_named' },
  ], link_task_chains: { task_related: 'chain_related' } });
  await withDeck([item], async (h) => {
    assert.doesNotMatch(h.text(), /task_related|art_report|chat_named/);
    await click(h, 'Related ticket');
    assert.equal(h.dom.window.location.hash, '#/chains/chain_related/tasks/task_related');
    await click(h, 'Report');
    assert.equal(h.dom.window.location.hash, '#/library/artifacts/art_report');
    await click(h, 'Coordination');
    assert.equal(h.dom.window.location.hash, '#/conversations/inst_chat');
  }, { routes: { '/chats': [{ conversation_id: 'chat_named', agent_instance_id: 'inst_chat' }] } });
});

test('approval echoes the displayed attempt and a stale response restores the card', async () => {
  await withDeck([taskItem('guard')], async (h) => {
    await click(h, 'Approve');
    assert.deepEqual(h.writes.at(-1), { expected_attempt_no: 2 });
    assert.match(h.text(), /Review guard/);
    assert.match(h.q('[data-debug-id="attention-deck-error-notice"]').textContent, /Approve failed: the task attempt changed/);
  }, { acceptFailures: 1 });
});

test('the Request changes modal keeps the attempt seen before a refetch', async () => {
  const item = taskItem('version');
  await withDeck([item], async (h) => {
    await click(h, 'Request changes');
    h.serve([{ ...item, headline: 'New attempt is ready', action_refs: { ...item.action_refs, attempt_no: 3 } }]);
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    await h.act(async () => { h.store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }])); });
    await settle(h);
    assert.match(h.text(), /New attempt is ready/);
    await click(h, 'Clarify the recommendation');
    assert.deepEqual(h.writes.at(-1), { summary: 'Clarify the recommendation', expected_attempt_no: 2 });
  });
});

test('long gist wraps and reveals any clipped rows without losing the third line', async () => {
  const gist = ['A'.repeat(119) + '.', 'B'.repeat(119) + '.', 'C'.repeat(119) + '.'];
  await withDeck([taskItem('long', { gist })], async (h) => {
    const target = button(h, 'Read full gist');
    assert.equal(target?.getAttribute('aria-expanded'), 'false');
    await click(h, 'Read full gist');
    assert.equal(button(h, 'Show less')?.getAttribute('aria-expanded'), 'true');
    const lines = h.q('#attention-card-crd_task_long-gist').querySelectorAll('p');
    assert.deepEqual(Array.from(lines).map((node: any) => node.textContent), gist);
    assert.ok(Array.from(lines).every((node: any) => !node.classList.contains('truncate')));
  }, { gistOverflow: true, tray: true });
  await withDeck([taskItem('long', { gist })], async (h) => {
    assert.equal(button(h, 'Read full gist'), undefined, 'the deck scrolls instead of clipping');
    assert.ok(h.text().includes(gist[2]));
  }, { gistOverflow: true });
});

test('a memory pick leaves the group open and refreshes after a partial batch success', async () => {
  const a = memoryItem('pick-a', { memory_group: 'chain_secret_id' });
  const b = memoryItem('pick-b', { memory_group: 'chain_secret_id' });
  const c = memoryItem('pick-c', { memory_group: 'chain_secret_id' });
  await withDeck([a, b, c], async (h) => {
    await click(h, 'Open to pick');
    await h.act(async () => h.q(`[data-debug-id="attention-memory-approve-${a.card_id}"]`).click());
    assert.ok(h.q('[data-debug-id="attention-card-crd_mem_mem_secret_pick-b-dialog-memories"]'));
    assert.ok(!h.q(`[data-debug-id="attention-memory-approve-${a.card_id}"]`));
    await h.act(async () => h.dom.window.document.activeElement.dispatchEvent(new h.dom.window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true })));
  });
  await withDeck([a, b], async (h) => {
    const before = h.hits.filter((hit) => hit.includes('/attention?')).length;
    await click(h, 'Approve all');
    assert.equal(posts(h).length, 2);
    h.serve([a]);
    await h.act(async () => { await new Promise((r) => setTimeout(r, 30)); });
    assert.ok(h.hits.filter((hit) => hit.includes('/attention?')).length > before);
    assert.match(h.text(), /Remember pick-a/);
    assert.match(h.q('[data-debug-id$="-failure"]').textContent, /Approve all failed/);
    assert.doesNotMatch(h.text(), /Remember pick-b/);
  }, { acceptFailures: 1 });
});

const actionCard = (extra: any = {}) => ({
  card_id: 'crd_approval', kind: 'approval', type: 'approve', headline: 'Save crd_approval to memory', gist: ['Keeps the rule for later work.'], attention_since: '2026-10-16T11:00:00Z',
  operations: [{ op: 'memory.approve', label: 'Approve' }], operation_labels: ['Approve a memory', 'Create issue crd_approval'], status: 'pending', urgency: 'warn', details: { payload: 'raw_payload' },
  action_refs: { chain_id: 'chain_secret_id', task_id: 'task_secret_approval' }, context: { chain_id: 'chain_secret_id', chain_title: 'Attention work' }, ...extra,
});

test('an action card names each operation, approves, rejects and keeps its context', async () => {
  for (const tray of [false, true]) {
    await withDeck([actionCard()], async (h) => {
      assert.match(h.text(), /Save to memory.*Keeps the rule for later work/);
      assert.deepEqual(Array.from(h.q('[data-debug-id$="-operations"]').querySelectorAll('li')).map((node: any) => node.textContent), ['Approve a memory', 'Create issue']);
      assert.doesNotMatch(h.text(), /raw_payload|memory\.approve|crd_approval|task_secret|chain_secret/);
      if (tray) await menu(h, 'Open context'); else await click(h, 'Open context');
      assert.equal(h.dom.window.location.hash, '#/chains/chain_secret_id/tasks/task_secret_approval');
      assert.deepEqual(posts(h), []);
    }, { tray });
    // A curator's card has no agent waiting in a chat.
    for (const [label, verb] of [['Approve', 'accept'], ['Reject', 'reject']] as const) {
      await withDeck([actionCard()], async (h) => {
        await click(h, label);
        await settle(h);
        assert.deepEqual(posts(h), [`POST /api/v1/cards/crd_approval/${verb}`]);
        assert.equal(h.q('[data-attention-card]'), null);
      }, { tray });
    }
  }
  await withDeck([actionCard()], async (h) => {
    await press(h, 'a');
    await settle(h);
    assert.ok(h.q('[data-attention-card]'), 'a card whose guard refuses comes back');
    assert.match(h.q('[data-debug-id$="-failure"]').textContent, /Approve failed: changed/);
  }, { refuse: /\/accept$/ });
});

test('topic decisions refresh retired cards and keep the refusal visible', async () => {
  const stale = actionCard({
    card_id: 'crd_topic_archive', provider: 'knowledge_topic_change', headline: 'Archive knowledge topic',
    action_refs: {}, context: {}, operation_labels: ['Archive knowledge topic'],
  });
  // The Hub has already removed the legacy duplicates when this response arrives.
  await withDeck([stale, { ...stale, card_id: 'crd_topic_duplicate' }], async (h) => {
    await click(h, 'Approve');
    await settle(h);
    assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_topic_archive/accept']);
    assert.match(h.q('[data-debug-id="attention-deck-error-notice"]').textContent, /This proposal was removed because a knowledge topic changed/);
    assert.ok(!h.q('[data-attention-card]'), 'the deck reloads and does not keep either legacy card');
  }, { decide: () => ({
    remaining: [],
    response: new Response(JSON.stringify({ error: { message: 'This proposal was removed because a knowledge topic changed.' } }), { status: 409 }),
  }) });
  // A true failure on an otherwise pending proposal must leave Reject available.
  await withDeck([stale], async (h) => {
    await click(h, 'Approve');
    await settle(h);
    assert.match(h.q('[data-debug-id="attention-deck-error-notice"]').textContent, /Could not save the topic/);
    h.later();
    await click(h, 'Reject');
    await settle(h);
    assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_topic_archive/accept', 'POST /api/v1/cards/crd_topic_archive/reject']);
    assert.equal(h.q('[data-attention-card]'), null);
    assert.match(h.text(), /Rejected/);
  }, { decide: (verb) => verb === 'accept' ? {
    remaining: [stale],
    response: new Response(JSON.stringify({ error: { message: 'Could not save the topic.' } }), { status: 500 }),
  } : { remaining: [], response: new Response('{}') } });
});

test('Reject and Approve tell the agent that sent the action card; Delete and a refusal do not', async () => {
  const sent = () => actionCard({ action_refs: { chain_id: 'chain_secret_id', agent_instance_id: 'inst_sender' } });
  const routes = { '/chats/by-instance/inst_sender': { conversation_id: 'chat_sender', agent_instance_id: 'inst_sender' } };
  const { decryptVaultText, getActiveVaultKey } = await import('../src/ui/utils/vaultContent.ts');
  for (const [key, tag, verb] of [['x', '[Action Rejected]', 'reject'], ['a', '[Action Approved]', 'accept']] as const) {
    await withDeck([sent()], async (h) => {
      await press(h, key);
      await settle(h);
      await settle(h);
      assert.deepEqual(posts(h), [`POST /api/v1/cards/crd_approval/${verb}`, 'POST /api/v1/chats/chat_sender/messages']);
      const body = await decryptVaultText(h.writes.at(-1).body, getActiveVaultKey()!);
      assert.ok(body.startsWith(`${tag} Action crd_approval (`), body);
      assert.equal(h.writes.at(-1).action_card_id, 'crd_approval', 'the hub can check which decision it reports');
    }, { routes, unlocked: true });
  }
  await withDeck([sent()], async (h) => {
    await press(h, 'd');
    await settle(h);
    assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_approval/discard']);
  }, { routes, unlocked: true });
  await withDeck([sent()], async (h) => {
    await press(h, 'x');
    await settle(h);
    assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_approval/reject'], 'a refused decision is not announced');
  }, { routes, unlocked: true, refuse: /\/reject$/ });
  await withDeck([sent()], async (h) => {
    await press(h, 'x');
    await settle(h);
    await settle(h);
    assert.equal(h.q('[data-attention-card]'), null, 'it was rejected');
    assert.match(h.text(), /Telling the agent failed/);
  }, { routes, unlocked: true, refuse: /\/messages$/ });
});

test('deciding an action card keeps a half-filled question of the same chat', async () => {
  const { Simulate } = await import('react-dom/test-utils');
  const group = { version: 1, questions: [{ id: 'target', text: 'Where?', options: [{ id: 'stage', label: 'Staging' }] }, { id: 'notes', text: 'What to report?', options: [{ id: 'all', label: 'Everything' }] }] };
  const question = messageItem('g', { question_group: group });
  const decision = actionCard({ action_refs: { chain_id: 'chain_secret_id', agent_instance_id: 'inst_secret_g' } });
  const routes = { ...chatRows({ metadata: { multi_question: group } }), '/chats/by-instance/inst_secret_g': { conversation_id: 'chat_secret_id', agent_instance_id: 'inst_secret_g' } };
  const part = (h: DeckHarness, suffix: string) => h.q(`[data-debug-id="attention-card-${question.card_id}-questions-${suffix}"]`);
  for (const key of ['a', 'x']) {
    await withDeck([decision, question], async (h) => {
      await press(h, 'ArrowRight');
      await settle(h);
      await h.act(async () => part(h, 'question-target-option-stage').click());
      await h.act(async () => part(h, 'question-notes-other').click());
      await h.act(async () => Simulate.change(part(h, 'question-notes-custom'), { target: { value: 'Failures only' } } as any));
      await h.act(async () => h.q('[data-debug-id="attention-deck-prev"]').click());
      await settle(h);
      await press(h, key);
      await settle(h);
      await settle(h);
      assert.deepEqual(posts(h), [`POST /api/v1/cards/crd_approval/${key === 'a' ? 'accept' : 'reject'}`, 'POST /api/v1/chats/chat_secret_id/messages']);
      assert.equal(part(h, 'question-target-option-stage').checked, true);
      assert.equal(part(h, 'question-notes-custom').value, 'Failures only');
      h.later();
      await h.act(async () => Simulate.submit(part(h, 'form')));
      await settle(h);
      assert.equal(posts(h).at(-1), `POST /api/v1/cards/${question.card_id}/accept`);
      assert.equal(h.writes.at(-1).expected_message_id, 'msg_secret_id');
    }, { unlocked: true, routes });
  }
});

test('a ticket question linked to a chat message that takes no answer here sends the user to that chat', async () => {
  const linked = taskItem('linked', { type: 'answer', headline: 'Which approach?', primary_op: 'task.answer',
    action_refs: { chain_id: 'chain_secret_id', task_id: 'task_secret_linked', block_id: 'b1', conversation_id: 'chat_secret_id', message_id: 'msg_secret_id', agent_instance_id: 'inst_asker' } });
  await withDeck([linked], async (h) => {
    assert.equal(button(h, 'Answer'), undefined);
    await click(h, 'Open chat to answer');
    assert.equal(h.dom.window.location.hash, '#/conversations/inst_asker');
    assert.equal(h.hits.some((hit) => hit.startsWith('POST')), false);
  });
});

const BODY_ROUTE = (cardId: string, body: string) => ({ [`/attention/${cardId}/body`]: { card_id: cardId, request_key: 'rk1', body } });
const withBody = (id: string, extra: any = {}) => taskItem(id, { has_body: true, request_key: 'rk1', ...extra });

test('an ask body renders as Markdown in deck and tray, below a gist with inline Markdown', async () => {
  const source = '## Plan\n\n- one\n- two\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n> quoted\n\n```js\nlet a = 1;\n```\n\nSee [notes](https://example.com).';
  const item = withBody('md', { gist: ['Pilot **first** in `eu`, see [why](https://example.com/why) <b>x</b>.'] });
  for (const tray of [false, true]) {
    await withDeck([item], async (h) => {
      await settle(h);
      const body = h.q('[data-debug-id$="-body"]');
      for (const tag of ['h2', 'ul li', 'table td', 'blockquote', 'pre code', 'a[href="https://example.com"]']) assert.ok(body.querySelector(tag), tag);
      const gist = h.q('[id$="-gist"]');
      assert.equal(gist.querySelector('strong').textContent, 'first');
      assert.equal(gist.querySelector('code').textContent, 'eu');
      assert.equal(gist.querySelector('a').getAttribute('href'), 'https://example.com/why');
      assert.equal(gist.querySelector('b'), null);
      assert.ok(h.hits.includes(`GET /api/v1/attention/${item.card_id}/body?request_key=rk1`));
    }, { unlocked: true, tray, routes: BODY_ROUTE(item.card_id, source) });
  }
});

test('a body is read only for the shown card, its request and an open vault, and goes when the vault locks', async () => {
  const a = withBody('a');
  const b = withBody('b');
  const routes = { ...BODY_ROUTE(a.card_id, 'Body **of a**'), ...BODY_ROUTE(b.card_id, 'Body of b') };
  for (const tray of [false, true]) {
    await withDeck([a, b], async (h) => {
      const reads = () => h.hits.filter((hit) => hit.includes('/body'));
      assert.equal(reads().length, 0, 'nothing before the card is on screen');
      await h.act(async () => { h.reveal(a.card_id, true); h.reveal(b.card_id, false); });
      await settle(h);
      assert.deepEqual(reads(), [`GET /api/v1/attention/${a.card_id}/body?request_key=rk1`]);
      assert.match(h.text(), /Body of a/);
      await h.act(async () => lockVaultFully(h.store));
      assert.equal(h.q('[data-debug-id$="-body"]'), null);
      assert.doesNotMatch(h.text(), /Body of a/);
    }, { unlocked: true, tray, controlledVisibility: true, routes });
  }
  await withDeck([a, memoryItem('m')], async (h) => {
    assert.ok(!h.hits.some((hit) => /\/body|\/memories\//.test(hit)), 'locked: not even requested');
  }, { routes });
  await withDeck([a], async (h) => {
    await settle(h);
    assert.equal(h.q('[data-debug-id$="-body"]'), null, 'an answer for another request is not shown');
  }, { unlocked: true, routes: { [`/attention/${a.card_id}/body`]: { card_id: a.card_id, request_key: 'rk2', body: 'newer' } } });
});

test('a chat question, a memory and an action card show their own Markdown; permission input stays text', async () => {
  const question = messageItem('q', { details: { excerpt: { author_name: '', body: 'Use **redis**?\n\n- a\n- b', at: '' }, options: ['Yes', 'No'] } });
  await withDeck([question], async (h) => {
    await settle(h);
    assert.equal(h.q('[data-debug-id$="-body"] strong').textContent, 'redis');
    assert.equal(h.q('[id$="-gist"]'), null, 'the line taken from the message is not repeated');
    assert.ok(button(h, 'Yes'));
  }, { unlocked: true });
  const memory = memoryItem('one');
  memory.context.scope = { legacy: false, projects: ['Platform'], templates: ['Reviewer'] };
  await withDeck([memory], async (h) => {
    await settle(h);
    assert.equal(h.q('[data-debug-id$="-body"] strong').textContent, 'CAS');
    assert.match(h.q('article').textContent, /Project Platform · Role Reviewer/);
  }, { unlocked: true, routes: { '/memories/mem_secret_one': { memory_id: 'mem_secret_one', title: 't', body: '## Rule\n\nUse **CAS** writes.' } } });
  const proposal = { card_id: 'crd_approval', kind: 'approval', type: 'approve', headline: 'Archive chains', gist: ['Review it.'], operation_labels: [], action_refs: {}, context: {}, reason: 'approval' };
  await withDeck([proposal], async (h) => {
    await settle(h);
    assert.equal(h.q('[data-debug-id$="-body"] em').textContent, 'done');
  }, { unlocked: true, routes: { '/cards/crd_approval': { card_id: 'crd_approval', rationale: 'They are *done*.', operations: [] } } });
  const text = 'echo "**x**" <b>y</b> `z`';
  await withDeck([{ card_id: 'blk:p', kind: 'agent_blocker', type: 'allow', headline: 'Allow?', gist: ['Check.'], reason: 'permission', tool_input_preview: text, action_refs: { agent_instance_id: 'inst_test', blocker_id: 'blk_test' }, context: {} }], async (h) => {
    assert.equal(h.q('pre').textContent, text);
    assert.equal(h.q('pre').children.length, 0);
    assert.equal(h.q('[data-debug-id$="-body"]'), null);
  }, { unlocked: true });
});

test('a sealed chat question has a plain one-line headline that its body does not repeat', async () => {
  const { encryptVaultText, getActiveVaultKey } = await import('../src/ui/utils/vaultContent.ts');
  const { diagrams } = await import('../src/ui/components/diagramFrame.ts');
  const draw = diagrams.draw;
  diagrams.draw = async () => ({ svg: '<svg/>', width: 40, height: 20 });
  const store = await makeVaultStore();
  await unlockVault(store, '00'.repeat(32));
  const seal = (text: string) => encryptVaultText(text, getActiveVaultKey()!);
  const diagram = '```mermaid\nflowchart LR\nA-->B\n```';
  const cases = [
    { body: `**Deploy** target?\n\n- Staging\n- \`prod\`\n\n${diagram}`, headline: 'Deploy target?', rest: /Staging/ },
    { body: 'Keep it?', headline: 'Keep it?', rest: null },
    // A line that would lose its link, or a block that is no line, stays in the body.
    { body: 'Is [this](https://example.com) fine?', headline: 'Answer the agent', rest: /Is this fine\?/ },
    { body: `${diagram}\n\nFine?`, headline: 'Answer the agent', rest: /Fine\?/ },
  ];
  const sealed: string[] = [];
  for (const { body } of cases) sealed.push(await seal(body));
  const title = await seal('Ticket **title**');
  await lockVaultFully(store);
  try {
    for (const [i, { headline, rest }] of cases.entries()) {
      const extra = { headline: 'Answer the agent', gist: ['The agent is waiting for your reply.'], sealed_title: sealed[i] };
      const linked = taskItem('linked', { ...extra, type: 'answer', primary_op: 'task.answer',
        action_refs: { chain_id: 'chain_secret_id', task_id: 'task_secret_linked', block_id: 'b1', conversation_id: 'chat_secret_id', message_id: 'msg_secret_id', agent_instance_id: 'inst_asker' } });
      for (const item of [messageItem('sealed', extra), linked]) for (const tray of [false, true]) {
        const routes = chatRows({ body: sealed[i], metadata: { options: [] } });
        await withDeck([item], async (h) => {
          await settle(h);
          const text = h.q('[data-debug-id$="-body"]')?.textContent ?? '';
          assert.equal(h.q('h3').textContent, headline);
          if (rest) assert.match(text, rest);
          else assert.equal(text, '');
          assert.ok(!text.includes(headline), 'the body does not repeat the headline');
          await h.act(async () => lockVaultFully(h.store));
          assert.equal(h.q('h3').textContent, 'Encrypted · vault locked');
          assert.ok(!h.text().includes('Deploy target?'));
        }, { unlocked: true, tray, routes });
      }
      await withDeck([messageItem('sealed', extra)], async (h) => {
        assert.equal(h.q('h3').textContent, 'Encrypted · vault locked');
      }, { routes: chatRows({ body: sealed[i], metadata: { options: [] } }) });
    }
    // A ticket's or memory's own sealed title reads as before.
    for (const item of [taskItem('t', { sealed_title: title }), memoryItem('m', { sealed_title: title })]) {
      await withDeck([item], async (h) => {
        await settle(h);
        assert.equal(h.q('h3').textContent, 'Ticket **title**');
      }, { unlocked: true });
    }
  } finally { diagrams.draw = draw; }
});

test('chatLead takes only a short first line that loses nothing as plain text', async () => {
  const { chatLead } = await import('../src/ui/components/attention/compactCardModel.ts');
  for (const [source, headline, rest] of [
    ['## Use `redis`? ##\nBody', 'Use redis?', 'Body\n'],
    ['\n\nA & B <now>?\n- x', 'A & B <now>?', '- x\n'],
    ['Which?\\n\\nOne', 'Which?', '\nOne\n'],
  ] as const) assert.deepEqual(chatLead(source), { headline, rest });
  for (const source of ['', '- one\n- two', '1. one', '> quote', '| A |\n| --- |\n| 1 |', 'A | B\n--- | ---\n1 | 2', '---\n\nx', '    code', '~~~\nx\n~~~',
    'One sentence\nthat goes on.', 'Title\n---', 'See https://example.com', 'See artifact://art_18ecc1223626f74d', 'Check task_18ecc1e82b430fd4?', 'Fix c9d6c229?', 'An **open mark', `${'long '.repeat(20)}?`]) {
    assert.equal(chatLead(source), null, source);
  }
  assert.equal(chatLead('About my_own_ref?', ['my_own_ref']), null);
});

test('hostile Markdown beside Approve adds no control, script or link of its own, and shows no ID', async () => {
  const evil = '<script>window.pwned=1</script><img src=x onerror="window.pwned=1"><button data-artifact-id="art_x">Approve</button>\n\n[a](javascript:window.pwned=1) [b](data:text/html,x) [c](//evil.test) [d](/\\evil.test)\n\nSee chain_18ec90bc75e276ac, task_18ecc1e82b430fd4, c9d6c229 and artifact://art_18ecc1223626f74d\n\n```sh\nrun task_18ecc1e82b430fd4 task_list\n```';
  const item = withBody('evil');
  await withDeck([item], async (h) => {
    await settle(h);
    const body = h.q('[data-debug-id$="-body"]');
    assert.equal(body.querySelector('script, img, [onerror], [onclick], form, input'), null);
    assert.deepEqual([...body.querySelectorAll('a')].map((a: any) => a.getAttribute('href')), ['#/chains/chain_18ec90bc75e276ac']);
    assert.deepEqual([...body.querySelectorAll('button')].map((b: any) => b.textContent), ['Artifact', 'Copy']);
    assert.equal(body.querySelector('a').textContent, 'Chain');
    assert.equal(body.querySelector('pre').textContent, 'run [id] task_list');
    assert.doesNotMatch(body.textContent, /18ec|c9d6c229/);
    assert.equal((h.dom.window as any).pwned, undefined);
    assert.equal(h.hits.some((hit) => hit.startsWith('POST')), false);
  }, { unlocked: true, routes: BODY_ROUTE(item.card_id, evil) });
});

test('dragging a table, code block or diagram never moves the deck; a diagram enlarges in its own dialog', async () => {
  const source = '| A |\n| --- |\n| 1 |\n\n```js\nx\n```\n\n```mermaid\nflowchart LR\nA-->B\n```';
  const { diagrams } = await import('../src/ui/components/diagramFrame.ts');
  const drawn: string[] = [];
  const draw = diagrams.draw;
  diagrams.draw = async (code, theme) => { drawn.push(`${theme} ${code}`); return { svg: '<svg onload="x()"><script>1</script></svg>', width: 40, height: 20 }; };
  const a = withBody('drag');
  const b = taskItem('other');
  try {
    await withDeck([a, b], async (h) => {
      await settle(h);
      const counter = () => h.q('[data-debug-id="attention-deck-counter"] span').textContent;
      const before = counter();
      for (const sel of ['table', 'pre', '.mermaid-diagram-container']) {
        const el = h.q(`[data-debug-id$="-body"] ${sel}`);
        for (const [type, x] of [['pointerdown', 300], ['pointermove', 100], ['pointerup', 20]] as const) {
          const event: any = new h.dom.window.MouseEvent(type, { bubbles: true, clientX: x, clientY: 10 });
          Object.defineProperty(event, 'pointerId', { value: 1 });
          Object.defineProperty(event, 'pointerType', { value: 'touch' });
          await h.act(async () => { el.dispatchEvent(event); });
        }
        assert.equal(counter(), before, sel);
      }
      assert.deepEqual(drawn, ['dark flowchart LR\nA-->B']);
      const image = h.q('[data-debug-id$="-body"] .mermaid-diagram-container').children[0];
      assert.equal(image.tagName, 'IMG', 'the page never holds the SVG itself');
      assert.match(image.src, /^data:image\/svg\+xml/);
      assert.equal(image.alt, 'Diagram: flowchart LR A-->B');
      assert.equal(image.draggable, false);
      assert.equal(h.q('[data-debug-id$="-body"] .mermaid-block').querySelector('svg, script'), null);
      const dialogs = () => h.dom.window.document.querySelectorAll('[role="dialog"]').length;
      const close = async () => h.act(async () => h.dom.window.document.activeElement.dispatchEvent(new h.dom.window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true })));
      const pressOn = async (xs: number[], pointerType: string) => {
        const steps = [['pointerdown', xs[0]], ...xs.slice(1).map((x) => ['pointermove', x]), ['pointerup', xs.at(-1)!], ['click', xs.at(-1)!]] as Array<[string, number]>;
        for (const [type, x] of steps) {
          const event: any = new h.dom.window.MouseEvent(type, { bubbles: true, clientX: x, clientY: 10, detail: type === 'click' ? 1 : 0, buttons: type === 'pointermove' ? 1 : 0 });
          Object.defineProperty(event, 'pointerId', { value: 1 });
          Object.defineProperty(event, 'pointerType', { value: pointerType });
          await h.act(async () => { image.dispatchEvent(event); });
        }
      };
      for (const pointerType of ['mouse', 'touch']) {
        for (const xs of [[300, 200], [300, 200, 300]]) {
          await pressOn(xs, pointerType);
          assert.equal(dialogs(), 1, `${pointerType}: a drag does not open it, also one that ends where it began`);
        }
        await pressOn([300, 302], pointerType);
        assert.equal(dialogs(), 2, `${pointerType}: a click with a shaky hand opens it`);
        await close();
      }
      await pressOn([300, 200], 'mouse');
      await h.act(async () => image.click());
      assert.equal(dialogs(), 2, 'a press without a pointer after a drag opens it');
      await close();
      assert.equal(counter(), before);
      await pressOn([300, 200], 'mouse');
      await click(h, 'Enlarge');
      assert.equal(dialogs(), 2);
      await settle(h);
      assert.ok(h.q('[data-debug-id$="-diagram"] .mermaid-diagram-container[data-mermaid-rendered="true"]'));
      await h.act(async () => h.dom.window.document.activeElement.dispatchEvent(new h.dom.window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true })));
      assert.equal(h.dom.window.document.querySelectorAll('[role="dialog"]').length, 1);
      assert.equal(h.closed(), 0);
    }, { unlocked: true, routes: BODY_ROUTE(a.card_id, source) });
  } finally { diagrams.draw = draw; }
});

test('a patched card with a new request or a new body loads it, and only then', async () => {
  const before = taskItem('patch', { request_key: 'rk0', order: [1, '2026-10-16T10:00:00Z'] });
  let rows = [before];
  const bodies: Record<string, string> = { rk1: 'First body', rk2: 'Second body' };
  const counts = { total: 1, older: 0, message: 0, task: 1, memory: 0, approval: 0, agent_blocker: 0, snoozed: 0 };
  const changes: any = { items: rows, views: [{ counts, card_ids: [before.card_id] }], revision: 1, epoch: 'e1', version: 2 };
  const bodyRoute: any = { card_id: before.card_id, request_key: '', body: '' };
  await withDeck([before], async (h) => {
    const reads = () => h.hits.filter((hit) => hit.includes('/body'));
    const lists = () => h.hits.filter((hit) => hit.includes('/attention?')).length;
    const patch = async (version: number, key: string) => {
      rows = [{ ...before, has_body: true, request_key: key }];
      Object.assign(changes, { items: rows, version });
      Object.assign(bodyRoute, { request_key: key, body: bodies[key] });
      const { queueAttentionChange } = await import('../src/ui/api/attentionChanges.ts');
      await h.act(async () => {
        queueAttentionChange(h.store.dispatch, { epoch: 'e1', from: version - 1, version, cards: [{ card_id: before.card_id, kind: 'task' }] });
        await new Promise((r) => setTimeout(r, 400));
      });
      await settle(h);
    };
    assert.deepEqual(reads(), [], 'no body, no read');
    const listed = lists();
    await patch(2, 'rk1');
    assert.match(h.text(), /First body/, 'has_body became true');
    await patch(3, 'rk2');
    assert.match(h.text(), /Second body/);
    assert.doesNotMatch(h.text(), /First body/);
    await patch(4, 'rk2');
    assert.deepEqual(reads().map((hit) => hit.slice(-3)), ['rk1', 'rk2'], 'the same request is not read again');
    assert.equal(h.hits.filter((hit) => hit.includes('/attention/changes')).length, 3);
    assert.equal(lists(), listed, 'the list was patched, not refetched');
  }, { unlocked: true, page: (url) => ({ counts, items: url.searchParams.get('kind') === 'task' ? rows : [], epoch: 'e1', version: 1 }), routes: { '/attention/changes': changes, [`/attention/${before.card_id}/body`]: bodyRoute } });
});

test('details that did not load say so and can be retried', async () => {
  const item = withBody('fail');
  const answers: any = { [`/attention/${item.card_id}/body`]: new Response('{"error":{"message":"newer request"}}', { status: 409, headers: { 'content-type': 'application/json' } }) };
  await withDeck([item], async (h) => {
    await settle(h);
    assert.match(h.text(), /The details did not load/);
    answers[`/attention/${item.card_id}/body`] = { card_id: item.card_id, request_key: 'rk1', body: 'Now here' };
    await click(h, 'Retry');
    await settle(h);
    assert.match(h.text(), /Now here/);
    assert.doesNotMatch(h.text(), /did not load/);
  }, { unlocked: true, routes: answers });
});

test('resource links read as names, and following one leaves the deck, from the gist too', async () => {
  const item = withBody('names', { gist: ['Open [the board](#/chains/chain_x).'] });
  await withDeck([item], async (h) => {
    await settle(h);
    await settle(h);
    assert.deepEqual([...h.q('[data-debug-id$="-body"]').querySelectorAll('a')].map((a: any) => a.textContent), ['Deck worker', 'worker #4', 'Deck rule']);
    await h.act(async () => h.q('[id$="-gist"] a').click());
    assert.equal(h.closed(), 1);
    await h.act(async () => h.q('[data-debug-id$="-body"] a').click());
    assert.equal(h.closed(), 2);
  }, { unlocked: true, routes: {
    ...BODY_ROUTE(item.card_id, 'agt_18d12f2157c26a1f inst_18eca1144d04840a act_18eca1144d04840b'),
    '/agents/agt_18d12f2157c26a1f': { id: 'agt_18d12f2157c26a1f', name: 'Deck worker' },
    '/agent-instances/inst_18eca1144d04840a': { display_name: 'worker #4' },
    '/actions/act_18eca1144d04840b': { id: 'act_18eca1144d04840b', name: 'Deck rule' },
  } });
});

test('a diagram that cannot be drawn shows its source, and its frame starts only for a shown diagram', async () => {
  const { diagrams, DiagramSyntaxError } = await import('../src/ui/components/diagramFrame.ts');
  const draw = diagrams.draw;
  let calls = 0;
  let fail: Error = new DiagramSyntaxError('bad');
  diagrams.draw = async () => { calls += 1; throw fail; };
  const item = withBody('broken');
  const source = '```mermaid\nflowchart ?? <b>\n```';
  try {
    for (const [error, reason] of [[fail, 'Invalid diagram syntax'], [new Error('timeout'), 'This diagram could not be drawn']] as const) {
      fail = error;
      await withDeck([item], async (h) => {
        assert.equal(calls, 0, 'not for a card that is not shown');
        await h.act(async () => h.reveal(item.card_id, true));
        await settle(h);
        const box = h.q('.mermaid-diagram-container');
        assert.match(box.textContent, new RegExp(reason));
        assert.equal(box.querySelector('pre').textContent, 'flowchart ?? <b>');
      }, { unlocked: true, controlledVisibility: true, routes: BODY_ROUTE(item.card_id, source) });
      calls = 0;
    }
    await withDeck([item], async () => { assert.equal(calls, 0, 'nor while the vault is locked'); }, { routes: BODY_ROUTE(item.card_id, source) });
  } finally { diagrams.draw = draw; }
});

test('a diagram whose image does not decode shows its source', async () => {
  const { diagrams } = await import('../src/ui/components/diagramFrame.ts');
  const draw = diagrams.draw;
  diagrams.draw = async () => ({ svg: '<svg>\u0001</svg>', width: 10, height: 10 });
  const item = withBody('undecodable');
  try {
    await withDeck([item], async (h) => {
      await settle(h);
      const box = h.q('.mermaid-diagram-container');
      assert.equal(box.getAttribute('data-mermaid-rendered'), 'error');
      assert.equal(box.querySelector('img'), null);
      assert.equal(box.querySelector('pre').textContent, 'flowchart LR\nA["a#1;b"]-->B');
    }, { unlocked: true, brokenImages: true, routes: BODY_ROUTE(item.card_id, '```mermaid\nflowchart LR\nA["a#1;b"]-->B\n```') });
  } finally { diagrams.draw = draw; }
});

const askTask = (extra: any = {}) => taskItem('ask', {
  type: 'answer', primary_op: 'task.answer', recommended: 'stage',
  options: [{ id: 'prod', label: 'Production', hint: 'Everyone sees it' }, { id: 'stage', label: 'Staging' }],
  action_refs: { chain_id: 'chain_secret_id', task_id: 'task_secret_ask', block_id: 'b1' }, ...extra,
});

test('a ticket question is answered by its buttons, the recommended one marked; Other… is the only typed path', async () => {
  for (const tray of [false, true]) {
    await withDeck([askTask()], async (h) => {
      const shown = Array.from(h.q('[data-attention-options]').querySelectorAll('button')) as HTMLElement[];
      assert.deepEqual(shown.map((node) => node.textContent!.replace(/^\d/, '')), ['ProductionEveryone sees it', 'StagingRecommended', 'Other…']);
      assert.deepEqual(shown.map((node) => node.dataset.recommended ?? ''), ['', 'true', '']);
      assert.equal(button(h, 'Answer'), undefined);
      assert.equal(h.q('textarea'), null);
      await h.act(async () => shown[1].click());
      assert.deepEqual(h.writes, [{ option_id: 'stage', expected_block: 'b1' }]);
    }, { tray });
  }
  await withDeck([askTask()], async (h) => {
    await press(h, '1');
    assert.deepEqual(h.writes, [{ option_id: 'prod', expected_block: 'b1' }]);
  });
  const { Simulate } = await import('react-dom/test-utils');
  for (const open of [(h: DeckHarness) => click(h, 'Other…'), (h: DeckHarness) => press(h, 'a')]) {
    await withDeck([askTask()], async (h) => {
      await open(h);
      await h.act(async () => Simulate.change(h.q('textarea'), { target: { value: 'The test box' } } as any));
      await click(h, 'Send answer');
      assert.deepEqual(h.writes, [{ note: 'The test box', expected_block: 'b1' }]);
    });
  }
});

const chatRows = (extra: any = {}) => ({ '/chats/chat_secret_id/messages': [{ message_id: 'msg_secret_id', body: 'Which approach?', is_latest_message: true, metadata: { options: ['Keep it', 'Skip it'] }, ...extra }] });

test('a chat question with option ids settles through its card, sealed, also when linked to a ticket', async () => {
  const { decryptVaultText, getActiveVaultKey } = await import('../src/ui/utils/vaultContent.ts');
  const { Simulate } = await import('react-dom/test-utils');
  const options = [{ id: '0', label: 'Keep it' }, { id: '1', label: 'Skip it' }];
  const linked = askTask({ options: [], question_options: options,
    action_refs: { chain_id: 'chain_secret_id', task_id: 'task_secret_ask', block_id: 'b1', conversation_id: 'chat_secret_id', message_id: 'msg_secret_id', agent_instance_id: 'inst_asker' } });
  for (const item of [messageItem('m', { question_options: options }), linked]) {
    await withDeck([item], async (h) => {
      await press(h, '2');
      await settle(h);
      assert.deepEqual(posts(h), [`POST /api/v1/cards/${item.card_id}/accept`]);
      const { note, ...answer } = h.writes[0];
      assert.deepEqual(answer, { expected_message_id: 'msg_secret_id', option_id: '1' });
      assert.equal(await decryptVaultText(note, getActiveVaultKey()!), 'Skip it');
    }, { unlocked: true, routes: chatRows() });
  }
  await withDeck([linked], async (h) => {
    await click(h, 'Other…');
    await h.act(async () => Simulate.change(h.q('textarea'), { target: { value: 'Neither' } } as any));
    await click(h, 'Send answer');
    await settle(h);
    const { note, ...answer } = h.writes[0];
    assert.deepEqual(answer, { expected_message_id: 'msg_secret_id' });
    assert.equal(await decryptVaultText(note, getActiveVaultKey()!), 'Neither');
  }, { unlocked: true, routes: chatRows() });
  await withDeck([linked], async (h) => {
    assert.equal(h.q('[data-attention-options]'), null, 'a locked vault offers no linked answer');
    assert.ok(button(h, 'Open chat to answer'));
  }, { routes: chatRows() });
});

test('grouped questions are answered inside the card and keep a half-filled or refused answer', async () => {
  const { decryptVaultText, getActiveVaultKey } = await import('../src/ui/utils/vaultContent.ts');
  const { Simulate } = await import('react-dom/test-utils');
  const group = { version: 1, questions: [
    { id: 'target', text: 'Where?', options: [{ id: 'stage', label: 'Staging' }, { id: 'prod', label: 'Production' }] },
    { id: 'notes', text: 'What to report?', options: [{ id: 'all', label: 'Everything' }] },
  ] };
  const item = messageItem('g', { question_group: group });
  const routes = chatRows({ metadata: { multi_question: group } });
  const part = (h: DeckHarness, suffix: string) => h.q(`[data-debug-id="attention-card-${item.card_id}-questions-${suffix}"]`);
  const fill = async (h: DeckHarness) => {
    assert.equal(h.q('textarea'), null, 'typing is behind Other…');
    await h.act(async () => part(h, 'question-target-option-stage').click());
    await h.act(async () => part(h, 'question-notes-other').click());
    await h.act(async () => Simulate.change(part(h, 'question-notes-custom'), { target: { value: 'Failures only' } } as any));
  };
  for (const tray of [false, true]) {
    await withDeck([item], async (h) => {
      assert.equal(h.q('[data-attention-options]'), null);
      await fill(h);
      if (!tray) await swipe(h, [[200, 100], [100, 100]], { on: '[data-debug-id$="-questions-form"]' });
      assert.deepEqual(posts(h), []);
      await h.act(async () => Simulate.submit(part(h, 'form')));
      await settle(h);
      assert.deepEqual(posts(h), [`POST /api/v1/cards/${item.card_id}/accept`]);
      const { expected_message_id, question_answer } = h.writes[0];
      assert.equal(expected_message_id, 'msg_secret_id');
      assert.deepEqual(question_answer.answers[0], { question_id: 'target', option_ids: ['stage'] });
      assert.equal(await decryptVaultText(question_answer.answers[1].custom_text, getActiveVaultKey()!), 'Failures only');
      assert.equal(h.q('[data-attention-card]') && part(h, 'form'), null, 'the card hides once the hub has the answers');
    }, { tray, unlocked: true, routes });
  }
  await withDeck([item, messageItem('other', { headline: 'Other', action_refs: { conversation_id: 'chat_other', agent_instance_id: 'inst_o', message_id: 'msg_o' } })], async (h) => {
    await fill(h);
    await h.act(async () => Simulate.submit(part(h, 'form')));
    await settle(h);
    assert.equal(part(h, 'error').textContent, 'task_secret_gone changed');
    assert.equal(button(h, 'Retry answers'), undefined);
    assert.equal(part(h, 'question-notes-custom').matches(':disabled'), false, 'a refused answer can be corrected');
    assert.equal(part(h, 'question-target-option-stage').checked, true);
    await press(h, 'ArrowRight');
    await press(h, 'ArrowLeft');
    await settle(h);
    assert.equal(part(h, 'question-target-option-stage').checked, true, 'kept while another card was shown');
    assert.equal(part(h, 'question-notes-custom').value, 'Failures only');
    const first = h.writes[0].question_answer.idempotency_key;
    await h.act(async () => part(h, 'question-target-option-prod').click());
    await h.act(async () => Simulate.submit(part(h, 'form')));
    await settle(h);
    assert.deepEqual(h.writes[1].question_answer.answers[0].option_ids, ['prod']);
    assert.notEqual(h.writes[1].question_answer.idempotency_key, first);
  }, { unlocked: true, routes, refuse: /\/accept$/ });
  // The hub may have saved it: only the same answer may be sent again, also after another card was shown.
  const lost = new Response(JSON.stringify({ error: { message: 'gateway' } }), { status: 502 });
  await withDeck([item, messageItem('other', { headline: 'Other', action_refs: { conversation_id: 'chat_other', agent_instance_id: 'inst_o', message_id: 'msg_o' } })], async (h) => {
    await fill(h);
    await h.act(async () => Simulate.submit(part(h, 'form')));
    await settle(h);
    await press(h, 'ArrowRight');
    await press(h, 'ArrowLeft');
    await settle(h);
    assert.equal(part(h, 'question-target-option-stage').matches(':disabled'), true);
    await h.act(async () => Simulate.submit(part(h, 'form')));
    await settle(h);
    assert.equal(h.writes[1].question_answer.idempotency_key, h.writes[0].question_answer.idempotency_key);
  }, { unlocked: true, routes: { ...routes, '/accept': lost } });
});

test('typing an answer never reaches the deck\'s keys', async () => {
  const { Simulate } = await import('react-dom/test-utils');
  const group = { version: 1, questions: [{ id: 'notes', text: 'What to report?', options: [{ id: 'all', label: 'Everything' }] }] };
  const item = messageItem('g', { question_group: group });
  const routes = chatRows({ metadata: { multi_question: group } });
  const other = messageItem('other', { headline: 'Other', action_refs: { conversation_id: 'chat_other', agent_instance_id: 'inst_o', message_id: 'msg_o' } });
  const part = (h: DeckHarness, suffix: string) => h.q(`[data-debug-id="attention-card-${item.card_id}-questions-${suffix}"]`);
  const focused = (h: DeckHarness) => h.dom.window.document.activeElement.dataset.debugId;
  const field = `attention-card-${item.card_id}-questions-question-notes-custom`;
  const type = async (h: DeckHarness, value: string) => {
    for (const key of 'dmsx1') await press(h, key);
    await h.act(async () => Simulate.change(part(h, 'question-notes-custom'), { target: { value } } as any));
  };
  await withDeck([item, other], async (h) => {
    part(h, 'question-notes-other').focus();
    await h.act(async () => part(h, 'question-notes-other').click());
    assert.equal(focused(h), field);
    await type(h, 'deploy');
    await type(h, '');
    assert.equal(focused(h), field, 'emptying it keeps the field');
    await type(h, 'deploy');
    // A refreshed card with the same questions keeps the field, its focus and its text.
    h.serve([{ ...item, question_group: structuredClone(group), attention_since: '2026-10-16T11:31:00Z' }, other]);
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    await h.act(async () => { h.store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }])); });
    assert.equal(focused(h), field);
    await settle(h);
    assert.equal(focused(h), field);
    assert.equal(part(h, 'question-notes-custom').value, 'deploy');
    await h.act(async () => h.q('[data-debug-id="attention-deck-next"]').click());
    await h.act(async () => h.q('[data-debug-id="attention-deck-prev"]').click());
    await settle(h);
    assert.notEqual(focused(h), field, 'coming back takes no focus');
    part(h, 'question-notes-custom').focus();
    await type(h, '');
    assert.equal(focused(h), field, 'a kept answer is edited in place too');
    await press(h, 'd');
    assert.deepEqual(posts(h), []);
    // The message is read again: its fields go and come back, with the focus.
    const { chatEndpoints } = await import('../src/ui/api/endpoints/chats.ts');
    const patch = (latest: boolean) => h.act(async () => { h.store.dispatch(chatEndpoints.util.updateQueryData('fetchConversationMessages', { conversationId: 'chat_secret_id' }, (old: any) => { old.messages[0].is_latest_message = latest; })); await new Promise((r) => setTimeout(r, 20)); });
    part(h, 'question-notes-custom').focus();
    await patch(false);
    assert.equal(part(h, 'question-notes-custom') === null, true);
    await patch(true);
    assert.equal(focused(h), field);
    // The question is answered elsewhere mid-word: the field goes, the rest of the word does nothing.
    const { expireConversationOptions } = await import('../src/ui/api/conversationMessageEvents.ts');
    await h.act(async () => expireConversationOptions('chat_secret_id'));
    assert.equal(part(h, 'question-notes-custom') === null, true);
    for (const key of 'dmsx') await press(h, key);
    assert.deepEqual(posts(h), []);
    assert.equal(h.q('[data-debug-id$="-dialog-assign"]') === null, true);
  }, { unlocked: true, routes });
});

const PEOPLE = {
  '/agents': [
    { agent_id: 'agt_coord', name: 'coordinator', state: 'active' }, { agent_id: 'agt_worker', name: 'worker', state: 'active' },
    { agent_id: 'agt_reviewer', name: 'reviewer', state: 'active' }, { agent_id: 'agt_scout', name: 'scout', state: 'active' },
    { agent_id: 'agt_helper', name: 'helper', state: 'active' }, { agent_id: 'agt_gone', name: 'gone', state: 'archived' },
  ],
  '/task-chains/chain_secret_id/fleets': [
    { agent_id: 'agt_worker', effective: { bridge_id: 'brg_lap', provider: 'claude', provider_profile: 'claude', model: 'opus' } },
    { agent_id: 'agt_reviewer', effective: { bridge_id: 'brg_lap', provider: 'claude', provider_profile: 'claude', model: 'opus' } },
    { agent_id: 'agt_scout', effective: { bridge_id: 'brg_lap', provider: 'claude', provider_profile: 'claude', model: 'opus' } },
    { agent_id: 'agt_helper', paused: true },
  ],
  '/task-chains/chain_secret_id': { chain_id: 'chain_secret_id', tasks: [], members: [{ chain_id: 'chain_secret_id', agent_instance_id: 'inst_c', agent_id: 'agt_coord', role: 'coordinator' }] },
  '/tasks/task_secret_one': { task_id: 'task_secret_one', chain_id: 'chain_secret_id', brief: { assignee: 'agt_worker', reviewers: ['agt_reviewer'] } },
  '/bridges': [{ bridge_id: 'brg_desk', label: 'desk', status: 'online', runtime_connected: true }, { bridge_id: 'brg_lap', label: 'laptop', status: 'online', runtime_connected: true }],
  '/bridges/brg_lap/provider-status': { bridge_id: 'brg_lap', providers: [{ provider: 'claude', profile_id: 'claude', display_name: 'Claude', enabled: true, state: 'present', catalog_state: 'active', models: [{ model_id: 'sonnet', state: 'active' }, { model_id: 'opus', state: 'active' }] }] },
  '/launch-defaults': { bridge_id: 'brg_lap', revision: 1, default_runtime: { provider: 'claude', provider_profile: 'claude', model: 'sonnet' }, overrides: [] },
};
const dialog = (h: DeckHarness, suffix: string) => h.q(`[data-debug-id$="-assign-${suffix}"]`);

test('who can take a card: the hub\'s refusals are left out and an agent of the chain is suggested', async () => {
  const { assignCandidates, newInstanceDefaults } = await import('../src/ui/components/attention/assignModel.ts');
  const { normalizeFleet } = await import('../src/ui/api/endpoints/taskChains.ts');
  const who = (item: any) => {
    const { suggested, inChain, others } = assignCandidates({ item, agents: PEOPLE['/agents'], fleets: PEOPLE['/task-chains/chain_secret_id/fleets'].map(normalizeFleet),
      coordinatorAgentId: 'agt_coord', assignee: 'agt_worker', reviewers: ['agt_reviewer'] });
    return [suggested?.name ?? null, inChain.map((a: any) => a.name), others.map((a: any) => a.name)];
  };
  assert.deepEqual(who(taskItem('one')), ['scout', ['scout'], []], 'not the coordinator, the author or a reviewer of a review');
  assert.deepEqual(who(askTask()), ['reviewer', ['reviewer', 'scout', 'worker'], []], 'a question: anyone but the coordinator; never suggest who asks');
  assert.deepEqual(who(taskItem('fix', { type: 'fix' })), ['scout', ['scout', 'worker'], ['coordinator']]);
  assert.deepEqual(who(messageItem('m')), ['reviewer', ['reviewer', 'scout', 'worker'], ['coordinator']]);
  const capabilities: any = [{ provider: 'claude', profile_id: 'claude', models: ['sonnet', 'opus'] }];
  const defaults = (over: any) => newInstanceDefaults({ agentId: 'agt_scout', bridgeId: 'brg_lap', capabilities, ...over })?.model;
  const fleet: any = { effective: { bridge_id: 'brg_lap', provider: 'claude', provider_profile: 'claude', model: 'opus' } };
  const settings: any = { default_runtime: { provider: 'claude', provider_profile: 'claude', model: 'sonnet' }, overrides: [{ agent_id: 'agt_scout', runtime: { provider: 'claude', provider_profile: 'claude', model: 'opus' } }] };
  assert.equal(defaults({ fleet, settings: { ...settings, overrides: [] } }), 'opus', 'what the chain runs it with');
  assert.equal(defaults({ settings }), 'opus', 'the machine\'s setting for this agent');
  assert.equal(defaults({ settings: { ...settings, overrides: [] } }), 'sonnet', 'the machine\'s default');
  assert.equal(defaults({ settings: { overrides: [], default_runtime: { provider: 'gone', provider_profile: 'gone', model: 'x' } } }), 'sonnet', 'never a model the machine does not offer');
  assert.equal(newInstanceDefaults({ agentId: 'a', bridgeId: 'b', capabilities: [] }), null);
});

test('Assign opens on a suggestion, then More, then New instance with machine and model filled in', async () => {
  for (const tray of [false, true]) {
    await withDeck([taskItem('one'), taskItem('two')], async (h) => {
      if (tray) await h.act(async () => h.q('[data-debug-id="attention-card-crd_task_one-assign"]').click()); else await press(h, 's');
      await settle(h);
      assert.deepEqual(posts(h), []);
      assert.equal(dialog(h, 'suggested').textContent, 'Assign to scout');
      assert.equal(dialog(h, 'agent-agt_reviewer'), null);
      await h.act(async () => dialog(h, 'suggested').click());
      await settle(h);
      assert.deepEqual(posts(h), ['POST /api/v1/attention/crd_task_one/assign']);
      const { request_id, ...rest } = h.writes[0];
      assert.ok(request_id);
      assert.deepEqual(rest, { agent_id: 'agt_scout' });
      assert.match(h.text(), /Assigned to scout/);
      assert.equal(dialog(h, 'suggested'), null);
      assert.equal(h.q('[data-debug-id="attention-card-crd_task_one"]'), null, 'the card left this list');
    }, { tray, unlocked: true, routes: PEOPLE });
  }
  await withDeck([askTask()], async (h) => {
    await press(h, 's');
    await settle(h);
    await h.act(async () => dialog(h, 'more').click());
    assert.deepEqual(Array.from(dialog(h, 'more-list').querySelectorAll('button')).map((node: any) => node.textContent), ['scout', 'worker']);
    await h.act(async () => dialog(h, 'new').click());
    await settle(h);
    await settle(h);
    await h.act(async () => dialog(h, 'new-submit').click());
    await settle(h);
    assert.deepEqual(h.writes[0].new_instance, { bridge_id: 'brg_lap', provider: 'claude', provider_profile: 'claude', model: 'opus' });
    assert.equal(h.writes[0].agent_id, 'agt_reviewer');
  }, { unlocked: true, routes: PEOPLE });
  await withDeck([taskItem('one')], async (h) => {
    await press(h, 's');
    await settle(h);
    await h.act(async () => dialog(h, 'suggested').click());
    await settle(h);
    assert.equal(dialog(h, 'error').textContent, 'changed', 'the hub\'s words without ids; the dialog and the card stay');
    const first = h.writes[0].request_id;
    await h.act(async () => dialog(h, 'suggested').click());
    await settle(h);
    assert.notEqual(h.writes[1].request_id, first, 'a refused request left nothing to repeat');
    await press(h, 'a');
    assert.equal(posts(h).some((hit) => hit.endsWith('/accept')), false, 'the dialog owns the keys');
    await press(h, 'Escape');
    assert.equal(h.q('[role="dialog"] [data-debug-id$="-assign-suggested"]'), null);
    assert.equal(h.closed(), 0);
  }, { unlocked: true, routes: PEOPLE, refuse: /\/assign$/ });
});

test('focus stays in the Assign dialog, Escape closes only it, and it stays open while sending', async () => {
  const inside = (h: DeckHarness) => h.q('[data-debug-id$="-dialog-assign"]')?.contains(h.dom.window.document.activeElement);
  const use = async (h: DeckHarness, suffix: string) => { dialog(h, suffix).focus(); await h.act(async () => dialog(h, suffix).click()); };
  await withDeck([askTask()], async (h) => {
    await press(h, 's');
    await settle(h);
    await use(h, 'more');
    assert.equal(inside(h), true, 'More is gone, its list has the focus');
    await press(h, 'Escape');
    assert.equal(h.q('[data-debug-id$="-dialog-assign"]') === null, true);
    assert.equal(h.closed(), 0);
    await press(h, 's');
    await settle(h);
    await use(h, 'new');
    await settle(h);
    assert.equal(inside(h), true);
    await use(h, 'back');
    assert.equal(inside(h), true);
    await press(h, 'Escape');
    assert.equal(h.closed(), 0);
  }, { unlocked: true, routes: PEOPLE });
  await withDeck([taskItem('one')], async (h) => {
    await press(h, 's');
    await settle(h);
    h.holdRoutes();
    await use(h, 'suggested');
    assert.equal(inside(h), true, 'the pressed button is disabled while sending');
    assert.equal(h.dom.window.document.activeElement.matches(':disabled'), false);
    await press(h, 'Escape');
    assert.equal(dialog(h, 'close').disabled, true);
    assert.ok(dialog(h, 'suggested'), 'stays open until the hub answered');
    assert.equal(h.closed(), 0);
    await h.act(async () => h.releaseRoutes());
    await settle(h);
    assert.equal(h.dom.window.document.activeElement.textContent, 'changed', 'the refusal has the focus');
    await press(h, 'Escape');
    assert.equal(dialog(h, 'suggested') === null, true);
    assert.equal(h.closed(), 0);
  }, { unlocked: true, routes: PEOPLE, refuse: /\/assign$/ });
});

test('Assign asks for a chain only when the hub needs one', async () => {
  const refusal = new Response(JSON.stringify({ error: { code: 'validation_failed', message: 'choose a chain for this card', details: { code: 'chain_required' } } }), { status: 422, headers: { 'content-type': 'application/json' } });
  const item = messageItem('m');
  const routes: any = { ...PEOPLE, '/assign': refusal, '/task-chains': [{ project_id: '', chains: [{ chain_id: 'chain_a', title: 'Release work', status: 'active' }, { chain_id: 'chain_b', title: 'Old work', status: 'completed' }] }] };
  await withDeck([item], async (h) => {
    await press(h, 's');
    await settle(h);
    assert.equal(dialog(h, 'chain'), null);
    await h.act(async () => dialog(h, 'agent-agt_scout').click());
    await settle(h);
    assert.match(dialog(h, 'error').textContent, /choose a chain/);
    assert.ok(dialog(h, 'chain'));
    assert.equal(dialog(h, 'agent-agt_scout').disabled, true, 'nothing to send until a chain is chosen');
    delete routes['/assign'];
    const trigger = dialog(h, 'chain');
    await h.act(async () => (trigger.querySelector('button') ?? trigger).click());
    const entry = Array.from(h.dom.window.document.querySelectorAll('[role="option"]')) as HTMLElement[];
    assert.deepEqual(entry.map((node) => node.textContent!.trim()).filter((label) => /work/.test(label)), ['Release work']);
    await h.act(async () => entry.find((node) => /Release work/.test(node.textContent!))!.click());
    await h.act(async () => dialog(h, 'agent-agt_scout').click());
    await settle(h);
    assert.equal(h.writes.at(-1).chain_id, 'chain_a');
    assert.equal(h.q('[data-attention-card]'), null);
  }, { unlocked: true, routes });
});

const assignment = (status: string, extra: any = {}) => ({ request_id: 'req_1', status, agent_name: 'scout', work_task_id: 'task_secret_work', ...extra });
const assignedPage = (items: any[]) => (url: URL) => {
  const mine = (item: any) => item.assignment?.status === 'assigned';
  const kind = url.searchParams.get('kind');
  const open = items.filter((item) => !mine(item));
  return { counts: { total: open.length, older: 0, message: open.filter((i) => i.kind === 'message').length, task: open.filter((i) => i.kind === 'task').length, memory: 0, approval: 0, agent_blocker: 0, snoozed: 0, assigned: items.filter(mine).length },
    items: kind === 'assigned' ? items.filter(mine) : open.filter((item) => !kind || item.kind === kind) };
};

test('the Assigned tab names the agent and offers Take back; the deck never moves there by itself', async () => {
  const items = [taskItem('mine', { assignment: assignment('assigned') })];
  await withDeck(items, async (h) => {
    assert.match(h.text(), /All clear/);
    assert.equal(h.q('[data-debug-id="attention-deck-tab-assigned"]').textContent, 'Assigned1');
    assert.equal(h.q('[data-debug-id="attention-deck-tab-snoozed"]'), null);
    await h.act(async () => h.q('[data-debug-id="attention-deck-tab-assigned"]').click());
    await settle(h);
    assert.match(h.q('[data-debug-id$="-assigned"][role="status"]').textContent, /With scout, who will report back/);
    assert.deepEqual(Array.from(h.q('[data-debug-id="attention-deck-dock"]').querySelectorAll('button')).map((node: any) => node.title), ['Take back (T)']);
    await press(h, 'a');
    await press(h, 'd');
    assert.deepEqual(posts(h), [], 'an assigned card takes no decision');
    await press(h, 't');
    await settle(h);
    assert.deepEqual(posts(h), ['POST /api/v1/attention/crd_task_mine/take-back']);
    assert.deepEqual(h.writes, [{ request_id: 'req_1' }]);
    assert.match(h.text(), /Taken back/);
  }, { page: assignedPage(items) });
  await withDeck(items, async (h) => {
    await h.act(async () => h.q('[data-debug-id="attention-deck-tab-assigned"]').click());
    await settle(h);
    await press(h, 't');
    await settle(h);
    assert.match(h.q('[data-debug-id$="-failure"]').textContent, /Take back failed: changed/);
  }, { page: assignedPage(items), refuse: /take-back$/ });
});

test('a returned card shows what its agent recommends, marks it, and is still the user\'s to decide', async () => {
  const review = taskItem('back', { assignment: assignment('returned', { recommendation: 'Ship it, the **tests** pass.', recommended_option_id: 'approve' }) });
  for (const tray of [false, true]) {
    await withDeck([review], async (h) => {
      const note = h.q('[data-debug-id$="-recommendation"]');
      assert.match(note.textContent, /scout recommends.*Ship it, the tests pass/);
      const marked = tray ? button(h, 'Approve · Recommended') : h.q('[data-debug-id="attention-action-approve"][data-recommended="true"]');
      assert.ok(marked);
      assert.equal(button(h, 'Take back'), undefined, 'not after it was submitted');
      if (!tray) await press(h, 'r');
      assert.deepEqual(posts(h), []);
    }, { tray, unlocked: true });
  }
  await withDeck([askTask({ recommended: 'prod', assignment: assignment('returned', { recommended_option_id: 'stage' }) })], async (h) => {
    assert.equal(h.dom.window.document.querySelectorAll('[data-attention-options] [data-recommended]').length, 1);
    assert.match(h.q('[data-attention-options] [data-recommended]').textContent, /Staging/);
    assert.match(h.text(), /No reason was given/);
  });
  const { encryptVaultText } = await import('../src/ui/utils/vaultContent.ts');
  const { keyringFromHex } = await import('./helpers/vaultTestKeyring.ts');
  const sealed = await encryptVaultText('Hold it for now.', await keyringFromHex('00'.repeat(32)));
  const locked = taskItem('sealed', { assignment: assignment('returned', { recommendation: sealed }) });
  await withDeck([locked], async (h) => {
    assert.match(h.q('[data-debug-id$="-recommendation"]').textContent, /Encrypted · vault locked/);
    assert.doesNotMatch(h.text(), /vault:/);
  });
  await withDeck([locked], async (h) => {
    await settle(h);
    assert.match(h.q('[data-debug-id$="-recommendation"]').textContent, /Hold it for now/);
  }, { unlocked: true });
});

test('assigning hides a card under its own key, so an assigned, returned or taken-back card is never hidden by it', () => {
  const card = taskItem('t');
  const assigned = { ...card, assignment: assignment('assigned') };
  const returned = { ...card, assignment: assignment('returned') };
  assert.equal(new Set([card, assigned, returned].map(model.hideKey)).size, 3);
  assert.equal(model.requestHideKey(returned), model.hideKey(card));
  assert.equal(model.tabOf(assigned), 'assigned');
  assert.equal(model.tabOf(returned), 'task');
});

test('no button repeats a link shown on the card, and every source stays reachable', async () => {
  const blocker = (reason: string, extra: any = {}) => ({ card_id: 'blk:x', kind: 'agent_blocker', type: 'allow', headline: 'Allow?', gist: [], reason, tool_input_preview: 'ls', action_refs: { agent_instance_id: 'inst_t', blocker_id: 'blk_t' }, context: {}, ...extra });
  const full = [1, 2, 3].map((n) => ({ label: `Report ${n}`, ref: `artifact://art_${n}` }));
  const ticket = '#/chains/chain_secret_id/tasks/';
  const linkedRefs = { chain_id: 'chain_secret_id', task_id: 'task_secret_ask', block_id: 'b1', conversation_id: 'chat_secret_id', message_id: 'msg_secret_id', agent_instance_id: 'inst_asker' };
  // Card, the link that shows its source (none: a button must), the button's label, its letter key, where it leads.
  const cases: Array<[string, any, string | null, string, string, string]> = [
    ['review', taskItem('r'), 'Ticket', 'Open', 'o', `${ticket}task_secret_r`],
    ['review without room for its link', taskItem('r', { links: full }), null, 'Open', 'o', `${ticket}task_secret_r`],
    ['review linking another ticket only', taskItem('r', { links: [...full.slice(0, 2), { label: 'Earlier', ref: 'task:task_other' }] }), null, 'Open', 'o', `${ticket}task_secret_r`],
    ['plan', taskItem('p', { plan_refs: [{ label: 'Plan', task_id: 'task_up', attempt_no: 1, kind: 'plan' }] }), 'Ticket', 'Open', 'o', `${ticket}task_secret_p`],
    ['question', askTask(), 'Ticket', 'Open', 'o', `${ticket}task_secret_ask`],
    ['fix', taskItem('f', { type: 'fix', hub_options: true, options: [{ id: 'retry', label: 'Try again' }, { id: 'open', label: 'Open ticket' }], primary_op: 'task.answer' }), 'Ticket', 'Open ticket', 'o', `${ticket}task_secret_f`],
    ['fix without room for its link', taskItem('f', { links: full, type: 'fix', hub_options: true, options: [{ id: 'retry', label: 'Try again' }, { id: 'open', label: 'Open ticket' }], primary_op: 'task.answer' }), null, 'Open ticket', 'o', `${ticket}task_secret_f`],
    ['placement', taskItem('l', { type: 'fix', reason: 'placement', primary_op: null, hub_options: true, options: [{ id: 'open', label: 'Open ticket' }] }), 'Ticket', 'Open ticket', 'o', `${ticket}task_secret_l?placement=1`],
    ['message', messageItem('m'), 'Chat', 'Open', 'o', '#/conversations/inst_secret_m'],
    ['message without room for its link', messageItem('m', { links: full }), null, 'Open', 'o', '#/conversations/inst_secret_m'],
    ['linked question, its chat not shown', taskItem('ask', { type: 'answer', primary_op: 'task.answer', action_refs: linkedRefs }), null, 'Open chat to answer', 'a', '#/conversations/inst_asker'],
    ['linked question, its chat shown', taskItem('ask', { type: 'answer', primary_op: 'task.answer', action_refs: linkedRefs, links: [{ label: 'Chat', ref: 'chat:chat_secret_id' }] }), 'Chat', 'Open chat to answer', 'a', '#/conversations/inst_asker'],
    ['memory', memoryItem('x'), null, 'Edit', 'e', '#/memory/mem_secret_x/edit'],
    ['action card of a ticket', actionCard(), null, 'Open context', 'o', `${ticket}task_secret_approval`],
    ['action card linking its ticket', actionCard({ links: [{ label: 'Ticket', ref: 'task:task_secret_approval' }] }), 'Ticket', 'Open context', 'o', `${ticket}task_secret_approval`],
    ['action card of an agent', actionCard({ action_refs: { agent_instance_id: 'inst_sender' } }), null, 'Open context', 'o', '#/conversations/inst_sender'],
    ['curator card', actionCard({ action_refs: {}, context: {} }), null, 'Open library', 'o', '#/library'],
    ['permission', blocker('permission'), null, 'Open', 'o', '#/conversations/inst_t'],
    ['startup', blocker('startup'), null, 'Open agent', 'o', '#/conversations/inst_t'],
    ['terminal prompt', blocker('terminal_prompt'), null, 'Open terminal', 'o', '#/conversations/inst_t?panel=terminal'],
    ['terminal prompt with its chat linked', blocker('terminal_prompt', { links: [{ label: 'Chat', ref: 'chat:chat_secret_id' }] }), null, 'Open terminal', 'o', '#/conversations/inst_t?panel=terminal'],
  ];
  for (const [name, item, link, label, key, target] of cases) {
    for (const tray of [false, true]) {
      await withDeck([item], async (h) => {
        const controls = async () => {
          const more = h.q('[aria-label="More actions"]');
          if (more) await h.act(async () => more.click());
          return Array.from(h.dom.window.document.querySelectorAll('[aria-label="Card actions"] button, [data-attention-options] button, [role="menuitem"]'))
            .filter((node: any) => [label, 'Open', 'Open ticket', 'Open chat'].includes(Array.from(node.querySelectorAll('span:not([aria-hidden])')).map((n: any) => n.textContent).join('') || node.textContent.replace(/^\d/, '').trim()));
        };
        const shown = (await controls()) as HTMLElement[];
        const chip = Array.from(h.dom.window.document.querySelectorAll('[aria-label="Related links"] button')).find((node: any) => node.textContent === link) as HTMLElement | undefined;
        if (link) {
          assert.deepEqual(shown.map((node) => node.textContent), [], `${name}: no button repeats the link`);
          assert.ok(chip, name);
        } else {
          assert.ok(shown.length, `${name}: a button opens it`);
        }
        await h.act(async () => (chip ?? shown[0]).click());
        assert.equal(h.dom.window.location.hash, target, name);
        assert.deepEqual(posts(h), [], name);
      }, { tray });
    }
    await withDeck([item], async (h) => {
      await press(h, key);
      assert.equal(h.dom.window.location.hash, target, `${name}: its letter key works`);
    });
  }
});

test('Assign is on every card, in the bar and the tray, and only opens its dialog', async () => {
  const blocker = { card_id: 'blk:x', kind: 'agent_blocker', type: 'allow', headline: 'Allow?', gist: [], reason: 'permission', tool_input_preview: 'ls', action_refs: { agent_instance_id: 'inst_t', blocker_id: 'blk_t' }, context: {} };
  const placement = taskItem('placement', { type: 'fix', reason: 'placement' });
  for (const item of [taskItem('t'), askTask(), taskItem('f', { type: 'fix' }), placement, messageItem('m'), memoryItem('x'), actionCard(), blocker, { ...blocker, reason: 'terminal_prompt' }, { ...blocker, reason: 'startup' }]) {
    await withDeck([item], async (h) => {
      assert.ok(h.q('[data-debug-id="attention-action-assign"]'));
      await press(h, 's');
      await settle(h);
      assert.ok(h.q('[data-debug-id$="-dialog-assign"]'), item.card_id);
      assert.deepEqual(posts(h), []);
    }, { routes: PEOPLE });
    await withDeck([item], async (h) => {
      assert.ok(button(h, 'Assign'), item.card_id);
    }, { tray: true });
  }
  const group = [memoryItem('a', { memory_group: 'g' }), memoryItem('b', { memory_group: 'g' })];
  await withDeck(group, async (h) => {
    await press(h, 's');
    await h.act(async () => h.q(`[data-debug-id="attention-memory-assign-${group[1].card_id}"]`).click());
    await settle(h);
    await h.act(async () => dialog(h, 'suggested').click());
    await settle(h);
    assert.deepEqual(posts(h), [`POST /api/v1/attention/${group[1].card_id}/assign`], 'one proposal of the group');
    assert.match(h.text(), /Remember a/);
    await press(h, 'Escape');
    assert.equal(h.closed(), 1, 'no panel is left open behind it');
  }, { routes: PEOPLE });
});

test('automation alert: its own tab, counted, first when it is the only kind waiting', () => {
  const item = automationItem('a');
  assert.equal(model.tabOf(item), 'automation');
  assert.ok(model.DECK_TABS.some((t: any) => t.id === 'automation' && t.label === 'Automations'));
  const per = model.tabCounts({ total: 1, older: 0, message: 0, task: 0, memory: 0, automation: 1, snoozed: 0, agent_blocker: 0 }, []);
  assert.equal(per.automation, 1);
  assert.equal(model.defaultTab(per), 'automation');
  assert.equal(model.nextLiveTab('memory', per), 'automation');
  // An older hub sends no automation count: the tab is simply empty.
  assert.equal(model.tabCounts({ total: 0, older: 0, message: 0, task: 0, memory: 0, snoozed: 0, agent_blocker: 0 }, []).automation, 0);
  assert.equal(model.requestHideKey(item), `${item.card_id}#${item.attention_since}`, 'a new failure episode shows again at once');
});

test('automation alert names automation, target and reason; Start agent accepts it, in deck and tray', async () => {
  for (const tray of [false, true]) {
    await withDeck([automationItem('a')], async (h) => {
      if (!tray) assert.equal(h.q('[role="tab"][aria-selected="true"]').textContent, 'Automations1');
      assert.match(h.text(), /Automation "Nightly a" failed for Night bot #1/);
      assert.match(h.text(), /Automation · Night bot #1/, 'the source line says what it is');
      assert.match(h.text(), /did not pick up the prompt.*Start the agent, or open the automation.*clears when a run is delivered/);
      assert.doesNotMatch(h.text(), /inst_secret|act_secret|crd_automation/, 'never shows ids');
      assert.ok(button(h, 'Start agent'), 'Start agent offered');
      await click(h, 'Start agent');
      await settle(h);
      assert.deepEqual(posts(h), ['POST /api/v1/cards/crd_automation_act_secret_a_inst_secret/accept']);
      assert.deepEqual(h.writes.at(-1), {}, 'no task guard and no answer: the hub starts the target');
      assert.equal(h.q('[data-attention-card]'), null);
    }, { tray });
  }
  // The hub refuses (the agent is running again, or the launch failed): the card comes back with why.
  await withDeck([automationItem('a')], async (h) => {
    await press(h, 'a');
    await settle(h);
    assert.ok(h.q('[data-attention-card]'), 'a refused start comes back');
    assert.match(h.q('[data-debug-id$="-failure"]').textContent, /Start agent failed/);
  }, { refuse: /\/accept$/ });
});

test('automation alert without a startable target only opens the automation', async () => {
  await withDeck([automationItem('b', { startable: false })], async (h) => {
    assert.equal(button(h, 'Start agent'), undefined);
    assert.match(h.text(), /Open the automation to check its target/);
    await press(h, 'a');
    assert.deepEqual(posts(h), [], 'nothing to start');
    await press(h, 'o');
    assert.deepEqual(posts(h), [], 'Open only navigates');
    assert.equal(h.dom.window.location.hash, '#/actions/act_secret_b');
    assert.equal(h.closed(), 1);
  });
});
