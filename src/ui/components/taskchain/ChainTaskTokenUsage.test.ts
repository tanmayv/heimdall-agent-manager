// Chain token usage By task (REQ-TTU-7): the By task / By agent switch, ticket
// rows with separate Work and Review columns, All tickets, one Chain (no task)
// row, and the unchanged chain total (ticket rows + Chain (no task) = chain
// total, the By agent figure); the expanded ticket breakdown; reconciliation
// lines; the By agent view rendered exactly as before; one chain read for the
// side panel, the board and the ticket card; debug ids registered.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test src/ui/components/taskchain/ChainTaskTokenUsage.test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';
import type { ChainTaskTokenUsageWire, TaskTokenFiguresWire, TaskTokenUsageWire } from '../../api/taskTokenUsage.ts';

const view = await import('./ChainTokenUsage.tsx');
const byTaskView = await import('./ChainTaskTokenUsage.tsx');
const chainModel = await import('./chainTokenUsageModel.ts');
const model = await import('./taskTokenUsageModel.ts');

const fig = (input: number, cacheRead: number, cacheWrite: number, output: number, cost: number, extra: Partial<TaskTokenFiguresWire> = {}): TaskTokenFiguresWire => {
  const total = input + cacheRead + cacheWrite + output;
  return {
    total_tokens: total, tool_calls: 1,
    consumed: { input, cache_read: cacheRead, cache_write: cacheWrite, output, reasoning: 0 },
    cost_usd: cost, cost_source: 'estimate', priced_all: true, partial: false,
    cache_share: total ? cacheRead / total : 0,
    ...extra,
  };
};
const ZERO = fig(0, 0, 0, 0, 0, { cost_source: 'none', tool_calls: 0 });

// Three tickets (one with no review yet) and Chain (no task).
const T2W = fig(100_000, 80_000_000, 3_000_000, 1_000_000, 30.1);   // 84.1M
const T2R = fig(20_000, 11_500_000, 400_000, 180_000, 6.69);        // 12.1M
const T3W = fig(50_000, 39_000_000, 1_500_000, 450_000, 14.36);     // 41.0M
const T3R = fig(10_000, 5_300_000, 120_000, 70_000, 3.40);          // 5.5M
const T4W = fig(30_000, 26_800_000, 700_000, 270_000, 9.12);        // 27.8M
const NO_TASK = fig(40_000, 21_000_000, 700_000, 260_000, 7.94);    // 22.0M
const sum = (...f: TaskTokenFiguresWire[]): TaskTokenFiguresWire => fig(
  f.reduce((s, x) => s + x.consumed.input, 0), f.reduce((s, x) => s + x.consumed.cache_read, 0),
  f.reduce((s, x) => s + x.consumed.cache_write, 0), f.reduce((s, x) => s + x.consumed.output, 0),
  Math.round(f.reduce((s, x) => s + x.cost_usd, 0) * 100) / 100,
);
const CHAIN_TOTAL_TOKENS = sum(T2W, T2R, T3W, T3R, T4W, NO_TASK).total_tokens;

// The chain endpoint's Figures (per-run members) for the By agent view and the total.
const chainFig = (total: number, cost: number) => ({
  total_tokens: total, context_tokens: 0, est_tool_tokens: 900, output_tokens: 0, runs: 4, tool_calls: 212,
  consumed: { input: 0, cache_read: total, cache_write: 0, output: 0, reasoning: 0 },
  cost_usd: cost, cost_source: 'estimate', priced_all: true, consumption_runs: 4, legacy_runs: 0,
});

const BY_TASK: ChainTaskTokenUsageWire = {
  tasks: [
    { task_id: 'task_t3', title: 'API + ham-ctl: task token usage', state: 'in_review', total: sum(T3W, T3R), work: T3W, review: T3R, attempts: 1 },
    { task_id: 'task_t2', title: 'Hub: usage buckets + migration', state: 'done', total: sum(T2W, T2R), work: T2W, review: T2R, attempts: 2 },
    { task_id: 'task_t4', title: 'UI: ticket usage panel', state: 'in_progress', total: T4W, work: T4W, review: ZERO, attempts: 1 },
  ],
  work: sum(T2W, T3W, T4W),
  review: sum(T2R, T3R),
  no_task: NO_TASK,
};

