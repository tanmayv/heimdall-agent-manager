// Inline review from summary-backed views (chain side panel NEEDS YOU card,
// TaskCard / TaskDetails). `?view=summary` rows omit `requirements`, so the
// verdict binds to `submitted_revision` / `submitted_head` instead; without
// them an amended or resubmitted task failed with "review context is stale".
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_summary_review_binding_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import { installFetchCapture, installWindowShim, makeVaultStore, lockVaultFully } from './helpers/vaultEndpointHarness.ts';

const { tasksApi } = await import('../src/ui/api/endpoints/tasks.ts');
const { reviewBindingContext } = await import('../src/ui/components/tasks/useTaskActions.ts');

const CHAIN = 'chain_review_ctx';

/** A `?view=summary` row as the hub serves it (Task_List_Summary_Wire). */
function summaryRow(id: string, extra: Record<string, unknown> = {}): any {
  return {
    task_id: id, chain_id: CHAIN, title: `Ticket ${id}`, state: 'in_review', priority: 'p1', assignee: 'agt_worker',
    publish_state: 'published', kind: 'task', reviewers: [], depends_on: [], blocked: false, unblocks_dependents: false,
    requires_user_approval: true, user_approved: false, worker: null, review_claims: [], comment_count: 0, attempt_no: 2,
    max_attempts: 5, workflow_execution_no: 0, stage_index: 0, workflow_run_id: '', stage_key: '', bridge_id: '',
    ready_since: '', created_at: '2026-12-01T10:00:00Z', updated_at: '2026-12-01T11:00:00Z', completed_at: '', blocked_on: null,
    ...extra,
  };
}

test('fetchTaskSummaries keeps the review binding and never invents requirements', async () => {
  const cap = installFetchCapture();
  installWindowShim();
  const store = await makeVaultStore();
  try {
    cap.setNextResponse({ data: [
      summaryRow('task_amended', { submitted_revision: 3, submitted_head: 'abc123' }),
      summaryRow('task_plain', { attempt_no: 1, submitted_revision: 1 }),
      summaryRow('task_done', { state: 'done', attempt_no: 1 }),
    ] });
    const res = await store.dispatch(tasksApi.endpoints.fetchTaskSummaries.initiate({ chainId: CHAIN }));
    assert.ok(!res.error, JSON.stringify(res.error));
    cap.find((r) => r.method === 'GET' && r.url.includes(`/task-chains/${CHAIN}/tasks?view=summary`));
    const byId = Object.fromEntries(res.data!.tasks.map((t: any) => [t.task_id, t]));
    assert.equal(byId.task_amended.submitted_revision, 3);
    assert.equal(byId.task_amended.submitted_head, 'abc123');
    assert.equal(byId.task_plain.submitted_revision, 1);
    assert.equal(byId.task_plain.submitted_head, undefined, 'no head is sent when the attempt had none');
    assert.equal(byId.task_done.submitted_revision, undefined);
    for (const t of res.data!.tasks) assert.equal(t.requirements, undefined, `${t.task_id}: summaries carry no partial requirements`);
  } finally {
    await lockVaultFully(store);
  }
});

test('reviewBindingContext prefers the full requirements and falls back to summary scalars', () => {
  const full: any = {
    task_id: 't', attempt_no: 4, submitted_revision: 1, submitted_head: 'summary-head',
    requirements: { revision: 5, submitted_revision: 5, submitted_head: 'detail-head', checkpoint_required: false, acknowledgements: [], history: '', history_truncated: false },
  };
  assert.deepEqual(reviewBindingContext(full), { requirementsRevision: 5, expectedAttemptNo: 4, expectedHead: 'detail-head' });
  // An opened ticket with no head keeps its (empty) head rather than a summary one.
  assert.deepEqual(reviewBindingContext({ ...full, requirements: { ...full.requirements, submitted_head: '' } }).expectedHead, '');
  assert.deepEqual(reviewBindingContext({ ...full, requirements: undefined }), { requirementsRevision: 1, expectedAttemptNo: 4, expectedHead: 'summary-head' });
  assert.deepEqual(reviewBindingContext({ task_id: 't', attempt_no: 2 } as any), { requirementsRevision: undefined, expectedAttemptNo: 2, expectedHead: undefined });
  assert.deepEqual(reviewBindingContext(undefined), { requirementsRevision: undefined, expectedAttemptNo: undefined, expectedHead: undefined });
});

