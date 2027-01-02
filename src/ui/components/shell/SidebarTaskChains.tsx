import { useCallback, useEffect, useId, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { useDispatch, useSelector } from 'react-redux';
import { Icon, IconButton } from '@ui';
import { tasksApi, type ChainListItem, type SidebarChainQuery } from '../../api/endpoints/tasks';
import { subscribeTaskChainCreation, taskChainCreationRevision } from '../../api/taskChainCreationEvents';
import { ANY_CHAIN, subscribeChainActivity, subscribeChainListChange } from '../../api/chainActivityEvents';
import type { ChainIndicators } from '../../api/endpoints/chainIndicators';
import { selectSearchChains } from '../../store/searchTitleSlice';
import { selectIsVaultUnlocked } from '../../store/vaultSlice';
import { buildRouteHash } from '../../utils/appLocation';
import { chainConversationRoute } from '../../utils/paneTarget';
import { navigateToHash } from '../../utils/conversationUrl';
import type { store } from '../../store/store';
import { searchTaskChainsEncrypted, taskChainSearchErrorMessage } from '../../utils/taskChainSearch';
import { useAuthUser } from '../auth/AuthUserContext';
import { readSidebarChainPreferences, sidebarChainPreferencesKey, SidebarChainFilters } from './SidebarChainFilters';
import { useSidebarChainGroups, type SidebarGroupPage } from './useSidebarChainGroups';
import { useChainIndicatorRefresh } from './useChainIndicatorRefresh';
import { SidebarChainRow } from './SidebarChainRow';
import { groupSummary, groupSummaryText, hiddenForQuery } from './sidebarChainModel';
import { VaultText } from '../vault/VaultText';
import {
  filterHomeChains, homeChainsFromSearchHits,
  HOME_RECENT_CHAIN_LIMIT, HOME_REMOTE_SEARCH_MIN_CHARS, type HomeChainItem,
} from '../home/homeChainSearchLogic';

export interface SidebarTaskChainsProps {
  scrollRoot: HTMLElement | null;
  active: boolean;
  mobile?: boolean;
  currentPath: string;
  onNavigate?: () => void;
  onChainsChange?: (chains: ChainListItem[]) => void;
  /** Projects with their own coordinator: their chains live in the project's panel,
   * so this list leaves them out unless the user asks for every chain. */
  coordinatedProjectIds?: ReadonlySet<string>;
}

/** Per browser: list the chains of coordinated projects here too. */
export const ALL_CHAINS_KEY = 'heimdall:sidebar:all-chains';
const NO_PROJECTS: ReadonlySet<string> = new Set();

const EMPTY_GROUPS: SidebarGroupPage[] = [];
export const HEADS_REFRESH_MS = 3000;

/** Remount the sidebar's local preferences and request scope on account switch. */
export function SidebarTaskChains(props: SidebarTaskChainsProps) {
  const userId = useAuthUser()?.user_id ?? '';
  return <AccountSidebarChains key={userId} userId={userId} {...props} />;
}

function AccountSidebarChains({ userId, scrollRoot, active, mobile = false, currentPath, onNavigate, onChainsChange, coordinatedProjectIds = NO_PROJECTS }:
  SidebarTaskChainsProps & { userId: string }) {
  const dispatch = useDispatch<typeof store.dispatch>();
  const creationRevision = useSyncExternalStore(subscribeTaskChainCreation, taskChainCreationRevision);
  const [prefs, setPrefs] = useState(() => readSidebarChainPreferences(userId));
  const updatePrefs = (next: SidebarChainQuery) => {
    setPrefs(current => JSON.stringify(current) === JSON.stringify(next) ? current : next);
    if (userId) {
      try { localStorage.setItem(sidebarChainPreferencesKey(userId), JSON.stringify(next)); } catch { /* storage can be disabled */ }
    }
  };
  const [collapsed, setCollapsed] = useState(() => new Set<string>());
  const { state, load, refreshHeads, reload } = useSidebarChainGroups(prefs, creationRevision);
  const groups = state.status === 'ready' ? state.groups : EMPTY_GROUPS;
  const loaded = useMemo(() => {
    const byId = new Map<string, ChainListItem>();
    for (const group of groups) {
      for (const chain of group.items) if (!byId.has(chain.chainId)) byId.set(chain.chainId, chain);
    }
    return [...byId.values()];
  }, [groups]);
  useEffect(() => { onChainsChange?.(loaded); }, [loaded, onChainsChange]);
  const loadedById = useMemo(() => new Map(loaded.map(chain => [chain.chainId, chain])), [loaded]);
  const loadedIds = useMemo(() => loaded.map(chain => chain.chainId), [loaded]);
  const fresh = useChainIndicatorRefresh(loadedIds, JSON.stringify([userId, prefs, creationRevision]));
  const indicatorsFor = (chainId: string) => fresh.get(chainId) ?? loadedById.get(chainId)?.indicators;
  // Keep each chain in its right place without resetting paging: a chain we
  // do not show yet had activity (it may have moved onto a loaded page), a
  // chain changed itself, or a row's facts crossed its group's line.
  const headsTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const lastHeads = useRef(0);
  const scheduleHeads = useCallback(() => {
    if (headsTimer.current) return;
    const wait = Math.max(0, lastHeads.current + HEADS_REFRESH_MS - Date.now());
    headsTimer.current = setTimeout(() => {
      headsTimer.current = undefined;
      lastHeads.current = Date.now();
      void refreshHeads();
    }, wait);
  }, [refreshHeads]);
  useEffect(() => () => { if (headsTimer.current) clearTimeout(headsTimer.current); headsTimer.current = undefined; }, [refreshHeads]);
  const loadedIdSet = useRef(new Set<string>());
  loadedIdSet.current = new Set(loadedIds);
  useEffect(() => {
    const offActivity = subscribeChainActivity(changed => {
      for (const id of changed) if (id !== ANY_CHAIN && !loadedIdSet.current.has(id)) { scheduleHeads(); return; }
    });
    const offList = subscribeChainListChange(() => scheduleHeads());
    return () => { offActivity(); offList(); };
  }, [scheduleHeads]);
  const seenFacts = useRef(new Map<string, ChainIndicators>());
  useEffect(() => {
    const groupedByFacts = prefs.mode === 'pending' || prefs.mode === 'active_agents'
      || prefs.filters.includes('pending') || prefs.filters.includes('active_agents');
    let moved = false;
    for (const [id, now] of fresh) {
      const before = seenFacts.current.get(id) ?? loadedById.get(id)?.indicators;
      seenFacts.current.set(id, now);
      if (!groupedByFacts || !before) continue;
      if ((before.agentsRunning > 0) !== (now.agentsRunning > 0) || (before.toLand > 0) !== (now.toLand > 0)) moved = true;
    }
    if (moved) scheduleHeads();
  }, [fresh, loadedById, prefs, scheduleHeads]);
  const [expanded, setExpanded] = useState(() => new Set<string>());
  const toggleExpanded = useCallback((chainId: string, open: boolean) => setExpanded(current => {
    if (open === current.has(chainId)) return current;
    const next = new Set(current);
    if (open) next.add(chainId); else next.delete(chainId);
    return next;
  }), []);
  // Row ages ("4m") move on without a request.
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (!active) return;
    const timer = setInterval(() => setNow(Date.now()), 60_000);
    return () => clearInterval(timer);
  }, [active]);
  const [searchOpen, setSearchOpen] = useState(false);
  const filtered = prefs.filters.length > 0 || prefs.projects.length > 0;
  // The existing encrypted search API doesn't return delivery predicates.
  // Preserve remote search for the unfiltered flat view. A scoped search only
  // matches loaded rows, so remote hits cannot bypass the selected filters.
  const remoteAllowed = prefs.mode === 'none' && !filtered;
  const titles = useSelector(selectSearchChains) as Record<string, { decryptedTitle?: string }>;
  const unlocked = useSelector(selectIsVaultUnlocked);
  const [query, setQuery] = useState('');
  const trimmed = query.trim();
  const searchKey = JSON.stringify([userId, unlocked, trimmed, remoteAllowed]);
  const [remote, setRemote] = useState<{
    key: string; rows: HomeChainItem[] | null; state: 'searching' | 'stale' | 'error' | 'idle'; error?: string;
  } | null>(null);
  useEffect(() => {
    if (!remoteAllowed || !unlocked || trimmed.length < HOME_REMOTE_SEARCH_MIN_CHARS || !userId) {
      setRemote(null);
      return;
    }
    let cancelled = false;
    setRemote(null);
    const timer = setTimeout(() => {
      setRemote({ key: searchKey, rows: null, state: 'searching' });
      searchTaskChainsEncrypted(trimmed, userId, { limit: HOME_RECENT_CHAIN_LIMIT })
        .then(response => {
          if (!cancelled) setRemote({
            key: searchKey, rows: homeChainsFromSearchHits(response.hits, loaded),
            state: response.stale ? 'stale' : 'idle',
          });
        })
        .catch(error => {
          if (!cancelled) setRemote({ key: searchKey, rows: null, state: 'error', error: taskChainSearchErrorMessage(error) });
        });
    }, 150);
    return () => { cancelled = true; clearTimeout(timer); };
  }, [searchKey, trimmed, unlocked, userId, loaded, remoteAllowed]);
  const activeRemote = remoteAllowed && unlocked && remote?.key === searchKey ? remote : null;
  const remoteRows = activeRemote?.rows;
  const [allChains, setAllChains] = useState(() => {
    try { return localStorage.getItem(ALL_CHAINS_KEY) === '1'; } catch { return false; }
  });
  const toggleAllChains = () => setAllChains(current => {
    try { localStorage.setItem(ALL_CHAINS_KEY, current ? '0' : '1'); } catch { /* storage can be disabled */ }
    return !current;
  });
  // A search, or a project the user picked in the filter, always shows its chains.
  const hides = coordinatedProjectIds.size > 0 && !allChains && !trimmed && !prefs.projects.length;
  const displayed = groups
    .filter(group => !hides || prefs.mode !== 'project' || !coordinatedProjectIds.has(group.key.slice('project:'.length)))
    .map(source => {
      if (!hides) return { group: source, rows: trimmed ? remoteRows ?? filterHomeChains(source.items, trimmed, titles, Infinity) : source.items };
      const items = source.items.filter(chain => !coordinatedProjectIds.has(chain.projectId));
      const hidden = source.items.length - items.length;
      // The server's counts cover the hidden chains; the loaded rows' do not.
      const group: SidebarGroupPage = hidden ? { ...source, items, total: source.total - hidden, summary: undefined } : source;
      return { group, rows: items };
    });
  // The flat endpoint returns no groups when empty, but encrypted search may
  // still find an authorized hit (for example, on a bridge behind the Hub).
  const showRemoteOnly = Boolean(remoteRows?.length && !groups.length);

  const open = async (event: React.MouseEvent<HTMLAnchorElement>, chain: HomeChainItem) => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    // Group rows do not include a coordinator. Resolve only on selection,
    // through the same cache the destination pane uses, not the full chain detail.
    const coordinator = chain.coordinatorAgentInstanceId || (await dispatch(
      tasksApi.endpoints.fetchTaskChainConversation.initiate({ chainId: chain.chainId }, { subscribe: false }),
    )).data?.coordinatorAgentInstanceId;
    navigateToHash(buildRouteHash(coordinator ? chainConversationRoute(chain.chainId) : `/chains/${encodeURIComponent(chain.chainId)}`, ''));
    onNavigate?.();
  };
  const renderRow = (chain: HomeChainItem, groupKey = '') => {
    const route = chainConversationRoute(chain.chainId);
    return <SidebarChainRow key={chain.chainId} chainId={chain.chainId}
      title={titles[chain.chainId]?.decryptedTitle || chain.title}
      href={buildRouteHash(route, '')} updatedAt={chain.updatedAt}
      indicators={indicatorsFor(chain.chainId)} current={currentPath === route} currentPath={currentPath}
      hidden={hiddenForQuery(prefs, groupKey)} now={now}
      expanded={expanded.has(chain.chainId)} onToggle={open => toggleExpanded(chain.chainId, open)}
      onOpen={event => void open(event, chain)} onNavigate={onNavigate} />;
  };
  return (
    <section aria-label="Task chains" data-debug-id="sidebar-task-chains" className="mt-3 min-w-0 border-t border-subtle pt-2">
      <div className="mb-1 flex min-h-8 items-center justify-between gap-2 px-1.5">
        <h2 className="text-[11px] font-medium text-muted">{hides ? 'Other chains' : 'Task chains'}</h2>
        <div className="flex items-center">
          {coordinatedProjectIds.size ? (
            <IconButton icon={allChains ? 'eye' : 'eye-off'} size={mobile ? 'md' : 'sm'} data-debug-id="sidebar-chain-all-toggle"
              label={allChains ? 'Hide chains that are in a project' : 'Show chains that are in a project'} aria-pressed={allChains}
              onClick={toggleAllChains} className={allChains ? 'text-primary' : 'text-muted'} />
          ) : null}
          <IconButton icon="search" size={mobile ? 'md' : 'sm'} data-debug-id="sidebar-chain-search-toggle"
            label={searchOpen ? 'Hide task chain search' : 'Search task chains'} aria-expanded={searchOpen || Boolean(query)}
            onClick={() => { if (searchOpen) setQuery(''); setSearchOpen(!searchOpen); }}
            className={searchOpen || query ? 'text-primary' : 'text-muted'} />
          <SidebarChainFilters active={active} mobile={mobile} query={prefs} onChange={updatePrefs} />
        </div>
      </div>
      {searchOpen || query ? (
        <div className="relative mb-1.5">
          <Icon name="search" size={14} className="pointer-events-none absolute left-2.5 top-1/2 -translate-y-1/2 text-muted" />
          <input type="search" autoFocus aria-label={remoteAllowed ? 'Search task chains' : 'Search loaded task chains'}
            placeholder="Search task chains…" data-debug-id="sidebar-chain-search" value={query}
            onChange={event => setQuery(event.target.value)}
            onKeyDown={event => { if (event.key === 'Escape') { setQuery(''); setSearchOpen(false); } }}
            className="min-h-11 w-full min-w-0 rounded-lg border border-subtle bg-surface pl-8 pr-3 text-base text-primary placeholder:text-muted focus:border-accent focus:outline-none md:min-h-8 sm:text-[13px]" />
        </div>
      ) : null}
      {activeRemote && activeRemote.state !== 'idle' ? (
        <p role="status" className="px-2.5 py-2 text-xs text-muted">
          {activeRemote.state === 'searching' ? 'Searching unlocked Bridges…' : activeRemote.state === 'stale' ? 'Results may be stale.' : activeRemote.error}
        </p>
      ) : null}
      {state.status === 'loading' ? (
        <p role="status" className="px-2.5 py-3 text-sm text-muted">Loading task chains…</p>
      ) : state.status === 'error' ? (
        <div role="status" className="px-2.5 py-2 text-xs text-muted">
          <p>Could not load task chains.</p>
          <Retry onClick={reload} />
        </div>
      ) : showRemoteOnly ? (
        <ul aria-label="Task chains">{remoteRows?.map(chain => renderRow(chain))}</ul>
      ) : !displayed.some(({ rows }) => rows.length) && (trimmed || !displayed.some(({ group }) => group.nextCursor)) ? (
        <p data-debug-id="sidebar-chain-empty" className="px-2.5 py-3 text-sm text-muted">
          {trimmed && !remoteAllowed ? 'No matching loaded chains.' : trimmed || filtered ? 'No matching task chains.' : hides ? 'Every chain is in a project.' : 'No task chains yet.'}
        </p>
      ) : (
        <div className={prefs.mode === 'none' ? undefined : 'divide-y divide-subtle'}>
          {displayed.map(({ group, rows }) => {
            const key = prefs.mode + ':' + group.key;
            if (trimmed && !rows.length) return null;
            const label = prefs.mode === 'none' ? '' : group.key === 'pending' ? 'With pending work' :
              group.key === 'active_agents' ? 'With active agents' : group.label;
            // Every row loaded: count the live rows. Otherwise the server's count
            // covers the chains past the loaded page.
            const summary = !label ? '' : group.items.length >= group.total || !group.summary
              ? groupSummary(group.items.map(chain => indicatorsFor(chain.chainId)))
              : groupSummaryText(group.summary);
            return <ChainGroup key={key} group={group} label={label} summary={summary}
              collapsed={prefs.mode !== 'none' && collapsed.has(key)}
              toggle={() => setCollapsed(current => {
                const next = new Set(current);
                if (next.has(key)) next.delete(key);
                else next.add(key);
                return next;
              })}
              scrollRoot={scrollRoot} active={active && !trimmed} load={load}>
              {rows.map(chain => renderRow(chain, group.key))}
            </ChainGroup>;
          })}
        </div>
      )}
    </section>
  );
}

