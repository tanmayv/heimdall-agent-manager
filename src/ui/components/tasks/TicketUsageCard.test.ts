// Ticket detail token usage (REQ-TTU-6, redesigned in REQ-TTU-10): one
// collapsible card, closed on load, whose header shows tokens and cost; opened,
// the 4px Work/Review split bar, one Work/Review/Total table (attempts newest
// first, then Total with the costs) and the cache / chain share footer; attempt
// rows open to their workers and reviewers, the footer to the channels and the
// note. The header states (Working row, 0, at least ~$, no cost, Loading…,
// Couldn't load + Retry), the removed REQ-TTU-6 elements, the Attempts row
// figure, accessibility and the debug-id registry.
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

const ALL_OPEN = { defaultOpen: true, defaultOpenAttempts: [1, 2], defaultCacheOpen: true };

test('closed on load: the header shows Token usage, tokens (primary ink) and cost (muted) and a chevron; nothing else', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  assert.equal(usage.total.totalTokens, 91_660_000);
  const html = await view({ usage, chainTotalTokens: 236_800_000 });
  assert.match(html, /^<section data-debug-id="ticket-usage" class="rounded-lg border border-subtle bg-surface">/, 'styled like TicketDetailsCard');
  assert.match(html, /<button type="button" aria-expanded="false" data-debug-id="ticket-usage-toggle"/);
  assert.equal(textOf(html, 'ticket-usage-toggle'), 'Token usage91M · ~$36.79');
  assert.match(html, /<span class="font-medium text-primary">91M<\/span>/);
  assert.match(html, /data-debug-id="ticket-usage-total-cost" title="Estimated cost from the pricing table" class="text-label text-muted"> · ~\$36\.79</);
  assert.match(html, /<svg[^>]*aria-hidden="true"/, 'a decorative chevron');
  assert.doesNotMatch(html, /ticket-usage-body/);
});

test('opened: 4px Work/Review split bar with a text label, then the column names', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage, defaultOpen: true });
  assert.match(html, /aria-expanded="true" data-debug-id="ticket-usage-toggle"/);
  const split = card.roleSplit(usage.work, usage.review);
  assert.equal(split.workPct + split.reviewPct, 100);
  assert.match(html, new RegExp(`data-debug-id="ticket-usage-split-bar" role="img" aria-label="Work ${split.work.replace('.', '\\.')} percent, review ${split.review.replace('.', '\\.')} percent"[^>]*class="flex h-1 w-full`));
  assert.match(html, /data-part="work" class="block h-full bg-info"/);
  assert.match(html, /data-part="review" class="block h-full bg-review"/);
  // The column header is decorative; each cell carries its own name for screen readers.
  assert.match(html, /<div aria-hidden="true" class="grid grid-cols-\[minmax\(0,1fr\)_3\.75rem_3\.75rem_3\.75rem\][^"]*"><span><\/span><span[^>]*><i class="[^"]*bg-info"><\/i>Work<\/span><span[^>]*><i class="[^"]*bg-review"><\/i>Review<\/span><span class="text-right">Total<\/span>/);
});

test('opened: one Work/Review/Total table, attempts newest first, then a Total row with the cost under each figure', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage, defaultOpen: true });
  assert.ok(html.indexOf('"ticket-usage-attempt-2"') < html.indexOf('"ticket-usage-attempt-1"'), 'newest attempt first');
  assert.ok(html.indexOf('"ticket-usage-attempt-1"') < html.indexOf('"ticket-usage-total-row"'), 'Total after the attempts');
  assert.equal(textOf(html, 'ticket-usage-attempt-1-work'), 'Work 56M');
  assert.equal(textOf(html, 'ticket-usage-attempt-1-review'), 'Review 7.9M');
  assert.equal(textOf(html, 'ticket-usage-attempt-1-total'), 'Total 64M');
  assert.equal(textOf(html, 'ticket-usage-attempt-2-total'), 'Total 26M');
  // No cost on attempt lines (user decision); cost under Work, Review and Total of the Total row.
  assert.doesNotMatch(html, /ticket-usage-attempt-\d-[a-z]+-cost/);
  assert.equal(textOf(html, 'ticket-usage-total-work'), 'Work 79MWork cost ~$29.13');
  assert.equal(textOf(html, 'ticket-usage-total-review'), 'Review 12MReview cost ~$7.66');
  assert.equal(textOf(html, 'ticket-usage-total-total'), 'Total 91MTotal cost ~$36.79');
  // Attempt rows start closed.
  assert.match(html, /aria-expanded="false" data-debug-id="ticket-usage-attempt-2-toggle"/);
  assert.doesNotMatch(html, /ticket-usage-attempt-\d-people/);
});

