// Task-level token usage model (REQ-TTU-5): normalization of
// GET /tasks/{id}/token-usage and the by_task member of
// GET /task-chains/{id}/token-usage?include=tasks for empty, partial, legacy
// (pre-upgrade, reads 0) and live payloads.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test src/ui/components/taskchain/taskTokenUsageModel.test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { TaskTokenFiguresWire, TaskTokenUsageWire, ChainTaskTokenUsageWire } from '../../api/taskTokenUsage.ts';

const model = await import('./taskTokenUsageModel.ts');

const fig = (input: number, cacheRead: number, cacheWrite: number, output: number, extra: Partial<TaskTokenFiguresWire> = {}): TaskTokenFiguresWire => {
  const total = input + cacheRead + cacheWrite + output;
  return {
    total_tokens: total, tool_calls: 3,
    consumed: { input, cache_read: cacheRead, cache_write: cacheWrite, output, reasoning: 0 },
    cost_usd: 0.5, cost_source: 'estimate', priced_all: true, partial: false,
    cache_share: total ? cacheRead / total : 0,
    ...extra,
  };
};
const ZERO_WIRE = fig(0, 0, 0, 0, { tool_calls: 0, cost_usd: 0, cost_source: 'none' });
const holder = (id: string, f: TaskTokenFiguresWire, live = false) => ({ agent_instance_id: id, display_name: id === 'inst_nameless' ? '' : `${id} name`, figures: f, first_at: '2026-12-23T08:00:00Z', last_at: '2026-12-23T09:00:00Z', live });

// A live task: two attempts, attempt 2 has two reviewers; usage still arriving.
const W1 = fig(1000, 9000, 500, 500);
const W2 = fig(2000, 6000, 0, 2000);
const R1A = fig(100, 800, 0, 100);
const R2A = fig(200, 700, 0, 100);
const R2B = fig(50, 400, 0, 50, { cost_source: 'reported', cost_usd: 0.2 });
const LIVE: TaskTokenUsageWire = {
  task_id: 'task_1', chain_id: 'chain_1',
  total: fig(3350, 16900, 500, 2750),
  work: fig(3000, 15000, 500, 2500),
  review: fig(350, 1900, 0, 250, { cost_source: 'mixed' }),
  reviewers: [
    { agent_id: 'agt_rev_a', agent_name: 'Reviewer A', figures: fig(300, 1500, 0, 200), rounds: [{ attempt_no: 2, figures: R2A }, { attempt_no: 1, figures: R1A }] },
    { agent_id: 'agt_rev_b', agent_name: '', figures: R2B, rounds: [{ attempt_no: 2, figures: R2B }] },
  ],
  // Out of order on purpose: the model sorts ascending.
  attempts: [
    { attempt_no: 2, work: { figures: W2, holders: [holder('inst_w2', W2, true)] }, review: { figures: fig(250, 1100, 0, 150, { cost_source: 'mixed' }), reviewers: [
      { agent_id: 'agt_rev_a', agent_name: 'Reviewer A', figures: R2A, holders: [holder('inst_ra', R2A)] },
      { agent_id: 'agt_rev_b', agent_name: 'Reviewer B', figures: R2B, holders: [holder('inst_nameless', R2B, true)] },
    ] } },
    { attempt_no: 1, work: { figures: W1, holders: [holder('inst_w1', W1)] }, review: { figures: R1A, reviewers: [
      { agent_id: 'agt_rev_a', agent_name: 'Reviewer A', figures: R1A, holders: [holder('inst_ra', R1A)] },
    ] } },
  ],
};

test('live task payload: separate work/review at task, attempt and reviewer level; no waiting figure', () => {
  const u = model.normalizeTaskTokenUsage(LIVE)!;
  assert.equal(u.taskId, 'task_1');
  assert.equal(u.chainId, 'chain_1');
  assert.equal(u.hasData, true);
  assert.equal(u.work.totalTokens, 21000);
  assert.equal(u.review.totalTokens, 2500);
  assert.equal(u.total.totalTokens, 23500, 'hub total (work + review)');
  assert.equal(u.review.costSource, 'mixed');
  assert.equal(u.work.consumed.cacheRead, 15000);
  assert.ok(Math.abs(u.work.cacheShare - 15000 / 21000) < 1e-9);
  assert.equal(JSON.stringify(u).includes('aiting'), false, 'no waiting figure anywhere');

  assert.deepEqual(u.attempts.map((a) => a.attemptNo), [1, 2]);
  const [a1, a2] = u.attempts;
  assert.equal(a1.work.figures.totalTokens, 11000);
  assert.equal(a1.total.totalTokens, 11000 + 1000, 'attempt total = work + review');
  assert.equal(a2.work.holders[0].live, true);
  assert.equal(a2.work.holders[0].name, 'inst_w2 name');
  assert.deepEqual(a2.review.reviewers.map((r) => r.agentId), ['agt_rev_a', 'agt_rev_b']);
  assert.equal(a2.review.reviewers[1].holders[0].name, 'inst_nameless', 'holder name falls back to the instance id');
  assert.equal(a2.total.costSource, 'mixed', 'estimate work + mixed review');

  assert.equal(u.reviewers[1].name, 'agt_rev_b', 'reviewer name falls back to the agent id');
  assert.deepEqual(u.reviewers[0].rounds.map((r) => r.attemptNo), [1, 2], 'rounds sorted by attempt');
  assert.equal(u.reviewers[1].figures.costSource, 'reported');
  assert.equal(u.reviewers[1].figures.costUsd, 0.2);
});

