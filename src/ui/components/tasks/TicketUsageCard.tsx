// Ticket detail: token usage of one ticket (REQ-TTU-6, redesigned in REQ-TTU-10
// per the user's spec artifact://art_18f3e8f59f68e54c and its mock).
//
// One collapsible card like TicketDetailsCard, closed on load. The header always
// shows the ticket's tokens and cost; opened it shows the Work/Review split bar,
// one Work/Review/Total table (attempts newest first, then a Total row with the
// costs) and a footer with the cache share and the share of the chain. Attempt
// rows expand to their workers and reviewers; the footer expands to the
// consumed channels.
//
// TicketUsageCardView is pure apart from its open/closed state (its initial
// state is a prop, for tests and static renders); the TicketView wires the hub
// read through useTicketTokenUsage and passes the same usage to the Attempts
// rows (AttemptUsageFigure), so one fetch serves both. Normalization lives in
// taskchain/taskTokenUsageModel.ts (REQ-TTU-5).
//
// Rules from the user's decisions (plan section 9):
//   - Work and Review are always two separate totals;
//   - waiting-time tokens are inside them (there is no waiting figure);
//   - usage on no ticket is the chain-level "Outside tickets" figure, never here;
//   - a ticket from before per-ticket tracking has no rows and shows 0.
//
// Tests: TicketUsageCard.test.ts beside this file.
import React from 'react';
import { Icon, Text } from '@ui';
import { useGetTaskChainTokenUsageByTaskQuery, useGetTaskTokenUsageQuery } from '../../api/endpoints/taskChains';
import { retainTaskTokenUsageView } from '../../api/taskTokenUsageRefresh';
import { retainChainTokenUsageView } from '../../api/chainTokenUsageRefresh';
import { costLabel, formatTokens } from '../extension/tokenUsageModel';
import { normalizeChainTokenUsage } from '../taskchain/chainTokenUsageModel';
import {
  normalizeTaskTokenUsage,
  type TaskTokenAttempt,
  type TaskTokenFigures,
  type TaskTokenUsage,
} from '../taskchain/taskTokenUsageModel';

/* Pure helpers (exported for the tests and the Progress panel) ------------ */

/** part / whole as a percentage with one decimal ("87.4"); "0" when whole is 0. */
export function percentText(part: number, whole: number): string {
  if (!(whole > 0) || !(part > 0)) return '0';
  const pct = Math.min((part * 100) / whole, 100);
  const rounded = Math.round(pct * 10) / 10;
  return Number.isInteger(rounded) ? String(rounded) : rounded.toFixed(1);
}

/** part / whole as a whole percentage ("93"); "<1" for a share that rounds to 0. */
export function wholePercent(part: number, whole: number): string {
  if (!(whole > 0) || !(part > 0)) return '0';
  const pct = Math.round(Math.min((part * 100) / whole, 100));
  return pct === 0 ? '<1' : String(pct);
}

/** Work's and review's share of the ticket, one decimal each, summing to 100 when there is usage. */
export function roleSplit(work: TaskTokenFigures, review: TaskTokenFigures): { work: string; review: string; workPct: number; reviewPct: number } {
  const sum = work.totalTokens + review.totalTokens;
  if (sum <= 0) return { work: '0', review: '0', workPct: 0, reviewPct: 0 };
  const workPct = Math.round((work.totalTokens * 1000) / sum) / 10;
  const reviewPct = Math.round((100 - workPct) * 10) / 10;
  const fmt = (n: number) => (Number.isInteger(n) ? String(n) : n.toFixed(1));
  return { work: fmt(workPct), review: fmt(reviewPct), workPct, reviewPct };
}

/**
 * The cost as shown beside a figure: "~$1.69", "$1.69" (reported), "at least
 * ~$1.20" when some tokens had no price; null when no cost is known.
 */
export function costText(f: { costUsd: number | null; costSource: TaskTokenFigures['costSource']; pricedAll: boolean }): { text: string; title: string } | null {
  const label = costLabel(f.costUsd, f.costSource, f.pricedAll);
  if (!label) return null;
  return { text: label.complete ? label.text : `at least ${label.text}`, title: label.title };
}