test('opened: footer row with % read from cache (left) and % of chain (right), shown once for the ticket', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage, chainTotalTokens: 236_800_000, defaultOpen: true });
  const cache = card.wholePercent(usage.total.consumed.cacheRead, usage.total.totalTokens);
  assert.equal(cache, '97');
  assert.equal(textOf(html, 'ticket-usage-cache-share'), '97% read from cache');
  assert.equal(textOf(html, 'ticket-usage-chain-share'), `${card.wholePercent(usage.total.totalTokens, 236_800_000)}% of chain`);
  assert.equal(textOf(html, 'ticket-usage-chain-share'), '39% of chain');
  assert.ok(html.indexOf('ticket-usage-cache-share') < html.indexOf('ticket-usage-chain-share'));
  assert.equal((html.match(/read from cache/g) || []).length, 1, 'cache share once per ticket');
  assert.match(html, /aria-expanded="false" data-debug-id="ticket-usage-cache-toggle"/);
  // Unknown chain total: no "% of chain", never "0% of chain".
  assert.doesNotMatch(await view({ usage, chainTotalTokens: null, defaultOpen: true }), /of chain/);
});

test('an attempt row opens to its workers and reviewers, one line each, with the figure in the Work or Review column', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage, defaultOpen: true, defaultOpenAttempts: [1] });
  assert.match(html, /aria-expanded="true" data-debug-id="ticket-usage-attempt-1-toggle"/);
  assert.equal(textOf(html, 'ticket-usage-attempt-1-holder-inst_w'), 'worker #121Work 56MReview none');
  assert.equal(textOf(html, 'ticket-usage-attempt-1-reviewer-agt_safety'), 'Safety Reviewer #24Work noneReview 5.2M');
  assert.equal(textOf(html, 'ticket-usage-attempt-1-reviewer-agt_runner'), 'Test Runner #7Work noneReview 2.7M');
  assert.doesNotMatch(html, /ticket-usage-attempt-2-people/, 'attempt 2 stays closed');
  // Empty cells: a visible dash on attempt rows is aria-hidden and reads "none"; sub-rows read "none" only.
  const review = { ...WIRE, attempts: [{ ...WIRE.attempts[0], review: { figures: ZERO, reviewers: [] } }] };
  const dash = await view({ usage: model.normalizeTaskTokenUsage(review)!, defaultOpen: true });
  assert.match(dash, /data-debug-id="ticket-usage-attempt-1-review"[^>]*><span class="max-w-full truncate"><span class="sr-only">Review <\/span><span aria-hidden="true" class="text-muted">—<\/span><span class="sr-only">none<\/span>/);
});

test('the footer opens to cache read, cache write, new input and output, plus the one-line note', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const html = await view({ usage, defaultOpen: true, defaultCacheOpen: true });
  assert.match(html, /aria-expanded="true" data-debug-id="ticket-usage-cache-toggle"/);
  assert.equal(textOf(html, 'ticket-usage-channel-cache-read'), '88M');
  assert.equal(textOf(html, 'ticket-usage-channel-cache-write'), '2.2M');
  assert.equal(textOf(html, 'ticket-usage-channel-input'), '110K');
  assert.equal(textOf(html, 'ticket-usage-channel-output'), '740K');
  assert.match(textOf(html, 'ticket-usage-channels'), /^Cache read88MCache write2\.2MNew input110KOutput740K/);
  assert.equal(textOf(html, 'ticket-usage-note'), 'Includes time waiting on review. Costs marked ~ are estimates.');
});

