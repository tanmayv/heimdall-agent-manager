// Ticket detail token usage (REQ-TTU-6): TicketUsageCardView renders total,
// cost, cache share, share of chain, Work and Review side by side (work per
// attempt, review per reviewer), the channels, and the By attempt table with
// each attempt's worker and reviewer holders; the empty and pre-upgrade (0)
// states; the Attempts row figure; the accessible split bars; and that every
// debug id is registered in docs/ui-debug-ids.md.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test src/ui/components/tasks/TicketUsageCard.test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';
import type { TaskTokenFiguresWire, TaskTokenUsageWire } from '../../api/taskTokenUsage.ts';

const card = await import('./TicketUsageCard.tsx');
const model = await import('../taskchain/taskTokenUsageModel.ts');

const fig = (input: number, cacheRead: number, cacheWrite: number, output: number, cost: number, extra: Partial<TaskTokenFiguresWire> = {}): TaskTokenFiguresWire => {
  const total = input + cacheRead + cacheWrite + output;
  return {
    total_tokens: total, tool_calls: 2,
    consumed: { input, cache_read: cacheRead, cache_write: cacheWrite, output, reasoning: 0 },
    cost_usd: cost, cost_source: 'estimate', priced_all: true, partial: false,
    cache_share: total ? cacheRead / total : 0,
    ...extra,
  };
};
const holder = (id: string, name: string, f: TaskTokenFiguresWire, live = false) => ({ agent_instance_id: id, display_name: name, figures: f, first_at: '2026-12-23T08:00:00Z', last_at: '2026-12-23T09:00:00Z', live });

// Two attempts: attempt 1 has two reviewers (one requested changes), attempt 2 one.
const W1 = fig(60_000, 55_000_000, 1_400_000, 400_000, 21.1);   // 56.86M
const W2 = fig(30_000, 22_000_000, 500_000, 170_000, 8.03);     // 22.7M
const RS1 = fig(10_000, 5_000_000, 100_000, 90_000, 3.41);      // 5.2M
const RT1 = fig(5_000, 2_600_000, 60_000, 35_000, 1.54);        // 2.7M
const RS2 = fig(5_000, 4_000_000, 150_000, 45_000, 2.71);       // 4.2M
const sum = (...f: TaskTokenFiguresWire[]): TaskTokenFiguresWire => fig(
  f.reduce((s, x) => s + x.consumed.input, 0), f.reduce((s, x) => s + x.consumed.cache_read, 0),
  f.reduce((s, x) => s + x.consumed.cache_write, 0), f.reduce((s, x) => s + x.consumed.output, 0),
  Math.round(f.reduce((s, x) => s + x.cost_usd, 0) * 100) / 100,
);
const WORK = sum(W1, W2);
const REVIEW = sum(RS1, RT1, RS2);
const WIRE: TaskTokenUsageWire = {
  task_id: 'task_1', chain_id: 'chain_1',
  total: sum(W1, W2, RS1, RT1, RS2), work: WORK, review: REVIEW,
  reviewers: [
    { agent_id: 'agt_safety', agent_name: 'Safety Reviewer', figures: sum(RS1, RS2), rounds: [{ attempt_no: 1, figures: RS1 }, { attempt_no: 2, figures: RS2 }] },
    { agent_id: 'agt_runner', agent_name: 'Test Runner', figures: RT1, rounds: [{ attempt_no: 1, figures: RT1 }] },
  ],
  attempts: [
    { attempt_no: 1, work: { figures: W1, holders: [holder('inst_w', 'worker #121', W1)] }, review: { figures: sum(RS1, RT1), reviewers: [
      { agent_id: 'agt_safety', agent_name: 'Safety Reviewer', figures: RS1, holders: [holder('inst_s', 'Safety Reviewer #24', RS1)] },
      { agent_id: 'agt_runner', agent_name: 'Test Runner', figures: RT1, holders: [holder('inst_t', 'Test Runner #7', RT1)] },
    ] } },
    { attempt_no: 2, work: { figures: W2, holders: [holder('inst_w', 'worker #121', W2, true)] }, review: { figures: RS2, reviewers: [
      { agent_id: 'agt_safety', agent_name: 'Safety Reviewer', figures: RS2, holders: [holder('inst_s', 'Safety Reviewer #24', RS2)] },
    ] } },
  ],
};