/** "61.4M · ~$21.10", or just the tokens when no cost is known. */
export function figureText(f: TaskTokenFigures): string {
  const cost = costText(f);
  return cost ? `${formatTokens(f.totalTokens)} · ${cost.text}` : formatTokens(f.totalTokens);
}

/** The Attempts row figure: total and cost, with work + review in the tooltip; null without usage. */
export function attemptFigure(attempt: TaskTokenAttempt | undefined): { text: string; title: string } | null {
  if (!attempt || attempt.total.totalTokens <= 0) return null;
  return {
    text: figureText(attempt.total),
    title: `Attempt ${attempt.attemptNo}: work ${formatTokens(attempt.work.figures.totalTokens)} + review ${formatTokens(attempt.review.figures.totalTokens)} tokens consumed`,
  };
}

/* Data hook --------------------------------------------------------------- */

/**
 * Reads the ticket's usage (and the chain total for "% of chain") and keeps
 * both refreshed by token events while the ticket is shown (paced,
 * api/taskTokenUsageRefresh.ts, api/chainTokenUsageRefresh.ts). Call it once
 * per ticket view; the card and the Attempts rows share its result.
 */
export interface TicketTokenUsageData {
  usage: TaskTokenUsage | null;
  chainTotalTokens: number | null;
  loading: boolean;
  error: boolean;
  /** Re-reads the ticket's usage (the error state's Retry). */
  retry?: () => void;
}

export function useTicketTokenUsage(taskId: string, chainId: string): TicketTokenUsageData {
  const task = useGetTaskTokenUsageQuery({ taskId }, { skip: !taskId });
  // The ?include=tasks chain read: the same cache entry as the board and the chain
  // usage view, so a chain is fetched once (REQ-TTU-7); its total is unchanged.
  const chain = useGetTaskChainTokenUsageByTaskQuery({ chainId }, { skip: !chainId });
  const usage = React.useMemo(() => normalizeTaskTokenUsage(task.data), [task.data]);
  const chainUsage = React.useMemo(() => normalizeChainTokenUsage(chain.data), [chain.data]);
  // Missed changes while hidden mark the view stale: refetch once on mount
  // unless a fetch is already under way.
  const taskFetching = React.useRef(task.isFetching);
  taskFetching.current = task.isFetching;
  const chainFetching = React.useRef(chain.isFetching);
  chainFetching.current = chain.isFetching;
  const refetchTask = task.refetch;
  const refetchChain = chain.refetch;
  React.useEffect(() => {
    if (!taskId) return undefined;
    const view = retainTaskTokenUsageView(taskId, chainId);
    if (view.stale && !taskFetching.current) refetchTask();
    return view.release;
  }, [taskId, chainId]);
  React.useEffect(() => {
    if (!chainId) return undefined;
    const view = retainChainTokenUsageView(chainId);
    if (view.stale && !chainFetching.current) refetchChain();
    return view.release;
  }, [chainId]);
  return {
    usage,
    chainTotalTokens: chainUsage?.hasData ? chainUsage.total.totalTokens : null,
    // Uninitialized counts as loading, so the first paint never flashes the "0" empty state.
    loading: !!taskId && !task.data && !task.error && (task.isLoading || task.isUninitialized || task.isFetching),
    error: !!task.error && !task.data,
    retry: () => { if (taskId) refetchTask(); },
  };
}

/* Shared pieces (also used by the Progress panel) ------------------------- */

/** Tokens in primary ink, cost muted: "1.9M · ~$1.69". */
export function UsageFigure({ figures, debugId, tokensText }: {
  figures: Pick<TaskTokenFigures, 'totalTokens' | 'costUsd' | 'costSource' | 'pricedAll'>;
  debugId: string;
  /** Overrides the token text (a signed figure). */
  tokensText?: string;
}) {
  const cost = costText(figures);
  return (
    <span data-debug-id={debugId} className="whitespace-nowrap text-body-sm tabular-nums">
      <span className="font-medium text-primary">{tokensText ?? formatTokens(figures.totalTokens)}</span>
      {cost ? (
        <span data-debug-id={`${debugId}-cost`} title={cost.title} className="text-label text-muted">{` · ${cost.text}`}</span>
      ) : null}
    </span>
  );
}