test('{data} envelope is unwrapped like the chain model', () => {
  assert.deepEqual(model.normalizeTaskTokenUsage({ data: LIVE }), model.normalizeTaskTokenUsage(LIVE));
});

test('legacy (pre-upgrade) task reads as 0 with no extra rows', () => {
  const pre: TaskTokenUsageWire = { task_id: 'task_old', chain_id: 'chain_1', total: ZERO_WIRE, work: ZERO_WIRE, review: ZERO_WIRE, reviewers: [], attempts: [] };
  const u = model.normalizeTaskTokenUsage(pre)!;
  assert.equal(u.hasData, false);
  assert.equal(u.total.totalTokens, 0);
  assert.equal(u.work.totalTokens, 0);
  assert.equal(u.review.totalTokens, 0);
  assert.equal(u.total.costUsd, null, 'cost_source none -> no cost');
  assert.equal(u.total.partial, false);
  assert.deepEqual(u.attempts, []);
  assert.deepEqual(u.reviewers, []);
});

test('empty and unusable payloads', () => {
  assert.equal(model.normalizeTaskTokenUsage(null), null);
  assert.equal(model.normalizeTaskTokenUsage(undefined), null);
  assert.equal(model.normalizeTaskTokenUsage([]), null);
  assert.equal(model.normalizeTaskTokenUsage({}), null, 'no task id');
  assert.equal(model.normalizeTaskTokenUsage({ data: {} }), null);
  const bare = model.normalizeTaskTokenUsage({ task_id: 'task_e' })!;
  assert.equal(bare.hasData, false);
  assert.deepEqual(bare.total, model.ZERO_TASK_TOKEN_FIGURES);
  assert.deepEqual(bare.work, model.ZERO_TASK_TOKEN_FIGURES);
  assert.deepEqual(bare.review, model.ZERO_TASK_TOKEN_FIGURES);
  assert.equal(model.normalizeChainTaskTokenUsage(null), null);
  assert.equal(model.normalizeChainTaskTokenUsage({ chain_id: 'c', agents: [] }), null, 'chain payload without by_task (no include / older hub)');
});

test('partial payloads: legacy figure flag, missing members and junk entries', () => {
  const legacy = fig(0, 0, 0, 400, { total_tokens: 90400, partial: true, cost_source: 'none' });
  const u = model.normalizeTaskTokenUsage({
    task_id: 'task_p',
    // no total: derived as work + review
    work: legacy,
    review: { total_tokens: 100, consumed: { input: -5, output: 'x', reasoning: 999 } },
    reviewers: [null, { agent_name: 'no id' }, { agent_id: 'agt_r', figures: null, rounds: [{ attempt_no: 0 }, { attempt_no: 1.9 }] }],
    attempts: [null, { attempt_no: -1 }, { attempt_no: 1 }, { attempt_no: 2, work: { holders: [{}, { agent_instance_id: 'inst_x' }] } }],
  })!;
  assert.equal(u.work.partial, true, 'partial survives (legacy context + output)');
  assert.equal(u.work.costUsd, null);
  assert.equal(u.review.consumed.input, 0, 'negative channel reads 0');
  assert.equal(u.review.consumed.reasoning, 0, 'reasoning is a subset of output');
  assert.equal(u.total.totalTokens, 90500);
  assert.equal(u.total.partial, true);
  assert.equal(u.reviewers.length, 1);
  assert.deepEqual(u.reviewers[0].rounds.map((r) => r.attemptNo), [1]);
  assert.deepEqual(u.attempts.map((a) => a.attemptNo), [1, 2]);
  assert.equal(u.attempts[0].work.figures.totalTokens, 0, 'attempt without members reads 0');
  assert.deepEqual(u.attempts[0].review.reviewers, []);
  assert.deepEqual(u.attempts[1].work.holders.map((h) => h.name), ['inst_x']);
  assert.equal(u.hasData, true);
});

