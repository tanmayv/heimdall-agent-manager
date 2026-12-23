// Ticket board token figure (REQ-TTU-7, plan v4 section 7): total and cost on
// the first line, "work X · review Y" on the second. The board reads one
// ?include=tasks chain fetch and joins its By task rows by task id
// (taskTokenUsageModel.ts indexChainTaskTokenRows); there is no per-ticket
// read and no change to the task list wire.
//
// The slot has a fixed width and a fixed number of lines for the board's
// width, so loading, an empty ticket and later updates never move the row.
// The board measures its own width (an aux pane can be narrow on a wide
// screen, so viewport breakpoints would not do):
//   - card: 9rem, tokens · cost, then work · review (two lines);
//   - finished row: 7rem, tokens · cost (one line; the split is in the tooltip);
//   - compact (board narrower than BOARD_USAGE_FULL_MIN_PX, or mobile): 3rem,
//     tokens only, the rest in the tooltip and for screen readers; on a card
//     it sits beside the context line (BoardTicketCard), never beside the title.
// Tests: BoardUsageFigure.test.ts beside this file.
import React from 'react';
import { costLabel, formatTokens } from '../extension/tokenUsageModel';
import type { ChainTaskTokenRow } from '../taskchain/taskTokenUsageModel';

export interface BoardUsageText {
  /** "27.8M" */
  tokens: string;
  /** "~$9.12", or "" without a known cost. */
  cost: string;
  /** "work 27.8M · review —" */
  split: string;
  /** Tooltip with the exact figures. */
  title: string;
}

/** The figure's text for a ticket's By task row; null when the ticket has no recorded usage (or it is not known yet). */
export function boardUsageText(row: ChainTaskTokenRow | undefined): BoardUsageText | null {
  if (!row || row.total.totalTokens <= 0) return null;
  const cost = costLabel(row.total.costUsd, row.total.costSource, row.total.pricedAll);
  const fmt = (n: number) => (n > 0 ? formatTokens(n) : '—');
  const parts = [
    `${row.total.totalTokens.toLocaleString()} tokens consumed`,
    ...(cost ? [`${cost.text} (${cost.title})`] : []),
    `work ${row.work.totalTokens.toLocaleString()}`,
    `review ${row.review.totalTokens.toLocaleString()}`,
  ];
  if (row.attempts > 1) parts.push(`${row.attempts} attempts`);
  if (row.total.partial) parts.push('partly from an older bridge without cost');
  return {
    tokens: formatTokens(row.total.totalTokens),
    cost: cost ? cost.text : '',
    split: `work ${fmt(row.work.totalTokens)} · review ${fmt(row.review.totalTokens)}`,
    title: parts.join(' · '),
  };
}

/** Below this board width (px) the figures are compact (tokens only), so ticket titles keep their room. */
export const BOARD_USAGE_FULL_MIN_PX = 640;

const NO_DATA_TITLE = 'No tokens recorded on this ticket. Tickets that ran before per-task tracking show 0.';

/**
 * The right-aligned figure on a board row. `row` is the ticket's By task row
 * (undefined = no usage, or the chain read has not answered yet: a dash).
 * `compact` = a narrow board (see BOARD_USAGE_FULL_MIN_PX): tokens only.
 */
export function BoardUsageFigure({ taskId, row, variant = 'card', compact = false }: {
  taskId: string; row: ChainTaskTokenRow | undefined; variant?: 'card' | 'finished'; compact?: boolean;
}) {
  const t = boardUsageText(row);
  const debugId = variant === 'card' ? `task-card-usage-${taskId}` : `ticket-board-finished-usage-${taskId}`;
  const width = compact ? 'w-12' : variant === 'card' ? 'w-36' : 'w-28';
  const twoLines = variant === 'card' && !compact;
  return (
    <span
      data-debug-id={debugId}
      data-has-usage={t ? 'true' : undefined}
      data-compact={compact ? 'true' : undefined}
      title={t ? (compact ? `${t.title} · full figures on the ticket` : t.title) : NO_DATA_TITLE}
      className={`flex shrink-0 flex-col items-end overflow-hidden text-right text-caption tabular-nums ${width}`}
    >
      <span className="sr-only">Token usage: </span>
      <span className="max-w-full truncate text-muted">
        {t ? (
          <>
            <span className="text-primary">{t.tokens}</span>
            {t.cost && !compact ? ` · ${t.cost}` : null}
            {compact ? <span className="sr-only">{`${t.cost ? `, ${t.cost}` : ''}${variant === 'card' ? `, ${t.split}` : ''}`}</span> : null}
          </>
        ) : (
          <><span aria-hidden="true" className="text-faint">—</span><span className="sr-only">none</span></>
        )}
      </span>
      {twoLines ? (
        <span aria-hidden={t ? undefined : true} className="max-w-full truncate text-faint">
          {t ? t.split : '\u00a0'}
        </span>
      ) : null}
    </span>
  );
}