/** The chevron of a toggle; decorative (the button carries aria-expanded). */
export function ToggleChevron({ open }: { open: boolean }) {
  return <Icon name={open ? 'chevron-up' : 'chevron-down'} size={14} className="shrink-0 text-muted" />;
}

/** A 4px horizontal split bar, named in words (never colour alone). */
export function SplitBar({ parts, label, debugId }: { parts: Array<{ key: string; pct: number; className: string }>; label: string; debugId: string }) {
  return (
    <div data-debug-id={debugId} role="img" aria-label={label} title={label} className="flex h-1 w-full overflow-hidden rounded-pill bg-neutral-soft">
      {parts.filter((p) => p.pct > 0).map((p) => (
        <i key={p.key} data-part={p.key} className={`block h-full ${p.className}`} style={{ width: `${Math.round(Math.min(p.pct, 100) * 100) / 100}%` }} />
      ))}
    </div>
  );
}

/* Table ------------------------------------------------------------------- */

/* One column template for the header, the rows, the sub-rows and the Total
   row. Three 3.75rem figure columns leave ~90px for the name in a 360px
   viewport, so the same layout serves the phone (no compact variant). */
const COLS = 'grid grid-cols-[minmax(0,1fr)_3.75rem_3.75rem_3.75rem] items-center gap-x-2';
/* Rows are 44px tall on a phone (touch target), denser from sm. */
const ROW_H = 'min-h-11 sm:min-h-9';
const TOGGLE = 'w-full text-left rounded-md hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus';

/**
 * One figure cell. Its column name is part of the cell for screen readers
 * (the header row is decorative), so a row never reads as bare numbers (WCAG
 * 1.3.1). An empty cell reads as "none": with a visible dash on attempt rows,
 * blank on sub-rows (dash = false).
 */
function Cell({ label, tokens, debugId, className = 'text-primary', dash = true, cost }: {
  label: string; tokens: number | null; debugId?: string; className?: string; dash?: boolean; cost?: TaskTokenFigures;
}) {
  const has = tokens !== null && tokens > 0;
  // The short form fits the 3.75rem column: "~$0.85", or "~$0.85+" when some
  // tokens had no price (read "at least ~$0.85"; the header keeps the words).
  const c = cost ? costLabel(cost.costUsd, cost.costSource, cost.pricedAll) : null;
  return (
    <span data-debug-id={debugId} className={`flex min-w-0 flex-col items-end text-right tabular-nums ${className}`}>
      <span className="max-w-full truncate">
        <span className="sr-only">{`${label} `}</span>
        {has
          ? formatTokens(tokens!)
          : <>{dash ? <span aria-hidden="true" className="text-muted">—</span> : null}<span className="sr-only">none</span></>}
      </span>
      {c ? (
        <span data-debug-id={debugId && `${debugId}-cost`} title={c.title} className="max-w-full truncate text-label font-normal text-muted">
          <span className="sr-only">{`${label} cost ${c.complete ? '' : 'at least '}`}</span>{c.text}
          {c.complete ? null : <span aria-hidden="true">+</span>}
        </span>
      ) : null}
    </span>
  );
}

function plural(n: number, word: string): string {
  return `${n} ${word}${n === 1 ? '' : 's'}`;
}

