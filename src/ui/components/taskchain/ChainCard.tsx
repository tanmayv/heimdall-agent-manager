/**
 * One task chain in the Task chains grid: title and status, ticket progress by
 * state, how many tickets wait for the user's review, and who runs it where.
 * Every field comes from the chain list item (`GET /task-chains`).
 */
import {
  Badge,
  CollectionCard,
  CollectionCardFooter,
  CollectionCardMenu,
  CollectionCardTitle,
  Icon,
  StatusPill,
  type CollectionCardAction,
  type Tone,
} from '@ui';
import type { ChainListItem } from '../../api/endpoints/tasks';
import { VaultText } from '../vault/VaultText';
import { absoluteTime, relativeTime } from '../projects/projectModel';

const STATUS_TONE: Record<string, Tone> = { active: 'info', completed: 'success', archived: 'neutral', cancelled: 'neutral' };

/** Progress segments, in the order the bar draws them. */
const SEGMENTS: { state: string; label: string; className: string }[] = [
  { state: 'done', label: 'done', className: 'bg-success' },
  { state: 'in_review', label: 'in review', className: 'bg-accent' },
  { state: 'in_progress', label: 'in progress', className: 'bg-info' },
  { state: 'ready', label: 'ready', className: 'bg-[var(--color-text-faint)]' },
  { state: 'backlog', label: 'backlog', className: 'bg-[var(--color-border-strong)]' },
];

export interface ChainProgress {
  done: number;
  total: number;
  segments: { state: string; label: string; className: string; count: number }[];
  /** "1 in progress · 2 ready": the open states, in board order. */
  breakdown: string;
}

/** Ticket counts by state, from `task_counts_by_state` (falls back to the done/total pair). */
export function chainProgress(chain: Pick<ChainListItem, 'taskCountsByState' | 'taskCount' | 'completedTaskCount'>): ChainProgress {
  const counts = chain.taskCountsByState || {};
  const hasStates = Object.values(counts).some((n) => Number(n) > 0);
  const segments = hasStates
    ? SEGMENTS.map((seg) => ({ ...seg, count: Number(counts[seg.state] || 0) })).filter((seg) => seg.count > 0)
    : [{ ...SEGMENTS[0], count: chain.completedTaskCount || 0 }].filter((seg) => seg.count > 0);
  const done = hasStates ? Number(counts.done || 0) : chain.completedTaskCount || 0;
  const total = Math.max(chain.taskCount || 0, segments.reduce((sum, seg) => sum + seg.count, 0));
  const breakdown = segments.filter((seg) => seg.state !== 'done').map((seg) => `${seg.count} ${seg.label}`).join(' · ');
  return { done, total, segments, breakdown };
}

export interface ChainCardProps {
  chain: ChainListItem;
  href: string;
  onOpen: () => void;
  onOpenBoard?: () => void;
  onArchive: () => void;
  onRestore: () => void;
}

export function ChainCard({ chain, href, onOpen, onOpenBoard, onArchive, onRestore }: ChainCardProps) {
  const id = chain.chainId;
  const status = String(chain.status || 'unknown').toLowerCase();
  const progress = chainProgress(chain);
  const waiting = chain.userValidationCount || 0;
  const actions: CollectionCardAction[] = [
    ...(onOpenBoard ? [{ label: 'Open ticket board', debugId: `task-chains-row-board-btn-${id}`, onClick: onOpenBoard }] : []),
    status === 'archived'
      ? { label: 'Restore', debugId: `task-chains-restore-btn-${id}`, onClick: onRestore }
      : { label: 'Archive chain', danger: true, debugId: `task-chains-archive-btn-${id}`, onClick: onArchive },
  ];

  return (
    <CollectionCard href={href} onOpen={onOpen} data-debug-id={`task-chains-row-${id}`} data-chain-row={id}>
      <div className="flex min-w-0 items-start justify-between gap-3">
        <span className="flex min-w-0 items-start gap-1.5">
          {chain.isPinned ? <Icon name="pin" title="Pinned" size="sm" className="mt-1 shrink-0 text-accent" /> : null}
          <CollectionCardTitle lines={2} data-debug-id={`task-chains-row-select-${id}`}>
            <VaultText value={chain.title} fallback={id} />
          </CollectionCardTitle>
        </span>
        <span data-row-control className="flex shrink-0 items-center gap-1">
          {chain.kind === 'workflow' ? <Badge tone="info">Workflow</Badge> : null}
          <StatusPill tone={STATUS_TONE[status] || 'neutral'} data-debug-id={`task-chains-row-status-${id}`} className="capitalize">
            {status}
          </StatusPill>
          <CollectionCardMenu label="Chain actions" actions={actions} data-debug-id={`task-chains-row-menu-${id}`} />
        </span>
      </div>

      {progress.total > 0 ? (
        <div className="flex flex-col gap-1.5">
          <div
            role="img"
            aria-label={`${progress.done} of ${progress.total} tickets done${progress.breakdown ? `, ${progress.breakdown}` : ''}`}
            className="flex h-1.5 gap-0.5 overflow-hidden rounded-full bg-neutral-soft"
          >
            {progress.segments.map((seg) => (
              <div key={seg.state} className={`h-full ${seg.className}`} style={{ flex: `${seg.count} 1 0` }} />
            ))}
          </div>
          <div className="flex min-w-0 justify-between gap-3 text-caption text-muted">
            <span data-debug-id={`task-chains-row-task-count-${id}`}>{progress.done} of {progress.total} tickets done</span>
            <span className="truncate">{progress.breakdown}</span>
          </div>
        </div>
      ) : (
        <span data-debug-id={`task-chains-row-task-count-${id}`} className="text-caption text-muted">No tickets yet</span>
      )}

      {waiting > 0 ? (
        <span data-debug-id={`task-chains-row-needs-you-${id}`} className="self-start rounded-[var(--radius-sm)] bg-warning-soft px-2 py-0.5 text-label text-warning">
          {waiting} waiting for your review
        </span>
      ) : null}

      <CollectionCardFooter className="mt-auto text-caption">
        <span className="flex min-w-0 items-center gap-1.5">
          <Icon name="bot" size="sm" className="shrink-0" />
          <span className="truncate">{chain.coordinatorName || (chain.coordinatorAgentInstanceId ? 'Coordinator' : 'No coordinator')}</span>
        </span>
        <span className="flex shrink-0 items-center gap-3 whitespace-nowrap">
          {chain.projectName ? <span className="max-w-[12rem] truncate"><VaultText value={chain.projectName} fallback="" /></span> : null}
          {chain.updatedAt ? <span title={absoluteTime(chain.updatedAt)}>{relativeTime(chain.updatedAt)}</span> : null}
        </span>
      </CollectionCardFooter>
    </CollectionCard>
  );
}

export default ChainCard;
