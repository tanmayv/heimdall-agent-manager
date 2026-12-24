import { CompactDeliveryLine } from '../delivery/DeliveryPanels';
import type { DeliveryRow } from '../../api/endpoints/delivery';
import React from 'react';
import { useDispatch } from 'react-redux';
import { Badge, Button, Icon, IconButton, Menu, StatusDot } from '@ui';
import type { TaskWire } from '../../api/taskWire';
import { TASK_STATE_LABELS, TASK_STATE_TONE, holdSummary, normalizeTaskState, reviewLeaseHolders, reviewingSentenceRest, inProgressSentenceRest, taskHold } from './taskV2Types';
import { TASK_ACTION_LABELS, editLock, getTaskActions, recheckToast, type TaskActionId } from './taskActions';
import { showToast } from '../../store/toastSlice';
import { useTaskActions } from './useTaskActions';
import { VaultText, useDecryptedText } from '../vault/VaultText';
import { usePrefersReducedMotion } from './useTicketClock';
import { HoldReasonDialog } from './HoldReasonDialog';
import type { TaskEditField } from './TaskEditModal';
import type { TaskNames } from './taskNames';
import { BoardUsageFigure } from './BoardUsageFigure';
import type { ChainTaskTokenRow } from '../taskchain/taskTokenUsageModel';
import {
  ASK_LABELS,
  attemptInfo,
  formatAgo,
  isRework,
  keyFor,
  workClaim,
  needsYouContext,
  requirementChangeLine,
  ticketAsk,
  upNextContext,
} from './ticketModel';

/** Decisions that need words or context: the card opens the ticket tab at its decision block. */
const OPENS_DECISION = new Set<TaskActionId>(['approve', 'request_changes', 'answer']);

export type TicketOpenFocus = 'decision' | 'requirement_changes' | null;

export interface BoardTicketCardProps {
  task: TaskWire;
  chainId: string;
  /** Every ticket of the chain (dependency context). */
  tasks: readonly TaskWire[];
  keys: Map<string, string>;
  names: TaskNames;
  now: number;
  /** Key of the ticket that replaced this one (gap G2), when known. */
  replacedByTaskId?: string | null;
  chainKind?: string;
  onOpen: (taskId: string, focus?: TicketOpenFocus) => void;
  onEdit: (taskId: string, field: TaskEditField) => void;
  /** The ticket's delivery row when it works in a repo (delivery records). */
  deliveryRow?: DeliveryRow;
  /** The ticket's By task token row from the board's one chain read (REQ-TTU-7); undefined = no usage or not loaded. */
  usageRow?: ChainTaskTokenRow;
  /** A narrow board: the token figure shows tokens only. */
  usageCompact?: boolean;
  /** Agents whose chain row runs only external agents (12.7 R2). */
  externalAgents?: ReadonlySet<string>;
}

/**
 * One open ticket on the board (REQ-B4, B5, B7): key, title, state pill, who is
 * on it, ownership phase, the attempt once and its token figure. State is a pill with a word,
 * never a coloured rail, outline or glow. The whole card opens the ticket tab;
 * its controls do their own thing.
 */
