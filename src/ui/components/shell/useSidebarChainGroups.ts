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

const HEADS = '\u0000heads';

// Newest first, as the server pages them (updated_at, then chain id).
function byRecent(a: SidebarChainGroup['items'][number], b: SidebarChainGroup['items'][number]) {
  if (a.updatedAt !== b.updatedAt) return a.updatedAt < b.updatedAt ? 1 : -1;
  return a.chainId < b.chainId ? 1 : a.chainId > b.chainId ? -1 : 0;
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
      // A head refresh may have changed the group meanwhile: append to what it holds now.
      const now = run.groups.get(key) ?? group;
      update({ ...now, paging: false, items: uniqueItems([...now.items, ...page.items]), nextCursor: page.nextCursor, pageError: false });
    } catch {
      if (!run.controller.signal.aborted) update({ ...(run.groups.get(key) ?? group), paging: false, pageError: true });
    } finally {
      run.pending.delete(key);
    }
  }, [query]);

  /**
   * Refresh the first page of every group and merge it into what is loaded,
   * keeping the deeper pages and their cursors. A chain that moved (renamed,
   * new activity, joined or left a group) shows up in its new place without
   * a reset: the keyset cursors of later pages are positions, so they stay
   * valid, and a chain the head now places in another group leaves its old one.
   */
  const refreshHeads = useCallback(async () => {
    const run = session.current;
    if (!run || run.pending.has(HEADS)) return;
    run.pending.add(HEADS);
    try {
      const heads = await fetchSidebarChainGroups(query, run.controller.signal);
      if (run.controller.signal.aborted || session.current !== run) return;
      const home = new Map<string, string>();
      for (const head of heads) for (const item of head.items) home.set(item.chainId, head.key);
      const next = new Map<string, SidebarGroupPage>();
      for (const head of heads) {
        const old = run.groups.get(head.key);
        const kept = (old?.items ?? []).filter(item => (home.get(item.chainId) ?? head.key) === head.key);
        const items = uniqueItems([...head.items, ...kept]).sort(byRecent);
        next.set(head.key, old
          ? { ...old, label: head.label, total: head.total, summary: head.summary, items }
          : { ...head, items: uniqueItems(head.items) });
      }
      run.groups = next;
      setState({ status: 'ready', groups: [...next.values()] });
    } catch {
      /* keep what is shown; the next change or a reload tries again */
    } finally {
      run.pending.delete(HEADS);
    }
  }, [query]);

  return { state: current ? state : { status: 'loading', groups: [] } as const, load, refreshHeads, reload: () => setRetry(n => n + 1) };
}
