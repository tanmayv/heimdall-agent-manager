import { useCallback, useEffect, useMemo, useRef } from 'react';
import type { MutableRefObject } from 'react';

// cdl_chat_scroll_fix (plan art_18ed5654321b126e, REQ-SCROLL-2b/3/4/5): the ONE owner of
// ChatMessageList's scroll position. No other code sets scrollTop, calls scrollTo or
// scrollIntoView, or animates the list.
//
// - Anchor: a row the reader is looking at, kept at the same place on screen across every
//   layout change (growth or shrink-and-regrow above it, trimmed or prepended pages). It
//   replaces the browser's overflow-anchor, which WebKit lacks and the list switches off.
//   After an own send the anchor is the sent row (Pinned); once the reader scrolls it is
//   the first visible row (Reading).
// - Motion: at most one animated scroll at a time. Callers ask with an intent; a
//   higher- or equal-priority intent cancels the running motion, a lower one is dropped.
//   Targets are live (recomputed every frame), so content arriving mid-motion moves where
//   the motion ends instead of making it over- or undershoot.
// - Gesture: while the reader scrolls (finger down, momentum, wheel, keys, scrollbar) the
//   owner never writes; a pending correction lands once the scroll is idle.

export type ScrollIntent = 'gesture' | 'pin' | 'jump' | 'focus' | 'settle';

// Highest first: reader gesture > own send (pin) > Jump to latest > deep-link focus >
// opening a conversation / settling after layout.
export const INTENT_PRIORITY: Record<ScrollIntent, number> = { gesture: 4, pin: 3, jump: 2, focus: 1, settle: 0 };

// Whether an incoming intent may start while `running` is in progress. An equal or higher
// priority cancels the running motion (it finishes at once from where it is); a lower one
// is dropped.
export function resolveIntent(running: ScrollIntent | null, incoming: ScrollIntent): 'start' | 'drop' {
  if (running === null) return 'start';
  return INTENT_PRIORITY[incoming] >= INTENT_PRIORITY[running] ? 'start' : 'drop';
}

// One anchored row: its key and its layout position (offsetTop, which ignores the send
// travel's transforms) when the anchor was taken.
export type AnchorEntry = { key: string; top: number };
// `entries` are the anchor row and the rows after it, as fallbacks if it leaves the list.
// `scrollTop` is where the list should be while entries[0] sits at `top`.
export type ScrollAnchor = { entries: AnchorEntry[]; scrollTop: number };

// Where the list should be now: the first surviving anchor row moved by `delta`, so the
// list moves with it. null when no anchor row survives.
export function anchorTargetFor(anchor: ScrollAnchor, topOf: (key: string) => number | null): { scrollTop: number; index: number } | null {
  for (let index = 0; index < anchor.entries.length; index += 1) {
    const entry = anchor.entries[index];
    const top = topOf(entry.key);
    if (top !== null) return { scrollTop: anchor.scrollTop + top - entry.top, index };
  }
  return null;
}

// The first row whose bottom is below the scroller's top edge (viewport coordinates),
// i.e. the row the reader is reading. -1 when there is none. Rows stack top to bottom,
// so their bottoms never decrease: a binary search reads O(log n) rows, not all of them
// (this runs on every reader scroll event, on long chats, on phones).
export function firstVisibleRow<T>(rows: readonly T[], viewportTop: number,
  bottomOf: (row: T) => number = (row) => (row as { bottom: number }).bottom): number {
  let lo = 0;
  let hi = rows.length;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (bottomOf(rows[mid]) > viewportTop + 0.5) hi = mid; else lo = mid + 1;
  }
  return lo < rows.length ? lo : -1;
}

// A scroll event the owner did not cause: the reader's, or a browser clamp (the range
// shrank under a scrollTop at its end), which must never move the anchor.
export function classifyScroll(args: { own: boolean; inputActive: boolean; scrollTop: number; previous: number; max: number }): 'own' | 'user' | 'clamp' {
  if (args.inputActive) return 'user';
  if (args.own) return 'own';
  if (args.scrollTop < args.previous - 0.5 && args.scrollTop >= args.max - 1) return 'clamp';
  return 'user';
}

// The owner's own tween duration: short hops are quick, long ones capped at the send travel.
export function tweenDurationFor(distance: number, maxMs: number): number {
  return Math.round(Math.min(maxMs, 220 + Math.abs(distance) / 4));
}