test('removed: stat tiles, Work/Review cards, the consumed bar and legend, the bordered By attempt list and the explanation paragraph', async () => {
  const html = await view({ usage: model.normalizeTaskTokenUsage(WIRE)!, chainTotalTokens: 236_800_000, ...ALL_OPEN });
  assert.doesNotMatch(html, /ticket-usage-stats|ticket-usage-cost"|ticket-usage-work"|ticket-usage-review"|ticket-usage-role-split|ticket-usage-channels-bar|ticket-usage-footnote/);
  assert.doesNotMatch(html, /What was consumed|By attempt|Share of chain|Cache share|% of ticket|Consumed</);
  assert.doesNotMatch(html, /overflow-hidden rounded-lg border border-subtle bg-surface/, 'no bordered list inside the card');
  assert.doesNotMatch(html, /<details|<summary/, 'toggles are buttons');
  assert.doesNotMatch(html, /[Ww]aiting<|Waiting on/, 'no waiting figure');
});

test('states: a running first attempt says Working; nothing recorded shows 0 and does not open', async () => {
  const one = { ...WIRE, total: WIRE.attempts[0].work.figures, work: WIRE.attempts[0].work.figures, review: ZERO, reviewers: [],
    attempts: [{ attempt_no: 1, work: WIRE.attempts[0].work, review: { figures: ZERO, reviewers: [] } }] };
  const running = await view({ usage: model.normalizeTaskTokenUsage(one)!, workingAttempt: 1, defaultOpen: true });
  assert.equal(textOf(running, 'ticket-usage-toggle'), 'Token usage56M · ~$21.10');
  assert.equal(textOf(running, 'ticket-usage-attempt-1-working'), 'Working');
  assert.match(running, /data-debug-id="ticket-usage-attempt-1-working" class="[^"]*text-info"><i aria-hidden="true"/);
  assert.doesNotMatch(await view({ usage: model.normalizeTaskTokenUsage(WIRE)!, workingAttempt: 0, defaultOpen: true }), /-working"/);

  for (const usage of [model.normalizeTaskTokenUsage(PRE_UPGRADE), null]) {
    const html = await view({ usage, defaultOpen: true });
    assert.equal(textOf(html, 'ticket-usage-empty-total'), '0');
    assert.doesNotMatch(html, /<button|aria-expanded|ticket-usage-body/, 'does not open');
  }
});

test('states: some tokens unpriced = "at least ~$"; no cost known = tokens only; a reported cost has no ~', async () => {
  const unpriced = { ...WIRE, total: { ...WIRE.total, priced_all: false } };
  assert.equal(textOf(await view({ usage: model.normalizeTaskTokenUsage(unpriced)! }), 'ticket-usage-toggle'), 'Token usage91M · at least ~$36.79');
  const none = { ...WIRE, total: { ...WIRE.total, cost_source: 'none' as const } };
  const noCost = await view({ usage: model.normalizeTaskTokenUsage(none)! });
  assert.equal(textOf(noCost, 'ticket-usage-toggle'), 'Token usage91M');
  assert.doesNotMatch(noCost, /ticket-usage-total-cost/);
  const reported = { ...WIRE, total: { ...WIRE.total, cost_source: 'reported' as const } };
  assert.equal(textOf(await view({ usage: model.normalizeTaskTokenUsage(reported)! }), 'ticket-usage-toggle'), 'Token usage91M · $36.79');
  // Opened: the Total-row cells use the short form "~$36.79+" so the 3.75rem column never
  // truncates it, and still read "at least" to screen readers ("+" is aria-hidden).
  const allUnpriced = { ...unpriced, work: { ...WIRE.work, priced_all: false }, review: { ...WIRE.review, priced_all: false } };
  const opened = await view({ usage: model.normalizeTaskTokenUsage(allUnpriced)!, defaultOpen: true });
  assert.equal(textOf(opened, 'ticket-usage-total-total-cost'), 'Total cost at least ~$36.79+');
  assert.equal(textOf(opened, 'ticket-usage-total-work-cost'), 'Work cost at least ~$29.13+');
  assert.match(opened, /data-debug-id="ticket-usage-total-review-cost"[^>]*><span class="sr-only">Review cost at least <\/span>~\$7\.66<span aria-hidden="true">\+<\/span><\/span>/);
  const visibleBody = textOf(opened.replace(/<span class="sr-only">[^<]*<\/span>/g, ''), 'ticket-usage-body');
  assert.doesNotMatch(visibleBody, /at least/, 'visible body text uses the short form; the words stay in the header and the screen-reader text');
  assert.match(textOf(opened, 'ticket-usage-toggle'), /at least ~\$36\.79/);
  assert.equal(card.costText({ costUsd: 1.2, costSource: 'estimate', pricedAll: false })!.text, 'at least ~$1.20');
  assert.equal(card.costText({ costUsd: null, costSource: 'none', pricedAll: true }), null);
});

test('states: Loading… and Couldn\u2019t load + Retry sit in the header and do not open', async () => {
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const loading = await view({ usage: null, loading: true, defaultOpen: true });
  assert.equal(textOf(loading, 'ticket-usage-loading'), 'Loading…');
  assert.match(loading, /aria-busy="true"/);
  assert.doesNotMatch(loading, /<button|ticket-usage-body/);
  // An error with stale data still shows the error, not the old figures.
  const error = await view({ usage, error: true, onRetry: () => {}, defaultOpen: true });
  assert.equal(textOf(error, 'ticket-usage-error'), "Couldn't loadRetry");
  assert.match(error, /<button type="button" data-debug-id="ticket-usage-retry-btn" class="[^"]*text-accent/);
  assert.doesNotMatch(error, /aria-expanded|ticket-usage-body/);
  assert.doesNotMatch(await view({ usage: null, error: true }), /ticket-usage-retry-btn/, 'no dead Retry without a callback');
});

test('TicketUsageCard passes the hook\u2019s data, Retry and the working attempt to the view', async () => {
  let calls = 0;
  const retry = () => { calls += 1; };
  const usage = model.normalizeTaskTokenUsage(WIRE)!;
  const el: any = card.TicketUsageCard({ data: { usage, chainTotalTokens: 5, loading: false, error: true, retry }, workingAttempt: 2 });
  assert.equal(el.type, card.TicketUsageCardView);
  assert.deepEqual({ ...el.props, onRetry: undefined }, { usage, chainTotalTokens: 5, loading: false, error: true, onRetry: undefined, workingAttempt: 2 });
  el.props.onRetry();
  assert.equal(calls, 1);
});

test('partial (legacy) usage is one muted line inside the opened card, only when it applies', async () => {
  const partial = { ...WIRE, total: { ...WIRE.total, partial: true } };
  const html = await view({ usage: model.normalizeTaskTokenUsage(partial)!, defaultOpen: true });
  assert.match(html, /<p data-debug-id="ticket-usage-partial" class="pb-2 text-label text-muted">Some of this usage came from an older bridge/);
  assert.doesNotMatch(await view({ usage: model.normalizeTaskTokenUsage(WIRE)!, defaultOpen: true }), /ticket-usage-partial/);
  assert.doesNotMatch(await view({ usage: model.normalizeTaskTokenUsage(partial)! }), /ticket-usage-partial/, 'not in the closed header');
});

test('styling: tokens only, gold only on Retry, tabular numerals, 44px rows on a phone, one layout at every width', async () => {
  const html = await view({ usage: model.normalizeTaskTokenUsage(WIRE)!, chainTotalTokens: 236_800_000, ...ALL_OPEN });
  // No raw hex in any class or style (names such as "worker #121" are text).
  assert.doesNotMatch(html, /(class|style)="[^"]*#[0-9a-fA-F]{3,8}\b/);
  assert.doesNotMatch(html, /accent/, 'no gold in the opened card (only Retry and focus)');
  for (const id of ['ticket-usage-attempt-1-work', 'ticket-usage-total-total', 'ticket-usage-cache-share', 'ticket-usage-channel-output']) {
    assert.match(html, new RegExp(`data-debug-id="${id}" class="[^"]*tabular-nums`), `${id} uses tabular numerals`);
  }
  assert.match(html, /data-debug-id="ticket-usage-attempt-1-toggle"[^>]*class="[^"]*min-h-11 sm:min-h-9/);
  assert.match(html, /data-debug-id="ticket-usage-cache-toggle" class="[^"]*min-h-11 sm:min-h-9/);
  assert.match(html, /data-debug-id="ticket-usage-toggle" class="flex min-h-11 /);
  assert.doesNotMatch(html, /data-compact|grid-cols-2 gap-3|grid-cols-4/, 'no compact variant');
});

