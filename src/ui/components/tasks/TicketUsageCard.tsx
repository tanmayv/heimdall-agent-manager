// Ticket detail: token usage of one ticket (REQ-TTU-6, plan v4 section 7).
//
// TicketUsageCardView is pure (renders a normalized TaskTokenUsage); the
// TicketView wires the hub read through useTicketTokenUsage and passes the
// same usage to the Attempts rows (AttemptUsageFigure), so one fetch serves
// both. Normalization lives in taskchain/taskTokenUsageModel.ts (REQ-TTU-5).
//
// Rules from the user's decisions (plan section 9):
//   - Work and Review are always two separate totals, shown side by side;
//   - waiting-time tokens are inside them (there is no waiting figure);
//   - usage on no ticket is the chain-level Chain (no task) figure, never here;
//   - a ticket from before per-ticket tracking has no rows and shows 0.
//
// Tests: TicketUsageCard.test.ts beside this file.
import React from 'react';
import { Badge, Icon, Text } from '@ui';
import { useGetTaskChainTokenUsageQuery, useGetTaskTokenUsageQuery } from '../../api/endpoints/taskChains';
import { retainTaskTokenUsageView } from '../../api/taskTokenUsageRefresh';
import { retainChainTokenUsageView } from '../../api/chainTokenUsageRefresh';
import { costLabel, formatTokens } from '../extension/tokenUsageModel';
import { CostText } from '../extension/TokenUsage';
import { normalizeChainTokenUsage } from '../taskchain/chainTokenUsageModel';
import {
  normalizeTaskTokenUsage,
  type TaskTokenAttempt,
  type TaskTokenFigures,
  type TaskTokenHolder,
  type TaskTokenUsage,
} from '../taskchain/taskTokenUsageModel';

/* Pure helpers (exported for the tests) ---------------------------------- */