function Retry({ onClick }: { onClick: () => void }) {
  return <button type="button" data-debug-id="sidebar-chain-retry" onClick={onClick}
    className="min-h-11 rounded-xl px-3 text-sm text-accent hover:bg-neutral-soft">Retry</button>;
}

function ChainGroup({ group, label, summary, collapsed, toggle, scrollRoot, active, load, children }: {
  group: SidebarGroupPage;
  label: string;
  summary: string;
  collapsed: boolean;
  toggle: () => void;
  scrollRoot: HTMLElement | null;
  active: boolean;
  load: (key: string, cursor: string, explicitRetry?: boolean) => void;
  children: React.ReactNode;
}) {
  const bodyId = useId();
  const sentinel = useRef<HTMLDivElement>(null);
  const { key, nextCursor, paging, pageError } = group;
  const scrollable = Boolean(label && (group.total > 5 || group.items.length > 5));
  const observe = active && !collapsed && !paging && !pageError && Boolean(nextCursor);
  useEffect(() => {
    const node = sentinel.current;
    if (!observe || !nextCursor || !scrollRoot || !node || typeof IntersectionObserver === 'undefined') return;
    let observing = true;
    const observer = new IntersectionObserver(entries => {
      if (observing && entries.some(entry => entry.isIntersecting && entry.intersectionRatio > 0)) load(key, nextCursor);
    }, { root: scrollRoot, threshold: 1 });
    observer.observe(node);
    return () => { observing = false; observer.disconnect(); };
  }, [observe, scrollRoot, key, nextCursor, load]);

  return (
    <div data-chain-group={key}>
      {label ? (
        <button type="button" id={bodyId + '-label'} data-debug-id={'sidebar-chain-group-toggle-' + key}
          aria-expanded={!collapsed} aria-controls={bodyId} onClick={toggle}
          className="flex min-h-11 w-full items-center gap-1 rounded-md px-1.5 text-left text-[11px] text-muted hover:bg-neutral-soft md:min-h-7">
          <Icon name={collapsed ? 'chevron-right' : 'chevron-down'} size={12} />
          <span className="min-w-0 truncate font-medium"><VaultText value={label} fallback={key} /></span>
          <span className="shrink-0 tabular-nums">· {group.total}</span>
          {summary ? <span data-debug-id={'sidebar-chain-group-summary-' + key} className="ml-auto shrink-0 pl-2">{summary}</span> : null}
        </button>
      ) : null}
      <div id={bodyId} hidden={collapsed}
        tabIndex={scrollable ? 0 : undefined} role={scrollable ? 'region' : undefined}
        aria-labelledby={scrollable ? bodyId + '-label' : undefined}
        // On a phone the drawer scrolls as one list: no scroll area inside it.
        className={scrollable ? 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-accent md:max-h-[14.25rem] md:overflow-y-auto' : undefined}>
        {!collapsed ? (
          <>
            <ul aria-labelledby={label ? bodyId + '-label' : undefined} aria-label={label ? undefined : 'Task chains'} aria-busy={paging}
              className="space-y-px">{children}</ul>
            {paging ? <p role="status" className="flex items-center gap-1.5 px-2.5 py-2 text-xs text-muted"><Icon name="refresh" size={12} className="motion-safe:animate-spin" />Loading more chains…</p> : null}
            {pageError && nextCursor ? (
              <div role="status" className="px-2.5 py-2 text-xs text-muted">
                <p>Could not load more task chains.</p>
                <Retry onClick={() => load(key, nextCursor, true)} />
              </div>
            ) : null}
            {observe ? <div ref={sentinel} data-debug-id="sidebar-chain-sentinel" aria-hidden="true" className="h-px" /> : null}
          </>
        ) : null}
      </div>
    </div>
  );
}
