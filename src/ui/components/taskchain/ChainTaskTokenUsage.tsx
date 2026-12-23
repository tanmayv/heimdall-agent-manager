// Chain token usage, By task (REQ-TTU-7, plan v4 section 7). The view is pure:
// it renders the normalized by_task member (taskTokenUsageModel.ts) of the
// same ?include=tasks chain read the By agent view and the ticket board use
// (one fetch per chain). Only an expanded ticket row reads that ticket's
// breakdown (GET /tasks/{id}/token-usage), through renderBreakdown.
//
// Rules from the user's decisions (plan section 9):
//   - Work and Review are separate columns on every row; Total = work + review;
//   - there is no waiting figure (waiting-time tokens are inside work/review);
//   - usage on no ticket is the one Chain (no task) row, never spread to tickets;
//   - ticket rows + Chain (no task) = the chain total, the same figure as By agent;
//   - tickets from before per-task tracking have no row (they read as 0).
//
// The layout works at side-panel widths: each row puts its name on its own
// line and the four figures on a full-width line under it, aligned with the
// column header. Tests: ChainTaskTokenUsage.test.ts beside this file.
import React from 'react';
import { Badge, Icon, Text } from '@ui';
import { costLabel, formatTokens } from '../extension/tokenUsageModel';
import { CostText } from '../extension/TokenUsage';
import { TASK_STATE_LABELS, normalizeTaskState } from '../tasks/taskV2Types';
import { percentText } from '../tasks/TicketUsageCard';
import { isVaultArmored } from '../../utils/vaultCrypto';
import type { ChainTokenFigures } from './chainTokenUsageModel';
import type { ChainTaskTokenRow, ChainTaskTokenUsage, TaskTokenFigures, TaskTokenUsage } from './taskTokenUsageModel';

/* Pure helpers (exported for the tests) ---------------------------------- */

/** Ticket rows + Chain (no task), in total tokens: equals the chain total unless the hub reports a reconciliation. */
export function byTaskSum(byTask: ChainTaskTokenUsage): number {
  return byTask.tasks.reduce((s, r) => s + r.total.totalTokens, 0) + byTask.noTask.totalTokens;
}

/** "Done · 2 attempts · 40.6% of chain" (attempts: those with recorded usage). */
export function taskRowCaption(row: ChainTaskTokenRow, chainTotal: number): string {
  const state = TASK_STATE_LABELS[normalizeTaskState(row.state)] || row.state || 'Unknown state';
  const parts = [state];
  if (row.attempts > 0) parts.push(`${row.attempts} attempt${row.attempts === 1 ? '' : 's'}`);
  parts.push(`${percentText(row.total.totalTokens, chainTotal)}% of chain`);
  if (row.taskChainId) parts.push('ticket of another chain');
  return parts.join(' · ');
}

/** formatTokens keeping the sign: only a buggy Chain (no task) is negative, and it is shown, not hidden (plan 5.3). */
export function signedTokens(n: number): string {
  return n < 0 ? `-${formatTokens(-n)}` : formatTokens(n);
}

/** The ticket label when the host gives none: the title, unless it is still vault ciphertext. */
function defaultTaskLabel(row: ChainTaskTokenRow): React.ReactNode {
  const title = row.title && !isVaultArmored(row.title) ? row.title : '';
  return title || <span className="font-mono text-faint">{row.taskId}</span>;
}

/* Cells ------------------------------------------------------------------ */

/* Shared by the header and every row: four equal right-aligned columns,
   indented past the row chevron. */
const FIG_COLS = 'grid grid-cols-4 gap-x-2 pl-5 text-right';

/**
 * One figure. Its column name is part of the cell for screen readers (the
 * header row is decorative), so a row never reads as bare numbers (WCAG
 * 1.3.1); a missing figure is a dash read as "none".
 */
function TokenCell({ label, tokens, className = 'text-primary', debugId }: { label: string; tokens: number | null; className?: string; debugId?: string }) {
  return (
    <span data-debug-id={debugId} className={`min-w-0 truncate tabular-nums ${className}`}>
      <span className="sr-only">{`${label} `}</span>
      {tokens !== null && tokens !== 0
        ? signedTokens(tokens)
        : <><span aria-hidden="true" className="text-faint">—</span><span className="sr-only">none</span></>}
    </span>
  );
}

function CostCell({ figures, debugId }: { figures: TaskTokenFigures | ChainTokenFigures; debugId?: string }) {
  const has = Boolean(costLabel(figures.costUsd, figures.costSource, figures.pricedAll));
  return (
    <span className="min-w-0 truncate">
      <span className="sr-only">Cost </span>
      {has
        ? <CostText usd={figures.costUsd} source={figures.costSource} pricedAll={figures.pricedAll} debugId={debugId || ''} className="tabular-nums text-faint" />
        : <><span aria-hidden="true" className="text-faint">—</span><span className="sr-only">none</span></>}
    </span>
  );
}