const ANCHOR_FALLBACK_ROWS = 3;
const OWN_WRITE_MS = 120;

// 'tween': the owner's own animated scroll; it owns scrollTop until it lands, so anchor
// corrections stand aside. 'claimed': a motion the caller runs (the send travel, which
// moves transforms, not scrollTop); corrections keep running under it.
type Motion = { intent: ScrollIntent; kind: 'tween' | 'claimed'; finish: () => void };

export function useChatScrollOwner({ scrollRef, contentRef, userScrolling, reduceMotionRef, ease, maxTweenMs }: {
  scrollRef: MutableRefObject<HTMLDivElement | null>;
  contentRef: MutableRefObject<HTMLDivElement | null>;
  userScrolling: () => boolean;
  reduceMotionRef: MutableRefObject<boolean>;
  ease: (progress: number) => number;
  maxTweenMs: number;
}) {
  const anchorRef = useRef<ScrollAnchor | null>(null);
  const motionRef = useRef<Motion | null>(null);
  const tweenFrameRef = useRef(0);
  const pendingRef = useRef(false);
  const ownRef = useRef({ top: Number.NaN, until: 0 });
  const lastTopRef = useRef(0);

  const rowByKey = useCallback((key: string): HTMLElement | null => {
    const content = contentRef.current;
    if (!content) return null;
    for (const row of content.querySelectorAll<HTMLElement>('[data-chat-row-key]')) {
      if (row.dataset.chatRowKey === key) return row;
    }
    return null;
  }, [contentRef]);

  // Every scrollTop write on the list goes through here: the scroll event it raises is
  // recognised as the owner's own, never as the reader's gesture.
  const write = useCallback((top: number) => {
    const node = scrollRef.current;
    if (!node) return;
    node.scrollTop = top;
    ownRef.current = { top: node.scrollTop, until: performance.now() + OWN_WRITE_MS };
    lastTopRef.current = node.scrollTop;
  }, [scrollRef]);

  // Take the anchor from what is on screen now: `key`'s row (the pinned send, a focused
  // message), else the first visible row and the next ones as fallbacks.
  const record = useCallback((key?: string | null) => {
    const node = scrollRef.current;
    const content = contentRef.current;
    anchorRef.current = null;
    if (!node || !content) return;
    const rows = [...content.querySelectorAll<HTMLElement>('[data-chat-row-key]')];
    let start = -1;
    if (key) start = rows.findIndex((row) => row.dataset.chatRowKey === key);
    if (start < 0) {
      const viewportTop = node.getBoundingClientRect().top;
      start = firstVisibleRow(rows, viewportTop, (row) => row.getBoundingClientRect().bottom);
    }
    if (start < 0) return;
    anchorRef.current = {
      scrollTop: node.scrollTop,
      entries: rows.slice(start, start + ANCHOR_FALLBACK_ROWS).map((row) => ({ key: row.dataset.chatRowKey!, top: row.offsetTop })),
    };
  }, [contentRef, scrollRef]);

  const clear = useCallback(() => { anchorRef.current = null; pendingRef.current = false; }, []);

  // Put the anchor row back where it was on screen. `structural` (rows trimmed or
  // prepended) applies even during a gesture, as the old prepend fix did, because the
  // reader's content would otherwise vanish from under them; anything else waits for idle.
  const correct = useCallback((structural = false) => {
    const node = scrollRef.current;
    if (!node) return;
    if (motionRef.current?.kind === 'tween') return; // the tween's live target owns scrollTop
    const anchor = anchorRef.current;
    if (!anchor) { record(); return; }
    if (!structural && userScrolling()) { pendingRef.current = true; return; }
    pendingRef.current = false;
    const target = anchorTargetFor(anchor, (key) => rowByKey(key)?.offsetTop ?? null);
    if (!target) { record(); return; }
    // Re-base on the surviving rows; `scrollTop` stays the desired value even when the
    // range cannot reach it yet (a shrink that will regrow), so the regrowth is undone.
    const entries = anchor.entries.slice(target.index).flatMap((entry) => {
      const row = rowByKey(entry.key);
      return row ? [{ key: entry.key, top: row.offsetTop }] : [];
    });
    anchorRef.current = { entries, scrollTop: target.scrollTop };
    const max = Math.max(0, node.scrollHeight - node.clientHeight);
    const reachable = Math.max(0, Math.min(target.scrollTop, max));
    if (Math.abs(node.scrollTop - reachable) > 0.5) write(reachable);
  }, [record, rowByKey, scrollRef, userScrolling, write]);

  const correctIfPending = useCallback(() => {
    if (pendingRef.current) correct();
  }, [correct]);

  const runningIntent = useCallback(() => motionRef.current?.intent ?? null, []);

  // Finish the running motion at once from where it is (a cancelled tween stays put).
  const cancel = useCallback(() => {
    const motion = motionRef.current;
    motionRef.current = null;
    cancelAnimationFrame(tweenFrameRef.current);
    tweenFrameRef.current = 0;
    motion?.finish();
  }, []);

  // A motion run by the caller (the send travel): the owner arbitrates and can cancel it.
  const claim = useCallback((intent: ScrollIntent, finish: () => void): boolean => {
    if (resolveIntent(runningIntent(), intent) === 'drop') return false;
    cancel();
    motionRef.current = { intent, kind: 'claimed', finish };
    return true;
  }, [cancel, runningIntent]);

  const release = useCallback((intent: ScrollIntent) => {
    if (motionRef.current?.kind === 'claimed' && motionRef.current.intent === intent) motionRef.current = null;
  }, []);

  // The owner's own animated scroll to a live target (replaces native smooth scrolling).
  // `done` runs when it lands or is cancelled. Reduced motion lands at once.
  const tween = useCallback((intent: ScrollIntent, targetOf: () => number | null, done?: () => void): boolean => {
    const node = scrollRef.current;
    if (!node) return false;
    if (resolveIntent(runningIntent(), intent) === 'drop') return false;
    cancel();
    const clamp = (value: number) => Math.max(0, Math.min(value, node.scrollHeight - node.clientHeight));
    const first = targetOf();
    if (first === null) return false;
    const from = node.scrollTop;
    const duration = tweenDurationFor(clamp(first) - from, maxTweenMs);
    const motion: Motion = { intent, kind: 'tween', finish: () => done?.() };
    const land = () => {
      if (motionRef.current === motion) motionRef.current = null;
      cancelAnimationFrame(tweenFrameRef.current);
      tweenFrameRef.current = 0;
      done?.();
    };
    if (reduceMotionRef.current || Math.abs(clamp(first) - from) < 1) {
      write(clamp(first));
      done?.();
      return true;
    }
    motionRef.current = motion;
    let begin = -1;
    const step = (now: number) => {
      if (begin < 0) begin = now;
      const progress = Math.min(1, (now - begin) / duration);
      const target = targetOf();
      if (target === null) { land(); return; }
      write(clamp(from + (target - from) * ease(progress)));
      if (progress >= 1) { land(); return; }
      tweenFrameRef.current = requestAnimationFrame(step);
    };
    tweenFrameRef.current = requestAnimationFrame(step);
    return true;
  }, [cancel, ease, maxTweenMs, reduceMotionRef, runningIntent, scrollRef, write]);

  // Classify a scroll event (call from onScroll). `inputActive`: a reader input (touch,
  // wheel, key, scrollbar) is in progress.
  const classify = useCallback((inputActive: boolean): 'own' | 'user' | 'clamp' => {
    const node = scrollRef.current;
    if (!node) return 'own';
    const now = performance.now();
    const own = motionRef.current?.kind === 'tween'
      || (now < ownRef.current.until && Math.abs(node.scrollTop - ownRef.current.top) < 1);
    const kind = classifyScroll({ own, inputActive, scrollTop: node.scrollTop, previous: lastTopRef.current,
      max: node.scrollHeight - node.clientHeight });
    lastTopRef.current = node.scrollTop;
    return kind;
  }, [scrollRef]);

  useEffect(() => () => cancelAnimationFrame(tweenFrameRef.current), []);

  // One stable object: callers list it as an effect dependency.
  return useMemo(() => ({ anchorRef, write, record, clear, correct, correctIfPending, claim, release, cancel, tween, classify, runningIntent, rowByKey }),
    [cancel, claim, classify, clear, correct, correctIfPending, record, release, rowByKey, runningIntent, tween, write]);
}

export type ChatScrollOwner = ReturnType<typeof useChatScrollOwner>;
