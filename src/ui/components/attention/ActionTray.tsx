import { useMemo, useSyncExternalStore } from 'react';
import { Button, Icon } from '@ui';
import type { AttentionItem } from '../../api/endpoints/attention';
import { attentionScheduler, type ActionScheduler } from '../../services/attention/actionScheduler';
import { hideKey } from './attentionModel';
import { AttentionList } from './AttentionList';
import { useAttentionPages } from './useAttentionPages';

/** A question card, standalone or linked to a ticket block, for this exact chat message. */
function isCardForMessage(item: AttentionItem, conversationId: string | undefined, messageId: string): boolean {
  if (item.kind !== 'message' && item.kind !== 'task') return false;
  return Boolean(conversationId) && item.action_refs.conversation_id === conversationId && item.action_refs.message_id === messageId;
}

/** Chain scope is resolved by the Hub, before it orders or pages the rows. */
export function useActionTrayItems(scope: { chainId: string; agentInstanceId: string; conversationId?: string; liveQuestionId?: string },
  { skip = false, scheduler = attentionScheduler }: { skip?: boolean; scheduler?: ActionScheduler } = {}) {
  const chainId = scope.chainId || undefined;
  const instanceId = chainId ? undefined : scope.agentInstanceId || undefined;
  const active = !skip && Boolean(chainId || instanceId);
  const pages = useAttentionPages({ chainId, instanceId }, active);
  const { hidden } = useSyncExternalStore(scheduler.subscribe, scheduler.getSnapshot, scheduler.getSnapshot);
  const { conversationId, liveQuestionId } = scope;
  const items = useMemo(() => active ? pages.items.filter((item) =>
    !item.snoozed && !hidden.has(hideKey(item)) &&
    !(liveQuestionId && isCardForMessage(item, conversationId, liveQuestionId))
  ) : [], [active, pages.items, hidden, conversationId, liveQuestionId]);
  const liveRows = pages.items.filter((item) => !item.snoozed).length;
  return { items, next: active && liveRows < (pages.counts?.total ?? 0) ? pages.next : undefined, paging: pages.paging || pages.pending, pageError: pages.failed };
}

export function ActionTray({ id, items, mobile, onCollapse, next, paging, pageError, scheduler = attentionScheduler, nowMs }: {
  id?: string;
  items: AttentionItem[];
  mobile: boolean;
  onCollapse: () => void;
  next?: () => void;
  paging?: boolean;
  pageError?: boolean;
  scheduler?: ActionScheduler;
  nowMs?: number;
}) {
  if (!items.length && !next) return null;
  return (
    <section id={id} aria-label="Waiting on you" data-debug-id="action-tray"
      className={`ui-frost-card flex min-w-0 flex-col rounded-[var(--radius-lg)] border border-subtle ${mobile ? 'max-h-[60svh] p-2.5' : 'max-h-[min(64vh,620px)] p-4'}`}>
      <header className="mb-2 flex shrink-0 items-center gap-2">
        <span aria-hidden="true" className="h-2 w-2 shrink-0 rounded-full bg-warning" />
        <h2 className="min-w-0 flex-1 text-sm font-semibold text-primary">{needYouLabel(items.length)}</h2>
        <Button data-debug-id="action-tray-collapse" onClick={onCollapse}><Icon name="chevron-down" size={14} />Collapse</Button>
      </header>
      <div className="min-h-0 overflow-y-auto overscroll-contain">
        <AttentionList items={items} scheduler={scheduler} now={nowMs ?? Date.now()}
          next={next} paging={paging} pageError={pageError} />
      </div>
    </section>
  );
}

function needYouLabel(count: number): string { return `${count} need you`; }

export function NeedYouPill({ count, controls, onClick }: { count: number; controls: string; onClick: () => void }) {
  return (
    <button type="button" data-debug-id="action-tray-need-you-pill" aria-expanded={false} aria-controls={controls} onClick={onClick}
      className="inline-flex min-h-9 max-w-full items-center gap-1.5 rounded-full border border-warning-soft bg-surface-raised px-3 text-[13px] font-semibold text-warning shadow-panel hover:bg-warning-soft">
      <span aria-hidden="true" className="h-2 w-2 shrink-0 rounded-full bg-warning" />
      <span className="shrink-0 tabular-nums">{needYouLabel(count)}</span>
    </button>
  );
}