const PAYLOAD = {
  chain_id: 'chain_1', has_data: true, instances: 3, instances_with_data: 3, warn_pct: 40, rollover_pct: 70,
  total: chainFig(CHAIN_TOTAL_TOKENS, 86.9),
  agents: [
    { agent_id: 'agt_worker', agent_name: 'Worker', has_data: true, live_instances: 1, lifetime: chainFig(CHAIN_TOTAL_TOKENS - 30_000_000, 60),
      instances: [{ agent_instance_id: 'inst_w', display_name: 'worker #121', runtime_status: 'running', live: true, has_data: true, snapshot_counted: false, lifetime: chainFig(CHAIN_TOTAL_TOKENS - 30_000_000, 60), run_count: 2 }] },
    { agent_id: 'agt_rev', agent_name: 'Reviewer', has_data: true, live_instances: 0, lifetime: chainFig(30_000_000, 26.9),
      instances: [{ agent_instance_id: 'inst_r', display_name: 'reviewer #24', runtime_status: 'stopped', live: false, has_data: true, snapshot_counted: true, lifetime: chainFig(30_000_000, 26.9), run_count: 2 }] },
  ],
  by_task: BY_TASK,
};

async function render(element: any): Promise<string> {
  const React = await import('react');
  const { renderToStaticMarkup } = await import('react-dom/server');
  return renderToStaticMarkup(React.createElement(React.Fragment, null, element));
}

function grouped(payload: unknown, grouping: 'task' | 'agent', extra: Record<string, unknown> = {}) {
  return view.ChainTokenUsageGroupedView({
    usage: chainModel.normalizeChainTokenUsage(payload),
    byTask: model.normalizeChainTaskTokenUsage(payload),
    grouping,
    onGroupingChange: () => {},
    ...extra,
  } as any);
}

/** Text of the element carrying a debug id (first match), without tags. */
function cellText(html: string, id: string): string {
  // <span id><span sr-only>Label </span>value or <span>—</span><span>none</span></span>
  const m = html.match(new RegExp(`data-debug-id="${id}"[^>]*>((?:<span[^>]*>[^<]*</span>|[^<]+)*)</span>`));
  assert.ok(m, `${id} rendered`);
  return m![1].replace(/<[^>]+>/g, '');
}

test('By task is the default: ticket rows with separate Work and Review, All tickets, one Chain (no task) row, then the chain total', async () => {
  const html = await render(grouped(PAYLOAD, 'task'));
  assert.match(html, /data-debug-id="chain-token-usage-grouped"[^>]*data-grouping="task"/);
  assert.match(html, /data-debug-id="chain-token-usage-grouping-task"[^>]*aria-selected="true"|aria-selected="true"[^>]*data-debug-id="chain-token-usage-grouping-task"/);
  assert.match(html, /data-debug-id="chain-token-usage-grouping-agent"/);
  assert.match(html, />By task</);
  assert.match(html, />By agent</);

  // Rows by total descending: TTU-2 (96.2M), TTU-3 (46.5M), TTU-4 (27.8M); formatTokens floors (96M).
  const order = ['task_t2', 'task_t3', 'task_t4'].map((id) => html.indexOf(`data-debug-id="chain-token-usage-task-${id}"`));
  assert.ok(order.every((i) => i > 0) && order[0] < order[1] && order[1] < order[2], 'tickets by total descending');

  assert.equal(cellText(html, 'chain-token-usage-task-task_t2-work'), 'Work 84M');
  assert.equal(cellText(html, 'chain-token-usage-task-task_t2-review'), 'Review 12M');
  assert.equal(cellText(html, 'chain-token-usage-task-task_t2-total'), 'Total 96M');
  assert.equal(cellText(html, 'chain-token-usage-task-task_t4-review'), 'Review —none', 'no review yet: a dash read as none');
  assert.match(html, /Done · 2 attempts · 50% of chain/);
  assert.match(html, /In review · 1 attempt · 24\.2% of chain/);

  assert.equal(cellText(html, 'chain-token-usage-all-tasks-work'), 'Work 152M');
  assert.equal(cellText(html, 'chain-token-usage-all-tasks-review'), 'Review 17M');
  assert.equal(cellText(html, 'chain-token-usage-all-tasks-total'), 'Total 170M');

  assert.equal((html.match(/data-debug-id="chain-token-usage-no-task"/g) || []).length, 1, 'one Chain (no task) row');
  assert.equal(cellText(html, 'chain-token-usage-no-task-work'), 'Work —none', 'Chain (no task) has no work/review split');
  assert.equal(cellText(html, 'chain-token-usage-no-task-review'), 'Review —none');
  assert.equal(cellText(html, 'chain-token-usage-no-task-total'), 'Total 22M');

  // Order: tickets, All tickets, Chain (no task), chain total.
  const allAt = html.indexOf('data-debug-id="chain-token-usage-all-tasks"');
  const noTaskAt = html.indexOf('data-debug-id="chain-token-usage-no-task"');
  const totalAt = html.indexOf('data-debug-id="chain-token-usage-total"');
  assert.ok(order[2] < allAt && allAt < noTaskAt && noTaskAt < totalAt);
  assert.match(html, /data-debug-id="chain-token-usage-total-value"[^>]*>192M</);
  assert.match(html, /data-debug-id="chain-token-usage-by-task-footnote"/);
  assert.match(html, /Ticket rows plus Chain \(no task\) add up to the chain total/);
  // No waiting figure anywhere, no "before tracking" row.
  assert.doesNotMatch(html, /[Ww]aiting<|before tracking/);
});

