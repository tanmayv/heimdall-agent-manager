import type { ReactNode } from 'react';
import { Button, Icon } from '@ui';
import type { ChatMessage } from './types';
import { sendNowErrorText, type TrayView, type UnreadTrayState } from './acpDelivery';

/**
 * Delivery actions under the user's own bubbles in the transcript (docs/acp-send-now.md).
 * Every message lands in the transcript the moment it is sent; until the agent has it,
 * a short line under the newest waiting bubble says what happens next and carries the one
 * action for the group: Send now, Sending…, Retry, or (PTY) Interrupt.
 */

const QUIET_ACTION = 'shrink-0 !px-1.5 !py-0.5 text-[11px] max-sm:-my-2 max-sm:min-h-11';
/**
 * Every message here is already saved at the Hub. When Send now or the agent notice fails,
 * only the notification is missing, so the label says so in a warning tone instead of a
 * red "Not sent" that would read as a lost message.
 */
const NOT_NOTIFIED_LABEL = 'Saved – agent not notified';
const NOT_NOTIFIED_HINT = 'Saved, but the agent was not notified yet';
const INTERRUPT_HINT = "Interrupt the agent's current turn so it reads now";

const count = (n: number) => `${n} ${n === 1 ? 'message' : 'messages'}`;

/** A small label under a user bubble, right-aligned with it, with at most one quiet action. */
function DeliveryLine({ children, action, tone = 'faint', title, debugId, announcement, sectionDebugId, state }: {
  children: ReactNode; action?: ReactNode; tone?: 'faint' | 'warning'; title?: string; debugId: string;
  announcement: string; sectionDebugId: string; state?: string;
}) {
  return (
    <div data-debug-id={sectionDebugId} data-unread-state={state} className="flex min-h-7 items-center justify-end gap-1 pr-1">
      <span data-debug-id="conversation-queued-status" role="status" aria-live="polite" className="sr-only">{announcement}</span>
      <span data-debug-id={debugId} data-label-tone={tone} title={title}
        className={`inline-flex min-w-0 items-center gap-1 truncate text-[11px] font-medium leading-4 ${tone === 'warning' ? 'text-warning' : 'text-faint'}`}>
        {children}
      </span>
      {action}
    </div>
  );
}

/** Which bubbles carry the queued group's line: the newest of the batch and of the waiting rows. */
export function queuedAnchors(view: TrayView<ChatMessage>): { batch: string; waiting: string } {
  return {
    batch: view.batch[view.batch.length - 1]?.key ?? '',
    waiting: view.waiting[view.waiting.length - 1]?.key ?? '',
  };
}

/**
 * ACP: the line under the newest turn-held bubble. `group` says which group this bubble
 * ends: the in-flight or failed batch, or the rows waiting for this turn to end.
 */
export function QueuedSendNow({ view, group, tooltip, localError, onSendNow, onRetry }: {
  view: TrayView<ChatMessage>;
  group: 'batch' | 'waiting';
  tooltip: string;
  /** A Send now request the Hub refused outright (stale epoch, not ACP, network). */
  localError: string;
  onSendNow: (messageIds: string[]) => void;
  onRetry: () => void;
}) {
  const { batch, waiting, batchPhase, batchError } = view;
  const pending = batchPhase === 'pending';
  const failed = batchPhase === 'failed';
  if (group === 'batch' && pending) {
    return (
      <DeliveryLine sectionDebugId="conversation-queued" debugId="conversation-queued-title" announcement={`Sending ${count(batch.length)} now.`} action={
        <Button size="sm" variant="ghost" data-debug-id="conversation-queued-send-now" loading
          aria-label={`Sending ${count(batch.length)} now`} className={`${QUIET_ACTION} text-muted`}>
          Sending…
        </Button>
      }>After this turn</DeliveryLine>
    );
  }
  if (group === 'batch' && failed) {
    return (
      <DeliveryLine sectionDebugId="conversation-queued" debugId="conversation-queued-title" tone="warning"
        title={`${NOT_NOTIFIED_HINT}. ${sendNowErrorText(batchError)}`}
        announcement={`${sendNowErrorText(batchError)} ${count(batch.length)} saved, the agent was not notified.`} action={
          <Button size="sm" variant="ghost" data-debug-id="conversation-queued-retry"
            aria-label={`Retry sending ${count(batch.length)} now`} title={tooltip}
            className={`${QUIET_ACTION} text-warning`} leading={<Icon name="refresh" size={12} />} onClick={onRetry}>
            Retry
          </Button>
        }><Icon name="alert" size={12} className="shrink-0" />{NOT_NOTIFIED_LABEL}</DeliveryLine>
    );
  }
  if (group !== 'waiting' || !waiting.length) return null;
  const later = (pending || failed) && batch.length > 0;
  const sendLabel = `Send ${waiting.length === 1 ? 'the waiting message' : `all ${waiting.length} waiting messages`} now`;
  const announcement = localError ? `${localError} ${count(waiting.length)} saved, the agent was not notified.`
    : `${count(waiting.length)} will be sent after this turn.`;
  return (
    <DeliveryLine sectionDebugId={later ? 'conversation-queued-later' : 'conversation-queued'} debugId={later ? 'conversation-queued-later-title' : 'conversation-queued-title'}
      tone={localError ? 'warning' : 'faint'} title={localError ? `${NOT_NOTIFIED_HINT}. ${localError}` : tooltip} announcement={announcement} action={
        <Button size="sm" variant="ghost" data-debug-id="conversation-queued-send-now"
          aria-label={sendLabel} title={tooltip} className={`${QUIET_ACTION} text-accent`}
          onClick={() => onSendNow(waiting.map((m) => m.messageId))}>
          Send now
        </Button>
      }>
      {localError ? <><Icon name="alert" size={12} className="shrink-0" />{NOT_NOTIFIED_LABEL}</> : later ? 'Arrived later · after this turn' : 'After this turn'}
    </DeliveryLine>
  );
}