type Dom = {
  dom: any;
  act: (fn: () => unknown) => Promise<void>;
  q: (sel: string) => any;
  reviews: Array<{ path: string; body: any }>;
  settle: () => Promise<void>;
};

/** Renders `element(store)` under jsdom with a real store; `rows` answer `?view=summary`. */
async function withDom(rows: any[], element: (store: any) => React.ReactElement, run: (h: Dom) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const { act } = await import('react');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  // Create the store before the window: RTK captures requestAnimationFrame at
  // creation, and its callbacks must not outlive the closed jsdom window.
  const store = await makeVaultStore();
  const dom = new JSDOM('<!DOCTYPE html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/', pretendToBeVisual: true });
  const saved: any = {};
  for (const k of ['window', 'document', 'HTMLElement', 'Node', 'KeyboardEvent', 'IS_REACT_ACT_ENVIRONMENT', 'fetch']) saved[k] = (globalThis as any)[k];
  (globalThis as any).window = dom.window;
  (globalThis as any).document = dom.window.document;
  (globalThis as any).HTMLElement = dom.window.HTMLElement;
  (globalThis as any).Node = dom.window.Node;
  (globalThis as any).KeyboardEvent = dom.window.KeyboardEvent;
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  // react-dom may keep its legacy input polyfill (see the textarea typing below).
  (dom.window.HTMLElement.prototype as any).attachEvent = () => {};
  (dom.window.HTMLElement.prototype as any).detachEvent = () => {};
  (dom.window.HTMLElement.prototype as any).scrollIntoView = () => {};
  (globalThis as any).CSS ??= { escape: (value: string) => value.replace(/[^\w-]/g, '\\$&') };
  const { Provider } = await import('react-redux');
  const { createRoot } = await import('react-dom/client');
  const reviews: Array<{ path: string; body: any }> = [];
  const json = (body: unknown) => ({
    ok: true, status: 200,
    headers: { get: (h: string) => (h.toLowerCase() === 'content-type' ? 'application/json' : null) },
    text: async () => JSON.stringify(body), json: async () => body,
  });
  (globalThis as any).fetch = async (input: any, init: any = {}) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    const method = String(init?.method || 'GET').toUpperCase();
    if (method === 'POST' && url.pathname.endsWith('/review')) {
      reviews.push({ path: url.pathname, body: JSON.parse(init.body) });
      return json({ data: { task_id: url.pathname.split('/').at(-2), state: 'done' } });
    }
    if (url.pathname.endsWith(`/task-chains/${CHAIN}/tasks`) && url.searchParams.get('view') === 'summary') return json({ data: rows });
    if (url.pathname.endsWith(`/task-chains/${CHAIN}`)) return json({ data: { chain_id: CHAIN, title: 'Review context', members: [], directories: [] } });
    return json({ data: {} });
  };
  const root = createRoot(dom.window.document.getElementById('root')!);
  const settle = () => act(async () => { await new Promise((r) => setTimeout(r, 30)); });
  try {
    await act(async () => { root.render(React.createElement(Provider, { store }, element(store))); });
    await settle();
    await settle();
    await run({ dom, act: (fn) => act(async () => { await fn(); }), q: (sel) => dom.window.document.querySelector(sel), reviews, settle });
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    await act(async () => { await new Promise((r) => setTimeout(r, 50)); });
    dom.window.close();
    for (const [k, v] of Object.entries(saved)) (globalThis as any)[k] = v;
  }
}

/** The review POST body for each binding the hub accepts (see taskchain_read_views_test.odin). */
const CASES = [
  { name: 'amended requirements', row: { attempt_no: 1, submitted_revision: 3, submitted_head: 'abc123' }, body: { requirements_revision: 3, expected_attempt_no: 1, expected_head: 'abc123' } },
  { name: 'resubmitted after a withdrawal', row: { attempt_no: 2, submitted_revision: 2, submitted_head: 'new222' }, body: { requirements_revision: 2, expected_attempt_no: 2, expected_head: 'new222' } },
  { name: 'plain revision 1 without a head', row: { attempt_no: 1, submitted_revision: 1 }, body: { requirements_revision: 1, expected_attempt_no: 1 } },
];

