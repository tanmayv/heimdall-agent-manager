import { useCallback, useMemo, useSyncExternalStore } from 'react';
import { useDispatch } from 'react-redux';
import { Button, Icon } from '@ui';
import { heimdallApi } from '../../api/heimdallApi';
import type { AttentionItem, AttentionTaskItem } from '../../api/endpoints/attention';
import { attentionScheduler, type ActionScheduler } from '../../services/attention/actionScheduler';
import { acceptCard, rejectCard } from '../../services/attention/attentionActions';
import { hideKey } from './attentionModel';
import { TRAY_MODE_COPY, needYouLabel, type TrayModeKind, type TrayScope } from './actionTrayModel';
import { AttentionList } from './AttentionList';
import { useAttentionPages } from './useAttentionPages';

/** Chain scope is resolved by the Hub, before it orders or pages the rows. */
export function useActionTrayItems(scope: TrayScope, { skip = false, scheduler = attentionScheduler }: { skip?: boolean; scheduler?: ActionScheduler } = {}) {
  const chainId = scope.chainId || undefined;
  const instanceId = chainId ? undefined : scope.agentInstanceId || undefined;
  const active = !skip && Boolean(chainId || instanceId);
  const pages = useAttentionPages({ chainId, instanceId }, active);
  const { hidden } = useSyncExternalStore(scheduler.subscribe, scheduler.getSnapshot, scheduler.getSnapshot);
  const items = useMemo(() => active ? pages.items.filter((item) => !item.snoozed && !hidden.has(hideKey(item))) : [], [active, pages.items, hidden]);
  const liveRows = pages.items.filter((item) => !item.snoozed).length;
  return { items, next: active && liveRows < (pages.counts?.total ?? 0) ? pages.next : undefined, paging: pages.paging || pages.pending, pageError: pages.failed };
}

/** The tray's borrowed composer pins its answer to the exact block on the card. */
export function useSendTrayMode(scheduler: ActionScheduler = attentionScheduler) {
  const dispatch = useDispatch<any>();
  return useCallback(async (item: AttentionTaskItem, kind: TrayModeKind, text: string): Promise<string> => {
    if (kind === 'answer') await acceptCard(item.card_id, false, { note: text, expected_block: item.action_refs.block_id });
    else await rejectCard(item.card_id, false, { summary: text });
    scheduler.settle(hideKey(item));
    dispatch(heimdallApi.util.invalidateTags([
      { type: 'Cards', id: 'LIST' }, { type: 'Task', id: 'LIST' }, { type: 'Chain', id: 'LIST' },
    ]));
    return TRAY_MODE_COPY[kind].sent;
  }, [scheduler, dispatch]);
}

export function ActionTray({ items, mobile, onShowComposer, onStartMode, next, paging, pageError, scheduler = attentionScheduler, nowMs }: {
  items: AttentionItem[];
  mobile: boolean;
  onShowComposer: () => void;
  onStartMode: (kind: TrayModeKind, item: AttentionTaskItem) => void;
  next?: () => void;
  paging?: boolean;
  pageError?: boolean;
  scheduler?: ActionScheduler;
  nowMs?: number;
}) {
  if (!items.length && !next) return null;
  return (
    <section aria-label="Waiting on you" data-debug-id="action-tray"
      className={`ui-frost-card flex min-w-0 flex-col rounded-[var(--radius-lg)] border border-subtle ${mobile ? 'max-h-[60svh] p-2.5' : 'max-h-[min(64vh,620px)] p-4'}`}>
      <header className="mb-2 flex shrink-0 items-center gap-2">
        <span aria-hidden="true" className="h-2 w-2 shrink-0 rounded-full bg-warning" />
        <h2 className="min-w-0 flex-1 text-sm font-semibold text-primary">{needYouLabel(items.length)}</h2>
        <Button data-debug-id="action-tray-show-composer" onClick={onShowComposer}><Icon name="pencil" size={14} />Composer</Button>
      </header>
      <div className="min-h-0 overflow-y-auto overscroll-contain">
        <AttentionList items={items} scheduler={scheduler} now={nowMs ?? Date.now()} onStartMode={onStartMode}
          next={next} paging={paging} pageError={pageError} />
      </div>
    </section>
  );
}

export function NeedYouPill({ count, onClick }: { count: number; onClick: () => void }) {
  return (
    <button type="button" data-debug-id="action-tray-need-you-pill" onClick={onClick}
      className="inline-flex min-h-9 max-w-full items-center gap-1.5 rounded-full border border-warning-soft bg-surface-raised px-3 text-[13px] font-semibold text-warning shadow-panel hover:bg-warning-soft">
      <span aria-hidden="true" className="h-2 w-2 shrink-0 rounded-full bg-warning" />
      <span className="shrink-0 tabular-nums">{needYouLabel(count)}</span>
    </button>
  );
}