function AttemptRow({ attempt, working, open, onToggle }: { attempt: TaskTokenAttempt; working: boolean; open: boolean; onToggle: () => void }) {
  const n = attempt.attemptNo;
  const base = `ticket-usage-attempt-${n}`;
  const workers = new Set(attempt.work.holders.map((h) => h.instanceId)).size;
  const reviewers = attempt.review.reviewers.length;
  return (
    <li data-debug-id={base} className="border-t border-subtle">
      <button
        type="button"
        aria-expanded={open}
        onClick={onToggle}
        data-debug-id={`${base}-toggle`}
        title={`Attempt ${n}: ${plural(workers, 'worker')} · ${plural(reviewers, 'reviewer')}`}
        className={`${COLS} ${ROW_H} ${TOGGLE} py-1.5 text-body-sm`}
      >
        <span className="flex min-w-0 flex-wrap items-center gap-x-1.5">
          <Icon name={open ? 'chevron-down' : 'chevron-right'} size={12} className="shrink-0 text-muted" />
          <span className="truncate font-medium text-primary">{`Attempt ${n}`}</span>
          {working ? (
            <span data-debug-id={`${base}-working`} className="inline-flex items-center gap-1 text-label text-info">
              <i aria-hidden="true" className="inline-block size-1.5 shrink-0 rounded-full bg-info" />
              Working
            </span>
          ) : null}
        </span>
        <Cell label="Work" tokens={attempt.work.figures.totalTokens} debugId={`${base}-work`} />
        <Cell label="Review" tokens={attempt.review.figures.totalTokens} debugId={`${base}-review`} />
        <Cell label="Total" tokens={attempt.total.totalTokens} debugId={`${base}-total`} />
      </button>
      {open ? (
        <ul data-debug-id={`${base}-people`} className="pb-1.5">
          {attempt.work.holders.map((h) => (
            <li key={`w-${h.instanceId}`} data-debug-id={`${base}-holder-${h.instanceId}`} className={`${COLS} py-1 text-body-sm text-muted`}>
              <span className="min-w-0 truncate pl-5" title={`${h.name} (${h.instanceId})${h.live ? ' · live' : ''}`}>{h.name}</span>
              <Cell label="Work" tokens={h.figures.totalTokens} className="text-muted" />
              <Cell label="Review" tokens={null} dash={false} />
              <span aria-hidden="true" />
            </li>
          ))}
          {attempt.review.reviewers.map((r) => {
            const names = Array.from(new Set(r.holders.map((h) => h.name))).join(', ') || r.name;
            return (
              <li key={`r-${r.agentId}`} data-debug-id={`${base}-reviewer-${r.agentId}`} className={`${COLS} py-1 text-body-sm text-muted`}>
                <span className="min-w-0 truncate pl-5" title={`${r.name} (${r.agentId})`}>{names}</span>
                <Cell label="Work" tokens={null} dash={false} />
                <Cell label="Review" tokens={r.figures.totalTokens} className="text-muted" />
                <span aria-hidden="true" />
              </li>
            );
          })}
          {attempt.work.holders.length === 0 && attempt.review.reviewers.length === 0 ? (
            <li className="py-1 pl-5 text-label text-muted">No usage recorded on this attempt.</li>
          ) : null}
        </ul>
      ) : null}
    </li>
  );
}

export const TICKET_USAGE_NOTE = 'Includes time waiting on review. Costs marked ~ are estimates.';

const PARTIAL_NOTE = 'Some of this usage came from an older bridge that reports context + output instead of consumption, with no cost.';

/** Below this main-column width (px) the ticket view shows the Attempts row figure as tokens only. */
export const TICKET_USAGE_FULL_MIN_PX = 560;

export interface TicketUsageCardViewProps {
  usage: TaskTokenUsage | null;
  chainTotalTokens?: number | null;
  loading?: boolean;
  error?: boolean;
  onRetry?: () => void;
  /** The attempt a worker is on right now (its row says "Working"); 0 = none. */
  workingAttempt?: number;
  /* Initial toggle states (closed by default; tests and static renders open them). */
  defaultOpen?: boolean;
  defaultOpenAttempts?: number[];
  defaultCacheOpen?: boolean;
}