for (const c of CASES) {
  test(`chain side panel NEEDS YOU: inline Approve sends the summary review binding (${c.name})`, async () => {
    const { ChainSidePanel } = await import('../src/ui/components/chat/ChainSidePanel.tsx');
    const row = summaryRow('task_needs_you', c.row);
    await withDom([row], () => React.createElement(ChainSidePanel, { chainId: CHAIN, open: true, onOpenChange: () => {} }), async (h) => {
      const approve = h.q('[data-debug-id="chain-side-panel-approve-task_needs_you"]');
      assert.ok(approve, `the NEEDS YOU card offers Approve; body: ${h.dom.window.document.body.textContent}`);
      await h.act(() => approve.click());
      await h.settle();
      assert.equal(h.reviews.length, 1);
      assert.equal(h.reviews[0].path, `/api/v1/task-chains/${CHAIN}/tasks/task_needs_you/review`);
      assert.deepEqual(h.reviews[0].body, { verdict: 'approve', ...c.body });
    });
  });
}

test('TaskDetails from a summary row: inline Approve and Request changes send the summary review binding', async () => {
  const { TaskDetails } = await import('../src/ui/components/tasks/TaskDetails.tsx');
  const { useTaskActions } = await import('../src/ui/components/tasks/useTaskActions.ts');
  const { normalizeTask } = await import('../src/ui/api/endpoints/tasks.ts');
  // As TaskCard does: actions bound to the summary row, passed to the details.
  const row = summaryRow('task_card', { submitted_revision: 2, submitted_head: 'def456' });
  const task = normalizeTask({ ...row, brief: { goal: 'g', acceptance: ['a'] } });
  function SummaryCard() {
    const actions = useTaskActions(CHAIN, task.task_id, task.title, task);
    return React.createElement(TaskDetails, { chainId: CHAIN, task, actions });
  }
  await withDom([row], () => React.createElement(SummaryCard), async (h) => {
    const block = h.q('[data-debug-id="your-review-block"]');
    assert.ok(block, 'the review decision block renders for an in-review task awaiting you');
    const button = (label: string) => [...block.querySelectorAll('button')].find((b: any) => b.textContent.trim() === label);
    await h.act(() => button('Approve').click());
    await h.settle();
    const binding = { requirements_revision: 2, expected_attempt_no: 2, expected_head: 'def456' };
    assert.deepEqual(h.reviews.map((r) => r.body), [{ verdict: 'approve', ...binding }]);

    const textarea = block.querySelector('[data-debug-id="your-review-composer"] textarea');
    assert.ok(textarea, 'the review composer has a text box');
    await h.act(() => {
      // Whichever change detection react-dom chose when it was first imported
      // in this process (the `input` event, or its focus + keyup fallback when
      // no window existed yet), these events reach it.
      textarea.focus();
      const setter = Object.getOwnPropertyDescriptor(h.dom.window.HTMLTextAreaElement.prototype, 'value')!.set!;
      setter.call(textarea, 'Rename x');
      textarea.dispatchEvent(new h.dom.window.Event('input', { bubbles: true }));
      textarea.dispatchEvent(new h.dom.window.KeyboardEvent('keyup', { bubbles: true, key: 'x' }));
    });
    await h.settle();
    const changes = button('Request changes');
    assert.equal(changes.disabled, false, `Request changes is enabled once findings are typed (text box: ${JSON.stringify(textarea.value)})`);
    await h.act(() => changes.click());
    await h.settle();
    assert.equal(h.reviews.length, 2);
    assert.deepEqual(h.reviews[1].body, { verdict: 'request_changes', findings: ['Rename x'], summary: 'Rename x', ...binding });
    assert.ok(h.reviews.every((r) => r.path === `/api/v1/task-chains/${CHAIN}/tasks/task_card/review`));
  });
});