const ZERO = fig(0, 0, 0, 0, 0, { tool_calls: 0, cost_source: 'none' });
// A ticket that ran before per-ticket tracking: the hub has no rows and sends zeros.
const PRE_UPGRADE: TaskTokenUsageWire = { task_id: 'task_old', chain_id: 'chain_1', total: ZERO, work: ZERO, review: ZERO, reviewers: [], attempts: [] };

async function render(element: any): Promise<string> {
  const React = await import('react');
  const { renderToStaticMarkup } = await import('react-dom/server');
  return renderToStaticMarkup(React.createElement(React.Fragment, null, element));
}

async function view(props: Record<string, unknown>): Promise<string> {
  const React = await import('react');
  return render(React.createElement(card.TicketUsageCardView, props as any));
}

/** The inner text of the element carrying data-debug-id=id (tags stripped). */
function textOf(html: string, id: string): string {
  const at = html.indexOf(`data-debug-id="${id}"`);
  assert.ok(at >= 0, `missing ${id}`);
  const open = html.lastIndexOf('<', at);
  const tag = html.slice(open + 1).match(/^[a-z0-9]+/)![0];
  // Walk to the matching close tag (same-name nesting counted).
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

test('renders total, cost, cache share and share of chain', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage, chainTotalTokens: 236_800_000 });
  const total = usage.total.totalTokens;
  assert.equal(total, 91_660_000);
  assert.equal(textOf(html, 'ticket-usage-total-value'), '91M');
  assert.match(textOf(html, 'ticket-usage-total'), /2 attempts · 1 worker · 2 reviewers/);
  assert.equal(textOf(html, 'ticket-usage-cost-value'), '~$36.79');
  assert.match(textOf(html, 'ticket-usage-cost'), /estimate/);
  assert.equal(textOf(html, 'ticket-usage-cache-share-value'), `${card.percentText(usage.total.consumed.cacheRead, total)}%`);
  assert.match(textOf(html, 'ticket-usage-cache-share'), /88M read from cache/);
  assert.equal(textOf(html, 'ticket-usage-chain-share-value'), `${card.percentText(total, 236_800_000)}%`);
  assert.match(textOf(html, 'ticket-usage-chain-share'), /of 236M/);
  // Unknown chain total: the stat is left out, not shown as 0%.
  assert.doesNotMatch(await view({ usage, chainTotalTokens: null }), /ticket-usage-chain-share/);
});

test('Work and Review are separate cards side by side: work per attempt, review per reviewer', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage });
  const work = textOf(html, 'ticket-usage-work');
  const review = textOf(html, 'ticket-usage-review');
  assert.equal(textOf(html, 'ticket-usage-work-total'), '79M');
  assert.equal(textOf(html, 'ticket-usage-review-total'), '12M');
  assert.match(work, /Work/);
  assert.match(review, /Review/);
  assert.equal(textOf(html, 'ticket-usage-work-attempt-1'), 'Attempt 1 · worker #12156M · ~$21.10');
  assert.equal(textOf(html, 'ticket-usage-work-attempt-2'), 'Attempt 2 · worker #12122M · ~$8.03');
  assert.equal(textOf(html, 'ticket-usage-reviewer-agt_safety'), 'Safety Reviewer · 2 rounds9.4M · ~$6.12');
  assert.equal(textOf(html, 'ticket-usage-reviewer-agt_runner'), 'Test Runner · 1 round2.7M · ~$1.54');
  // Review lines never appear in the work card and vice versa.
  assert.doesNotMatch(work, /Safety Reviewer|Test Runner/);
  assert.doesNotMatch(review, /Attempt \d/);
  // Side by side in a full-width column; Work above Review in a compact (narrow) one.
  assert.match(html, /<div class="grid gap-3 grid-cols-2"><div data-debug-id="ticket-usage-work"/);
  assert.match(await view({ usage, compact: true }), /<div class="grid gap-3 grid-cols-1"><div data-debug-id="ticket-usage-work"/);
  // Each card's share of the ticket; the shares add up to 100.
  const split = card.roleSplit(usage.work, usage.review);
  assert.equal(split.workPct + split.reviewPct, 100);
  assert.match(work, new RegExp(`${split.work.replace('.', '\\.')}% of ticket`));
  assert.match(review, new RegExp(`${split.review.replace('.', '\\.')}% of ticket`));
});

