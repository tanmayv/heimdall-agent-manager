import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { createPortal } from 'react-dom';
import { useDispatch } from 'react-redux';
import { Icon } from '@ui';
import { ATTENTION_RANGES, EMPTY_ATTENTION_COUNTS, attentionApi, type AttentionCounts, type AttentionItem, type AttentionRange } from '../../api/endpoints/attention';
import { hiddenCards as appHiddenCards, type HiddenCards } from '../../services/attention/hiddenCards';
import { ATTENTION_RANGE_LABELS } from '../../services/attention/attentionPrefs';
import { useAttentionError } from './AttentionErrorToast';
import { useDialogA11y } from '../ui/composites/useDialogA11y';
import { CompactAttentionCard, QuickReplies, useCardController } from './CompactAttentionCard';
import { DECK_TABS, clampIndex, defaultTab, hideKey, mergePagedItems, nextLiveTab, stepIndex, swipeAxis, swipeDelta, tabCounts, tabNeedsUser, tabOf, type DeckTab } from './attentionModel';
import { cardKey, groupCards } from './compactCardModel';
import { useAttentionPages } from './useAttentionPages';

/** The deck sheet slides up from the bottom on open and back down on close. */
export const SHEET_MS = 220;

function prefersReducedMotion(): boolean {
  try {
    return typeof window !== 'undefined' && !!window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
  } catch {
    return false;
  }
}

const DECK_CSS = `
@keyframes attention-in-right { from { transform: translateX(40%); opacity: 0 } to { transform: none; opacity: 1 } }
@keyframes attention-in-left { from { transform: translateX(-40%); opacity: 0 } to { transform: none; opacity: 1 } }
@keyframes attention-sheet-in { from { transform: translateY(calc(100% + var(--ui-bottom-chrome, 32px))) } to { transform: none } }
@keyframes attention-sheet-out { from { transform: none } to { transform: translateY(calc(100% + var(--ui-bottom-chrome, 32px))) } }
@keyframes attention-fade-in { from { opacity: 0 } to { opacity: 1 } }
@keyframes attention-fade-out { from { opacity: 1 } to { opacity: 0 } }
[data-attention-sheet='open'] { animation: attention-sheet-in ${SHEET_MS}ms cubic-bezier(0.2, 0.8, 0.2, 1) }
[data-attention-sheet='closing'] { animation: attention-sheet-out ${SHEET_MS}ms ease-in forwards }
[data-attention-backdrop='open'] { animation: attention-fade-in ${SHEET_MS}ms ease-out }
[data-attention-backdrop='closing'] { animation: attention-fade-out ${SHEET_MS}ms ease-in forwards; pointer-events: none }
[data-attention-top] { display: grid; grid-template-columns: minmax(0, 1fr) auto auto; grid-template-areas: 'title title actions' 'tabs range range'; align-items: center; column-gap: 0.5rem; row-gap: 0.75rem }
[data-attention-top] [data-attention-title] { grid-area: title; align-self: start }
[data-attention-top] [data-attention-actions] { grid-area: actions; align-self: start; justify-self: end }
[data-attention-top] [data-attention-tabs] { grid-area: tabs; overflow-x: auto; scrollbar-width: none }
[data-attention-top] [data-attention-tabs]::-webkit-scrollbar { display: none }
[data-attention-top] [data-attention-range] { grid-area: range; justify-self: end }
/* Compact: phones, foldables and short windows. One band: title, range and
   close on the first row, the tabs (scrolling sideways if needed) on the second;
   the subtitle goes and the rest of the chrome tightens so the card gets the room. */
@media (max-width: 639px), (max-height: 760px) {
  [data-attention-sheet] [data-attention-top] { grid-template-areas: 'title range actions' 'tabs tabs tabs'; row-gap: 0.5rem; padding-top: 0.625rem; padding-bottom: 0.5rem }
  [data-attention-top] [data-attention-title], [data-attention-top] [data-attention-actions] { align-self: center }
  [data-attention-top] [data-attention-title] h2 { font-size: 16px }
  [data-attention-top] [data-attention-title] p { display: none }
  [data-attention-sheet] [data-attention-card] { padding: 0.75rem }
  [data-attention-sheet] [data-attention-options] { padding-top: 0.5rem }
  [data-attention-sheet] [data-attention-counter] { padding-top: 0.25rem; padding-bottom: 0.25rem }
  [data-attention-sheet] [data-attention-dock] { margin-bottom: 0.5rem; padding-top: 0.25rem; padding-bottom: 0.25rem }
}
@media (prefers-reduced-motion: reduce) { [data-attention-slide], [data-attention-sheet], [data-attention-backdrop] { animation: none !important } }
`;

