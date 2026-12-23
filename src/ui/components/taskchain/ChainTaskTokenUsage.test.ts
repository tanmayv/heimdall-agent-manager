// Chain token usage in the Progress panel (REQ-TTU-7, redesigned in
// REQ-TTU-10): the By ticket / By agent switch (By ticket first), one-line rows
// (name, tokens, cost), ticket rows opening to Work · Review and Open ticket,
// Outside tickets last with its one line, agent rows opening to instances,
// runs and tool calls with % context only for live agents; the header figure
// states; the one-line notes; the removed REQ-TTU-7 elements; one chain read
// for the panel, the board and the ticket card; debug ids registered.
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

/** The inner text of the element carrying data-debug-id=id (tags stripped). */
function textOf(html: string, id: string): string {
  const at = html.indexOf(`data-debug-id="${id}"`);
  assert.ok(at >= 0, `missing ${id}`);
  const open = html.lastIndexOf('<', at);
  const tag = html.slice(open + 1).match(/^[a-z0-9]+/)![0];
  let depth = 0;
  const re = new RegExp(`<(/?)${tag}\\b[^>]*>`, 'g');
  re.lastIndex = open;
  let m: RegExpExecArray | null;
  while ((m = re.exec(html))) {
    depth += m[1] ? -1 : 1;
    if (depth === 0) return html.slice(open, m.index).replace(/<[^>]+>/g, '').replace(/&#x27;|&#39;/g, "'").replace(/&amp;/g, '&');
  }
  throw new Error(`unclosed ${id}`);
}

test('By ticket comes first and is the default; By agent is the other side of the switch', async () => {
  const html = await render(grouped(PAYLOAD, 'task'));
  assert.match(html, /data-debug-id="chain-token-usage-grouped" data-grouping="task"/);
  assert.match(html, /aria-selected="true"[^>]*data-debug-id="chain-token-usage-grouping-task"|data-debug-id="chain-token-usage-grouping-task"[^>]*aria-selected="true"/);
  assert.ok(html.indexOf('>By ticket<') > 0 && html.indexOf('>By ticket<') < html.indexOf('>By agent<'), 'By ticket first');
  assert.doesNotMatch(html, />By task</);
  const React = await import('react');
  const section = await render(React.createElement(view.ChainTokenUsageSection, { data: { usage: chainModel.normalizeChainTokenUsage(PAYLOAD), byTask: model.normalizeChainTaskTokenUsage(PAYLOAD), loading: false, error: false, retry: () => {} } }));
  assert.match(section, /data-grouping="task"/, 'the section opens on By ticket');
});

test('By ticket: one line per ticket (name, tokens, cost), total descending, Outside tickets last', async () => {
  const html = await render(grouped(PAYLOAD, 'task'));
  const order = ['task_t2', 'task_t3', 'task_t4', 'no-task'].map((id) => html.indexOf(id === 'no-task' ? 'data-debug-id="chain-token-usage-no-task"' : `data-debug-id="chain-token-usage-task-${id}"`));
  assert.ok(order.every((i) => i > 0) && order[0] < order[1] && order[1] < order[2] && order[2] < order[3], 'tickets by total descending, Outside tickets last');
  assert.equal(textOf(html, 'chain-token-usage-task-task_t2-toggle'), 'Hub: usage buckets + migration96M · ~$36.79');
  assert.equal(textOf(html, 'chain-token-usage-task-task_t4-toggle'), 'UI: ticket usage panel27M · ~$9.12');
  assert.equal(textOf(html, 'chain-token-usage-no-task-toggle'), 'Outside tickets22M · ~$7.94');
  assert.equal((html.match(/data-debug-id="chain-token-usage-no-task"/g) || []).length, 1, 'one Outside tickets row');
  // Rows start closed; Work/Review are not columns.
  assert.doesNotMatch(html, /-detail"|-split"/);
  assert.doesNotMatch(html, /chain-token-usage-task-task_t2-(work|review|total|cost)"/);
});

test('ticket rows + Outside tickets = the chain total in the header (the By agent figure)', () => {
  const usage = chainModel.normalizeChainTokenUsage(PAYLOAD)!;
  const byTask = model.normalizeChainTaskTokenUsage(PAYLOAD)!;
  assert.equal(byTaskView.byTaskSum(byTask), usage.total.totalTokens);
  assert.equal(byTask.allTasks.totalTokens + byTask.noTask.totalTokens, usage.total.totalTokens);
  for (const row of byTask.tasks) assert.equal(row.work.totalTokens + row.review.totalTokens, row.total.totalTokens, `${row.taskId}: total = work + review`);
});

test('an opened ticket row shows Work X · Review Y and an Open ticket link (gold)', async () => {
  let opened = '';
  const html = await render(grouped(PAYLOAD, 'task', { defaultOpen: ['task_t2', 'task_t4'], onOpenTicket: (id: string) => { opened = id; } }));
  assert.match(html, /aria-expanded="true" data-debug-id="chain-token-usage-task-task_t2-toggle"/);
  assert.match(html, /aria-expanded="false" data-debug-id="chain-token-usage-task-task_t3-toggle"/);
  assert.equal(textOf(html, 'chain-token-usage-task-task_t2-split'), 'Work 84M·Review 12M');
  assert.equal(textOf(html, 'chain-token-usage-task-task_t4-split'), 'Work 27M·Review 0');
  assert.match(html, /<i aria-hidden="true" class="[^"]*bg-info"><\/i>Work 84M/);
  assert.match(html, /<i aria-hidden="true" class="[^"]*bg-review"><\/i>Review 12M/);
  assert.match(html, /<button type="button" data-debug-id="chain-token-usage-task-task_t2-open" class="[^"]*text-accent[^"]*">Open ticket<\/button>/);
  assert.equal(opened, '');
  // Without a host handler there is no dead link.
  assert.doesNotMatch(await render(grouped(PAYLOAD, 'task', { defaultOpen: ['task_t2'] })), /-open"/);
});

test('a ticket of another chain opens to one muted line and has no Open ticket', async () => {
  const other = { ...PAYLOAD, by_task: { ...BY_TASK, tasks: [{ ...BY_TASK.tasks[1], task_chain_id: 'chain_other' }, BY_TASK.tasks[0], BY_TASK.tasks[2]] } };
  const html = await render(grouped(other, 'task', { defaultOpen: ['task_t2'], onOpenTicket: () => {} }));
  assert.match(textOf(html, 'chain-token-usage-task-task_t2-other-chain'), /^A ticket of another chain/);
  assert.doesNotMatch(html, /chain-token-usage-task-task_t2-open/);
  assert.doesNotMatch(await render(grouped(PAYLOAD, 'task', { defaultOpen: ['task_t2'] })), /other-chain/, 'only when it applies');
});

test('Outside tickets opens to one line saying what it covers, including usage from before the upgrade', async () => {
  const html = await render(grouped(PAYLOAD, 'task', { defaultOpen: ['no-task'] }));
  assert.equal(textOf(html, 'chain-token-usage-no-task-note'), 'Coordinator time between tickets, agents without a ticket, and usage from before per-ticket tracking.');
  assert.equal(textOf(html, 'chain-token-usage-no-task-detail'), textOf(html, 'chain-token-usage-no-task-note'), 'one line');
  // A negative figure (a hub bug the reconciliation reports) keeps its sign.
  const bug = { ...PAYLOAD, by_task: { ...BY_TASK, no_task: fig(0, 0, 0, -500_000, 0), reconciliation: { chain_total: 1, attributed_total: 2, reset_excess: 0, unexplained: -500_000 } } };
  assert.match(textOf(await render(grouped(bug, 'task')), 'chain-token-usage-no-task-figure'), /^-500K/);
});

test('reconciliation and legacy figures are one muted line, only when they apply', async () => {
  const clean = await render(grouped(PAYLOAD, 'task'));
  assert.doesNotMatch(clean, /chain-token-usage-note/);
  const reset = { ...PAYLOAD, by_task: { ...BY_TASK, reconciliation: { chain_total: CHAIN_TOTAL_TOKENS, attributed_total: CHAIN_TOTAL_TOKENS + 1_200_000, reset_excess: 1_200_000, unexplained: 0 } } };
  const html = await render(grouped(reset, 'task'));
  assert.match(html, /<p data-debug-id="chain-token-usage-note" class="px-2 text-label text-muted">1\.2M counted on tickets is missing from the chain total after a usage reset\.<\/p>/);
  const bug = { ...PAYLOAD, by_task: { ...BY_TASK, reconciliation: { chain_total: 1, attributed_total: 2, reset_excess: 1, unexplained: -500_000 } } };
  const bugHtml = await render(grouped(bug, 'task'));
  assert.equal((bugHtml.match(/chain-token-usage-note/g) || []).length, 1, 'one line');
  assert.match(textOf(bugHtml, 'chain-token-usage-note'), /differ by 500K for no known reason/);
  // Legacy runs in the chain total: one muted line.
  const legacy = { ...PAYLOAD, total: { ...PAYLOAD.total, legacy_runs: 2, partial: true } };
  assert.match(textOf(await render(grouped(legacy, 'agent')), 'chain-token-usage-note'), /older bridges that report context \+ output/);
});

test('removed: column headings, n% of chain, channel totals, the split legend, the chain total block and the paragraph', async () => {
  for (const g of ['task', 'agent'] as const) {
    const html = await render(grouped(PAYLOAD, g, { defaultOpen: ['task_t2', 'no-task', 'agt_worker'], onOpenTicket: () => {} }));
    assert.doesNotMatch(html, /aria-hidden="true" class="[^"]*uppercase|>Ticket<|>Consumed<|>Context now<|>Agent</, `${g}: no column headings`);
    assert.doesNotMatch(html, /% of chain/, `${g}: no n% of chain`);
    assert.doesNotMatch(html, /Cache read|cache-read|breakdown|split-bar|chain-token-usage-split-|All tickets|Chain total|chain-token-usage-total"|footnote|Consumed =/, `${g}: nothing else`);
    assert.doesNotMatch(html, /<details|<summary/, `${g}: toggles are buttons`);
    assert.doesNotMatch(html, /[Ww]aiting<|before tracking</);
  }
});

test('By agent: one line per agent; opened, its instances, runs and tool calls', async () => {
  const html = await render(grouped(PAYLOAD, 'agent', { defaultOpen: ['agt_worker'] }));
  assert.match(html, /data-grouping="agent"/);
  assert.equal(textOf(html, 'chain-token-usage-agent-agt_rev-toggle'), 'Reviewer30M · ~$26.90');
  assert.equal(textOf(html, 'chain-token-usage-agent-agt_worker-figure'), '162M · ~$60.00');
  assert.equal(textOf(html, 'chain-token-usage-agent-activity-agt_worker'), '1 instance · 1 live · 4 runs · 212 tool calls');
  assert.match(textOf(html, 'chain-token-usage-instance-inst_w'), /^worker #121 · running162M$/);
  assert.doesNotMatch(html, /chain-token-usage-agent-activity-agt_rev/, 'closed rows show nothing more');
});

test('By agent: % context only for a live agent, with the warning and danger tones at the existing thresholds', async () => {
  const agent = (id: string, live: boolean, pct: number | null, estimate = false) => ({
    agent_id: id, agent_name: id, has_data: true, live_instances: live ? 1 : 0, lifetime: chainFig(1000, 0.01),
    ...(pct !== null ? { context: { pct, tokens: pct * 2000, window: 200000, agent_instance_id: `${id}_i`, ...(estimate ? { context_source: 'estimate' } : {}) } } : {}),
    instances: [{ agent_instance_id: `${id}_i`, display_name: id, runtime_status: live ? 'running' : 'stopped', live, has_data: true, snapshot_counted: false, lifetime: chainFig(1000, 0.01) }],
  });
  const payload = { ...PAYLOAD, warn_pct: 40, rollover_pct: 70, agents: [agent('calm', true, 9), agent('warm', true, 45), agent('hot', true, 85), agent('est', true, 30, true), agent('gone', false, 50), agent('none', true, null)] };
  const html = await render(grouped(payload, 'agent'));
  assert.match(html, /data-debug-id="chain-token-usage-agent-context-calm" data-context-tone="neutral"[^>]*class="[^"]*text-muted">9% context</);
  assert.match(html, /data-debug-id="chain-token-usage-agent-context-warm" data-context-tone="warning"[^>]*class="[^"]*text-warning">45% context</);
  assert.match(html, /data-debug-id="chain-token-usage-agent-context-hot" data-context-tone="danger"[^>]*class="[^"]*text-danger">85% context</);
  assert.match(html, /data-debug-id="chain-token-usage-agent-context-est"[^>]*title="[^"]*estimated from tool traffic[^"]*"[^>]*>~30% context</);
  assert.doesNotMatch(html, /agent-context-(gone|none)/, 'no context for a stopped agent or one without a figure');
  assert.doesNotMatch(html, /n\/a|data-context-state|role="progressbar"/, 'no meter, pill or n/a cell');
});

test('a hub without by_task shows By agent only, with no switch; no usage renders nothing to open', async () => {
  const { by_task: _drop, ...older } = PAYLOAD;
  const plain = await render(grouped(older, 'task'));
  assert.doesNotMatch(plain, /chain-token-usage-grouping/);
  assert.match(plain, /data-grouping="agent"/);
  assert.match(plain, /chain-token-usage-agent-agt_worker/);
  const empty = await render(grouped({ chain_id: 'c', has_data: false, total: chainFig(0, 0), agents: [], by_task: { tasks: [], work: ZERO, review: ZERO, no_task: ZERO } }, 'task'));
  assert.equal(empty, '');
});

test('row labels come from the host; vault ciphertext never shows', async () => {
  const labelled = await render(grouped(PAYLOAD, 'task', { taskLabel: (row: any) => `KEY-${row.taskId}` }));
  assert.match(labelled, />KEY-task_t2</);
  const armored = { ...PAYLOAD, by_task: { ...BY_TASK, tasks: [{ ...BY_TASK.tasks[0], title: 'vault:v2:abc:e37:Zm9v' }] } };
  const html = await render(grouped(armored, 'task'));
  assert.doesNotMatch(html, /vault:v2/);
  assert.match(html, />task_t3</);
});

test('header figure: the chain total, or Loading…, 0, or Couldn\u2019t load + Retry (only the total opens)', async () => {
  const React = await import('react');
  const base = { usage: chainModel.normalizeChainTokenUsage(PAYLOAD), byTask: model.normalizeChainTaskTokenUsage(PAYLOAD), loading: false, error: false, retry: () => {} };
  const figure = (data: any) => render(React.createElement(view.ChainTokenUsageFigure, { data }));
  assert.equal(textOf(await figure(base), 'chain-token-usage-total'), '192M · ~$86.90');
  assert.ok(view.chainTokenUsageOpenable(base));
  const unpriced = { ...PAYLOAD, total: { ...PAYLOAD.total, priced_all: false } };
  assert.equal(textOf(await figure({ ...base, usage: chainModel.normalizeChainTokenUsage(unpriced) }), 'chain-token-usage-total'), '192M · at least ~$86.90');
  const noCost = { ...PAYLOAD, total: { ...PAYLOAD.total, cost_source: 'none' } };
  assert.equal(textOf(await figure({ ...base, usage: chainModel.normalizeChainTokenUsage(noCost) }), 'chain-token-usage-total'), '192M');

  const loading = { ...base, usage: null, loading: true };
  assert.equal(textOf(await figure(loading), 'chain-token-usage-loading'), 'Loading…');
  assert.equal(view.chainTokenUsageOpenable(loading), false);
  const error = { ...base, usage: null, error: true };
  const errorHtml = await figure(error);
  assert.equal(textOf(errorHtml, 'chain-token-usage-error'), "Couldn't loadRetry");
  assert.match(errorHtml, /<button type="button" data-debug-id="chain-token-usage-retry-btn" class="[^"]*text-accent/);
  assert.equal(view.chainTokenUsageOpenable(error), false);
  const zero = { ...base, usage: chainModel.normalizeChainTokenUsage({ has_data: false, agents: [] }) };
  assert.equal(textOf(await figure(zero), 'chain-token-usage-empty'), '0');
  assert.equal(view.chainTokenUsageOpenable(zero), false);
});

test('styling: tokens only, gold only on Open ticket and Retry, tabular numerals, 44px rows on a phone', async () => {
  const html = await render(grouped(PAYLOAD, 'task', { defaultOpen: ['task_t2'], onOpenTicket: () => {} }));
  assert.doesNotMatch(html, /(class|style)="[^"]*#[0-9a-fA-F]{3,8}\b/);
  assert.equal((html.match(/accent/g) || []).length, 1, 'gold only on Open ticket');
  assert.match(html, /data-debug-id="chain-token-usage-task-task_t2-figure" class="[^"]*tabular-nums/);
  assert.match(html, /data-debug-id="chain-token-usage-task-task_t2-split" class="[^"]*tabular-nums/);
  for (const b of html.match(/<button[^>]*aria-expanded[^>]*>/g) || []) {
    assert.match(b, /min-h-11 sm:min-h-9/);
    assert.match(b, /data-debug-id="chain-token-usage-[a-z0-9_-]+-toggle"/);
    assert.match(b, /focus-visible:shadow-focus/);
  }
  assert.equal((html.match(/<button[^>]*aria-expanded/g) || []).length, 4, 'three tickets and Outside tickets');
});

test('clicking a row opens and closes it', async () => {
  const { JSDOM } = await import('jsdom');
  const React = await import('react');
  const { act } = React;
  const { createRoot } = await import('react-dom/client');
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.test/' });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({ window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, navigator: dom.window.navigator, IS_REACT_ACT_ENVIRONMENT: true })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, configurable: true, writable: true });
  }
  const root = createRoot(dom.window.document.getElementById('root')!);
  const get = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  const click = async (id: string) => { assert.ok(get(id), id); await act(async () => { get(id)!.click(); }); };
  let opened = '';
  try {
    const byTask = model.normalizeChainTaskTokenUsage(PAYLOAD)!;
    await act(async () => root.render(React.createElement(byTaskView.ChainTaskTokenUsageView, { byTask, onOpenTicket: (id: string) => { opened = id; } })));
    assert.equal(get('chain-token-usage-task-task_t2-detail'), null);
    await click('chain-token-usage-task-task_t2-toggle');
    assert.equal(get('chain-token-usage-task-task_t2-toggle')!.getAttribute('aria-expanded'), 'true');
    await click('chain-token-usage-task-task_t2-open');
    assert.equal(opened, 'task_t2');
    await click('chain-token-usage-no-task-toggle');
    assert.ok(get('chain-token-usage-no-task-note'));
    await click('chain-token-usage-task-task_t2-toggle');
    assert.equal(get('chain-token-usage-task-task_t2-detail'), null);
  } finally {
    await act(async () => root.unmount());
    dom.window.close();
    for (const [key, value] of saved) { if (value) Object.defineProperty(globalThis, key, value); else delete (globalThis as any)[key]; }
  }
});

