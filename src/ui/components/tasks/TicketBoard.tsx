import React, { useMemo, useState } from 'react';
import { useSelector } from 'react-redux';
import { Alert, Button, ButtonLink, EmptyState, Icon, IconButton, Menu, Tab, Tabs, TabsList, Text } from '@ui';
import { DeliveryFilterChips } from '../delivery/DeliveryFilterChips';
import { ShownStateChip } from '../delivery/DeliveryActions';
import type { DeliveryRow } from '../../api/endpoints/delivery';
import type { TaskWire } from '../../api/taskWire';
import { selectIsVaultUnlocked } from '../../store/vaultSlice';
import { isVaultArmored } from '../../utils/vaultContent';
import { buildRouteHash } from '../../utils/appLocation';
import { VaultText } from '../vault/VaultText';
import { BoardTicketCard, type TicketOpenFocus } from './BoardTicketCard';
import { useGetChainDeliveryRowsQuery } from '../../api/endpoints/delivery';
import { useGetTaskChainFleetsQuery, useGetTaskChainTokenUsageByTaskQuery } from '../../api/endpoints/taskChains';
import { retainChainTokenUsageView } from '../../api/chainTokenUsageRefresh';
import { indexChainTaskTokenRows, normalizeChainTaskTokenUsage, type ChainTaskTokenRow } from '../taskchain/taskTokenUsageModel';
import { BOARD_USAGE_FULL_MIN_PX, BoardUsageFigure } from './BoardUsageFigure';
import { useElementWidth } from './useElementWidth';
import { type DeliveryFilterKey, rowMatchesFilter, rowsByTask } from '../delivery/deliveryModel';
import { useTicketClock } from './useTicketClock';
import type { TaskEditField } from './TaskEditModal';
import { EMPTY_TASK_NAMES, type TaskNames } from './taskNames';
import {
  attemptInfo,
  boardFilterCounts,
  formatAgo,
  groupTickets,
  needsYouHeadline,
  progressCaption,
  progressCounts,
  progressSegments,
  type BoardFilter,
  type FinishedOrder,
} from './ticketModel';

/** Finished rows shown before "Show N more" (REQ-B6). */
export const FINISHED_PREVIEW = 6;

export interface TicketBoardProps {
  chainId: string;
  /** The chain's tickets (workflow stages excluded). */
  tasks: TaskWire[];
  /** Includes current workflow-run tasks, for truthful progress and attention. */
  summaryTasks?: TaskWire[];
  keys: Map<string, string>;
  names?: TaskNames;
  chainKind?: string;
  /** Replacement links found so far (gap G2): old task id → new task id. */
  replacedBy?: Record<string, string>;
  isMobile?: boolean;
  onOpenTicket: (taskId: string, focus?: TicketOpenFocus) => void;
  onEditTicket: (taskId: string, field: TaskEditField) => void;
  onNewTask?: () => void;
  onOpenStaffing?: () => void;
  /** Shown in the board menu while the chain is a draft. */
  onPublishChain?: () => void;
  publishingChain?: boolean;
  publishError?: string;
  /** Workflow runs of the same chain, rendered before the tickets. */
  workSlot?: React.ReactNode;
  hasWorkflowRuns?: boolean;
}

const SEGMENT_CLASS: Record<string, string> = {
  done: 'bg-success',
  in_progress: 'bg-info',
  ready: 'bg-faint',
  cancelled: 'bg-strong',
};

const SEGMENT_LABEL: Record<string, string> = {
  done: 'done',
  in_progress: 'in progress or review',
  ready: 'ready or waiting',
  cancelled: 'cancelled',
};

/** Vault-locked notice shared by the board and the ticket tab (edge states). */
export function VaultLockedBanner({ debugId, editing = false }: { debugId: string; editing?: boolean }) {
  return (
    <div data-debug-id={debugId}>
      <Alert tone="warning" title="Your vault is locked">
        <span className="flex flex-wrap items-center gap-2">
          <span>{editing ? 'Titles and requirements stay masked. Unlock your vault to edit.' : 'Ticket titles stay masked until it is unlocked.'}</span>
          <ButtonLink size="sm" variant="secondary" href={buildRouteHash('/settings/devices', '')} data-debug-id={`${debugId}-unlock`}>
            Unlock vault
          </ButtonLink>
        </span>
      </Alert>
    </div>
  );
}

/**
 * The Tickets board in the aux pane (ticket board spec, REQ-B1..B7): a summary
 * header that leads with what needs you, the progress bar and filter, then the
 * ticket groups. Every value comes from cached queries patched by
 * WebSocket events; the only timer is the local clock for elapsed-time labels.
 */
