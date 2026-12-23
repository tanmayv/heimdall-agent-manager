// Ticket board token figure (REQ-TTU-7): total and cost on the first line,
// "work X · review Y" on the second; a fixed-width slot that renders the same
// box loading, empty and with data (no layout shift, also at narrow widths);
// the board passes each card and finished row its By task row; debug ids
// registered.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test src/ui/components/tasks/BoardUsageFigure.test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';
import type { TaskTokenFiguresWire } from '../../api/taskTokenUsage.ts';

const figure = await import('./BoardUsageFigure.tsx');
const model = await import('../taskchain/taskTokenUsageModel.ts');

const fig = (total: number, cost: number, extra: Partial<TaskTokenFiguresWire> = {}): TaskTokenFiguresWire => ({
  total_tokens: total, tool_calls: 0,
  consumed: { input: 0, cache_read: total, cache_write: 0, output: 0, reasoning: 0 },
  cost_usd: cost, cost_source: cost ? 'estimate' : 'none', priced_all: true, partial: false, cache_share: total ? 1 : 0,
  ...extra,
});

const BY_TASK = {
  tasks: [
    { task_id: 't3', title: 'API', state: 'in_review', total: fig(46_500_000, 17.76), work: fig(41_000_000, 14.36), review: fig(5_500_000, 3.4), attempts: 1 },
    { task_id: 't4', title: 'UI', state: 'in_progress', total: fig(27_800_000, 9.12), work: fig(27_800_000, 9.12), review: fig(0, 0), attempts: 2 },
  ],
  work: fig(68_800_000, 23.48), review: fig(5_500_000, 3.4), no_task: fig(1_000_000, 0.3),
};
const index = model.indexChainTaskTokenRows(model.normalizeChainTaskTokenUsage(BY_TASK));

async function render(element: any): Promise<string> {
  const React = await import('react');
  const { renderToStaticMarkup } = await import('react-dom/server');
  return renderToStaticMarkup(React.createElement(React.Fragment, null, element));
}

