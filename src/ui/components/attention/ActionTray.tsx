import { useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { Button, Icon } from '@ui';
import type { AttentionItem } from '../../api/endpoints/attention';
import { hiddenCards as appHiddenCards, type HiddenCards } from '../../services/attention/hiddenCards';
import { clampIndex, hideKey } from './attentionModel';
import { CompactAttentionCard, QuickReplies, useCardController } from './CompactAttentionCard';
import { cardKey, groupCards } from './compactCardModel';
import { useAttentionPages } from './useAttentionPages';

/** A question card, standalone or linked to a ticket block, for this exact chat message. */
function isCardForMessage(item: AttentionItem, conversationId: string | undefined, messageId: string): boolean {
  if (item.kind !== 'message' && item.kind !== 'task') return false;
  return Boolean(conversationId) && item.action_refs.conversation_id === conversationId && item.action_refs.message_id === messageId;
}

/** Chain scope is resolved by the Hub, before it orders or pages the rows. */
export function useActionTrayItems(scope: { chainId: string; agentInstanceId: string; conversationId?: string; liveQuestionId?: string },
  { skip = false, hiddenCards = appHiddenCards }: { skip?: boolean; hiddenCards?: HiddenCards } = {}) {
  const chainId = scope.chainId || undefined;
  const instanceId = chainId ? undefined : scope.agentInstanceId || undefined;
  const active = !skip && Boolean(chainId || instanceId);
  const pages = useAttentionPages({ chainId, instanceId }, active);
  const { hidden } = useSyncExternalStore(hiddenCards.subscribe, hiddenCards.getSnapshot, hiddenCards.getSnapshot);
  const { conversationId, liveQuestionId } = scope;
  const items = useMemo(() => active ? pages.items.filter((item) =>
    !item.snoozed && !hidden.has(hideKey(item)) &&
    !(liveQuestionId && isCardForMessage(item, conversationId, liveQuestionId))
  ) : [], [active, pages.items, hidden, conversationId, liveQuestionId]);
  const liveRows = pages.items.filter((item) => !item.snoozed).length;
  return { items, next: active && liveRows < (pages.counts?.total ?? 0) ? pages.next : undefined, paging: pages.paging || pages.pending, pageError: pages.failed };
}

/**
 * The chat pane's tray: one card per page (swipe, or the pager), beside the
 * composer. The same card and actions as the deck, drawn as a row.
 */
export function ActionTray({ id, items, mobile, onCollapse, next, paging, pageError, hiddenCards = appHiddenCards }: {
  id?: string;
  items: AttentionItem[];
  mobile: boolean;
  onCollapse: () => void;
  next?: () => void;
  paging?: boolean;
  pageError?: boolean;
  hiddenCards?: HiddenCards;
}) {
  const cards = useMemo(() => groupCards(items), [items]);
  const [page, setPage] = useState(0);
  const [notice, setNotice] = useState('');
  const safePage = clampIndex(page, cards.length);
  const scroller = useRef<HTMLDivElement>(null);
  const swiped = useRef(false);
  useEffect(() => {
    if (!notice) return;
    const timer = setTimeout(() => setNotice(''), 3500);
    return () => clearTimeout(timer);
  }, [notice]);

  // Stay on the card that was showing when the list changes; if it left, its
  // neighbour takes its place.
  const shownKey = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    if (!shownKey.current) return;
    const at = cards.findIndex((members) => cardKey(members) === shownKey.current);
    if (at >= 0 && at !== safePage) setPage(at);
  }, [cards]); // eslint-disable-line react-hooks/exhaustive-deps
  useLayoutEffect(() => { shownKey.current = cards[safePage] ? cardKey(cards[safePage]) : undefined; });

  // Keep the scroll position on the current page (pager, removed cards).
  useLayoutEffect(() => {
    const el = scroller.current;
    // A swipe is already on its way; the browser snaps it.
    if (swiped.current) { swiped.current = false; return; }
    if (!el || !el.clientWidth) return;
    const target = safePage * el.clientWidth;
    if (Math.abs(el.scrollLeft - target) > 2) el.scrollTo({ left: target });
  }, [safePage, cards.length]);

  useEffect(() => { if (next && !paging && !pageError && safePage >= cards.length - 2) next(); }, [next, paging, pageError, safePage, cards.length]); // eslint-disable-line react-hooks/exhaustive-deps

  if (!items.length && !next) return null;
  const onScroll = () => {
    const el = scroller.current;
    if (!el || !el.clientWidth) return;
    const at = clampIndex(Math.round(el.scrollLeft / el.clientWidth), cards.length);
    if (at !== safePage) { swiped.current = true; setPage(at); }
  };
  const go = (delta: number) => setPage(clampIndex(safePage + delta, cards.length));
  return (
    <section id={id} aria-label="Waiting on you" data-debug-id="action-tray"
      className={`ui-frost-card flex min-w-0 flex-col rounded-[var(--radius-lg)] border border-subtle ${mobile ? 'max-h-[60svh] p-2.5' : 'max-h-[min(64vh,620px)] p-4'}`}>
      <header className="mb-2 flex shrink-0 items-center gap-2">
        <span aria-hidden="true" className="h-2 w-2 shrink-0 rounded-full bg-warning" />
        <h2 className="min-w-0 truncate text-sm font-semibold text-primary">{needYouLabel(items.length)}</h2>
        {cards.length > 1 ? (
          <div data-debug-id="action-tray-pager" className="flex shrink-0 items-center text-[13px] tabular-nums text-muted">
            <button type="button" aria-label="Previous card" data-debug-id="action-tray-prev" disabled={safePage === 0} onClick={() => go(-1)} className="grid h-10 w-10 place-items-center rounded-full hover:text-primary disabled:opacity-30">
              <Icon name="chevron-left" size={18} />
            </button>
            <span data-debug-id="action-tray-page">{safePage + 1} / {cards.length}{next ? '+' : ''}</span>
            <button type="button" aria-label="Next card" data-debug-id="action-tray-next" disabled={safePage >= cards.length - 1} onClick={() => go(1)} className="grid h-10 w-10 place-items-center rounded-full hover:text-primary disabled:opacity-30">
              <Icon name="chevron-right" size={18} />
            </button>
          </div>
        ) : null}
        <Button className="ml-auto" data-debug-id="action-tray-collapse" onClick={onCollapse}><Icon name="chevron-down" size={14} />Collapse</Button>
      </header>
      {/* The card an action brings up sits under the same finger: a double tap stops here. */}
      <div ref={scroller} onScroll={onScroll} onClickCapture={(e) => { if (hiddenCards.guarded()) { e.preventDefault(); e.stopPropagation(); } }} data-debug-id="action-tray-cards"
        className="flex min-h-0 flex-1 snap-x snap-mandatory overflow-x-auto overscroll-x-contain [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
        {cards.map((members, i) => (
          <TrayCard key={cardKey(members)} members={members} active={i === safePage} mobile={mobile} hiddenCards={hiddenCards} onNotice={setNotice} onAdvance={() => go(1)} />
        ))}
      </div>
      {notice ? <p role="status" data-debug-id="action-tray-notice" className="pt-1 text-center text-xs text-success">{notice}</p> : null}
      {pageError ? <div className="flex items-center justify-center gap-2 pt-1">
        <p role="alert" className="text-sm text-danger">Could not load the next page.</p>
        <Button size="sm" data-debug-id="action-tray-load-more" disabled={paging} onClick={next}>Try again</Button>
      </div> : null}
    </section>
  );
}