test('split bars are accessible: role=img with the parts in words, and the numbers are visible text', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage });
  const split = card.roleSplit(usage.work, usage.review);
  assert.match(html, new RegExp(`data-debug-id="ticket-usage-role-split-bar" role="img" aria-label="Work ${split.work.replace('.', '\\.')} percent, review ${split.review.replace('.', '\\.')} percent"`));
  assert.match(html, /data-debug-id="ticket-usage-channels-bar" role="img" aria-label="Cache read [\d.]+ percent, cache write [\d.]+ percent, uncached input [\d.]+ percent, output [\d.]+ percent"/i);
  // Colour swatches are decorative; the legend names each channel with its figure.
  assert.match(html, /<i aria-hidden="true"/);
  assert.equal(textOf(html, 'ticket-usage-channel-cache-read'), '88M');
  assert.equal(textOf(html, 'ticket-usage-channel-cache-write'), '2.2M');
  assert.equal(textOf(html, 'ticket-usage-channel-input'), '110K');
  assert.equal(textOf(html, 'ticket-usage-channel-output'), '740K');
  // Tokens only: no raw hex in any class or style (names such as "worker #121" are text).
  assert.doesNotMatch(html, /(class|style)="[^"]*#[0-9a-fA-F]{3,8}\b/);
});

test('By attempt: Work and Review columns, newest first and open, rows expand to the worker and each reviewer', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage });
  assert.ok(html.indexOf('ticket-usage-attempt-2"') < html.indexOf('ticket-usage-attempt-1"'), 'newest attempt first');
  assert.match(html, /<details data-debug-id="ticket-usage-attempt-2"[^>]*open=""/);
  assert.doesNotMatch(html, /<details data-debug-id="ticket-usage-attempt-1"[^>]*open=""/);
  // Every cell carries its column name (screen-reader only in the full table).
  assert.equal(textOf(html, 'ticket-usage-attempt-1-work'), 'Work 56M');
  assert.equal(textOf(html, 'ticket-usage-attempt-1-review'), 'Review 7.9M');
  assert.equal(textOf(html, 'ticket-usage-attempt-1-total'), 'Total 64M');
  assert.equal(textOf(html, 'ticket-usage-attempt-1-cost'), '~$26.05');
  assert.match(textOf(html, 'ticket-usage-attempt-1-toggle'), /Attempt 11 worker · 2 reviewersWork 56MReview 7\.9MTotal 64MCost ~\$26\.05/);
  assert.match(textOf(html, 'ticket-usage-attempt-2-toggle'), /1 worker · 1 reviewer/);
  // Per-attempt holders: the worker (work column only) and each reviewer (review column only); a dash reads "none".
  assert.match(textOf(html, 'ticket-usage-attempt-1-holder-inst_w'), /^worker #121 · workerWork 56MReview —noneTotal 56MCost ~\$21\.10$/);
  assert.match(textOf(html, 'ticket-usage-attempt-2-holder-inst_w'), /worker · live/);
  assert.match(textOf(html, 'ticket-usage-attempt-1-reviewer-agt_safety'), /^Safety Reviewer · Safety Reviewer #24Work —noneReview 5\.2MTotal 5\.2MCost ~\$3\.41$/);
  assert.match(textOf(html, 'ticket-usage-attempt-1-reviewer-agt_runner'), /^Test Runner · Test Runner #7Work —noneReview 2\.7MTotal 2\.7MCost ~\$1\.54$/);
  // The labels and "none" are sr-only and the dash is aria-hidden in the full table; its header row is decorative.
  assert.match(html, /<span class="sr-only">Work <\/span>22M/);
  assert.match(html, /<span aria-hidden="true" class="text-faint">—<\/span><span class="sr-only">none<\/span>/);
  assert.match(html, /<span class="sr-only">Cost <\/span>/);
  assert.match(html, /<div aria-hidden="true" class="grid grid-cols-\[minmax\(0,1fr\)_5rem_5rem_4\.5rem_4\.5rem\][^"]*"><span class="pl-5">Attempt<\/span>/);
  // The expander is the native summary (keyboard and screen-reader operable) with a visible focus ring.
  assert.match(html, /<summary data-debug-id="ticket-usage-attempt-2-toggle" class="[^"]*focus-visible:shadow-focus/);
});

