import { useEffect, useRef, useState } from 'react';
import { ANY_CHAIN, subscribeChainActivity } from '../../api/chainActivityEvents';
import { fetchChainIndicators, type ChainIndicators } from '../../api/endpoints/chainIndicators';

export const INDICATOR_REFRESH_MS = 1500;

/**
 * Fresher indicators for the sidebar's loaded rows. Activity on a loaded chain
 * (or on an unknown one) queues a refresh; at most one request is in flight
 * and requests are at least INDICATOR_REFRESH_MS apart. The list itself and
 * its paging are untouched: only row facts change.
 */
export function useChainIndicatorRefresh(loadedIds: string[], scope: string): Map<string, ChainIndicators> {
  const [fresh, setFresh] = useState(() => new Map<string, ChainIndicators>());
  const loaded = useRef(loadedIds);
  loaded.current = loadedIds;
  const state = useRef({ wanted: new Set<string>(), inFlight: false, last: 0, timer: undefined as ReturnType<typeof setTimeout> | undefined });

  // A new list scope (account, filters, creation refresh) brings its own rows.
  useEffect(() => { setFresh(new Map()); }, [scope]);

  useEffect(() => {
    const s = state.current;
    let alive = true;
    const controller = new AbortController();
    const run = () => {
      s.timer = undefined;
      if (!alive || s.inFlight || !s.wanted.size) return;
      const wait = s.last + INDICATOR_REFRESH_MS - Date.now();
      if (wait > 0) { s.timer = setTimeout(run, wait); return; }
      const ids = [...s.wanted];
      s.wanted.clear();
      s.inFlight = true;
      s.last = Date.now();
      void fetchChainIndicators(ids, controller.signal).then(rows => {
        if (!alive) return;
        setFresh(current => {
          const next = new Map(current);
          for (const row of rows) next.set(row.chainId, row);
          return next;
        });
      }).catch(() => { /* the next activity retries; rows keep their last facts */ })
        .finally(() => {
          s.inFlight = false;
          if (alive && s.wanted.size && !s.timer) s.timer = setTimeout(run, Math.max(0, s.last + INDICATOR_REFRESH_MS - Date.now()));
        });
    };
    const unsubscribe = subscribeChainActivity(changed => {
      const visible = loaded.current;
      const any = changed.has(ANY_CHAIN);
      for (const id of visible) if (any || changed.has(id)) s.wanted.add(id);
      if (s.wanted.size && !s.timer && !s.inFlight) run();
    });
    return () => {
      alive = false;
      controller.abort();
      unsubscribe();
      if (s.timer) clearTimeout(s.timer);
      s.timer = undefined;
      s.inFlight = false;
      s.wanted.clear();
    };
  }, [scope]);

  return fresh;
}