test('accessibility: every toggle is a button with aria-expanded and a debug id', async () => {
  const html = await view({ usage: model.normalizeTaskTokenUsage(WIRE)!, ...ALL_OPEN });
  const buttons = html.match(/<button[^>]*>/g) || [];
  assert.equal(buttons.length, 4, 'header, 2 attempts, footer');
  for (const b of buttons) {
    assert.match(b, /type="button"/);
    assert.match(b, /aria-expanded="(true|false)"/);
    assert.match(b, /data-debug-id="ticket-usage-[a-z0-9-]+"/);
    assert.match(b, /focus-visible:shadow-focus/);
  }
});

test('clicking the header, an attempt row and the footer opens and closes them (closed on load)', async () => {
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
  try {
    await act(async () => root.render(React.createElement(card.TicketUsageCardView, { usage: model.normalizeTaskTokenUsage(WIRE)!, chainTotalTokens: 236_800_000 })));
    assert.equal(get('ticket-usage-toggle')!.getAttribute('aria-expanded'), 'false');
    assert.equal(get('ticket-usage-body'), null);
    await click('ticket-usage-toggle');
    assert.equal(get('ticket-usage-toggle')!.getAttribute('aria-expanded'), 'true');
    assert.ok(get('ticket-usage-body'));
    await click('ticket-usage-attempt-1-toggle');
    assert.equal(get('ticket-usage-attempt-1-toggle')!.getAttribute('aria-expanded'), 'true');
    assert.ok(get('ticket-usage-attempt-1-holder-inst_w'));
    assert.equal(get('ticket-usage-attempt-2-people'), null, 'rows open one by one');
    await click('ticket-usage-cache-toggle');
    assert.ok(get('ticket-usage-note'));
    await click('ticket-usage-attempt-1-toggle');
    assert.equal(get('ticket-usage-attempt-1-people'), null);
    await click('ticket-usage-toggle');
    assert.equal(get('ticket-usage-body'), null);
  } finally {
    await act(async () => root.unmount());
    dom.window.close();
    for (const [key, value] of saved) { if (value) Object.defineProperty(globalThis, key, value); else delete (globalThis as any)[key]; }
  }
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

test('TicketView marks the current attempt Working with the Attempts card\u2019s rule', () => {
  const src = fs.readFileSync(fileURLToPath(new URL('./TicketView.tsx', import.meta.url)), 'utf8');
  assert.match(src, /<TicketUsageCard data=\{tokenUsage\} workingAttempt=\{state === 'in_progress' && lease\?\.phase !== 'waiting' \? attempt\.no : 0\} \/>/);
});

test('pure helpers: percentages and role split', () => {
  assert.equal(card.percentText(0, 0), '0');
  assert.equal(card.percentText(1, 3), '33.3');
  assert.equal(card.percentText(5, 5), '100');
  assert.equal(card.wholePercent(0, 10), '0');
  assert.equal(card.wholePercent(1, 1000), '<1');
  assert.equal(card.wholePercent(14, 100), '14');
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
  for (const id of [...literal, ...passed]) assert.ok(row!.includes(`\`${id}\``), `${id} is registered`);
  // Templated ids: every `${base}-...` / `ticket-usage-...-${...}` family is listed by its prefix.
  for (const prefix of ['ticket-usage-attempt-${n}', 'ticket-usage-attempt-${n}-toggle', 'ticket-usage-attempt-${n}-working', 'ticket-usage-attempt-${n}-people', 'ticket-usage-total-${work', 'ticket-usage-channel-', 'ticket-view-attempt-usage-${n}']) {
    assert.ok(row!.includes(prefix), `${prefix} family is registered`);
  }
  // Removed REQ-TTU-6 ids are gone from the registry too.
  for (const gone of ['ticket-usage-stats', 'ticket-usage-role-split', 'ticket-usage-channels-bar', 'ticket-usage-footnote', 'ticket-usage-work-attempt-']) {
    assert.ok(!row!.includes(gone), `${gone} is no longer registered`);
  }
});