export const BoardTicketCard = React.memo(function BoardTicketCard({
  task,
  chainId,
  tasks,
  keys,
  names,
  now,
  replacedByTaskId,
  chainKind = '',
  onOpen,
  onEdit,
  deliveryRow,
  usageRow,
  usageCompact = false,
  externalAgents,
}: BoardTicketCardProps) {
  const id = task.task_id;
  const key = keyFor(keys, id);
  const state = normalizeTaskState(task.state);
  const ask = ticketAsk(task);
  const hold = taskHold(task);
  const lease = workClaim(task);
  const attempt = attemptInfo(task);
  // The accessible name never carries vault ciphertext.
  const { text: title } = useDecryptedText(task.title);
  const reqLine = requirementChangeLine(task, now);
  const rework = isRework(task);
  const actions = useTaskActions(chainId, id, task.title, task);
  const [holdOpen, setHoldOpen] = React.useState(false);
  const dispatch = useDispatch();
  const { primary, more } = getTaskActions(task);
  const lock = editLock(task, chainKind);
  const workflowOwned = chainKind === 'workflow' || Boolean(task.stage_key) || Boolean(task.workflow_run_id);
  const isGate = task.kind === 'gate';

  const editItems: { field: TaskEditField; label: string }[] = [];
  if (!workflowOwned && !isGate && state !== 'done' && state !== 'cancelled') editItems.push({ field: 'requirements', label: 'Change requirements' });
  if (!lock.locked) {
    editItems.push({ field: 'assignee', label: 'Change assignee' }, { field: 'reviewers', label: 'Change reviewers' }, { field: 'deps', label: 'Change what it waits for' });
  }

  const run = async (action: TaskActionId) => {
    if (OPENS_DECISION.has(action)) return onOpen(id, 'decision');
    switch (action) {
      case 'publish':
        return void actions.publish();
      case 'reopen':
        return void actions.reopen();
      case 'release':
        return void actions.release();
      case 'recheck': {
        const result = await actions.recheck();
        if (result) dispatch(showToast({ ...recheckToast(result), autoDismissMs: 6000 }));
        return;
      }
      case 'hold':
        return setHoldOpen(true);
      case 'cancel':
        if (window.confirm(`Cancel ${key}?`)) await actions.cancel();
        return;
      case 'copy_id':
        try {
          await navigator.clipboard?.writeText(id);
        } catch {
          /* clipboard unavailable */
        }
        return;
    }
  };

  // A requirement change arriving over the socket highlights the card for 3 s
  // (not under reduced motion).
  const reducedMotion = usePrefersReducedMotion();
  const revision = Number(task.requirements?.revision) || 0;
  const shownRevision = React.useRef(revision);
  const [highlight, setHighlight] = React.useState(false);
  React.useEffect(() => {
    const changed = revision > shownRevision.current;
    shownRevision.current = revision;
    if (!changed || reducedMotion) return;
    setHighlight(true);
    const t = setTimeout(() => setHighlight(false), 3000);
    return () => clearTimeout(t);
  }, [revision, reducedMotion]);

  // Failures show as a toast on the board (edge states: Action fails).
  React.useEffect(() => {
    if (actions.error) dispatch(showToast({ kind: 'error', title: `${key}: action failed`, message: actions.error, autoDismissMs: 8000 }));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [actions.error]);

  const holderName = lease ? names.instance(lease.holderInstanceId) || names.agent(String(task.brief?.assignee || '')) : '';
  const reviewing = reviewLeaseHolders(task, now);
  const stop = (e: React.SyntheticEvent) => e.stopPropagation();
  const replacedKey = replacedByTaskId ? keyFor(keys, replacedByTaskId) : '';

  // One line of context per ticket: what it needs, who is on it, or what it waits for.
  const contextTone: 'muted' | 'danger' | 'warning' = ask === 'agent_down' ? 'danger' : !ask && hold ? 'warning' : 'muted';
  const contextText = ask
    ? needsYouContext(task, names)
    : lease && state !== 'in_review'
      ? `${holderName || 'An agent'} ${inProgressSentenceRest(lease.phase, lease.waitReason)}`
      : state === 'in_review'
        ? `${reviewing.length
            ? reviewing.map((h) => `${names.instance(h.instanceId) || 'A reviewer'} ${reviewingSentenceRest(h.phase, h.waitReason)}`).join(' · ')
            : 'Waiting for a reviewer'}${attempt.no > 1 || attempt.exhausted ? ` · ${attempt.label}` : ''}`
        : hold
          ? holdSummary(hold, now, names)
          : upNextContext(task, keys, tasks, names, externalAgents);
  const showAttempt = Boolean(lease && state !== 'in_review' && !ask);
  const statusDebugId = !ask && hold && !(lease && state !== 'in_review') && state !== 'in_review' ? `task-card-hold-${id}` : `task-card-status-${id}`;
  const stateLabel = hold ? 'Held' : TASK_STATE_LABELS[state];
  const stateTone = hold ? 'warning' : TASK_STATE_TONE[state];
  const hasExtras = Boolean(reqLine || rework || replacedKey || primary.length > 0);

  return (
    <article
      data-debug-id={`task-card-${id}`}
      data-id={id}
      data-needs-you={ask ? 'true' : undefined}
      data-highlight={highlight || undefined}
      aria-label={`${key} ${title}`}
      onClick={() => onOpen(id)}
      className={`group cursor-pointer rounded-md border px-2 py-1.5 text-left transition-colors duration-slow motion-reduce:transition-none ${
        highlight
          ? 'border-info bg-info-soft'
          : ask
            ? 'border-strong bg-surface-raised hover:bg-surface-raised'
            : 'border-transparent hover:bg-surface-raised'
      }`}
    >
      <div className="flex min-h-8 min-w-0 items-center gap-3">
        <span className="w-12 shrink-0 font-mono text-caption text-faint">{key}</span>
        <div className="flex min-w-0 flex-1 flex-col sm:flex-row sm:items-center sm:gap-3">
          <button
            type="button"
            data-debug-id={`task-card-toggle-${id}`}
            onClick={(e) => {
              stop(e);
              onOpen(id);
            }}
            className="min-w-0 flex-1 truncate rounded-sm text-left text-body-sm text-primary focus-visible:outline-none focus-visible:shadow-focus"
            title={title}
          >
            <VaultText value={task.title} fallback="Untitled ticket" className="truncate" />
          </button>
          {/* Compact (narrow board): the token figure sits beside the context line, so
              it takes context width, never the title's. Full: it has its own slot. */}
          <span className={usageCompact ? 'flex min-w-0 items-center gap-2 sm:w-[34%] sm:min-w-12 sm:max-w-[280px] sm:shrink-0' : 'contents'}>
            <span
              data-debug-id={statusDebugId}
              title={contextText}
              className={`min-w-0 truncate text-caption ${usageCompact ? 'flex-1' : 'sm:w-[34%] sm:max-w-[280px] sm:shrink-0'} ${
                contextTone === 'danger' ? 'text-danger' : contextTone === 'warning' ? 'text-warning' : 'text-muted'
              }`}
            >
              {(task.depends_on || []).length > 0 && !ask && !lease && state !== 'in_review' && !hold ? (
                <Icon name="git-branch" size={11} className="mr-1 inline-block align-[-1px] text-faint" />
              ) : null}
              {contextText}
              {showAttempt ? (
                attempt.exhausted ? <span className="text-warning"> · {attempt.label} · budget spent</span> : <span className="text-faint"> · {attempt.label}</span>
              ) : null}
            </span>
            {usageCompact ? <BoardUsageFigure taskId={id} row={usageRow} compact /> : null}
          </span>
        </div>
        <span className="flex shrink-0 items-center gap-1.5">
          {deliveryRow ? <CompactDeliveryLine row={deliveryRow} /> : null}
          {usageCompact ? null : <BoardUsageFigure taskId={id} row={usageRow} />}
          {ask ? (
            <Badge tone="warning" data-debug-id={`task-card-ask-${id}`}>{ASK_LABELS[ask]}</Badge>
          ) : (
            <span className="inline-flex w-[88px] items-center gap-1.5 text-caption text-muted" data-debug-id={`task-card-state-${id}`}>
              <StatusDot size="sm" tone={stateTone} label={stateLabel} />
              <span className="truncate">{stateLabel}</span>
            </span>
          )}
          {(more.length > 0 || editItems.length > 0) ? (
            <span onClick={stop}>
              <Menu
                label={`More actions for ${key}`}
                align="end"
                trigger={<IconButton icon="more-horizontal" label="More actions" variant="ghost" size="sm" data-debug-id={`task-card-more-${id}`} />}
              >
                {editItems.map((it) => (
                  <Menu.Item key={it.field} data-debug-id={`task-card-edit-${it.field}-${id}`} onClick={() => onEdit(id, it.field)}>
                    {it.label}
                  </Menu.Item>
                ))}
                {more.map((action) => (
                  <Menu.Item key={action} danger={action === 'cancel'} data-debug-id={`task-menu-${action}-${id}`} onClick={() => void run(action)}>
                    {TASK_ACTION_LABELS[action]}
                  </Menu.Item>
                ))}
              </Menu>
            </span>
          ) : (
            <span className="w-7" aria-hidden="true" />
          )}
        </span>
      </div>

      {hasExtras && (
        <div className="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1.5 pb-0.5 pl-[60px] text-caption">
          {reqLine && (
            <button
              type="button"
              data-debug-id={`task-card-requirements-line-${id}`}
              onClick={(e) => {
                stop(e);
                onOpen(id, 'requirement_changes');
              }}
              className="inline-flex flex-wrap items-center gap-1.5 rounded-sm text-left text-caption text-info hover:underline focus-visible:outline-none focus-visible:shadow-focus"
            >
              <Icon name="clock" size={12} />
              <span>Requirements changed{reqLine.changedAtMs !== null ? ` ${formatAgo(reqLine.changedAtMs, now)}` : ''}</span>
              <Badge tone="neutral">Rev {reqLine.revision}</Badge>
              {reqLine.pendingReaders.length > 0 && (
                <span>{reqLine.pendingReaders.map((r) => names.instance(r) || 'the worker').join(', ')} reads it next</span>
              )}
            </button>
          )}
          {rework && <Badge tone="warning" data-debug-id={`task-card-rework-${id}`}>Rework</Badge>}
          {replacedKey && replacedByTaskId && (
            <button
              type="button"
              data-debug-id={`task-card-replaced-by-${id}`}
              onClick={(e) => {
                stop(e);
                onOpen(replacedByTaskId);
              }}
              className="rounded-sm text-caption text-accent hover:underline focus-visible:outline-none focus-visible:shadow-focus"
            >
              Replaced by {replacedKey}
            </button>
          )}
          {primary.length > 0 && (
            <span className="flex flex-wrap items-center gap-2" onClick={stop}>
              {primary.map((action) => (
                <Button
                  key={action}
                  size="sm"
                  variant={action === 'approve' || action === 'publish' ? 'primary' : 'secondary'}
                  disabled={actions.busy || (action === 'approve' && rework)}
                  data-debug-id={`task-action-${action}-${id}`}
                  onClick={() => void run(action)}
                >
                  {TASK_ACTION_LABELS[action]}
                </Button>
              ))}
            </span>
          )}
        </div>
      )}
      <span onClick={stop}>
        <HoldReasonDialog ticketKey={key} open={holdOpen} busy={actions.busy} onHold={actions.hold} onClose={() => setHoldOpen(false)} />
      </span>
    </article>
  );
});

export default BoardTicketCard;