/** Work, Review, Total, Cost on one line (null = not applicable: a dash). */
function FigureLine({ work, review, total, debugBase }: { work: number | null; review: number | null; total: TaskTokenFigures; debugBase?: string }) {
  return (
    <span className={`${FIG_COLS} text-body-sm`}>
      <TokenCell label="Work" tokens={work} className="text-info" debugId={debugBase && `${debugBase}-work`} />
      <TokenCell label="Review" tokens={review} className="text-review" debugId={debugBase && `${debugBase}-review`} />
      <TokenCell label="Total" tokens={total.totalTokens} debugId={debugBase && `${debugBase}-total`} />
      <CostCell figures={total} debugId={debugBase && `${debugBase}-cost`} />
    </span>
  );
}

function figuresTitle(label: string, work: number | null, review: number | null, total: TaskTokenFigures): string {
  const parts = [`${label}: ${total.totalTokens.toLocaleString()} tokens consumed`];
  if (work !== null) parts.push(`work ${work.toLocaleString()}`);
  if (review !== null) parts.push(`review ${review.toLocaleString()}`);
  const cost = costLabel(total.costUsd, total.costSource, total.pricedAll);
  if (cost) parts.push(`${cost.text}: ${cost.title}`);
  return parts.join(' · ');
}

/* Ticket breakdown (expanded row) ---------------------------------------- */

/**
 * The lines under an expanded ticket: each attempt's workers and reviewers,
 * with their figures in the Work or Review column. Pure; the section feeds it
 * from GET /tasks/{id}/token-usage, read only while the row is open.
 */
export function TaskRowBreakdownView({ taskId, usage, loading = false, error = false, onOpenTicket }: {
  taskId: string; usage: TaskTokenUsage | null; loading?: boolean; error?: boolean; onOpenTicket?: (taskId: string) => void;
}) {
  const base = `chain-token-usage-task-${taskId}`;
  const lines: Array<{ key: string; name: React.ReactNode; title: string; role: 'work' | 'review'; figures: TaskTokenFigures }> = [];
  for (const a of usage?.attempts || []) {
    for (const h of a.work.holders) {
      lines.push({ key: `a${a.attemptNo}-w-${h.instanceId}`, role: 'work', figures: h.figures, title: `${h.name} (${h.instanceId})`,
        name: <>{`Attempt ${a.attemptNo} · ${h.name}`}{h.live ? <span className="text-faint"> · live</span> : null}</> });
    }
    for (const r of a.review.reviewers) {
      const names = Array.from(new Set(r.holders.map((h) => h.name))).join(', ') || r.name;
      const live = r.holders.some((h) => h.live);
      lines.push({ key: `a${a.attemptNo}-r-${r.agentId}`, role: 'review', figures: r.figures, title: `${r.name} (${r.agentId})`,
        name: <>{`Attempt ${a.attemptNo} · ${names}`}{live ? <span className="text-faint"> · live</span> : null}</> });
    }
  }
  return (
    <ul data-debug-id={`${base}-breakdown`} className="mb-2 flex flex-col gap-1 pb-1">
      {loading && !usage ? (
        <li className="pl-5 text-caption text-faint" aria-busy="true">Loading the ticket's usage…</li>
      ) : error && !usage ? (
        <li className="pl-5 text-caption text-danger">Could not load the ticket's usage.</li>
      ) : lines.length === 0 ? (
        <li className="pl-5 text-caption text-faint">No usage recorded on this ticket's attempts.</li>
      ) : (
        lines.map((l) => (
          <li key={l.key} data-debug-id={`${base}-line-${l.key}`} className="flex min-w-0 flex-col text-muted">
            <span className="min-w-0 truncate pl-5 text-caption" title={l.title}>{l.name}</span>
            <FigureLine work={l.role === 'work' ? l.figures.totalTokens : null} review={l.role === 'review' ? l.figures.totalTokens : null} total={l.figures} />
          </li>
        ))
      )}
      {onOpenTicket ? (
        <li className="pl-5">
          <button
            type="button"
            data-debug-id={`${base}-open`}
            onClick={() => onOpenTicket(taskId)}
            className="inline-flex min-h-11 items-center rounded-sm text-caption text-accent hover:underline focus-visible:outline-none focus-visible:shadow-focus"
          >
            Open ticket ›
          </button>
        </li>
      ) : null}
    </ul>
  );
}

/* Rows ------------------------------------------------------------------- */

const ROW = 'flex min-w-0 flex-col gap-0.5 py-2';