function TrayCard({ members, active, mobile, hiddenCards, onNotice, onAdvance }: {
  members: AttentionItem[];
  active: boolean;
  mobile: boolean;
  hiddenCards: HiddenCards;
  onNotice: (text: string) => void;
  onAdvance: () => void;
}) {
  const card = useCardController({ members, hiddenCards, active, onNotice, onAdvance });
  const page = useRef<HTMLDivElement>(null);
  // Pages off screen take no focus or clicks.
  useLayoutEffect(() => { page.current?.toggleAttribute('inert', !active); });
  return (
    <div ref={page} data-debug-id={`${card.debug}-page`} className="flex w-full shrink-0 snap-start snap-always flex-col px-0.5">
      <div className={`flex min-h-0 flex-1 flex-col gap-3 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised ${mobile ? 'p-3.5' : 'p-5'}`}>
        <CompactAttentionCard card={card} className="flex-1" nativeSwipe />
        <QuickReplies card={card} />
        <div role="group" aria-label="Card actions" className="flex shrink-0 flex-wrap items-center gap-2">
          {card.actions.filter((action) => action.primary && !action.keyOnly).map((action, i) => (
            <Button key={action.id} variant={i === 0 && action.id !== 'assign' ? 'primary' : 'secondary'} disabled={action.disabled} data-debug-id={`${card.debug}-${action.id}`} onClick={action.run}>{action.label}{action.recommended ? ' · Recommended' : ''}</Button>
          ))}
        </div>
      </div>
    </div>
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