/** The whole card: header (always) and, when opened, the split bar, the table and the footer. */
export function TicketUsageCardView({
  usage, chainTotalTokens = null, loading = false, error = false, onRetry, workingAttempt = 0,
  defaultOpen = false, defaultOpenAttempts = [], defaultCacheOpen = false,
}: TicketUsageCardViewProps) {
  const [open, setOpen] = React.useState(defaultOpen);
  const [openAttempts, setOpenAttempts] = React.useState<ReadonlySet<number>>(() => new Set(defaultOpenAttempts));
  const [cacheOpen, setCacheOpen] = React.useState(defaultCacheOpen);
  const hasData = !loading && !error && !!usage && usage.hasData;

  const title = <Text as="h3" role="title" className="text-primary">Token usage</Text>;
  const head = 'flex min-h-11 w-full items-center justify-between gap-2 px-4 py-2';
  let header: React.ReactNode;
  if (loading) {
    header = (
      <div className={head} aria-busy="true">
        {title}
        <span data-debug-id="ticket-usage-loading" className="text-body-sm text-muted">Loading…</span>
      </div>
    );
  } else if (error) {
    header = (
      <div className={head}>
        {title}
        <span data-debug-id="ticket-usage-error" className="flex items-center gap-2 text-body-sm text-muted">
          Couldn&apos;t load
          {onRetry ? (
            <button
              type="button"
              onClick={onRetry}
              data-debug-id="ticket-usage-retry-btn"
              className="inline-flex min-h-11 items-center rounded-sm px-1 text-body-sm font-medium text-accent hover:underline focus-visible:outline-none focus-visible:shadow-focus sm:min-h-0"
            >
              Retry
            </button>
          ) : null}
        </span>
      </div>
    );
  } else if (!hasData) {
    // Nothing recorded, or the ticket ran before per-ticket tracking: 0, nothing to open.
    header = (
      <div className={head}>
        {title}
        <span data-debug-id="ticket-usage-empty-total" title="No tokens recorded on this ticket" className="text-body-sm font-medium tabular-nums text-primary">0</span>
      </div>
    );
  } else {
    header = (
      <button
        type="button"
        aria-expanded={open}
        onClick={() => setOpen((o) => !o)}
        data-debug-id="ticket-usage-toggle"
        className={`${head} text-left focus-visible:outline-none focus-visible:shadow-focus`}
      >
        {title}
        <span className="flex min-w-0 items-center gap-2">
          <UsageFigure figures={usage!.total} debugId="ticket-usage-total" />
          <ToggleChevron open={open} />
        </span>
      </button>
    );
  }

  return (
    <section data-debug-id="ticket-usage" className="rounded-lg border border-subtle bg-surface">
      {header}
      {hasData && open ? <TicketUsageBody usage={usage!} chainTotalTokens={chainTotalTokens} workingAttempt={workingAttempt}
        openAttempts={openAttempts}
        onToggleAttempt={(n) => setOpenAttempts((s) => { const next = new Set(s); if (next.has(n)) next.delete(n); else next.add(n); return next; })}
        cacheOpen={cacheOpen} onToggleCache={() => setCacheOpen((o) => !o)} /> : null}
    </section>
  );
}