test('one chain read: the Progress panel, the board and the ticket card share the ?include=tasks query; an opened row reads nothing', () => {
  const read = (rel: string) => fs.readFileSync(fileURLToPath(new URL(rel, import.meta.url)), 'utf8');
  for (const rel of ['./ChainTokenUsage.tsx', '../tasks/TicketBoard.tsx', '../tasks/TicketUsageCard.tsx']) {
    const src = read(rel);
    assert.match(src, /useGetTaskChainTokenUsageByTaskQuery\(\{ chainId \}/, `${rel} reads the ?include=tasks chain query`);
    assert.doesNotMatch(src, /useGetTaskChainTokenUsageQuery\b/, `${rel} does not open a second (plain) chain read`);
  }
  for (const rel of ['../tasks/BoardTicketCard.tsx', '../tasks/BoardUsageFigure.tsx', './ChainTaskTokenUsage.tsx']) {
    assert.doesNotMatch(read(rel), /use\w+Query\(/, `${rel} issues no query of its own`);
  }
  const section = read('./ChainTokenUsage.tsx');
  assert.equal((section.match(/use\w+Query\(/g) || []).length, 1, 'only the chain read; no per-ticket read');
  const board = read('../tasks/TicketBoard.tsx');
  assert.equal((board.match(/useGetTaskChainTokenUsageByTaskQuery\(/g) || []).length, 1, 'one fetch per chain for the board');
  assert.match(board, /retainChainTokenUsageView\(chainId\)[\s\S]{0,120}if \(view\.stale && !tokenFetching\.current\) refetchTokenUsage\(\)[\s\S]{0,40}return view\.release/);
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
  for (const prefix of ['chain-token-usage-task-${taskId}', 'chain-token-usage-task-${taskId}-${toggle', 'chain-token-usage-task-${taskId}-split', 'chain-token-usage-task-${taskId}-open', 'chain-token-usage-task-${taskId}-other-chain', 'chain-token-usage-no-task-${toggle', 'chain-token-usage-agent-${agentId}-${toggle', 'chain-token-usage-agent-context-${agentId}', 'chain-token-usage-agent-activity-${agentId}', 'chain-token-usage-instance-${instanceId}']) {
    assert.ok(row!.includes(prefix), `${prefix} family is registered`);
  }
  for (const gone of ['chain-token-usage-split-bar', 'chain-token-usage-all-tasks', 'chain-token-usage-by-task-footnote', 'chain-token-usage-total-value', 'chain-token-usage-table']) {
    assert.ok(!row!.includes(gone), `${gone} is no longer registered`);
  }
});