function Chevron() {
  return (
    <span aria-hidden="true" className="inline-flex w-4 shrink-0 text-faint transition-transform group-open:rotate-90 motion-reduce:transition-none">
      <Icon name="chevron-right" size="sm" />
    </span>
  );
}

function TaskRow({ row, chainTotal, label, renderBreakdown }: {
  row: ChainTaskTokenRow; chainTotal: number; label: React.ReactNode; renderBreakdown?: (row: ChainTaskTokenRow) => React.ReactNode;
}) {
  const [open, setOpen] = React.useState(false);
  const base = `chain-token-usage-task-${row.taskId}`;
  const head = (
    <>
      <span className="flex min-w-0 items-center gap-1">
        {renderBreakdown ? <Chevron /> : <span aria-hidden="true" className="w-4 shrink-0" />}
        <span className="flex min-w-0 items-center gap-2">
          <span className="min-w-0 truncate text-body-sm font-medium text-primary">{label}</span>
          {row.total.partial ? (
            <Badge tone="warning" title="Some usage on this ticket came from an older bridge that reports context + output, with no cost">partial</Badge>
          ) : null}
        </span>
      </span>
      <span className="truncate pl-5 text-caption text-faint">{taskRowCaption(row, chainTotal)}</span>
      <FigureLine work={row.work.totalTokens} review={row.review.totalTokens} total={row.total} debugBase={base} />
    </>
  );
  const title = figuresTitle('Ticket', row.work.totalTokens, row.review.totalTokens, row.total);
  if (!renderBreakdown) {
    return <li data-debug-id={base} title={title} className={`${ROW} border-b border-subtle`}>{head}</li>;
  }
  return (
    <li data-debug-id={base} className="border-b border-subtle">
      <details className="group" open={open} onToggle={(e) => setOpen((e.currentTarget as HTMLDetailsElement).open)}>
        <summary
          data-debug-id={`${base}-toggle`}
          title={title}
          className={`${ROW} min-h-11 cursor-pointer list-none rounded-md hover:bg-surface-raised focus-visible:outline-none focus-visible:shadow-focus [&::-webkit-details-marker]:hidden`}
        >
          {head}
        </summary>
        {open ? renderBreakdown(row) : null}
      </details>
    </li>
  );
}

const NO_TASK_TITLE =
  'Usage on this chain that is not on a specific ticket: coordinator time between tickets, agents that held no ticket, ' +
  'and usage recorded before per-task tracking. It is derived as the chain total minus the ticket rows and is never spread across tickets.';

