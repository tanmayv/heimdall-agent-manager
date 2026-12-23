/**
 * Token-usage refresh pacing (T14: the token reporting feature must not add
 * needless hub calls).
 *
 * The chain overview's token card (T10) and a ticket's usage card (REQ-TTU-5)
 * are aggregates the hub computes, so an instance's token event cannot patch
 * them in place. Instead of one GET per event, refreshes are:
 *   - only for keys (a chain, a task) whose card is mounted (viewed); an event
 *     for any other key just marks it stale, and it refreshes once when it is
 *     shown again;
 *   - throttled per key: at most one per CHAIN_TOKEN_USAGE_REFRESH_MS, the
 *     first at once and the rest folded into one trailing refresh at the end of
 *     the window (so the card still converges on the latest numbers).
 *
 * The module holds no store reference: callers pass the invalidate callback.
 */

export const CHAIN_TOKEN_USAGE_REFRESH_MS = 15_000;

type Invalidate = (key: string) => void;

interface RefreshWindow {
  last: number;
  timer: ReturnType<typeof setTimeout> | null;
}

export interface TokenUsageRefreshPacer {
  isViewed(key: string): boolean;
  /**
   * Registers a mounted card for key. Returns whether events were dropped
   * while nobody was viewing it (the caller refreshes once) and the release
   * callback for unmount.
   */
  retain(key: string): { stale: boolean; release: () => void };
  /**
   * Asks for key's usage to be refreshed after a token change. Calls
   * invalidate now, later (one trailing call per window), or not at all (not
   * viewed: marked stale).
   */
  request(key: string, invalidate: Invalidate, now?: number): void;
  /** Test/reset hook: forgets viewers, stale marks and pending timers. */
  reset(): void;
}

/** One independent pacer (its own viewers, stale marks and windows). */
export function createTokenUsageRefreshPacer(windowMs: number = CHAIN_TOKEN_USAGE_REFRESH_MS): TokenUsageRefreshPacer {
  const viewers = new Map<string, number>();
  const stale = new Set<string>();
  const windows = new Map<string, RefreshWindow>();
  const isViewed = (key: string) => (viewers.get(key) || 0) > 0;

  return {
    isViewed,
    retain(key) {
      if (!key) return { stale: false, release: () => {} };
      viewers.set(key, (viewers.get(key) || 0) + 1);
      const wasStale = stale.delete(key);
      let released = false;
      return {
        stale: wasStale,
        release: () => {
          if (released) return;
          released = true;
          const left = (viewers.get(key) || 0) - 1;
          if (left > 0) { viewers.set(key, left); return; }
          viewers.delete(key);
          // A trailing refresh nobody will see becomes a stale mark instead.
          const w = windows.get(key);
          if (w?.timer) {
            clearTimeout(w.timer);
            w.timer = null;
            stale.add(key);
          }
        },
      };
    },
    request(key, invalidate, now = Date.now()) {
      if (!key) return;
      if (!isViewed(key)) { stale.add(key); return; }
      const w = windows.get(key) || { last: Number.NEGATIVE_INFINITY, timer: null };
      windows.set(key, w);
      if (w.timer) return; // a trailing refresh is already scheduled
      const wait = w.last + windowMs - now;
      if (wait <= 0) {
        w.last = now;
        invalidate(key);
        return;
      }
      w.timer = setTimeout(() => {
        w.timer = null;
        if (!isViewed(key)) { stale.add(key); return; }
        w.last = Date.now();
        invalidate(key);
      }, wait);
    },
    reset() {
      for (const w of windows.values()) if (w.timer) clearTimeout(w.timer);
      windows.clear();
      viewers.clear();
      stale.clear();
    },
  };
}

const chainPacer = createTokenUsageRefreshPacer();

export function isChainTokenUsageViewed(chainId: string): boolean {
  return chainPacer.isViewed(chainId);
}

/** Registers a mounted chain token card (see TokenUsageRefreshPacer.retain). */
export function retainChainTokenUsageView(chainId: string): { stale: boolean; release: () => void } {
  return chainPacer.retain(chainId);
}

/** Paced refresh of chainId's token usage (see TokenUsageRefreshPacer.request). */
export function requestChainTokenUsageRefresh(chainId: string, invalidate: Invalidate, now: number = Date.now()): void {
  chainPacer.request(chainId, invalidate, now);
}

/** Test/reset hook: forgets viewers, stale marks and pending timers. */
export function resetChainTokenUsageRefresh(): void {
  chainPacer.reset();
}