export const TicketBoard: React.FC<TicketBoardProps> = ({
  chainId,
  tasks,
  summaryTasks = tasks,
  keys,
  names = EMPTY_TASK_NAMES,
  chainKind = '',
  replacedBy = {},
  isMobile = false,
  onOpenTicket,
  onEditTicket,
  onNewTask,
  onOpenStaffing,
  onPublishChain,
  publishingChain = false,
  publishError,
  workSlot,
  hasWorkflowRuns = false,
}) => {
  // Kept per chain: the board is keyed by chain, so this state is too.
  const [filter, setFilter] = useState<BoardFilter>('open');
  const [deliveryFilter, setDeliveryFilter] = useState<DeliveryFilterKey[]>([]);
  const [order, setOrder] = useState<FinishedOrder>('newest');
  const [showAllFinished, setShowAllFinished] = useState(false);
  const now = useTicketClock();
  const vaultUnlocked = useSelector(selectIsVaultUnlocked);
  // Repo tasks: one request for the chain's delivery rows feeds every card.
  const deliveryRows = useGetChainDeliveryRowsQuery({ chainId }, { skip: !chainId });
  const deliveryByTask = useMemo(() => rowsByTask(deliveryRows.data?.tasks), [deliveryRows.data?.tasks]);
  const filteredTasks = useMemo(() => deliveryFilter.length
    ? tasks.filter((task) => deliveryFilter.some((key) => rowMatchesFilter(deliveryByTask.get(task.task_id), key)))
    : tasks, [tasks, deliveryFilter, deliveryByTask]);
  // Token figures (REQ-TTU-7): one ?include=tasks read per chain feeds every
  // row (joined by task id); it shares its cache entry with the chain usage
  // view. Token events refresh it, paced, while the board is mounted; changes
  // missed while it was hidden mark it stale, so refetch once on mount.
  const tokenUsage = useGetTaskChainTokenUsageByTaskQuery({ chainId }, { skip: !chainId });
  const usageByTask = useMemo(() => indexChainTaskTokenRows(normalizeChainTaskTokenUsage(tokenUsage.data)), [tokenUsage.data]);
  const tokenFetching = React.useRef(tokenUsage.isFetching);
  tokenFetching.current = tokenUsage.isFetching;
  const refetchTokenUsage = tokenUsage.refetch;
  React.useEffect(() => {
    if (!chainId) return undefined;
    const view = retainChainTokenUsageView(chainId);
    if (view.stale && !tokenFetching.current) refetchTokenUsage();
    return view.release;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [chainId]);
  // The figures follow the board's width, not the window's (an aux pane can be
  // narrow on a wide screen); measured before paint, so rows do not jump.
  const [boardEl, setBoardEl] = useState<HTMLDivElement | null>(null);
  const boardWidth = useElementWidth(boardEl);
  const usageCompact = isMobile || boardWidth < BOARD_USAGE_FULL_MIN_PX;

  const counts = useMemo(() => boardFilterCounts(filteredTasks), [filteredTasks]);
  const groups = useMemo(() => groupTickets(filteredTasks, filter, order), [filteredTasks, filter, order]);
  const progress = useMemo(() => progressCounts(summaryTasks), [summaryTasks]);
  const segments = progressSegments(progress);
  const caption = progressCaption(progress);
  const fleetsQuery = useGetTaskChainFleetsQuery({ chainId }, { skip: !chainId });
  const externalAgents = useMemo(() => new Set((fleetsQuery.data || []).filter((f) => f.runner === 'external').map((f) => f.agent_id)), [fleetsQuery.data]);
  const headline = useMemo(() => needsYouHeadline(summaryTasks, keys, externalAgents), [summaryTasks, keys, externalAgents]);
  const masked = !vaultUnlocked && tasks.some((t) => isVaultArmored(t.title));

  const menuItems = [
    ...(onOpenStaffing ? [{ label: 'Chain staffing', onClick: onOpenStaffing, debugId: 'task-board-staffing-btn' }] : []),
    ...(onPublishChain ? [{ label: 'Publish chain', onClick: onPublishChain, debugId: 'task-board-publish-chain-btn' }] : []),
  ];

  const newTicket = onNewTask ? (
    <Button size={isMobile ? 'md' : 'sm'} variant="primary" leading={<Icon name="plus" size="sm" />} onClick={onNewTask} data-debug-id="task-board-new-task-btn">
      New ticket
    </Button>
  ) : null;

  return (
    <div ref={setBoardEl} data-debug-id="ticket-board-view" className="flex flex-col gap-5 p-4 text-left sm:p-5">
      <header className="flex flex-col gap-3" data-debug-id="ticket-board-header">
        <div className="flex min-w-0 items-start justify-between gap-3">
          <div className="min-w-0">
            <Text as="h2" role="heading" className="font-[family-name:var(--font-display)] text-primary" data-debug-id="ticket-board-headline">
              {headline.title}
            </Text>
            {headline.subtitle && (
              <Text as="p" role="body-sm" tone="muted" data-debug-id="ticket-board-subline">
                {headline.subtitle}
              </Text>
            )}
          </div>
          <div className="flex shrink-0 items-center gap-1">
            {menuItems.length > 0 && (
              <Menu
                label="Board actions"
                align="end"
                trigger={<IconButton icon="more-horizontal" label="Board actions" variant="ghost" size={isMobile ? 'md' : 'sm'} data-debug-id="ticket-board-menu-btn" />}
              >
                {menuItems.map((it) => (
                  <Menu.Item key={it.debugId} data-debug-id={it.debugId} onClick={it.onClick} disabled={it.debugId === 'task-board-publish-chain-btn' && publishingChain}>
                    {it.label}
                  </Menu.Item>
                ))}
              </Menu>
            )}
            {!isMobile && newTicket}
          </div>
        </div>
        {isMobile && newTicket && <div>{newTicket}</div>}
        {deliveryByTask.size > 0 && <DeliveryFilterChips rows={deliveryRows.data?.tasks ?? []} value={deliveryFilter} onChange={setDeliveryFilter} />}
        {publishError && (
          <Text role="caption" tone="danger" className="break-words">
            {publishError}
          </Text>
        )}

        {progress.total > 0 && (
          <div className="flex flex-col gap-2">
            <div
              role="img"
              aria-label={segments.map((s) => `${s.count} ${SEGMENT_LABEL[s.key]}`).join(', ')}
              data-debug-id="ticket-board-progress"
              className="flex h-1 w-full gap-0.5 overflow-hidden rounded-pill bg-neutral-soft"
            >
              {segments
                .filter((s) => s.count > 0)
                .map((s) => (
                  <span key={s.key} className={`h-full ${SEGMENT_CLASS[s.key]}`} style={{ width: `${s.percent}%` }} />
                ))}
            </div>
            <div className="flex flex-wrap items-center justify-between gap-2">
              <Text as="p" role="caption" tone="muted" data-debug-id="ticket-board-progress-caption">
                <span className="font-semibold text-primary">{caption.lead}</span>
                {caption.rest ? ` · ${caption.rest}` : ''}
              </Text>
              <Tabs value={filter} onChange={(v) => setFilter(v as BoardFilter)} variant="segmented">
                <TabsList label="Filter tickets">
                  {(['open', 'finished', 'all'] as BoardFilter[]).map((f) => (
                    <Tab key={f} value={f} data-debug-id={`ticket-board-filter-${f}`} className={isMobile ? 'min-h-11' : ''}>
                      {f === 'open' ? 'Open' : f === 'finished' ? 'Finished' : 'All'} <span className="tabular-nums text-faint">{counts[f]}</span>
                    </Tab>
                  ))}
                </TabsList>
              </Tabs>
            </div>
          </div>
        )}
      </header>

      {masked && <VaultLockedBanner debugId="ticket-board-vault-locked" />}

      {workSlot}
      {hasWorkflowRuns && tasks.length > 0 && <Text role="overline" tone="faint">Tickets {tasks.length}</Text>}

      {tasks.length === 0 ? (
        hasWorkflowRuns ? null : (
          <EmptyState
            icon="tasks"
            title="No tickets yet"
            description="Add a ticket with a goal and acceptance criteria."
            action={
              onNewTask ? (
                <Button size="sm" variant="primary" data-debug-id="task-board-empty-new-task-btn" onClick={onNewTask}>
                  New ticket
                </Button>
              ) : undefined
            }
          />
        )
      ) : groups.length === 0 ? (
        <Text role="caption" tone="faint" data-debug-id="ticket-board-filter-empty">
          {deliveryFilter.length ? 'No tickets in these delivery states.' : filter === 'open' ? 'No open tickets. Everything here is finished.' : 'Nothing finished yet.'}
        </Text>
      ) : (
        <div className="flex flex-col gap-5">
          {groups.map((group) => {
            const isFinished = group.key === 'finished';
            const visible = isFinished && !showAllFinished ? group.tasks.slice(0, FINISHED_PREVIEW) : group.tasks;
            const hidden = group.tasks.length - visible.length;
            return (
              <section key={group.key} aria-label={group.label} data-debug-id={`task-board-section-${group.key}`} className={`flex flex-col ${group.key === 'finished' ? 'gap-2' : 'gap-0.5'}`}>
                <div className="flex items-center justify-between gap-2 px-2 pb-1">
                  <Text as="h3" role="overline" tone={group.key === 'needs_you' ? 'warning' : 'faint'}>
                    {group.label} <span className="tabular-nums">{group.tasks.length}</span>
                  </Text>
                  {isFinished && (
                    <Button
                      size="sm"
                      variant="ghost"
                      leading={<Icon name={order === 'newest' ? 'arrow-down' : 'arrow-up'} size="sm" />}
                      onClick={() => setOrder((o) => (o === 'newest' ? 'oldest' : 'newest'))}
                      data-debug-id="ticket-board-finished-order"
                    >
                      {order === 'newest' ? 'Newest first' : 'Oldest first'}
                    </Button>
                  )}
                </div>
                {isFinished ? (
                  <div className="overflow-hidden rounded-lg border border-subtle bg-surface">
                    <ul className="divide-y divide-subtle">
                      {visible.map((t) => (
                        <li key={t.task_id}>
                          <FinishedRow task={t} keyLabel={keys.get(t.task_id) || ''} now={now} isMobile={isMobile} onOpen={() => onOpenTicket(t.task_id)} deliveryRow={deliveryByTask.get(t.task_id)} deliverySlot={visible.some((v) => deliveryByTask.has(v.task_id))} usageRow={usageByTask.get(t.task_id)} usageCompact={usageCompact} />
                        </li>
                      ))}
                    </ul>
                    {hidden > 0 && (
                      <button
                        type="button"
                        onClick={() => setShowAllFinished(true)}
                        data-debug-id="task-board-finished-toggle"
                        className="min-h-11 w-full border-t border-subtle px-3 py-2 text-center text-body-sm text-muted hover:bg-surface-raised hover:text-primary focus-visible:outline-none focus-visible:shadow-focus"
                      >
                        Show {hidden} more
                      </button>
                    )}
                  </div>
                ) : (
                  group.tasks.map((t) => (
                    <BoardTicketCard
                      key={t.task_id}
                      task={t}
                      chainId={chainId}
                      tasks={tasks}
                      keys={keys}
                      names={names}
                      now={now}
                      chainKind={chainKind}
                      replacedByTaskId={replacedBy[t.task_id] || null}
                      onOpen={onOpenTicket}
                      onEdit={onEditTicket}
                      deliveryRow={deliveryByTask.get(t.task_id)}
                      usageRow={usageByTask.get(t.task_id)}
                      usageCompact={usageCompact}
                      externalAgents={externalAgents}
                    />
                  ))
                )}
              </section>
            );
          })}
        </div>
      )}
    </div>
  );
};

/** A finished ticket as one line: check, title, attempts, finished time (REQ-B6).
 * The trailing columns have fixed widths, and when any row of the list has a
 * delivery chip every row keeps that slot, so attempts and times line up. */
export function FinishedRow({ task, keyLabel, now, isMobile, onOpen, deliveryRow, deliverySlot = false, usageRow, usageCompact = isMobile }: { task: TaskWire; keyLabel: string; now: number; isMobile: boolean; onOpen: () => void; deliveryRow?: DeliveryRow; deliverySlot?: boolean; usageRow?: ChainTaskTokenRow; usageCompact?: boolean }) {
  const cancelled = String(task.state || '').toLowerCase().startsWith('cancel');
  const attempts = attemptInfo(task).no;
  return (
    <div className="flex min-w-0 items-center gap-1.5 pr-3 hover:bg-surface-raised">
      <button
        type="button"
        data-debug-id={`ticket-board-finished-row-${task.task_id}`}
        aria-label={`${keyLabel} ${cancelled ? 'cancelled' : 'done'}`}
        onClick={onOpen}
        className="flex min-h-11 min-w-0 flex-1 items-center gap-3 py-2 pl-3 text-left focus-visible:outline-none focus-visible:shadow-focus"
      >
        <Icon name={cancelled ? 'close' : 'check'} size={14} className={`shrink-0 ${cancelled ? 'text-faint' : 'text-success'}`} />
        <VaultText value={task.title} fallback="Untitled ticket" className="min-w-0 flex-1 truncate text-body-sm text-muted" />
        <BoardUsageFigure taskId={task.task_id} row={usageRow} variant="finished" compact={usageCompact} />
        {!isMobile && <span className="w-20 shrink-0 text-right text-caption tabular-nums text-faint">{attempts} attempt{attempts === 1 ? '' : 's'}</span>}
        <span className="w-16 shrink-0 text-right text-caption tabular-nums text-faint">{formatAgo(task.completed_at || task.updated_at || task.created_at, now)}</span>
      </button>
      {deliverySlot || deliveryRow ? (
        <span data-debug-id={`ticket-board-finished-delivery-slot-${task.task_id}`}
          className={`flex shrink-0 justify-start overflow-hidden ${isMobile ? 'w-32' : 'w-40'}`}>
          {deliveryRow ? <ShownStateChip row={deliveryRow} debugId={`ticket-board-finished-delivery-${task.task_id}`} /> : null}
        </span>
      ) : null}
    </div>
  );
}

export default TicketBoard;