/** Pure view of the By task grouping. chainTotal is the unchanged chain total (shown by the host under the rows). */
export function ChainTaskTokenUsageView({ byTask, chainTotal, taskLabel, renderBreakdown }: {
  byTask: ChainTaskTokenUsage;
  chainTotal: ChainTokenFigures;
  taskLabel?: (row: ChainTaskTokenRow) => React.ReactNode;
  renderBreakdown?: (row: ChainTaskTokenRow) => React.ReactNode;
}) {
  const total = chainTotal.totalTokens;
  const workPct = percentText(byTask.work.totalTokens, total);
  const reviewPct = percentText(byTask.review.totalTokens, total);
  const noTaskPct = percentText(byTask.noTask.totalTokens, total);
  const bar = [
    { key: 'work', tokens: byTask.work.totalTokens, className: 'bg-info' },
    { key: 'review', tokens: byTask.review.totalTokens, className: 'bg-review' },
    { key: 'no-task', tokens: byTask.noTask.totalTokens, className: 'bg-faint' },
  ];
  const label = `Work ${workPct} percent, review ${reviewPct} percent, chain no task ${noTaskPct} percent`;
  const rec = byTask.reconciliation;
  return (
    <div data-debug-id="chain-token-usage-by-task" className="flex flex-col gap-3">
      <div data-debug-id="chain-token-usage-split" className="flex flex-col gap-1.5">
        <div role="img" aria-label={label} title={label} data-debug-id="chain-token-usage-split-bar" className="flex h-2 w-full overflow-hidden rounded-pill bg-neutral-soft">
          {total > 0 ? bar.filter((p) => p.tokens > 0).map((p) => (
            <i key={p.key} data-part={p.key} className={`block h-full ${p.className}`} style={{ width: `${Math.min((p.tokens * 100) / total, 100).toFixed(2)}%` }} />
          )) : null}
        </div>
        <div className="flex flex-wrap gap-x-3 gap-y-1 text-caption text-muted">
          {[
            { key: 'work', name: 'Work', f: byTask.work, pct: workPct, className: 'bg-info' },
            { key: 'review', name: 'Review', f: byTask.review, pct: reviewPct, className: 'bg-review' },
            { key: 'no-task', name: 'Chain (no task)', f: byTask.noTask, pct: noTaskPct, className: 'bg-faint' },
          ].map((p) => (
            <span key={p.key} data-debug-id={`chain-token-usage-split-${p.key}`} className="inline-flex items-center gap-1.5 tabular-nums">
              <i aria-hidden="true" className={`inline-block h-2 w-2 shrink-0 rounded-sm ${p.className}`} />
              {`${p.name} ${signedTokens(p.f.totalTokens)}`}
              {costLabel(p.f.costUsd, p.f.costSource, p.f.pricedAll) ? <>{' · '}<CostText usd={p.f.costUsd} source={p.f.costSource} pricedAll={p.f.pricedAll} debugId={`chain-token-usage-split-${p.key}-cost`} className="tabular-nums" /></> : null}
              {` · ${p.pct}%`}
            </span>
          ))}
        </div>
      </div>

      <div className="flex flex-col">
        {/* Decorative: each cell carries its own column name for screen readers. */}
        <div aria-hidden="true" className="flex flex-col border-b border-subtle pb-1 text-caption uppercase text-faint">
          <span className="pl-5">Ticket</span>
          <span className={FIG_COLS}><span>Work</span><span>Review</span><span>Total</span><span>Cost</span></span>
        </div>
        <ul data-debug-id="chain-token-usage-tasks" className="flex flex-col">
          {byTask.tasks.map((row) => (
            <TaskRow key={row.taskId} row={row} chainTotal={total} label={taskLabel ? taskLabel(row) : defaultTaskLabel(row)} renderBreakdown={renderBreakdown} />
          ))}
          {byTask.tasks.length === 0 ? (
            <li data-debug-id="chain-token-usage-tasks-empty" className="py-2 pl-5 text-caption text-faint">
              No usage recorded on a ticket yet. Tickets that ran before per-task tracking show 0.
            </li>
          ) : null}
          <li
            data-debug-id="chain-token-usage-all-tasks"
            title={figuresTitle('All tickets', byTask.work.totalTokens, byTask.review.totalTokens, byTask.allTasks)}
            className={`${ROW} border-b border-subtle`}
          >
            <span className="pl-5 text-body-sm font-medium text-primary">All tickets</span>
            <span className="truncate pl-5 text-caption text-faint">work and review totals</span>
            <FigureLine work={byTask.work.totalTokens} review={byTask.review.totalTokens} total={byTask.allTasks} debugBase="chain-token-usage-all-tasks" />
          </li>
          <li data-debug-id="chain-token-usage-no-task" title={NO_TASK_TITLE} className={`${ROW} border-b border-subtle`}>
            <span className="flex min-w-0 items-center gap-2 pl-5">
              <span className="truncate text-body-sm font-medium text-primary">Chain (no task)</span>
              {byTask.noTask.partial ? (
                <Badge tone="warning" data-debug-id="chain-token-usage-no-task-partial" title="Includes usage from an older bridge that reports context + output, with no cost">partial</Badge>
              ) : null}
            </span>
            <span className="truncate pl-5 text-caption text-faint" title={NO_TASK_TITLE}>
              {`Not on a specific ticket: coordinator time and agents without a ticket · ${noTaskPct}% of chain`}
            </span>
            <FigureLine work={null} review={null} total={byTask.noTask} debugBase="chain-token-usage-no-task" />
          </li>
        </ul>
      </div>

      {rec && (rec.resetExcess !== 0 || rec.unexplained !== 0) ? (
        <div data-debug-id="chain-token-usage-reconciliation" className="flex flex-col gap-0.5 text-caption">
          {rec.resetExcess !== 0 ? (
            <span className="text-warning">{`Counted per ticket but missing from the chain total after a usage reset: ${formatTokens(rec.resetExcess)}`}</span>
          ) : null}
          {rec.unexplained !== 0 ? (
            <span className="text-danger">{`Ticket rows and the chain total differ by ${formatTokens(Math.abs(rec.unexplained))} for no known reason. This is a bug; the hub has logged it.`}</span>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}

export const BY_TASK_FOOTNOTE =
  'Consumed = uncached input + cache read + cache write + output, each token once, including current runs. ' +
  'Work and review are recorded and shown separately for every ticket. Ticket rows plus Chain (no task) add up to the chain total, the same figure as the By agent view. ' +
  'Chain (no task) is never spread across tickets; time a ticket spends waiting on review counts to that ticket. Tickets that ran before per-task tracking show 0. ' +
  '~$ is an estimate from the pricing table; $ without ~ was reported by the provider.';

export function ByTaskFootnote() {
  return <Text as="p" role="caption" tone="faint" className="mt-1" data-debug-id="chain-token-usage-by-task-footnote">{BY_TASK_FOOTNOTE}</Text>;
}