function isTyping(target: EventTarget | null): boolean {
  const el = target as HTMLElement | null;
  return !!el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' || el.tagName === 'SELECT' || el.isContentEditable);
}

/** A text field can go away mid-word (its question was answered elsewhere); the rest of the word must not act. */
const TYPING_GUARD_MS = 1000;

function isText(target: EventTarget | null): boolean {
  const el = target as HTMLElement | null;
  return !!el && (el.tagName === 'TEXTAREA' || el.isContentEditable);
}

/**
 * What needs the user across every chain, one card at a time, actionable in
 * place. Swipe, drag, arrow keys and the pager only move between cards.
 *
 * Every action is sent at once and hides its card; a refused one brings the card
 * back with the error. Each tab reads its own light pages; only the shown card
 * loads details.
 */
export function AttentionDeck({ open, onClose, range, onRangeChange, hiddenCards = appHiddenCards, focusTask = null }: {
  open: boolean;
  /** Open on this ticket's card (from the chain panel); nonce changes per request. */
  focusTask?: { chainId: string; taskId: string; nonce: number } | null;
  onClose: () => void;
  range: AttentionRange;
  onRangeChange: (range: AttentionRange) => void;
  /** Injectable for tests. */
  hiddenCards?: HiddenCards;
}) {
  const dispatch = useDispatch<any>();
  // Stay mounted through the slide-down after open turns false (skipped under
  // reduced motion); input is ignored while closing.
  const [present, setPresent] = useState(open);
  useEffect(() => {
    if (open) { setPresent(true); return; }
    if (!present) return;
    if (prefersReducedMotion()) { setPresent(false); return; }
    const timer = setTimeout(() => setPresent(false), SHEET_MS);
    return () => clearTimeout(timer);
  }, [open]); // eslint-disable-line react-hooks/exhaustive-deps
  const phase: 'open' | 'closing' = open ? 'open' : 'closing';
  const panelRef = useRef<HTMLElement | null>(null);
  useDialogA11y(open, onClose, panelRef);
  // inert while sliding down: no clicks or focus on a closing deck (set on the
  // node directly; React 18 has no boolean inert prop).
  useLayoutEffect(() => { panelRef.current?.toggleAttribute('inert', !open); });

  const [tab, setTab] = useState<DeckTab>('message');
  const [index, setIndex] = useState(0);
  const [slide, setSlide] = useState<'left' | 'right' | null>(null);
  const [notice, setNotice] = useState('');
  const [dragX, setDragX] = useState(0);
  const [dockEl, setDockEl] = useState<HTMLElement | null>(null);
  const drag = useRef<{ x: number; y: number; id: number; t: number; dx: number; axis: 'pending' | 'x' | 'y' } | null>(null);

  const page = useAttentionPages({ kind: tab, since: range }, open);
  // Action cards share the Messages tab; the hub pages them as their own kind.
  const approvals = useAttentionPages({ kind: 'approval', since: range }, open && tab === 'message');
  const sources = tab === 'message' ? [page, approvals] : [page];
  const ready = sources.every((s) => s.loaded);
  const pending = sources.some((s) => s.pending);
  const failed = sources.some((s) => s.error);
  const retry = () => { for (const s of sources) if (s.error) void s.retry(); };

  // Every opening revalidates in the background: last time's cards stay on
  // screen while the refetch runs, then the response replaces them.
  const openedAt = useRef(0);
  if (!open) openedAt.current = 0;
  else if (openedAt.current === 0) openedAt.current = Date.now();
  const fresh = open && ready && !pending && !failed && sources.every((s) => s.fulfilledAt >= openedAt.current);

  // Counts cover every kind, so the newest page read serves all tabs and the bar.
  const lastCounts = useRef<{ range: AttentionRange; counts: AttentionCounts; at: number } | null>(null);
  if (page.counts) lastCounts.current = { range, counts: page.counts, at: page.countsAt };
  const known = lastCounts.current?.range === range ? lastCounts.current.counts : undefined;
  const counts = known ?? EMPTY_ATTENTION_COUNTS;
  useEffect(() => {
    const { counts: read, version } = page;
    if (!read || page.pending || page.error) return;
    dispatch((send: any, getState: any) => {
      const bar = attentionApi.endpoints.getAttentionSummary.select({ since: range })(getState()).data;
      if (bar?.version !== undefined && bar.epoch === version?.epoch && bar.version > (version?.version ?? 0)) return;
      send(attentionApi.util.upsertQueryData('getAttentionSummary', { since: range }, { since: range, counts: read, ...version }));
    });
  }, [page.counts, page.version?.version, page.pending, page.error, range, dispatch]); // eslint-disable-line react-hooks/exhaustive-deps

  const { hidden } = useSyncExternalStore(hiddenCards.subscribe, hiddenCards.getSnapshot, hiddenCards.getSnapshot);
  const items = useMemo(() => {
    const rows = [...page.items, ...(tab === 'message' ? approvals.items : [])];
    return rows.filter((item) => !item.snoozed && tabOf(item) === tab);
  }, [page.items, approvals.items, tab]);
  const seenKeys = useRef(new Map<string, DeckTab>());
  for (const item of items) seenKeys.current.set(hideKey(item), tab);
  // Loaded cards of this tab; in the other tabs, those acted on since these counts were read.
  const perTab = tabCounts(counts, [
    ...items.filter((item) => hidden.has(hideKey(item))).map(() => tab),
    ...[...hidden].filter(([, at]) => at > (lastCounts.current?.at ?? 0))
      .map(([key]) => seenKeys.current.get(key)).filter((at): at is DeckTab => at !== undefined && at !== tab),
  ]);
  // The paging callbacks change every render; whether they exist does not.
  const pageMore = Boolean(page.next);
  const approvalsMore = Boolean(approvals.next);
  const cards = useMemo(() => {
    const live = (rows: AttentionItem[]) => rows.filter((item) => !item.snoozed && tabOf(item) === tab);
    const rows = tab === 'message' ? mergePagedItems([
      { items: live(page.items), more: pageMore },
      { items: live(approvals.items), more: approvalsMore },
    ]) : live(page.items);
    return groupCards(rows.filter((item) => !hidden.has(hideKey(item))));
  }, [page.items, approvals.items, pageMore, approvalsMore, tab, hidden]);
  // The card an action brings up sits under the same finger: a double tap stops here.
  const stopRepeat = (e: React.SyntheticEvent) => {
    if (!hiddenCards.guarded()) return;
    e.preventDefault();
    e.stopPropagation();
  };
  // When the list itself changes, stay on the card that was showing, without a
  // frame on another one (that would remount it and drop typed text); if it left,
  // its neighbour takes its place. Navigation does not change the list.
  const shown = useRef<{ cards: AttentionItem[][]; key?: string } | null>(null);
  const kept = shown.current?.key && shown.current.cards !== cards ? cards.findIndex((members) => cardKey(members) === shown.current?.key) : -1;
  const safeIndex = kept >= 0 ? kept : clampIndex(index, cards.length);
  const current = cards[safeIndex];
  const more = sources.filter((s) => s.next);
  const paging = sources.some((s) => s.paging);
  const pageFailed = sources.some((s) => s.failed);
  const loadMore = () => { for (const s of more) void s.next?.(); };
  // Keep a card ahead of the user; never page a background tab.
  const nearEnd = open && ready && !pending && !paging && !pageFailed && more.length > 0 && safeIndex >= cards.length - 2;
  useEffect(() => { if (nearEnd) loadMore(); }, [nearEnd, cards.length, items.length]); // eslint-disable-line react-hooks/exhaustive-deps

  // Forget settled cards of this tab once the server stops returning them.
  useEffect(() => {
    if (!fresh || more.length) return;
    const snapshot = hiddenCards.getSnapshot();
    const elsewhere = [...snapshot.hidden.keys(), ...snapshot.failures.keys()].filter((key) => seenKeys.current.get(key) !== tab);
    hiddenCards.prune([...items.map(hideKey), ...elsewhere]);
  }, [fresh, more.length, items, tab, hiddenCards]);

  const selectTab = (next: DeckTab) => {
    setTab(next);
    setIndex(0);
    setDragX(0);
  };
  // The tab strip scrolls sideways when it does not fit; keep the shown tab in view
  // (the deck may open on a tab past the edge, e.g. Automations on a phone).
  useEffect(() => {
    if (!open) return;
    panelRef.current?.querySelector<HTMLElement>(`[data-debug-id="attention-deck-tab-${tab}"]`)?.scrollIntoView?.({ block: 'nearest', inline: 'nearest' });
  }, [open, tab]);

  // Reopening resumes on the same tab and card. Only when that tab is empty does
  // the deck move to the first tab with cards, unless the user picked a tab.
  const picked = useRef(false);
  const settled = useRef(false);
  useEffect(() => {
    if (!open) { picked.current = false; settled.current = false; return; }
    if (!known || picked.current || settled.current) return;
    if (perTab[tab] === 0) {
      const next = defaultTab(perTab);
      if (next !== tab) selectTab(next);
    }
    if (fresh) settled.current = true;
  }, [open, known, fresh]); // eslint-disable-line react-hooks/exhaustive-deps

  // Finishing the last card of a tab moves on to one with cards. Only a tab that
  // RAN OUT moves; clicking an empty tab stays there.
  const prevCount = useRef<{ tab: DeckTab; count: number } | null>(null);
  useEffect(() => {
    const prev = prevCount.current;
    prevCount.current = { tab, count: perTab[tab] };
    if (!open || !prev || prev.tab !== tab || prev.count === 0 || perTab[tab] > 0) return;
    const next = nextLiveTab(tab, perTab);
    if (next) {
      selectTab(next);
      setSlide('right');
    }
  }); // eslint-disable-line react-hooks/exhaustive-deps

  useLayoutEffect(() => {
    shown.current = { cards, key: current ? cardKey(current) : undefined };
    if (kept >= 0 && kept !== index) setIndex(kept);
  });

  // A card clicked in the chain panel: show its tab, then its card once loaded.
  const focusDone = useRef(0);
  useEffect(() => {
    if (!open || !focusTask || focusDone.current === focusTask.nonce) return;
    picked.current = true;
    if (tab !== 'task') { selectTab('task'); return; }
    const at = cards.findIndex((members) => members.some((item) => (item.action_refs as any)?.task_id === focusTask.taskId));
    if (at >= 0) {
      focusDone.current = focusTask.nonce;
      if (at !== safeIndex) setIndex(at);
    } else if (fresh && !more.length) {
      focusDone.current = focusTask.nonce;
    }
  }, [open, focusTask?.nonce, tab, cards, fresh, more.length]); // eslint-disable-line react-hooks/exhaustive-deps

  // A focused control leaves with its card: keep focus inside the deck.
  useEffect(() => {
    if (open && document.activeElement === document.body) panelRef.current?.focus();
  }, [open, current && cardKey(current)]); // eslint-disable-line react-hooks/exhaustive-deps

  const go = useCallback((delta: number) => {
    if (cards.length < 2) return;
    setSlide(delta > 0 ? 'right' : 'left');
    setIndex((i) => stepIndex(clampIndex(i, cards.length), delta, cards.length));
    setDragX(0);
  }, [cards.length]);

  const noticeTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  useEffect(() => () => { if (noticeTimer.current) clearTimeout(noticeTimer.current); }, []);
  const say = (text: string) => {
    setNotice(text);
    if (noticeTimer.current) clearTimeout(noticeTimer.current);
    noticeTimer.current = setTimeout(() => setNotice(''), 3500);
  };

  const error = useAttentionError(hiddenCards, open);

  if ((!open && !present) || typeof document === 'undefined') return null;

  // Swipe / drag moves between cards, never acts. Scrolling the card's content
  // wins: the gesture moves the card only once it is clearly horizontal
  // (swipeAxis). The pointer is captured only after that lock, and a
  // pointercancel (the browser took the gesture) never navigates. A mouse press
  // on the card's text selects it instead of dragging.
  const onPointerDown = (e: React.PointerEvent) => {
    const target = e.target as HTMLElement;
    // Dialogs and menus opened by the card bubble here through React, not the DOM.
    if (!e.currentTarget.contains(target)) return;
    if (target.closest('button, a, textarea, input, select, [data-no-drag], .markdown-table, [data-code-block], .mermaid-block')) return;
    if (e.pointerType === 'mouse' && (e.button !== 0 || target.closest('[data-card-text]'))) return;
    drag.current = { x: e.clientX, y: e.clientY, id: e.pointerId, t: e.timeStamp, dx: 0, axis: 'pending' };
  };
  const onPointerMove = (e: React.PointerEvent) => {
    const g = drag.current;
    if (!g || g.id !== e.pointerId || g.axis === 'y') return;
    const dx = e.clientX - g.x;
    if (g.axis === 'pending') {
      // A long press that started a selection keeps the gesture.
      if (window.getSelection?.()?.isCollapsed === false) { drag.current = null; return; }
      g.axis = swipeAxis(dx, e.clientY - g.y);
      if (g.axis !== 'x') return;
      try { (e.currentTarget as HTMLElement).setPointerCapture?.(e.pointerId); } catch { /* not capturable */ }
    }
    g.dx = dx;
    setDragX(dx);
  };
  const onPointerUp = (e: React.PointerEvent) => {
    const g = drag.current;
    if (!g || g.id !== e.pointerId) return;
    drag.current = null;
    setDragX(0);
    if (e.type === 'pointercancel' || g.axis !== 'x') return;
    const delta = swipeDelta(g.dx, e.timeStamp - g.t);
    if (delta !== 0) go(delta);
  };

  const showOlder = range !== 'all' && counts.older > 0;
  const total = `${cards.length}${more.length ? '+' : ''}`;

  return createPortal(
    <div data-debug-id="attention-deck-backdrop" data-attention-backdrop={phase} className="fixed inset-0 z-modal flex items-end justify-center bg-backdrop" onMouseDown={(e) => { if (open && e.target === e.currentTarget) onClose(); }}>
      <style>{DECK_CSS}</style>
      {/* Desktop: a tall sheet, centered, nearly full height (a 40px gap above,
          the bottom chrome below) with a readable max width. Phones: full screen. */}
      <section
        role="dialog"
        aria-modal="true"
        aria-label="What needs you"
        data-debug-id="attention-deck"
        data-attention-sheet={phase}
        ref={panelRef}
        tabIndex={-1}
        className="relative mb-[var(--ui-bottom-chrome,32px)] flex h-[calc(100%-var(--ui-bottom-chrome,32px)-40px)] w-full max-w-[760px] flex-col overflow-hidden rounded-t-[var(--radius-lg)] border border-subtle bg-surface shadow-panel max-sm:mb-0 max-sm:h-full max-sm:rounded-none"
      >
        {/* Header and filters share one grid so short / narrow screens (foldables,
            phones in landscape) can reflow them into a single compact band; see
            DECK_CSS. Desktop: title | close, then tabs | range. */}
        <header data-attention-top className="px-4 pb-3 pt-4">
          <div data-attention-title className="min-w-0">
            <h2 className="truncate text-[18px] font-semibold text-primary">What needs you</h2>
            <p className="text-[12px] text-muted">Questions from agents and tickets waiting on your review, across all chains.</p>
          </div>
          <div data-attention-actions className="flex items-center gap-2">
            {ready && failed && !pending ? (
              <button type="button" data-debug-id="attention-deck-refresh-error" className="text-[11px] text-danger underline" onClick={retry}>
                Couldn't refresh · Retry
              </button>
            ) : ready && !fresh ? (
              <span data-debug-id="attention-deck-checking" aria-live="polite" className="text-[11px] text-faint">Checking…</span>
            ) : null}
            <button type="button" data-debug-id="attention-deck-close" aria-label="Close" onClick={onClose} className="grid h-8 w-8 shrink-0 place-items-center rounded-full border border-subtle text-muted hover:text-primary">
              <Icon name="close" size={14} />
            </button>
          </div>
          <div role="tablist" aria-label="Kinds" data-attention-tabs className="flex min-w-0 gap-1">
            {DECK_TABS.map((t) => (
              <button
                key={t.id}
                role="tab"
                type="button"
                aria-selected={tab === t.id}
                data-debug-id={`attention-deck-tab-${t.id}`}
                onClick={() => { picked.current = true; selectTab(t.id); }}
                className={`shrink-0 whitespace-nowrap rounded-full border px-3 py-1 text-[12px] ${tab === t.id ? 'border-strong bg-surface-raised text-primary' : 'border-subtle text-muted hover:text-primary'}`}
              >
                {t.label}
                <span className={`ml-1.5 tabular-nums ${tab === t.id ? 'text-warning' : 'text-faint'}`}>{perTab[t.id]}</span>
              </button>
            ))}
          </div>
          <div role="group" aria-label="Time range" data-debug-id="attention-deck-range" data-attention-range className="flex rounded-[var(--radius-md)] border border-subtle p-0.5">
            {ATTENTION_RANGES.map((r) => (
              <button
                key={r}
                type="button"
                aria-pressed={range === r}
                data-debug-id={`attention-deck-range-${r}`}
                onClick={() => { onRangeChange(r); setIndex(0); }}
                className={`whitespace-nowrap rounded-[var(--radius-sm)] px-2 py-0.5 text-[11px] ${range === r ? 'bg-surface-raised text-primary' : 'text-muted hover:text-primary'}`}
              >
                {ATTENTION_RANGE_LABELS[r]}
              </button>
            ))}
          </div>
        </header>

        <div className="relative flex min-h-0 flex-1 flex-col" onClickCapture={stopRepeat} onPointerDown={onPointerDown} onPointerMove={onPointerMove} onPointerUp={onPointerUp} onPointerCancel={onPointerUp}>
          {current ? (
            <DeckCard key={cardKey(current)} members={current} hiddenCards={hiddenCards} open={open} panelRef={panelRef} dockEl={dockEl}
              onClose={onClose} onNotice={say} onMove={go} dragX={dragX} slide={slide} onSlideEnd={() => setSlide(null)} />
          ) : !ready && failed ? (
            <div data-debug-id="attention-deck-error" className="py-10 text-center text-[13px] text-danger">
              Could not load what needs you. <button type="button" className="underline" onClick={retry}>Retry</button>
            </div>
          ) : !ready || nearEnd || (paging && more.length > 0) ? (
            <p data-debug-id="attention-deck-loading" className="py-10 text-center text-[13px] text-muted">Loading…</p>
          ) : (
            <div data-debug-id="attention-deck-empty" className="flex h-full flex-col items-center justify-center gap-2 text-center">
              <Icon name="check" size={28} />
              <p className="text-[15px] font-semibold text-primary">All clear</p>
              <p className="text-[12px] text-muted">
                {DECK_TABS.some((t) => t.id !== tab && tabNeedsUser(t.id, perTab)) ? 'Nothing here. Another tab still has cards.' : tab === 'assigned' ? 'No agent has one of your cards in this time range.' : 'Nothing in this time range needs you.'}
              </p>
              {showOlder ? (
                <button type="button" data-debug-id="attention-deck-show-older" className="text-[12px] text-warning underline" onClick={() => onRangeChange('all')}>
                  Show {counts.older} older
                </button>
              ) : null}
            </div>
          )}
        </div>

        <div className="flex items-center justify-center gap-3 py-2 text-[12px] text-faint tabular-nums" data-debug-id="attention-deck-counter" data-attention-counter>
          {cards.length > 0 ? (
            <>
              <button type="button" aria-label="Previous card" title="Previous card (←)" data-debug-id="attention-deck-prev" disabled={cards.length < 2} onClick={() => go(-1)} className="grid h-8 w-8 place-items-center rounded-full border border-subtle text-muted hover:border-strong hover:text-primary disabled:opacity-40">
                <Icon name="chevron-left" size={16} />
              </button>
              <span className="min-w-[3.5rem] text-center">{safeIndex + 1} / {total}</span>
              <button type="button" aria-label="Next card" title="Next card (→)" data-debug-id="attention-deck-next" disabled={cards.length < 2} onClick={() => go(1)} className="grid h-8 w-8 place-items-center rounded-full border border-subtle text-muted hover:border-strong hover:text-primary disabled:opacity-40">
                <Icon name="chevron-right" size={16} />
              </button>
            </>
          ) : null}
          {pageFailed ? (
            <button type="button" data-debug-id="attention-deck-load-more" className="text-danger underline" onClick={loadMore}>Couldn't load more · Retry</button>
          ) : null}
          {showOlder && cards.length > 0 ? (
            <button type="button" data-debug-id="attention-deck-older" onClick={() => onRangeChange('all')} className="hover:text-primary">+{counts.older} older</button>
          ) : null}
        </div>
        {error ? (
          <p data-debug-id="attention-deck-error-notice" className="flex items-center justify-center gap-2 px-4 pb-1 text-center text-[12px] text-danger">
            <span role="alert">{error}</span>
            <button type="button" data-debug-id="attention-deck-error-dismiss" className="underline" onClick={() => hiddenCards.acknowledgeError()}>Dismiss</button>
          </p>
        ) : null}
        {notice && !error ? <p role="status" data-debug-id="attention-deck-notice" className="px-4 pb-1 text-center text-[12px] text-success">{notice}</p> : null}

        <div ref={setDockEl} data-debug-id="attention-deck-dock-slot" />
      </section>
    </div>,
    document.body,
  );
}