/** The outer slot's class attribute. */
function slotClass(html: string): string {
  return html.match(/^<span data-debug-id="[^"]+"[^>]*class="([^"]+)"/)![1];
}

test('figure text: total and cost, then work and review; a dash for no review; null without usage', () => {
  const t3 = figure.boardUsageText(index.get('t3'))!;
  assert.equal(t3.tokens, '46M', 'formatTokens floors');
  assert.equal(t3.cost, '~$17.76');
  assert.equal(t3.split, 'work 41M · review 5.5M');
  assert.match(t3.title, /46,500,000 tokens consumed · ~\$17\.76 \(.+\) · work 41,000,000 · review 5,500,000/);
  const t4 = figure.boardUsageText(index.get('t4'))!;
  assert.equal(t4.split, 'work 27M · review —');
  assert.match(t4.title, /2 attempts/);
  assert.equal(figure.boardUsageText(undefined), null, 'no row: the ticket has no recorded usage (or the read has not answered)');
  assert.equal(figure.boardUsageText(model.taskTokenRowFor(index, 't_old')), null, 'pre-upgrade ticket: zero row, no figure');
  const noCost = figure.boardUsageText(model.normalizeChainTaskTokenUsage({ ...BY_TASK, tasks: [{ ...BY_TASK.tasks[0], total: fig(46_500_000, 0) }] })!.tasks[0])!;
  assert.equal(noCost.cost, '', 'no known cost: tokens only');
});

test('card: the same fixed-width box with data, empty and loading, full and compact (no layout shift)', async () => {
  for (const compact of [false, true]) {
    const withData = await render(figure.BoardUsageFigure({ taskId: 't3', row: index.get('t3'), compact }));
    const empty = await render(figure.BoardUsageFigure({ taskId: 't9', row: undefined, compact }));
    assert.match(withData, /^<span data-debug-id="task-card-usage-t3"[^>]*data-has-usage="true"/);
    assert.match(empty, /^<span data-debug-id="task-card-usage-t9"/);
    assert.doesNotMatch(empty, /data-has-usage/);
    assert.equal(slotClass(withData), slotClass(empty), `${compact ? 'compact' : 'full'}: one box, data or not`);
    const cls = slotClass(withData);
    assert.match(cls, /\bshrink-0\b/);
    assert.match(cls, /\boverflow-hidden\b/, 'a long figure truncates inside the slot');
    assert.match(cls, compact ? /\bw-12\b/ : /\bw-36\b/);
    assert.doesNotMatch(cls, /\b(sm|md|lg):/, 'sized by the board width, not viewport breakpoints');
    const lines = (h: string) => (h.match(/class="max-w-full truncate text-faint"/g) || []).length;
    assert.equal(lines(withData), compact ? 0 : 1, 'second line in the full card only');
    assert.equal(lines(empty), lines(withData), 'the empty figure keeps the same line count');
    assert.match(withData, /<span class="sr-only">Token usage: <\/span>/);
    assert.match(empty, /<span aria-hidden="true" class="text-faint">—<\/span><span class="sr-only">none<\/span>/);
    assert.match(empty, /title="No tokens recorded on this ticket\. Tickets that ran before per-task tracking show 0\."/);
    assert.doesNotMatch(withData + empty, /#[0-9a-fA-F]{3,8}\b/, 'tokens only, no raw colours');
  }
  const full = await render(figure.BoardUsageFigure({ taskId: 't3', row: index.get('t3') }));
  assert.match(full, />46M<\/span> · ~\$17\.76</);
  assert.match(full, />work 41M · review 5\.5M</);
  const compact = await render(figure.BoardUsageFigure({ taskId: 't3', row: index.get('t3'), compact: true }));
  assert.doesNotMatch(compact, / · ~\$17\.76</, 'compact: tokens only on screen');
  assert.match(compact, /<span class="sr-only">, ~\$17\.76, work 41M · review 5\.5M<\/span>/, 'compact: cost and split for screen readers');
});

test('finished row: one line, fixed width', async () => {
  const html = await render(figure.BoardUsageFigure({ taskId: 't3', row: index.get('t3'), variant: 'finished' }));
  assert.match(html, /^<span data-debug-id="ticket-board-finished-usage-t3"/);
  assert.match(slotClass(html), /\bw-28\b/);
  assert.match(html, />46M<\/span> · ~\$17\.76</);
  assert.doesNotMatch(html, /work 41M/, 'the split stays in the tooltip on a finished row');
  assert.match(html, /title="46,500,000 tokens consumed/);
  assert.match(slotClass(await render(figure.BoardUsageFigure({ taskId: 't3', row: index.get('t3'), variant: 'finished', compact: true }))), /\bw-12\b/);
});

test('the board measures its own width: compact below BOARD_USAGE_FULL_MIN_PX or on mobile', () => {
  assert.equal(figure.BOARD_USAGE_FULL_MIN_PX, 640);
  const board = fs.readFileSync(fileURLToPath(new URL('./TicketBoard.tsx', import.meta.url)), 'utf8');
  assert.match(board, /const boardWidth = useElementWidth\(boardEl\);\n  const usageCompact = isMobile \|\| boardWidth < BOARD_USAGE_FULL_MIN_PX;/);
  assert.match(board, /<div ref=\{setBoardEl\} data-debug-id="ticket-board-view"/);
  assert.equal((board.match(/usageCompact=\{usageCompact\}/g) || []).length, 2, 'cards and finished rows');
});

test('the board joins its one chain read onto every card and finished row by task id', () => {
  const read = (rel: string) => fs.readFileSync(fileURLToPath(new URL(rel, import.meta.url)), 'utf8');
  const board = read('./TicketBoard.tsx');
  assert.match(board, /indexChainTaskTokenRows\(normalizeChainTaskTokenUsage\(tokenUsage\.data\)\)/);
  assert.equal((board.match(/usageRow=\{usageByTask\.get\(t\.task_id\)\}/g) || []).length, 2, 'cards and finished rows');
  assert.match(board, /<BoardUsageFigure taskId=\{task\.task_id\} row=\{usageRow\} variant="finished" compact=\{usageCompact\} \/>/);
  const card = read('./BoardTicketCard.tsx');
  assert.match(card, /\{usageCompact \? <BoardUsageFigure taskId=\{id\} row=\{usageRow\} compact \/> : null\}/, 'compact: beside the context line');
  assert.match(card, /\{usageCompact \? null : <BoardUsageFigure taskId=\{id\} row=\{usageRow\} \/>\}/, 'full: its own right-hand slot');
});

test('board figure debug ids are registered in docs/ui-debug-ids.md', () => {
  const docs = fs.readFileSync(fileURLToPath(new URL('../../../../docs/ui-debug-ids.md', import.meta.url)), 'utf8');
  const card = docs.split('\n').find((l) => l.startsWith('| `BoardTicketCard`'));
  const board = docs.split('\n').find((l) => l.startsWith('| `TicketBoard`'));
  assert.ok(card!.includes('`task-card-usage-${taskId}`'));
  assert.ok(board!.includes('`ticket-board-finished-usage-${taskId}`'));
});

test('card render: compact puts the figure beside the context line (not beside the title); full keeps the right-hand slot', async () => {
  const React = (await import('react')).default;
  const { renderToStaticMarkup } = await import('react-dom/server');
  const { Provider } = await import('react-redux');
  // A runtime path: a static import of tests/helpers from src/ui fails tsc -b (TS6307).
  const HARNESS = '../../../../tests/helpers/vaultEndpointHarness.ts';
  const { makeVaultStore } = await import(HARNESS);
  const { BoardTicketCard } = await import('./BoardTicketCard.tsx');
  const { EMPTY_TASK_NAMES } = await import('./taskNames.ts');
  const store = await makeVaultStore();
  const task = { task_id: 't3', chain_id: 'chain_1', title: 'API + ham-ctl: task token usage', publish_state: 'published', state: 'in_review', kind: 'task', priority: 'p2', attempt_no: 1, bridge_id: '', brief: { goal: 'g', acceptance: ['a'] }, blocked_on: null, requires_user_approval: false, ready_since: '', created_at: '2026-12-23T08:00:00Z', updated_at: '2026-12-23T09:00:00Z' } as any;
  const card = (usageCompact: boolean) => renderToStaticMarkup(React.createElement(Provider, { store, children: React.createElement(BoardTicketCard, {
    task, chainId: 'chain_1', tasks: [task], keys: new Map([['t3', 'T-3']]), names: EMPTY_TASK_NAMES, now: Date.parse('2026-12-23T10:00:00Z'),
    onOpen: () => {}, onEdit: () => {}, usageRow: index.get('t3'), usageCompact,
  }) }));
  const rightGroup = '<span class="flex shrink-0 items-center gap-1.5">';
  for (const compact of [true, false]) {
    const html = card(compact);
    assert.equal((html.match(/data-debug-id="task-card-usage-t3"/g) || []).length, 1, 'one figure');
    const fig = html.indexOf('data-debug-id="task-card-usage-t3"');
    const status = html.indexOf('data-debug-id="task-card-status-t3"');
    const right = html.indexOf(rightGroup);
    assert.ok(status > 0 && right > 0);
    if (compact) {
      assert.ok(status < fig && fig < right, 'compact: after the context text, inside the title/context column');
      assert.match(html, /<span class="flex min-w-0 items-center gap-2 sm:w-\[34%\] sm:min-w-12 sm:max-w-\[280px\] sm:shrink-0"><span data-debug-id="task-card-status-t3"[^>]*class="min-w-0 truncate text-caption flex-1 /, 'context and figure share the context column');
    } else {
      assert.ok(fig > right, 'full: in the right-hand group');
      assert.match(html, /<span class="contents"><span data-debug-id="task-card-status-t3"[^>]*class="min-w-0 truncate text-caption sm:w-\[34%\] sm:max-w-\[280px\] sm:shrink-0 /, 'full: the context column is laid out as before');
    }
  }
});