test('compact (narrow ticket column): stats in 2 columns and the By attempt table drops its Cost column', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const full = await view({ usage });
  const compact = await view({ usage, compact: true });
  assert.match(full, /data-debug-id="ticket-usage-stats" class="grid gap-3 grid-cols-4"/);
  assert.match(compact, /data-debug-id="ticket-usage-body" data-compact="true"/);
  assert.match(compact, /data-debug-id="ticket-usage-stats" class="grid gap-3 grid-cols-2"/);
  assert.match(full, /data-debug-id="ticket-usage-attempt-1-cost"/);
  assert.doesNotMatch(compact, /ticket-usage-attempt-\d-cost|ticket-usage-attempt-\d-(holder|reviewer)-[a-z_]+-cost|"sr-only">Cost /);
  // No fixed figure columns: the name has its own full-width line (at 360px a
  // 4-column grid left ~40px for it), the figures sit under it with visible names.
  assert.doesNotMatch(compact, /grid-cols-\[minmax\(0,1fr\)/);
  assert.match(compact, /<summary data-debug-id="ticket-usage-attempt-1-toggle" class="flex min-w-0 flex-col gap-0\.5 /);
  assert.match(compact, /<span class="grid grid-cols-3 gap-x-2 text-caption pl-6"><span data-debug-id="ticket-usage-attempt-1-work" class="min-w-0 tabular-nums truncate text-info"><span class="text-faint">Work <\/span>56M/);
  assert.equal(textOf(compact, 'ticket-usage-attempt-1-total'), 'Total 64M');
  // Sub-rows: name line, then Work / Review / Total; a smaller indent than the full table.
  assert.match(compact, /<li data-debug-id="ticket-usage-attempt-1-holder-inst_w" class="flex min-w-0 flex-col gap-0\.5 py-1 pr-3[^"]*"><span class="min-w-0 truncate"[^>]*>worker #121/);
  assert.match(textOf(compact, 'ticket-usage-attempt-1-reviewer-agt_safety'), /^Safety Reviewer · Safety Reviewer #24Work —noneReview 5\.2MTotal 5\.2M$/);
  assert.match(compact, /<ul class="mb-2 border-l border-subtle ml-4 pl-2">/);
  assert.match(full, /<ul class="mb-2 border-l border-subtle ml-7 pl-3">/);
  // The decorative header row is only in the full table.
  assert.doesNotMatch(compact, /class="pl-5">Attempt</);
});

test('footnote explains claim attribution, the tail and Chain (no task); there is no waiting figure', async () => {
  const html = await view({ usage: model.normalizeTaskTokenUsage(WIRE)! });
  const note = textOf(html, 'ticket-usage-footnote');
  assert.match(note, /including time spent waiting on review/);
  assert.match(note, /stays on this ticket until it picks up another ticket or its run ends/);
  assert.match(note, /Chain \(no task\)/);
  assert.doesNotMatch(html.replace(note, ''), /[Ww]aiting/, 'no separate waiting figure');
});

test('pre-upgrade ticket (hub sends zeros, no rows) shows 0 and says why; an unstarted one says when usage appears', async () => {
  const usage = model.normalizeTaskTokenUsage(PRE_UPGRADE)!;
  assert.equal(usage.hasData, false);
  const html = await view({ usage, chainTotalTokens: 1_000_000 });
  assert.equal(textOf(html, 'ticket-usage-empty-total'), '0');
  assert.match(textOf(html, 'ticket-usage-empty'), /ran before per-ticket tracking show 0; their usage is in Chain \(no task\)/);
  assert.doesNotMatch(html, /ticket-usage-stats|ticket-usage-work|before tracking/);
  const fresh = await view({ usage, started: false });
  assert.match(textOf(fresh, 'ticket-usage-empty'), /No tokens yet\. Usage appears here once an agent works on or reviews this ticket/);
  // An unusable payload reads the same as no usage.
  assert.match(await view({ usage: null }), /data-debug-id="ticket-usage-empty"/);
});

test('partial usage (older bridge) carries a Partial badge; reported cost has no ~', async () => {
  const partial = { ...WIRE, total: { ...WIRE.total, partial: true, cost_source: 'reported' as const } };
  const html = await view({ usage: model.normalizeTaskTokenUsage(partial)! });
  assert.match(html, /data-debug-id="ticket-usage-partial"/);
  assert.equal(textOf(html, 'ticket-usage-cost-value'), '$36.79');
  assert.match(textOf(html, 'ticket-usage-cost'), /reported by the provider/);
});

test('review-only usage: the work card reads 0 with its empty line, review is still per reviewer', async () => {
  const wire: TaskTokenUsageWire = {
    ...WIRE, total: RT1, work: ZERO, review: RT1,
    reviewers: [WIRE.reviewers[1]],
    attempts: [{ attempt_no: 1, work: { figures: ZERO, holders: [] }, review: { figures: RT1, reviewers: [WIRE.attempts[0].review.reviewers[1]] } }],
  };
  const html = await view({ usage: model.normalizeTaskTokenUsage(wire)! });
  assert.equal(textOf(html, 'ticket-usage-work-total'), '0');
  assert.match(textOf(html, 'ticket-usage-work'), /0% of ticket.*No work usage yet\./);
  assert.match(textOf(html, 'ticket-usage-review'), /100% of ticket/);
  assert.equal(textOf(html, 'ticket-usage-attempt-1-work'), 'Work —none');
});

test('Attempts row figure: total and cost with work + review in the tooltip; nothing for an attempt without usage', async () => {
  const React = await import('react');
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const one = await render(React.createElement(card.AttemptUsageFigure, { usage, attemptNo: 1 }));
  assert.match(one, /data-debug-id="ticket-view-attempt-usage-1" title="Attempt 1: work 56M \+ review 7\.9M tokens consumed"/);
  assert.equal(textOf(one, 'ticket-view-attempt-usage-1'), '64M · ~$26.05');
  // Compact (narrow ticket column): tokens only, so the row's description keeps its width; the tooltip still has the split.
  const compact = await render(React.createElement(card.AttemptUsageFigure, { usage, attemptNo: 1, compact: true }));
  assert.equal(textOf(compact, 'ticket-view-attempt-usage-1'), '64M');
  assert.match(compact, /title="Attempt 1: work 56M \+ review 7\.9M tokens consumed"/);
  assert.equal(await render(React.createElement(card.AttemptUsageFigure, { usage, attemptNo: 3 })), '');
  assert.equal(await render(React.createElement(card.AttemptUsageFigure, { usage: model.normalizeTaskTokenUsage(PRE_UPGRADE), attemptNo: 1 })), '');
  assert.equal(await render(React.createElement(card.AttemptUsageFigure, { usage: null, attemptNo: 1 })), '');
});

test('TicketAttemptsCard shows each attempt row\u2019s figure from the shared usage', async () => {
  const React = await import('react');
  const { TicketAttemptsCard } = await import('./TicketAttemptsCard.tsx');
  const { buildTaskNames } = await import('./taskNames.ts');
  const task: any = { task_id: 'task_1', chain_id: 'chain_1', title: 'T', state: 'done', attempt_no: 2, requirements: { revision: 1, submitted_revision: 1 }, brief: {} };
  const names = buildTaskNames({ tasks: [task] });
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await render(React.createElement(TicketAttemptsCard, { task, names, lease: null, usage }));
  assert.equal(textOf(html, 'ticket-view-attempt-usage-2'), card.figureText(usage.attempts[1].total));
  assert.equal(textOf(html, 'ticket-view-attempt-usage-1'), '64M · ~$26.05');
  // The figure sits between the row text and the state pill.
  const row = textOf(html, 'ticket-view-attempt-2');
  assert.match(row, /accepted.*~\$.*Done$/);
  const narrow = await render(React.createElement(TicketAttemptsCard, { task, names, lease: null, usage, usageCompact: true }));
  assert.equal(textOf(narrow, 'ticket-view-attempt-usage-1'), '64M');
  // Without usage the rows are unchanged.
  assert.doesNotMatch(await render(React.createElement(TicketAttemptsCard, { task, names, lease: null })), /ticket-view-attempt-usage/);
});

test('section wrapper: loading and error states', async () => {
  const React = await import('react');
  const base = { usage: null, chainTotalTokens: null, loading: false, error: false };
  const loading = await render(React.createElement(card.TicketUsageCard, { data: { ...base, loading: true }, started: true }));
  assert.match(loading, /data-debug-id="ticket-usage"/);
  // A card-sized placeholder (min height), not one line, to limit layout shift.
  assert.match(loading, /data-debug-id="ticket-usage-loading" aria-busy="true" class="flex min-h-72 /);
  assert.match(textOf(loading, 'ticket-usage-loading'), /^Loading token usage…$/);
  const error = await render(React.createElement(card.TicketUsageCard, { data: { ...base, error: true, retry: () => {} }, started: true }));
  assert.match(textOf(error, 'ticket-usage-error'), /^Could not load token usage\.Retry$/);
  assert.match(error, /<button[^>]*data-debug-id="ticket-usage-retry-btn"/);
  // Without a retry callback there is no dead button.
  const noRetry = await render(React.createElement(card.TicketUsageCard, { data: { ...base, error: true }, started: true }));
  assert.doesNotMatch(noRetry, /ticket-usage-retry-btn/);
});

test('error Retry calls the hook\u2019s retry', async () => {
  const React = await import('react');
  let calls = 0;
  const el: any = card.TicketUsageCard({ data: { usage: null, chainTotalTokens: null, loading: false, error: true, retry: () => { calls += 1; } }, started: true });
  // Find the Button element in the returned tree and invoke its onClick.
  const find = (node: any): any => {
    if (!node || typeof node !== 'object') return null;
    if (node.props?.['data-debug-id'] === 'ticket-usage-retry-btn') return node;
    const kids = React.Children.toArray(node.props?.children);
    for (const k of kids) { const hit = find(k); if (hit) return hit; }
    return null;
  };
  const btn = find(el);
  assert.ok(btn, 'retry button');
  btn.props.onClick();
  assert.equal(calls, 1);
});

test('stat label is Cost; its caption says estimate, reported or mixed', async () => {
  const html = await view({ usage: model.normalizeTaskTokenUsage(WIRE)! });
  assert.match(textOf(html, 'ticket-usage-cost'), /^Cost~\$36\.79estimate$/);
  assert.doesNotMatch(html, /Est\. cost/);
});

test('pure helpers: percentages and role split', () => {
  assert.equal(card.percentText(0, 0), '0');
  assert.equal(card.percentText(1, 3), '33.3');
  assert.equal(card.percentText(5, 5), '100');
  const z = model.ZERO_TASK_TOKEN_FIGURES;
  assert.deepEqual(card.roleSplit(z, z), { work: '0', review: '0', workPct: 0, reviewPct: 0 });
  const w = { ...z, totalTokens: 874 };
  const r = { ...z, totalTokens: 126 };
  assert.deepEqual(card.roleSplit(w, r), { work: '87.4', review: '12.6', workPct: 87.4, reviewPct: 12.6 });
  assert.equal(card.attemptFigure(undefined), null);
});

test('every debug id in TicketUsageCard.tsx is registered in docs/ui-debug-ids.md', () => {
  const src = fs.readFileSync(fileURLToPath(new URL('./TicketUsageCard.tsx', import.meta.url)), 'utf8');
  const docs = fs.readFileSync(fileURLToPath(new URL('../../../../docs/ui-debug-ids.md', import.meta.url)), 'utf8');
  const row = docs.split('\n').find((l) => l.startsWith('| `TicketUsageCard`'));
  assert.ok(row, 'TicketUsageCard row in the registry');
  const literal = [...src.matchAll(/data-debug-id="([^"]+)"/g)].map((m) => m[1]);
  const passed = [...src.matchAll(/debugId="([^"]+)"/g)].map((m) => m[1]);
  for (const id of [...literal, ...passed]) assert.ok(row!.includes(`\`${id}\``) || row!.includes(id), `${id} is registered`);
  // Templated ids: every `${base}-...` / `ticket-usage-...-${...}` family is listed by its prefix.
  for (const prefix of ['ticket-usage-attempt-${n}', 'ticket-usage-work-attempt-${n}', 'ticket-usage-reviewer-${agentId}', 'ticket-usage-channel-', 'ticket-view-attempt-usage-${n}']) {
    assert.ok(row!.includes(prefix), `${prefix} family is registered`);
  }
});