/** The shown card with its quick replies and action bar. Remounted per card, so no panel outlives its card. */
function DeckCard({ members, hiddenCards, open, panelRef, dockEl, onClose, onNotice, onMove, dragX, slide, onSlideEnd }: {
  members: AttentionItem[];
  hiddenCards: HiddenCards;
  open: boolean;
  panelRef: React.RefObject<HTMLElement | null>;
  dockEl: HTMLElement | null;
  onClose: () => void;
  onNotice: (text: string) => void;
  onMove: (delta: number) => void;
  dragX: number;
  slide: 'left' | 'right' | null;
  onSlideEnd: () => void;
}) {
  const card = useCardController({ members, hiddenCards, active: true, onNavigate: onClose, onAdvance: () => onMove(1), onNotice });

  const typedAt = useRef(-Infinity);
  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      // A menu or dialog on top of the deck owns its keys, wherever focus is. The
      // dialog hook would take the menu's Escape for the deck's, so close it here.
      if (card.menu) {
        if (e.key === 'Escape') {
          card.setMenu(false);
          panelRef.current?.querySelector<HTMLElement>('[aria-haspopup="menu"]')?.focus();
          e.preventDefault();
          e.stopPropagation();
        }
        return;
      }
      if ([...document.querySelectorAll('[role="dialog"]')].some((dialog) => dialog !== panelRef.current && !dialog.contains(panelRef.current))) return;
      if (e.key === 'Escape') {
        typedAt.current = -Infinity;
        if (card.panel) card.openPanel(null);
        else onClose();
        e.preventDefault();
        // Layered (panel, then the deck); keep the dialog hook's own Esc from
        // closing the deck on top of it.
        e.stopPropagation();
        return;
      }
      if (e.metaKey || e.ctrlKey || e.altKey) return;
      if (isText(e.target)) typedAt.current = Date.now();
      if (isTyping(e.target)) return;
      if (e.key === 'ArrowRight') { onMove(1); e.preventDefault(); return; }
      if (e.key === 'ArrowLeft') { onMove(-1); e.preventDefault(); return; }
      // A held key acts once, and a repeated press never reaches the next card.
      if (e.repeat || hiddenCards.guarded()) return;
      if (Date.now() - typedAt.current < TYPING_GUARD_MS) { typedAt.current = Date.now(); return; }
      const choice = card.choices.find(({ number }) => String(number) === e.key);
      if (choice) { e.preventDefault(); card.choose(choice); return; }
      const hit = card.actions.find((action) => action.key === e.key.toLowerCase());
      if (hit && !hit.disabled) { e.preventDefault(); hit.run(); }
    };
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  });

  return (
    <>
      <div className="min-h-0 flex-1 px-4">
        <div
          data-attention-slide
          data-debug-id="attention-deck-card"
          data-attention-card
          className="h-full cursor-grab touch-pan-y select-none rounded-[var(--radius-lg)] border border-subtle bg-surface-raised p-4 active:cursor-grabbing"
          style={{
            transform: dragX ? `translateX(${dragX}px) rotate(${dragX / 40}deg)` : undefined,
            transition: dragX ? 'none' : 'transform 180ms ease',
            animation: slide && !dragX ? `attention-in-${slide} 200ms ease-out` : undefined,
          }}
          onAnimationEnd={onSlideEnd}
        >
          <CompactAttentionCard card={card} className="h-full" />
        </div>
      </div>
      <QuickReplies card={card} keys className="justify-center px-4 pt-3" />
      {dockEl ? createPortal(
        <nav aria-label="Card actions" data-debug-id="attention-deck-dock" data-attention-dock className="mx-4 mb-4 flex justify-around rounded-[var(--radius-lg)] border border-subtle bg-surface-raised px-1 py-1.5">
          {card.actions.filter((action) => !action.keyOnly).map((action) => (
            <button
              key={action.id}
              type="button"
              disabled={action.disabled}
              data-debug-id={`attention-action-${action.id}`}
              title={`${action.label} (${action.key.toUpperCase()})`}
              aria-keyshortcuts={action.key.toUpperCase()}
              data-recommended={action.recommended || undefined}
              onClick={action.run}
              className={`relative flex min-h-11 min-w-0 flex-1 flex-col items-center gap-0.5 rounded-[var(--radius-md)] px-1 py-1 text-[11px] leading-tight text-muted hover:bg-surface hover:text-primary disabled:opacity-40 ${action.recommended ? 'max-sm:ring-1 max-sm:ring-warning' : ''}`}
            >
              <Icon name={action.icon} size={18} />
              <span className={action.tone === 'success' ? 'text-success' : action.tone === 'danger' ? 'text-danger' : undefined}>{action.label}</span>
              {action.recommended ? <span className="text-[10px] text-warning max-sm:sr-only">Recommended</span> : null}
              <span aria-hidden="true" className="absolute right-1 top-0.5 text-[9px] text-faint max-sm:hidden">{action.key.toUpperCase()}</span>
            </button>
          ))}
        </nav>, dockEl) : null}
    </>
  );
}

export default AttentionDeck;