/** part / whole as a percentage with one decimal ("87.4"); "0" when whole is 0. */
export function percentText(part: number, whole: number): string {
  if (!(whole > 0) || !(part > 0)) return '0';
  const pct = Math.min((part * 100) / whole, 100);
  const rounded = Math.round(pct * 10) / 10;
  return Number.isInteger(rounded) ? String(rounded) : rounded.toFixed(1);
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

/** "61.4M · ~$21.10", or just the tokens when no cost is known. */
export function figureText(f: TaskTokenFigures): string {
  const cost = costLabel(f.costUsd, f.costSource, f.pricedAll);
  return cost ? `${formatTokens(f.totalTokens)} · ${cost.text}` : formatTokens(f.totalTokens);
}

/** Distinct holder names, in order ("worker 1, worker 2"). */
function holderNames(holders: TaskTokenHolder[]): string {
  return Array.from(new Set(holders.map((h) => h.name))).join(', ');
}

function plural(n: number, word: string): string {
  return `${n} ${word}${n === 1 ? '' : 's'}`;
}

/** Distinct workers (instances) and reviewers (agents) over every attempt. */
export function ticketPeople(usage: TaskTokenUsage): { attempts: number; workers: number; reviewers: number } {
  const workers = new Set<string>();
  for (const a of usage.attempts) for (const h of a.work.holders) workers.add(h.instanceId);
  return { attempts: usage.attempts.length, workers: workers.size, reviewers: usage.reviewers.length };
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
 * Reads the ticket's usage (and the chain total for "Share of chain") and
 * keeps both refreshed by token events while the ticket is shown (paced,
 * api/taskTokenUsageRefresh.ts, api/chainTokenUsageRefresh.ts). Call it once
 * per ticket view; the card and the Attempts rows share its result.
 */
export function useTicketTokenUsage(taskId: string, chainId: string) {
  const task = useGetTaskTokenUsageQuery({ taskId }, { skip: !taskId });
  const chain = useGetTaskChainTokenUsageQuery({ chainId }, { skip: !chainId });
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
  };
}

/* View pieces ------------------------------------------------------------- */

/* A figure at the heading size, in the UI sans (text-heading is the serif,
   which DESIGN.md keeps for titles, never for numbers). */
const BIG_NUMBER = 'text-[length:var(--text-heading-size)] leading-[var(--text-heading-leading)] font-medium tabular-nums text-primary';

function Stat({ label, value, caption, debugId, title }: { label: string; value: React.ReactNode; caption: React.ReactNode; debugId: string; title?: string }) {
  return (
    <div data-debug-id={debugId} title={title} className="flex min-w-0 flex-col rounded-md border border-subtle bg-surface-raised px-3 py-2.5">
      <Text as="span" role="overline" tone="faint">{label}</Text>
      <span data-debug-id={`${debugId}-value`} className={`truncate ${BIG_NUMBER}`}>{value}</span>
      <span className="truncate text-caption text-faint">{caption}</span>
    </div>
  );
}

/** A horizontal split bar. The parts are named in aria-label; the same numbers are visible beside it (never colour alone). */
function SplitBar({ parts, label, debugId }: { parts: Array<{ key: string; pct: number; className: string }>; label: string; debugId: string }) {
  return (
    <div data-debug-id={debugId} role="img" aria-label={label} title={label} className="flex h-2 w-full overflow-hidden rounded-pill bg-neutral-soft">
      {parts.filter((p) => p.pct > 0).map((p) => (
        <i key={p.key} data-part={p.key} className={`block h-full ${p.className}`} style={{ width: `${Math.round(Math.min(p.pct, 100) * 100) / 100}%` }} />
      ))}
    </div>
  );
}

function costCaption(f: TaskTokenFigures): string {
  switch (f.costSource) {
    case 'reported': return 'reported by the provider';
    case 'mixed': return 'reported + estimate';
    case 'estimate': return 'estimate';
    default: return 'no price known';
  }
}

function RoleLine({ label, figures, debugId, title }: { label: string; figures: TaskTokenFigures; debugId: string; title?: string }) {
  return (
    <li data-debug-id={debugId} className="flex justify-between gap-2 py-0.5 tabular-nums" title={title}>
      <span className="min-w-0 truncate">{label}</span>
      <span className="whitespace-nowrap text-primary">{figureText(figures)}</span>
    </li>
  );
}

function RoleCard({ role, figures, share, children, empty, debugId }: {
  role: 'work' | 'review'; figures: TaskTokenFigures; share: string; children: React.ReactNode; empty: string; debugId: string;
}) {
  const isWork = role === 'work';
  return (
    <div
      data-debug-id={debugId}
      className={`flex min-w-0 flex-col gap-1.5 rounded-md border border-subtle border-t-2 bg-surface-raised p-3 ${isWork ? 'border-t-info' : 'border-t-review'}`}
    >
      <span className="flex items-center gap-2">
        <span className={`inline-flex items-center rounded-pill px-2 py-0.5 text-caption font-semibold ${isWork ? 'bg-info-soft text-info' : 'bg-review-soft text-review'}`}>
          {isWork ? 'Work' : 'Review'}
        </span>
        <span className="text-caption text-faint">{`${share}% of ticket`}</span>
      </span>
      <span data-debug-id={`${debugId}-total`} className={BIG_NUMBER}>{formatTokens(figures.totalTokens)}</span>
      <span className="text-caption tabular-nums text-faint">
        <CostText usd={figures.costUsd} source={figures.costSource} pricedAll={figures.pricedAll} debugId={`${debugId}-cost`} className="tabular-nums" />
        {costLabel(figures.costUsd, figures.costSource, figures.pricedAll) ? ' · ' : ''}
        {`cache share ${percentText(figures.consumed.cacheRead, figures.totalTokens)}%`}
      </span>
      <ul className="mt-1 border-t border-subtle pt-1.5 text-label text-muted">
        {children}
      </ul>
      {figures.totalTokens <= 0 && <span className="text-caption text-faint">{empty}</span>}
    </div>
  );
}

/* Channel colours: tokens only. Cache read and write are two shades of info so
   the 4 channels stay distinguishable; output uses success. Every segment is
   also named with its number in the legend. */
const CHANNELS = [
  { key: 'cache-read', label: 'Cache read', pick: (f: TaskTokenFigures) => f.consumed.cacheRead, className: 'bg-[color-mix(in_oklab,var(--color-info),var(--color-surface)_55%)]' },
  { key: 'cache-write', label: 'Cache write', pick: (f: TaskTokenFigures) => f.consumed.cacheWrite, className: 'bg-[color-mix(in_oklab,var(--color-info),var(--color-surface)_25%)]' },
  { key: 'input', label: 'Uncached input', pick: (f: TaskTokenFigures) => f.consumed.input, className: 'bg-info' },
  { key: 'output', label: 'Output', pick: (f: TaskTokenFigures) => f.consumed.output, className: 'bg-success' },
] as const;

function Channels({ total }: { total: TaskTokenFigures }) {
  const sum = CHANNELS.reduce((s, c) => s + c.pick(total), 0);
  const parts = CHANNELS.map((c) => ({ ...c, value: c.pick(total), pct: sum > 0 ? (c.pick(total) * 100) / sum : 0 }));
  const label = sum > 0 ? parts.map((p) => `${p.label} ${percentText(p.value, sum)} percent`).join(', ') : 'Nothing consumed yet';
  return (
    <div data-debug-id="ticket-usage-channels" className="flex flex-col gap-1.5">
      <Text as="span" role="overline" tone="faint">What was consumed</Text>
      <SplitBar debugId="ticket-usage-channels-bar" label={label} parts={parts.map((p) => ({ key: p.key, pct: p.pct, className: p.className }))} />
      <dl className="flex flex-wrap gap-x-4 gap-y-1 text-caption text-muted">
        {parts.map((p) => (
          <div key={p.key} className="inline-flex items-center gap-1.5 tabular-nums" title={p.key === 'output' && total.consumed.reasoning ? `Includes ${total.consumed.reasoning.toLocaleString()} reasoning tokens` : undefined}>
            <i aria-hidden="true" className={`inline-block h-2 w-2 shrink-0 rounded-sm ${p.className}`} />
            <dt>{p.label}</dt>
            <dd data-debug-id={`ticket-usage-channel-${p.key}`} className="m-0">{formatTokens(p.value)}</dd>
          </div>
        ))}
      </dl>
    </div>
  );
}

/* Shared column template of the By attempt table (header, rows, sub-rows).
   A compact card (narrow ticket column) drops the Cost column so the table
   fits; the card follows the ticket column's width, not the viewport, because
   a ticket tab can be a narrow pane on a wide screen. */
const ATTEMPT_COLS = 'grid grid-cols-[minmax(0,1fr)_5rem_5rem_4.5rem_4.5rem] items-center gap-x-3';
const ATTEMPT_COLS_COMPACT = 'grid grid-cols-[minmax(0,1fr)_4rem_4rem_4rem] items-center gap-x-3';
const CompactContext = React.createContext(false);
/** Below this main-column width (px) the ticket view renders the card compact. */
export const TICKET_USAGE_FULL_MIN_PX = 560;
const useAttemptCols = () => (React.useContext(CompactContext) ? ATTEMPT_COLS_COMPACT : ATTEMPT_COLS);

function Cell({ figures, className = '', debugId }: { figures: TaskTokenFigures | null; className?: string; debugId?: string }) {
  return (
    <span data-debug-id={debugId} className={`text-right tabular-nums ${className}`}>
      {figures && figures.totalTokens > 0 ? formatTokens(figures.totalTokens) : <span className="text-faint">—</span>}
    </span>
  );
}

function CostCell({ figures, debugId }: { figures: TaskTokenFigures; debugId: string }) {
  if (React.useContext(CompactContext)) return null;
  return (
    <span className="text-right">
      {costLabel(figures.costUsd, figures.costSource, figures.pricedAll)
        ? <CostText usd={figures.costUsd} source={figures.costSource} pricedAll={figures.pricedAll} debugId={debugId} className="tabular-nums text-faint" />
        : <span className="text-faint">—</span>}
    </span>
  );
}

function AttemptRow({ attempt, open }: { attempt: TaskTokenAttempt; open: boolean }) {
  const n = attempt.attemptNo;
  const workers = new Set(attempt.work.holders.map((h) => h.instanceId)).size;
  const reviewers = attempt.review.reviewers.length;
  const base = `ticket-usage-attempt-${n}`;
  const cols = useAttemptCols();
  return (
    <li className="border-t border-subtle first:border-t-0">
      <details data-debug-id={base} open={open} className="group">
        <summary
          data-debug-id={`${base}-toggle`}
          className={`${cols} min-h-11 cursor-pointer list-none px-3 py-2 text-body-sm rounded-md hover:bg-surface-raised focus-visible:outline-none focus-visible:shadow-focus [&::-webkit-details-marker]:hidden`}
        >
          <span className="flex min-w-0 items-center gap-2">
            <span aria-hidden="true" className="inline-flex shrink-0 text-faint transition-transform group-open:rotate-90 motion-reduce:transition-none"><Icon name="chevron-right" size="sm" /></span>
            <span className="min-w-0">
              <span className="block truncate font-medium text-primary">{`Attempt ${n}`}</span>
              <span className="block truncate text-caption text-faint">{`${plural(workers, 'worker')} · ${plural(reviewers, 'reviewer')}`}</span>
            </span>
          </span>
          <Cell figures={attempt.work.figures} className="text-info" debugId={`${base}-work`} />
          <Cell figures={attempt.review.figures} className="text-review" debugId={`${base}-review`} />
          <Cell figures={attempt.total} className="text-primary" debugId={`${base}-total`} />
          <CostCell figures={attempt.total} debugId={`${base}-cost`} />
        </summary>
        <ul className="mb-2 ml-7 border-l border-subtle pl-3">
          {attempt.work.holders.map((h) => (
            <li key={`w-${h.instanceId}`} data-debug-id={`${base}-holder-${h.instanceId}`} className={`${cols} py-1 pr-3 text-body-sm text-muted`}>
              <span className="min-w-0 truncate" title={`${h.name} (${h.instanceId})`}>
                {h.name}
                <span className="text-faint">{h.live ? ' · worker · live' : ' · worker'}</span>
              </span>
              <Cell figures={h.figures} className="text-primary" />
              <Cell figures={null} />
              <Cell figures={h.figures} className="text-primary" />
              <CostCell figures={h.figures} debugId={`${base}-holder-${h.instanceId}-cost`} />
            </li>
          ))}
          {attempt.review.reviewers.map((r) => (
            <li key={`r-${r.agentId}`} data-debug-id={`${base}-reviewer-${r.agentId}`} className={`${cols} py-1 pr-3 text-body-sm text-muted`}>
              <span className="min-w-0 truncate" title={`${r.name} (${r.holders.map((h) => `${h.name}, ${h.instanceId}`).join('; ') || r.agentId})`}>
                {r.name}
                <span className="text-faint">{r.holders.length ? ` · ${holderNames(r.holders)}${r.holders.some((h) => h.live) ? ' · live' : ''}` : ' · reviewer'}</span>
              </span>
              <Cell figures={null} />
              <Cell figures={r.figures} className="text-primary" />
              <Cell figures={r.figures} className="text-primary" />
              <CostCell figures={r.figures} debugId={`${base}-reviewer-${r.agentId}-cost`} />
            </li>
          ))}
          {attempt.work.holders.length === 0 && attempt.review.reviewers.length === 0 && (
            <li className="py-1 text-caption text-faint">No usage recorded on this attempt.</li>
          )}
        </ul>
      </details>
    </li>
  );
}

const FOOTNOTE =
  'Usage is assigned to the ticket an agent holds a claim on when its usage report arrives, including time spent waiting on review. ' +
  'What an agent spends after it posts its review, hands off or submits stays on this ticket until it picks up another ticket or its run ends. ' +
  'Tokens not on a specific ticket are shown once, as Chain (no task), in the chain\u2019s token usage.';

/**
 * The card body for a normalized usage (or null). chainTotalTokens feeds
 * "Share of chain" (hidden when unknown). compact = a narrow ticket column:
 * stats in 2 columns, Work above Review, no Cost column in By attempt.
 */
export function TicketUsageCardView({ usage, chainTotalTokens = null, started = true, compact = false }: {
  usage: TaskTokenUsage | null; chainTotalTokens?: number | null; started?: boolean; compact?: boolean;
}) {
  if (!usage || !usage.hasData) {
    return (
      <div data-debug-id="ticket-usage-empty" className="flex flex-col gap-1 rounded-lg border border-subtle bg-surface p-4">
        <span className={BIG_NUMBER} data-debug-id="ticket-usage-empty-total">0</span>
        <Text as="p" role="body-sm" tone="muted">
          {started
            ? 'No tokens recorded on this ticket. Tickets that ran before per-ticket tracking show 0; their usage is in Chain (no task) on the chain\u2019s token usage.'
            : 'No tokens yet. Usage appears here once an agent works on or reviews this ticket.'}
        </Text>
      </div>
    );
  }
  const t = usage.total;
  const people = ticketPeople(usage);
  const split = roleSplit(usage.work, usage.review);
  const chainShare = chainTotalTokens && chainTotalTokens > 0 ? percentText(t.totalTokens, chainTotalTokens) : null;
  const cost = costLabel(t.costUsd, t.costSource, t.pricedAll);
  const lastAttempt = usage.attempts.length ? usage.attempts[usage.attempts.length - 1].attemptNo : 0;
  return (
    <CompactContext.Provider value={compact}>
    <div data-debug-id="ticket-usage-body" data-compact={compact ? 'true' : undefined} className="flex flex-col gap-3.5 rounded-lg border border-subtle bg-surface p-4">
      <div data-debug-id="ticket-usage-stats" className={`grid gap-3 ${compact ? 'grid-cols-2' : 'grid-cols-4'}`}>
        <Stat
          debugId="ticket-usage-total"
          label="Consumed"
          value={formatTokens(t.totalTokens)}
          title={`${t.totalTokens.toLocaleString()} tokens consumed (uncached input + cache read + cache write + output)${t.toolCalls ? ` · ${t.toolCalls.toLocaleString()} tool calls` : ''}`}
          caption={`${plural(people.attempts, 'attempt')} · ${plural(people.workers, 'worker')} · ${plural(people.reviewers, 'reviewer')}`}
        />
        <Stat
          debugId="ticket-usage-cost"
          label="Est. cost"
          value={cost ? <CostText usd={t.costUsd} source={t.costSource} pricedAll={t.pricedAll} debugId="ticket-usage-cost-text" className="tabular-nums" /> : '—'}
          caption={costCaption(t)}
        />
        <Stat
          debugId="ticket-usage-cache-share"
          label="Cache share"
          value={`${percentText(t.consumed.cacheRead, t.totalTokens)}%`}
          caption={`${formatTokens(t.consumed.cacheRead)} read from cache`}
        />
        {chainShare !== null && (
          <Stat
            debugId="ticket-usage-chain-share"
            label="Share of chain"
            value={`${chainShare}%`}
            caption={`of ${formatTokens(chainTotalTokens || 0)}`}
          />
        )}
      </div>
      {t.partial && (
        <span>
          <Badge tone="warning" data-debug-id="ticket-usage-partial" title="Some usage on this ticket came from an older bridge that reports context + output instead of real consumption, with no cost">
            Partial
          </Badge>
        </span>
      )}

      <div data-debug-id="ticket-usage-role-split" className="flex flex-col gap-1.5">
        <Text as="span" role="overline" tone="faint">Work and review</Text>
        <SplitBar
          debugId="ticket-usage-role-split-bar"
          label={`Work ${split.work} percent, review ${split.review} percent`}
          parts={[{ key: 'work', pct: split.workPct, className: 'bg-info' }, { key: 'review', pct: split.reviewPct, className: 'bg-review' }]}
        />
        <div className={`grid gap-3 ${compact ? 'grid-cols-1' : 'grid-cols-2'}`}>
          <RoleCard role="work" figures={usage.work} share={split.work} debugId="ticket-usage-work" empty="No work usage yet.">
            {usage.attempts.filter((a) => a.work.figures.totalTokens > 0).map((a) => (
              <RoleLine
                key={a.attemptNo}
                debugId={`ticket-usage-work-attempt-${a.attemptNo}`}
                label={`Attempt ${a.attemptNo}${a.work.holders.length ? ` · ${holderNames(a.work.holders)}` : ''}`}
                figures={a.work.figures}
              />
            ))}
          </RoleCard>
          <RoleCard role="review" figures={usage.review} share={split.review} debugId="ticket-usage-review" empty="No review usage yet.">
            {usage.reviewers.map((r) => (
              <RoleLine
                key={r.agentId}
                debugId={`ticket-usage-reviewer-${r.agentId}`}
                label={`${r.name} · ${plural(r.rounds.length, 'round')}`}
                title={r.rounds.map((x) => `attempt ${x.attemptNo}: ${formatTokens(x.figures.totalTokens)}`).join(' · ')}
                figures={r.figures}
              />
            ))}
          </RoleCard>
        </div>
      </div>

      <Channels total={t} />

      <div data-debug-id="ticket-usage-attempts" className="flex flex-col gap-1">
        <Text as="span" role="overline" tone="faint">By attempt</Text>
        <div aria-hidden="true" className={`${compact ? ATTEMPT_COLS_COMPACT : ATTEMPT_COLS} px-3 text-caption text-faint`}>
          <span className="pl-5">Attempt</span>
          <span className="text-right">Work</span>
          <span className="text-right">Review</span>
          <span className="text-right">Total</span>
          {!compact && <span className="text-right">Cost</span>}
        </div>
        <ul className="overflow-hidden rounded-lg border border-subtle bg-surface">
          {[...usage.attempts].reverse().map((a) => (
            <AttemptRow key={a.attemptNo} attempt={a} open={a.attemptNo === lastAttempt} />
          ))}
        </ul>
      </div>

      <Text as="p" role="caption" tone="faint" data-debug-id="ticket-usage-footnote">{FOOTNOTE}</Text>
    </div>
    </CompactContext.Provider>
  );
}

/** The ticket's Token usage section (under Attempts). */
export function TicketUsageCard({ data, started, compact = false }: { data: ReturnType<typeof useTicketTokenUsage>; started: boolean; compact?: boolean }) {
  return (
    <section data-debug-id="ticket-usage" className="flex flex-col gap-2">
      <Text as="h3" role="title" className="text-primary">Token usage</Text>
      {data.loading ? (
        <Text as="p" role="body-sm" tone="muted" data-debug-id="ticket-usage-loading">Loading token usage…</Text>
      ) : data.error ? (
        <Text as="p" role="body-sm" tone="danger" data-debug-id="ticket-usage-error">Could not load token usage.</Text>
      ) : (
        <TicketUsageCardView usage={data.usage} chainTotalTokens={data.chainTotalTokens} started={started} compact={compact} />
      )}
    </section>
  );
}

/** Right-aligned tokens/cost figure on an Attempts row; nothing for an attempt without usage. */
export function AttemptUsageFigure({ usage, attemptNo }: { usage: TaskTokenUsage | null | undefined; attemptNo: number }) {
  const fig = attemptFigure(usage?.attempts.find((a) => a.attemptNo === attemptNo));
  if (!fig) return null;
  return (
    <span data-debug-id={`ticket-view-attempt-usage-${attemptNo}`} title={fig.title} className="shrink-0 whitespace-nowrap text-caption tabular-nums text-muted">
      {fig.text}
    </span>
  );
}