// The chain read with ?include=tasks.
const BY_TASK: ChainTaskTokenUsageWire = {
  tasks: [
    { task_id: 'task_b', title: 'Small', state: 'done', total: fig(10, 90, 0, 0), work: fig(10, 90, 0, 0), review: ZERO_WIRE, attempts: 1 },
    { task_id: 'task_a', title: 'Big', state: 'in_review', total: fig(100, 800, 0, 100), work: fig(80, 600, 0, 70), review: fig(20, 200, 0, 30), attempts: 2 },
    { task_id: 'task_x', title: 'Other chain ticket', state: 'done', task_chain_id: 'chain_2', total: fig(10, 90, 0, 0), work: fig(10, 90, 0, 0), review: ZERO_WIRE, attempts: 1 },
  ],
  work: fig(100, 780, 0, 70),
  review: fig(20, 200, 0, 30),
  no_task: fig(500, 4000, 0, 500),
};

test('by_task: rows by total descending, All tickets sum, Chain (no task), board index', () => {
  const chainPayload = { chain_id: 'chain_1', has_data: true, total: {}, agents: [], by_task: BY_TASK };
  const b = model.normalizeChainTaskTokenUsage({ data: chainPayload })!;
  assert.deepEqual(model.normalizeChainTaskTokenUsage(chainPayload), b, 'whole payload or envelope');
  assert.deepEqual(model.normalizeChainTaskTokenUsage(BY_TASK), b, 'or the by_task member itself');
  assert.deepEqual(b.tasks.map((t) => t.taskId), ['task_a', 'task_b', 'task_x'], 'total desc, then id');
  assert.equal(b.tasks[2].taskChainId, 'chain_2');
  assert.equal(b.tasks[0].taskChainId, '');
  assert.equal(b.tasks[0].work.totalTokens + b.tasks[0].review.totalTokens, b.tasks[0].total.totalTokens);
  assert.equal(b.allTasks.totalTokens, 1200, 'All tickets = work + review sums');
  assert.equal(b.noTask.totalTokens, 5000);
  assert.equal(b.reconciliation, null, 'absent when the sums match');

  const index = model.indexChainTaskTokenRows(b);
  assert.equal(model.taskTokenRowFor(index, 'task_a').attempts, 2);
  const none = model.taskTokenRowFor(index, 'task_new');
  assert.equal(none.total.totalTokens, 0, 'a ticket with no usage reads 0');
  assert.equal(model.workShare(b.tasks[0].work, b.tasks[0].review), 75);
  assert.equal(model.workShare(none.work, none.review), 0);
});

test('by_task on an empty / pre-upgrade chain, and reconciliation with a negative (bug) no_task kept', () => {
  const empty = model.normalizeChainTaskTokenUsage({ by_task: { tasks: [], work: ZERO_WIRE, review: ZERO_WIRE, no_task: fig(500, 0, 0, 0) } })!;
  assert.deepEqual(empty.tasks, []);
  assert.equal(empty.allTasks.totalTokens, 0);
  assert.equal(empty.noTask.totalTokens, 500, 'all of a pre-upgrade chain is Chain (no task)');

  const bug = model.normalizeChainTaskTokenUsage({ tasks: [], no_task: { total_tokens: -40, cost_usd: -0.01, cost_source: 'estimate', consumed: { input: -40 } },
    reconciliation: { chain_total: 100, attributed_total: 140, reset_excess: 0, unexplained: -40 } })!;
  assert.equal(bug.noTask.totalTokens, -40, 'no clamp: the bug is shown');
  assert.equal(bug.noTask.costUsd, -0.01);
  assert.equal(bug.noTask.consumed.input, -40);
  assert.deepEqual(bug.reconciliation, { chainTotal: 100, attributedTotal: 140, resetExcess: 0, unexplained: -40 });
  assert.equal(bug.work.totalTokens, 0, 'missing work/review read 0');
});

test('addTaskTokenFigures: cost source, priced_all, partial and cache share', () => {
  const a = model.normalizeTaskTokenFigures(fig(100, 300, 0, 100, { priced_all: false }));
  const b = model.normalizeTaskTokenFigures(fig(0, 500, 0, 0, { partial: true, cost_source: 'reported', cost_usd: 1 }));
  const s = model.addTaskTokenFigures(a, b);
  assert.equal(s.totalTokens, 1000);
  assert.equal(s.costSource, 'mixed');
  assert.equal(s.costUsd, 1.5);
  assert.equal(s.pricedAll, false);
  assert.equal(s.partial, true);
  assert.equal(s.cacheShare, 0.8);
  const z = model.addTaskTokenFigures(model.ZERO_TASK_TOKEN_FIGURES, model.ZERO_TASK_TOKEN_FIGURES);
  assert.equal(z.costUsd, null);
  assert.equal(z.cacheShare, 0);
});
