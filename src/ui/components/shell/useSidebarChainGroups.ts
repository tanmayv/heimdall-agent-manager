import { useCallback, useEffect, useRef, useState } from 'react';
import { fetchSidebarChainGroups, type SidebarChainGroup, type SidebarChainQuery } from '../../api/endpoints/tasks';

export type SidebarGroupPage = SidebarChainGroup & { paging?: boolean; pageError?: boolean };

type GroupState =
  | { status: 'loading' | 'error'; groups: [] }
  | { status: 'ready'; groups: SidebarGroupPage[] };

function uniqueItems(items: SidebarChainGroup['items']) {
  const ids = new Set<string>();
  return items.filter(item => {
    if (ids.has(item.chainId)) return false;
    ids.add(item.chainId);
    return true;
  });
}

/** One request session per account, filter scope and creation refresh. */
export function useSidebarChainGroups(query: SidebarChainQuery, revision: number) {
  const [state, setState] = useState<GroupState>({ status: 'loading', groups: [] });
  const [retry, setRetry] = useState(0);
  const scope = JSON.stringify(query);
  const [stateScope, setStateScope] = useState({ scope, revision, retry });
  const current = stateScope.scope === scope && stateScope.revision === revision && stateScope.retry === retry;
  const session = useRef<{
    controller: AbortController;
    pending: Set<string>;
    cursors: Map<string, Set<string>>;
    groups: Map<string, SidebarGroupPage>;
  } | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    const run = {
      controller, pending: new Set<string>(), cursors: new Map<string, Set<string>>(),
      groups: new Map<string, SidebarGroupPage>(),
    };
    session.current = run;
    setStateScope({ scope, revision, retry });
    setState({ status: 'loading', groups: [] });
    void fetchSidebarChainGroups(query, controller.signal).then(groups => {
      if (controller.signal.aborted) return;
      for (const group of groups) run.groups.set(group.key, { ...group, items: uniqueItems(group.items) });
      setState({ status: 'ready', groups: [...run.groups.values()] });
    }).catch(() => {
      if (!controller.signal.aborted) setState({ status: 'error', groups: [] });
    });
    return () => { controller.abort(); session.current = null; };
  }, [query, scope, revision, retry]);

  const load = useCallback(async (key: string, cursor: string, explicitRetry = false) => {
    const run = session.current;
    const group = run?.groups.get(key);
    if (!run || !group || group.nextCursor !== cursor || run.pending.has(key) || (group.pageError && !explicitRetry)) return;
    run.pending.add(key);
    const update = (next: SidebarGroupPage) => {
      run.groups.set(key, next);
      setState({ status: 'ready', groups: [...run.groups.values()] });
    };
    update({ ...group, paging: true, pageError: false });
    try {
      const [page] = await fetchSidebarChainGroups(query, run.controller.signal, { key, cursor });
      if (run.controller.signal.aborted) return;
      const seen = run.cursors.get(key) ?? new Set<string>();
      if (page.nextCursor && (page.nextCursor === cursor || seen.has(page.nextCursor))) {
        throw new Error('Task chain pagination did not advance');
      }
      seen.add(cursor);
      run.cursors.set(key, seen);
      // Continuation totals are not guaranteed on the wire. Keep the first
      // response's snapshot count and append items in cursor order.
      update({ ...group, items: uniqueItems([...group.items, ...page.items]), nextCursor: page.nextCursor, pageError: false });
    } catch {
      if (!run.controller.signal.aborted) update({ ...group, pageError: true });
    } finally {
      run.pending.delete(key);
    }
  }, [query]);

  return { state: current ? state : { status: 'loading', groups: [] } as const, load, reload: () => setRetry(n => n + 1) };
}
