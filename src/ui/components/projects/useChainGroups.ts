import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { ANY_CHAIN, subscribeChainActivity, subscribeChainListChange } from '../../api/chainActivityEvents';
import { subscribeTaskChainCreation, taskChainCreationRevision } from '../../api/taskChainCreationEvents';
import { fetchSidebarChainGroups, type ChainListItem, type SidebarChainGroup, type SidebarChainQuery } from '../../api/endpoints/tasks';
import type { ChainIndicators } from '../../api/endpoints/chainIndicators';
import { useChainIndicatorRefresh } from '../shell/useChainIndicatorRefresh';

export const CHAIN_GROUPS_REFRESH_MS = 3000;

type State = { scope: string; status: 'loading' | 'ready' | 'error'; groups: SidebarChainGroup[] };

/**
 * The first page of each chain group of `query`, kept current: a new, renamed or
 * moved chain refetches the page (at most once per CHAIN_GROUPS_REFRESH_MS) and
 * activity on a listed chain refreshes only its facts. Nothing polls.
 */
export function useChainGroups(query: SidebarChainQuery, { enabled = true, perGroup = 50, accountId = '' } = {}) {
  const scope = JSON.stringify([accountId, query, perGroup, enabled]);
  const queryRef = useRef(query);
  queryRef.current = query;
  const revision = useSyncExternalStore(subscribeTaskChainCreation, taskChainCreationRevision, taskChainCreationRevision);
  const [state, setState] = useState<State>({ scope: '', status: 'loading', groups: [] });
  const [retry, setRetry] = useState(0);
  const refresh = useRef<() => void>(() => undefined);

  useEffect(() => {
    if (!enabled) return;
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let last = 0;
    let inFlight = false;
    let again = false;
    const load = async () => {
      timer = undefined;
      if (inFlight) { again = true; return; }
      inFlight = true;
      last = Date.now();
      try {
        const groups = await fetchSidebarChainGroups(queryRef.current, controller.signal, undefined, perGroup);
        if (!controller.signal.aborted) setState({ scope, status: 'ready', groups });
      } catch {
        // Keep what is shown; the next change or a retry asks again.
        if (!controller.signal.aborted) setState(current => current.scope === scope && current.status === 'ready' ? current : { scope, status: 'error', groups: [] });
      } finally {
        inFlight = false;
        if (again && !controller.signal.aborted) { again = false; refresh.current(); }
      }
    };
    refresh.current = () => {
      if (timer || controller.signal.aborted) return;
      timer = setTimeout(() => void load(), Math.max(0, last + CHAIN_GROUPS_REFRESH_MS - Date.now()));
    };
    void load();
    return () => { controller.abort(); if (timer) clearTimeout(timer); refresh.current = () => undefined; };
  }, [scope, enabled, perGroup, retry]);

  const firstRevision = useRef(revision);
  useEffect(() => {
    if (firstRevision.current === revision) return;
    firstRevision.current = revision;
    refresh.current();
  }, [revision]);

  const ready = state.scope === scope;
  const groups = useMemo(() => (ready ? state.groups : []), [ready, state.groups]);
  const byId = useMemo(() => new Map(groups.flatMap(group => group.items).map(chain => [chain.chainId, chain])), [groups]);
  const byIdRef = useRef(byId);
  byIdRef.current = byId;
  useEffect(() => {
    if (!enabled) return;
    const offActivity = subscribeChainActivity(changed => {
      for (const id of changed) if (id !== ANY_CHAIN && !byIdRef.current.has(id)) { refresh.current(); return; }
    });
    const offList = subscribeChainListChange(() => refresh.current());
    return () => { offActivity(); offList(); };
  }, [enabled]);

  const ids = useMemo(() => [...byId.keys()], [byId]);
  const fresh = useChainIndicatorRefresh(ids, scope);
  const indicatorsOf = useCallback((chain: ChainListItem): ChainIndicators | undefined => {
    const listed = byId.get(chain.chainId)?.indicators ?? chain.indicators;
    const live = fresh.get(chain.chainId);
    // A refetched page can be newer than the last facts-only refresh.
    return live && listed && Date.parse(listed.lastActivityAt) > Date.parse(live.lastActivityAt) ? listed : live ?? listed;
  }, [byId, fresh]);

  return { status: ready ? state.status : 'loading' as const, groups, chainsById: byId, indicatorsOf, reload: () => setRetry(n => n + 1) };
}
