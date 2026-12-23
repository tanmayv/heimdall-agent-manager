// Chain token usage, By ticket (REQ-TTU-7, redesigned in REQ-TTU-10 per the
// user's spec artifact://art_18f3e8f59f68e54c). The view is pure apart from
// which rows are open: it renders the normalized by_task member
// (taskTokenUsageModel.ts) of the same ?include=tasks chain read the By agent
// view, the Progress panel header and the ticket board use (one fetch per
// chain). An opened ticket row needs no read of its own: Work and Review come
// from the same row.
//
// Rules from the user's decisions (plan section 9, REQ-TTU-10):
//   - every row is one line: name, tokens, cost;
//   - a ticket row opens to "Work X · Review Y" and an Open ticket link
//     (Work and Review moved from columns into the opened row);
//   - usage on no ticket is the one "Outside tickets" row, last, never spread;
//   - ticket rows + Outside tickets = the chain total shown in the header;
//   - tickets from before per-task tracking have no row (they read as 0).
//
// Tests: ChainTaskTokenUsage.test.ts beside this file.
import React from 'react';
import { formatTokens } from '../extension/tokenUsageModel';
import { UsageFigure, costText } from '../tasks/TicketUsageCard';
import { isVaultArmored } from '../../utils/vaultCrypto';
import type { ChainTokenFigures } from './chainTokenUsageModel';
import type { ChainTaskTokenRow, ChainTaskTokenUsage, TaskTokenFigures } from './taskTokenUsageModel';

/* Pure helpers (exported for the tests) ---------------------------------- */

/** Ticket rows + Outside tickets, in total tokens: equals the chain total unless the hub reports a reconciliation. */
export function byTaskSum(byTask: ChainTaskTokenUsage): number {
  return byTask.tasks.reduce((s, r) => s + r.total.totalTokens, 0) + byTask.noTask.totalTokens;
}

/** formatTokens keeping the sign: only a buggy Outside tickets figure is negative, and it is shown, not hidden (plan 5.3). */
export function signedTokens(n: number): string {
  return n < 0 ? `-${formatTokens(-n)}` : formatTokens(n);
}

/** The one muted line about a reconciliation difference, or null when there is none. */
export function reconciliationNote(byTask: ChainTaskTokenUsage): string | null {
  const rec = byTask.reconciliation;
  if (!rec) return null;
  if (rec.unexplained !== 0) return `Ticket rows and the chain total differ by ${formatTokens(Math.abs(rec.unexplained))} for no known reason; the hub has logged it.`;
  if (rec.resetExcess !== 0) return `${formatTokens(rec.resetExcess)} counted on tickets is missing from the chain total after a usage reset.`;
  return null;
}

/** The ticket label when the host gives none: the title, unless it is still vault ciphertext. */
function defaultTaskLabel(row: ChainTaskTokenRow): React.ReactNode {
  const title = row.title && !isVaultArmored(row.title) ? row.title : '';
  return title || <span className="font-mono text-muted">{row.taskId}</span>;
}

/* One-line rows (shared with the By agent view) --------------------------- */

/* Name, tokens, cost. Rows are 44px tall on a phone (touch target). */
export const USAGE_ROW_COLS = 'grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3';
export const USAGE_ROW = `${USAGE_ROW_COLS} min-h-11 sm:min-h-9 w-full rounded-md px-2 py-1.5 text-left text-body-sm hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus`;

/**
 * One expandable row: a button with aria-expanded over name + figure; the
 * opened content sits under it, indented like the name.
 */
export function UsageRow({ debugId, name, figures, tokensText, title, open, onToggle, children }: {
  debugId: string;
  name: React.ReactNode;
  figures: Pick<TaskTokenFigures, 'totalTokens' | 'costUsd' | 'costSource' | 'pricedAll'>;
  tokensText?: string;
  title?: string;
  open: boolean;
  onToggle: () => void;
  children: React.ReactNode;
}) {
  return (
    <li data-debug-id={debugId}>
      <button type="button" aria-expanded={open} onClick={onToggle} data-debug-id={`${debugId}-toggle`} title={title} className={USAGE_ROW}>
        <span className="min-w-0 truncate text-primary">{name}</span>
        <UsageFigure figures={figures} tokensText={tokensText} debugId={`${debugId}-figure`} />
      </button>
      {open ? <div data-debug-id={`${debugId}-detail`} className="flex flex-col gap-1 px-2 pb-2 text-label text-muted">{children}</div> : null}
    </li>
  );
}