test('ticket rows + Chain (no task) = the unchanged chain total (the By agent figure)', async () => {
  const usage = chainModel.normalizeChainTokenUsage(PAYLOAD)!;
  const byTask = model.normalizeChainTaskTokenUsage(PAYLOAD)!;
  assert.equal(byTaskView.byTaskSum(byTask), usage.total.totalTokens);
  assert.equal(byTask.allTasks.totalTokens + byTask.noTask.totalTokens, usage.total.totalTokens);
  for (const row of byTask.tasks) assert.equal(row.work.totalTokens + row.review.totalTokens, row.total.totalTokens, `${row.taskId}: total = work + review`);
  const byTaskHtml = await render(grouped(PAYLOAD, 'task'));
  const byAgentHtml = await render(grouped(PAYLOAD, 'agent'));
  const total = (h: string) => h.match(/data-debug-id="chain-token-usage-total-value"[^>]*>([^<]+)</)![1];
  assert.equal(total(byTaskHtml), total(byAgentHtml), 'both groupings end in the same chain total');
  // The split bar: work, review and no task shares of the chain total.
  assert.match(byTaskHtml, /aria-label="Work 79\.4 percent, review 9\.1 percent, chain no task 11\.4 percent"/);
});

test('By agent is the unchanged view, and a hub without by_task shows it with no switch', async () => {
  const before = await render(view.ChainTokenUsageView({ usage: chainModel.normalizeChainTokenUsage(PAYLOAD) }));
  const agent = await render(grouped(PAYLOAD, 'agent'));
  assert.ok(agent.includes(before), 'the By agent grouping renders exactly ChainTokenUsageView');
  assert.doesNotMatch(agent, /chain-token-usage-by-task|chain-token-usage-no-task/);

  const { by_task: _drop, ...older } = PAYLOAD;
  const plain = await render(grouped(older, 'task'));
  assert.equal(plain, await render(view.ChainTokenUsageView({ usage: chainModel.normalizeChainTokenUsage(older) })));
  assert.doesNotMatch(plain, /chain-token-usage-grouping/);

  const empty = await render(grouped({ chain_id: 'c', has_data: false, total: chainFig(0, 0), agents: [], by_task: { tasks: [], work: ZERO, review: ZERO, no_task: ZERO } }, 'task'));
  assert.match(empty, /data-debug-id="chain-token-usage-empty"/);
});

test('rows expand only with a breakdown; labels come from the host; vault ciphertext never shows', async () => {
  const React = await import('react');
  const plain = await render(grouped(PAYLOAD, 'task'));
  assert.doesNotMatch(plain, /<details/, 'no breakdown renderer: rows do not expand');
  assert.match(plain, />Hub: usage buckets \+ migration</);

  const withBreakdown = await render(grouped(PAYLOAD, 'task', {
    renderBreakdown: (row: any) => React.createElement('span', null, `breakdown ${row.taskId}`),
    taskLabel: (row: any) => `KEY-${row.taskId}`,
  }));
  assert.equal((withBreakdown.match(/<details/g) || []).length, 3, 'each ticket row expands');
  assert.match(withBreakdown, /data-debug-id="chain-token-usage-task-task_t2-toggle"/);
  assert.doesNotMatch(withBreakdown, /breakdown task_/, 'closed rows do not mount (or fetch) their breakdown');
  assert.match(withBreakdown, />KEY-task_t2</);

  const armored = { ...PAYLOAD, by_task: { ...BY_TASK, tasks: [{ ...BY_TASK.tasks[0], title: 'vault:v2:abc:e37:Zm9v' }] } };
  const html = await render(grouped(armored, 'task'));
  assert.doesNotMatch(html, /vault:v2/);
  assert.match(html, />task_t3</);
});