/**
 * Send now for a runtime without members (GET send-now `send_now: "notice"`, PTY), under
 * the newest unread bubble. The agent reads its own conversation, so this one action asks
 * it to read now (the current turn stops first). `state` (unreadTrayState): `waiting`
 * while an unread message is after the last typed notice; `notified` once the notice
 * covered all of them (offered as Interrupt); `pending` keeps "N not read yet" (an older
 * hub, or an agent that is not running).
 */
export function UnreadSendNow({ unread, state, phase, error, tooltip, localError, onSendNow, onRetry }: {
  unread: number;
  state: UnreadTrayState;
  phase: 'idle' | 'pending' | 'failed';
  error: string;
  tooltip: string;
  localError: string;
  onSendNow: () => void;
  onRetry: () => void;
}) {
  if (!unread) return null;
  const allNotified = state === 'notified';
  const label = allNotified ? 'Agent notified, not read yet'
    : state === 'waiting' ? 'Waiting for the current turn' : `${count(unread)} not read yet`;
  const spoken = allNotified ? `Agent notified, ${count(unread)} not read yet`
    : state === 'waiting' ? `${count(unread)} waiting for the current turn` : label;
  let action: ReactNode;
  let announcement = `${spoken}.`;
  if (phase === 'pending') {
    announcement = `Asking the agent to read ${count(unread)} now.`;
    action = (
      <Button size="sm" variant="ghost" data-debug-id="conversation-queued-send-now" loading
        aria-label={announcement} className={`${QUIET_ACTION} text-muted`}>
        Sending…
      </Button>
    );
  } else if (phase === 'failed') {
    announcement = `${sendNowErrorText(error)} ${spoken}.`;
    action = (
      <Button size="sm" variant="ghost" data-debug-id="conversation-queued-retry"
        aria-label={`Retry asking the agent to read ${count(unread)} now`} title={tooltip}
        className={`${QUIET_ACTION} text-warning`} leading={<Icon name="refresh" size={12} />} onClick={onRetry}>
        Retry
      </Button>
    );
  } else if (allNotified && !localError) {
    action = (
      <Button size="sm" variant="ghost" data-debug-id="conversation-queued-interrupt"
        aria-label={INTERRUPT_HINT} title={INTERRUPT_HINT} className={`${QUIET_ACTION} text-accent`} onClick={onSendNow}>
        Interrupt
      </Button>
    );
  } else {
    if (localError) announcement = `${localError} ${spoken}.`;
    action = (
      <Button size="sm" variant="ghost" data-debug-id="conversation-queued-send-now"
        aria-label={`Have the agent read ${unread === 1 ? 'the unread message' : `all ${unread} unread messages`} now`}
        title={tooltip} className={`${QUIET_ACTION} text-accent`} onClick={onSendNow}>
        Send now
      </Button>
    );
  }
  const failed = phase === 'failed' || (phase === 'idle' && Boolean(localError));
  return (
    <DeliveryLine sectionDebugId="conversation-unread" state={state} debugId="conversation-queued-title" tone={failed ? 'warning' : 'faint'}
      title={phase === 'failed' ? `${NOT_NOTIFIED_HINT}. ${sendNowErrorText(error)}` : localError ? `${NOT_NOTIFIED_HINT}. ${localError}` : spoken}
      announcement={announcement} action={action}>
      {failed ? <><Icon name="alert" size={12} className="shrink-0" />{NOT_NOTIFIED_LABEL}</> : label}
    </DeliveryLine>
  );
}