function TicketUsageBody({ usage, chainTotalTokens, workingAttempt, openAttempts, onToggleAttempt, cacheOpen, onToggleCache }: {
  usage: TaskTokenUsage; chainTotalTokens: number | null; workingAttempt: number;
  openAttempts: ReadonlySet<number>; onToggleAttempt: (n: number) => void; cacheOpen: boolean; onToggleCache: () => void;
}) {
  const t = usage.total;
  const split = roleSplit(usage.work, usage.review);
  const chainShare = chainTotalTokens && chainTotalTokens > 0 ? wholePercent(t.totalTokens, chainTotalTokens) : null;
  const channels: Array<[string, string, number, string?]> = [
    ['cache-read', 'Cache read', t.consumed.cacheRead],
    ['cache-write', 'Cache write', t.consumed.cacheWrite],
    ['input', 'New input', t.consumed.input, 'Input not read from the cache'],
    ['output', 'Output', t.consumed.output, t.consumed.reasoning ? `Includes ${t.consumed.reasoning.toLocaleString()} reasoning tokens` : undefined],
  ];
  return (
    <div data-debug-id="ticket-usage-body" className="flex flex-col border-t border-subtle px-4 pb-1 pt-3">
      <SplitBar
        debugId="ticket-usage-split-bar"
        label={`Work ${split.work} percent, review ${split.review} percent`}
        parts={[{ key: 'work', pct: split.workPct, className: 'bg-info' }, { key: 'review', pct: split.reviewPct, className: 'bg-review' }]}
      />
      {/* Decorative: every cell carries its own column name for screen readers. */}
      <div aria-hidden="true" className={`${COLS} pb-1 pt-2 text-label text-muted`}>
        <span />
        <span className="inline-flex items-center justify-end gap-1"><i className="inline-block size-1.5 rounded-full bg-info" />Work</span>
        <span className="inline-flex items-center justify-end gap-1"><i className="inline-block size-1.5 rounded-full bg-review" />Review</span>
        <span className="text-right">Total</span>
      </div>
      <ul data-debug-id="ticket-usage-attempts" className="flex flex-col">
        {[...usage.attempts].reverse().map((a) => (
          <AttemptRow key={a.attemptNo} attempt={a} working={a.attemptNo === workingAttempt} open={openAttempts.has(a.attemptNo)} onToggle={() => onToggleAttempt(a.attemptNo)} />
        ))}
      </ul>
      <div data-debug-id="ticket-usage-total-row" className={`${COLS} border-t border-subtle py-2 text-body-sm font-medium`}>
        <span className="pl-5 text-primary">Total</span>
        <Cell label="Work" tokens={usage.work.totalTokens} cost={usage.work} debugId="ticket-usage-total-work" />
        <Cell label="Review" tokens={usage.review.totalTokens} cost={usage.review} debugId="ticket-usage-total-review" />
        <Cell label="Total" tokens={t.totalTokens} cost={t} debugId="ticket-usage-total-total" />
      </div>
      <div className="border-t border-subtle">
        <button
          type="button"
          aria-expanded={cacheOpen}
          onClick={onToggleCache}
          data-debug-id="ticket-usage-cache-toggle"
          className={`flex ${ROW_H} items-center justify-between gap-2 py-1.5 text-label text-muted ${TOGGLE}`}
        >
          <span data-debug-id="ticket-usage-cache-share" className="tabular-nums">{`${wholePercent(t.consumed.cacheRead, t.totalTokens)}% read from cache`}</span>
          <span className="flex items-center gap-2">
            {chainShare !== null ? <span data-debug-id="ticket-usage-chain-share" className="tabular-nums">{`${chainShare}% of chain`}</span> : null}
            <ToggleChevron open={cacheOpen} />
          </span>
        </button>
        {cacheOpen ? (
          <div data-debug-id="ticket-usage-channels" className="flex flex-col gap-2 pb-2">
            <dl className="grid grid-cols-2 gap-x-6 gap-y-1 text-label">
              {channels.map(([key, label, value, title]) => (
                <div key={key} className="flex items-baseline justify-between gap-2" title={title}>
                  <dt className="text-muted">{label}</dt>
                  <dd data-debug-id={`ticket-usage-channel-${key}`} className="m-0 tabular-nums text-primary">{formatTokens(value)}</dd>
                </div>
              ))}
            </dl>
            <p data-debug-id="ticket-usage-note" className="text-label text-muted">{TICKET_USAGE_NOTE}</p>
          </div>
        ) : null}
      </div>
      {t.partial ? <p data-debug-id="ticket-usage-partial" className="pb-2 text-label text-muted">{PARTIAL_NOTE}</p> : null}
    </div>
  );
}

/** The ticket's Token usage card (under Attempts). */
export function TicketUsageCard({ data, workingAttempt = 0 }: { data: TicketTokenUsageData; workingAttempt?: number }) {
  return (
    <TicketUsageCardView
      usage={data.usage}
      chainTotalTokens={data.chainTotalTokens}
      loading={data.loading}
      error={data.error}
      onRetry={data.retry}
      workingAttempt={workingAttempt}
    />
  );
}

/**
 * Right-aligned tokens/cost figure on an Attempts row; nothing for an attempt
 * without usage. compact (narrow ticket column) shows the tokens only, so the
 * row's description keeps its width; cost and the work/review split are in
 * the usage card below.
 */
export function AttemptUsageFigure({ usage, attemptNo, compact = false }: { usage: TaskTokenUsage | null | undefined; attemptNo: number; compact?: boolean }) {
  const attempt = usage?.attempts.find((a) => a.attemptNo === attemptNo);
  const fig = attemptFigure(attempt);
  if (!fig || !attempt) return null;
  return (
    <span data-debug-id={`ticket-view-attempt-usage-${attemptNo}`} title={fig.title} className="shrink-0 whitespace-nowrap text-caption tabular-nums text-muted">
      {compact ? formatTokens(attempt.total.totalTokens) : fig.text}
    </span>
  );
}