test('the breakdown lists each attempt\'s workers and reviewers in the Work or Review column', async () => {
  const holder = (id: string, name: string, f: TaskTokenFiguresWire, live = false) => ({ agent_instance_id: id, display_name: name, figures: f, first_at: '', last_at: '', live });
  const W1 = fig(10_000, 61_000_000, 300_000, 90_000, 21.1);
  const W2 = fig(10_000, 22_500_000, 100_000, 90_000, 8.03);
  const R1 = fig(5_000, 5_100_000, 50_000, 45_000, 3.41);
  const wire: TaskTokenUsageWire = {
    task_id: 'task_t2', chain_id: 'chain_1', total: sum(W1, W2, R1), work: sum(W1, W2), review: R1,
    reviewers: [{ agent_id: 'agt_s', agent_name: 'Safety Reviewer', figures: R1, rounds: [{ attempt_no: 1, figures: R1 }] }],
    attempts: [
      { attempt_no: 2, work: { figures: W2, holders: [holder('inst_w', 'worker #121', W2, true)] }, review: { figures: ZERO, reviewers: [] } },
      { attempt_no: 1, work: { figures: W1, holders: [holder('inst_w', 'worker #121', W1)] }, review: { figures: R1, reviewers: [
        { agent_id: 'agt_s', agent_name: 'Safety Reviewer', figures: R1, holders: [holder('inst_s', 'Safety Reviewer #24', R1)] },
      ] } },
    ],
  };
  let opened = '';
  const element = byTaskView.TaskRowBreakdownView({ taskId: 'task_t2', usage: model.normalizeTaskTokenUsage(wire), onOpenTicket: (id: string) => { opened = id; } });
  const html = await render(element);
  const lines = [...html.matchAll(/data-debug-id="chain-token-usage-task-task_t2-line-([^"]+)"/g)].map((m) => m[1]);
  assert.deepEqual(lines, ['a1-w-inst_w', 'a1-r-agt_s', 'a2-w-inst_w'], 'attempts ascending, worker then reviewers');
  assert.match(html, /Attempt 1 · Safety Reviewer #24/);
  assert.match(html, /Attempt 2 · worker #121<span class="text-faint"> · live/);
  const reviewerLine = html.slice(html.indexOf('a1-r-agt_s'), html.indexOf('a2-w-inst_w'));
  assert.match(reviewerLine, /<span class="sr-only">Work <\/span><span aria-hidden="true" class="text-faint">—<\/span>/, 'a reviewer has no Work figure');
  assert.match(reviewerLine, /<span class="sr-only">Review <\/span>5\.2M/);
  assert.match(html, /data-debug-id="chain-token-usage-task-task_t2-open"/);
  // The button's handler is wired (find it in the element tree and call it).
  const find = (node: any): any => {
    if (!node || typeof node !== 'object') return null;
    if (node.props?.['data-debug-id'] === 'chain-token-usage-task-task_t2-open') return node;
    for (const c of [].concat(node.props?.children ?? [])) { const hit = find(c); if (hit) return hit; }
    return null;
  };
  find(element).props.onClick();
  assert.equal(opened, 'task_t2');

  const loading = await render(byTaskView.TaskRowBreakdownView({ taskId: 'x', usage: null, loading: true }));
  assert.match(loading, /aria-busy="true"/);
  const failed = await render(byTaskView.TaskRowBreakdownView({ taskId: 'x', usage: null, error: true }));
  assert.match(failed, /Could not load the ticket(&#x27;|')s usage/);
  const none = await render(byTaskView.TaskRowBreakdownView({ taskId: 'x', usage: model.normalizeTaskTokenUsage({ task_id: 'x', attempts: [] }) }));
  assert.match(none, /No usage recorded/);
  assert.doesNotMatch(none, /-open"/, 'no Open ticket without a handler');
});

test('reconciliation: a usage reset and an unexplained difference are shown, not hidden', async () => {
  const withRec = { ...PAYLOAD, by_task: { ...BY_TASK, reconciliation: { chain_total: CHAIN_TOTAL_TOKENS, attributed_total: CHAIN_TOTAL_TOKENS + 1_200_000, reset_excess: 1_200_000, unexplained: 0 } } };
  const html = await render(grouped(withRec, 'task'));
  assert.match(html, /data-debug-id="chain-token-usage-reconciliation"/);
  assert.match(html, /Counted per ticket but missing from the chain total after a usage reset: 1\.2M/);
  assert.doesNotMatch(html, /for no known reason/);

  const bug = { ...PAYLOAD, by_task: { ...BY_TASK, no_task: fig(0, 0, 0, -500_000, 0), reconciliation: { chain_total: 1, attributed_total: 2, reset_excess: 0, unexplained: -500_000 } } };
  const bugHtml = await render(grouped(bug, 'task'));
  assert.match(bugHtml, /differ by 500K for no known reason/);
  assert.match(cellText(bugHtml, 'chain-token-usage-no-task-total'), /-500K/, 'a negative Chain (no task) keeps its sign');

  const clean = await render(grouped(PAYLOAD, 'task'));
  assert.doesNotMatch(clean, /chain-token-usage-reconciliation/);
});

test('Chain (no task) carries the partial pill and explains what it contains', async () => {
  const partial = { ...PAYLOAD, by_task: { ...BY_TASK, no_task: { ...NO_TASK, partial: true } } };
  const html = await render(grouped(partial, 'task'));
  assert.match(html, /data-debug-id="chain-token-usage-no-task-partial"/);
  assert.match(html, /coordinator time between tickets, agents that held no ticket, and usage recorded before per-task tracking/);
  assert.match(html, /never spread across tickets/);
});

test('one chain read: side panel, board and ticket card share the ?include=tasks query; the board reads no ticket', () => {
  const read = (rel: string) => fs.readFileSync(fileURLToPath(new URL(rel, import.meta.url)), 'utf8');
  for (const rel of ['./ChainTokenUsage.tsx', '../tasks/TicketBoard.tsx', '../tasks/TicketUsageCard.tsx']) {
    const src = read(rel);
    assert.match(src, /useGetTaskChainTokenUsageByTaskQuery\(\{ chainId \}/, `${rel} reads the ?include=tasks chain query`);
    assert.doesNotMatch(src, /useGetTaskChainTokenUsageQuery\b/, `${rel} does not open a second (plain) chain read`);
  }
  for (const rel of ['../tasks/BoardTicketCard.tsx', '../tasks/BoardUsageFigure.tsx']) {
    assert.doesNotMatch(read(rel), /use\w+Query\(/, `${rel} issues no query of its own`);
  }
  const board = read('../tasks/TicketBoard.tsx');
  assert.equal((board.match(/useGetTaskChainTokenUsageByTaskQuery\(/g) || []).length, 1, 'one fetch per chain for the board');
  assert.match(board, /retainChainTokenUsageView\(chainId\)[\s\S]{0,120}if \(view\.stale && !tokenFetching\.current\) refetchTokenUsage\(\)[\s\S]{0,40}return view\.release/);
  // Only an open row reads its ticket (and registers a paced viewer).
  const section = read('./ChainTokenUsage.tsx');
  assert.match(section, /function TaskRowBreakdown[\s\S]{0,200}useGetTaskTokenUsageQuery\(\{ taskId \}[\s\S]{0,400}retainTaskTokenUsageView\(taskId, chainId\)/);
});

test('every debug id in ChainTokenUsage.tsx and ChainTaskTokenUsage.tsx is registered in docs/ui-debug-ids.md', () => {
  const docs = fs.readFileSync(fileURLToPath(new URL('../../../../docs/ui-debug-ids.md', import.meta.url)), 'utf8');
  const row = docs.split('\n').find((l) => l.startsWith('| `ChainTokenUsage`'));
  assert.ok(row, 'ChainTokenUsage row in the registry');
  for (const file of ['./ChainTokenUsage.tsx', './ChainTaskTokenUsage.tsx']) {
    const src = fs.readFileSync(fileURLToPath(new URL(file, import.meta.url)), 'utf8');
    const ids = [...src.matchAll(/(?:data-debug-id|debugId)="([^"]+)"/g)].map((m) => m[1]);
    for (const id of ids) assert.ok(row!.includes(`\`${id}\``), `${id} (${file}) is registered`);
  }
  for (const prefix of ['chain-token-usage-task-${taskId}', 'chain-token-usage-task-${taskId}-toggle', 'chain-token-usage-task-${taskId}-breakdown', 'chain-token-usage-task-${taskId}-line-', 'chain-token-usage-task-${taskId}-open', 'chain-token-usage-split-${work', 'chain-token-usage-all-tasks-${work', 'chain-token-usage-no-task-${work']) {
    assert.ok(row!.includes(prefix), `${prefix} family is registered`);
  }
});