function figuresTitle(label: string, f: TaskTokenFigures | ChainTokenFigures): string {
  const parts = [`${label}: ${f.totalTokens.toLocaleString()} tokens consumed`];
  const cost = costText(f);
  if (cost) parts.push(`${cost.text}: ${cost.title}`);
  return parts.join(' · ');
}

/* By ticket ---------------------------------------------------------------- */

function Swatch({ className }: { className: string }) {
  return <i aria-hidden="true" className={`inline-block size-1.5 shrink-0 rounded-full ${className}`} />;
}

function TaskRowDetail({ row, onOpenTicket }: { row: ChainTaskTokenRow; onOpenTicket?: (taskId: string) => void }) {
  const base = `chain-token-usage-task-${row.taskId}`;
  return (
    <>
      <span className="flex min-w-0 flex-wrap items-center justify-between gap-x-3">
        <span data-debug-id={`${base}-split`} className="inline-flex min-w-0 flex-wrap items-center gap-x-1.5 tabular-nums">
          <Swatch className="bg-info" />{`Work ${formatTokens(row.work.totalTokens)}`}
          <span aria-hidden="true">·</span>
          <Swatch className="bg-review" />{`Review ${formatTokens(row.review.totalTokens)}`}
        </span>
        {onOpenTicket && !row.taskChainId ? (
          <button
            type="button"
            data-debug-id={`${base}-open`}
            onClick={() => onOpenTicket(row.taskId)}
            className="inline-flex min-h-11 items-center rounded-sm text-label font-medium text-accent hover:underline focus-visible:outline-none focus-visible:shadow-focus sm:min-h-0"
          >
            Open ticket
          </button>
        ) : null}
      </span>
      {row.taskChainId ? <span data-debug-id={`${base}-other-chain`}>A ticket of another chain; its usage was paid by this one.</span> : null}
      {row.total.partial ? <span>Part of this is a legacy context + output figure, with no cost.</span> : null}
    </>
  );
}

export const OUTSIDE_TICKETS_NOTE =
  'Coordinator time between tickets, agents without a ticket, and usage from before per-ticket tracking.';

/**
 * The By ticket list: one row per ticket (total descending), then Outside
 * tickets. A ticket of another chain has no Open ticket (the host knows only
 * its own tickets). defaultOpen opens rows by debug-id key (tests, static renders).
 */
export function ChainTaskTokenUsageView({ byTask, taskLabel, onOpenTicket, defaultOpen = [] }: {
  byTask: ChainTaskTokenUsage;
  taskLabel?: (row: ChainTaskTokenRow) => React.ReactNode;
  onOpenTicket?: (taskId: string) => void;
  /** Task ids (or 'no-task') to render opened. */
  defaultOpen?: string[];
}) {
  const [open, setOpen] = React.useState<ReadonlySet<string>>(() => new Set(defaultOpen));
  const toggle = (key: string) => setOpen((s) => { const next = new Set(s); if (next.has(key)) next.delete(key); else next.add(key); return next; });
  return (
    <ul data-debug-id="chain-token-usage-tasks" className="flex flex-col">
      {byTask.tasks.map((row) => (
        <UsageRow
          key={row.taskId}
          debugId={`chain-token-usage-task-${row.taskId}`}
          name={taskLabel ? taskLabel(row) : defaultTaskLabel(row)}
          figures={row.total}
          title={figuresTitle('Ticket', row.total)}
          open={open.has(row.taskId)}
          onToggle={() => toggle(row.taskId)}
        >
          <TaskRowDetail row={row} onOpenTicket={onOpenTicket} />
        </UsageRow>
      ))}
      <UsageRow
        debugId="chain-token-usage-no-task"
        name="Outside tickets"
        figures={byTask.noTask}
        tokensText={signedTokens(byTask.noTask.totalTokens)}
        title={figuresTitle('Outside tickets', byTask.noTask)}
        open={open.has('no-task')}
        onToggle={() => toggle('no-task')}
      >
        <span data-debug-id="chain-token-usage-no-task-note">{OUTSIDE_TICKETS_NOTE}</span>
      </UsageRow>
    </ul>
  );
}
