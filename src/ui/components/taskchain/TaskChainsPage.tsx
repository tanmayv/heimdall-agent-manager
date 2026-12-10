/**
 * TaskChainsPage — `/chains` and `/chains/:chainId`.
 * ------------------------------------------------------------------
 * `/chains` is the collection layout shared with Apps, Actions, Projects,
 * Knowledge and Issues: chains as wide cards with ticket progress, the number
 * waiting for the user's review, and who coordinates them. `/chains/:chainId`
 * shows one chain's ticket board on its own page.
 *
 * Without a project filter the grouped endpoint previews a few chains per
 * project; a project with more offers "Show all", which switches to that
 * project's paged list.
 */
import React, { useCallback, useEffect, useMemo, useState } from 'react';
import {
  Alert,
  Button,
  CollectionFilterGroup,
  CollectionFilterOption,
  CollectionGrid,
  CollectionPage,
  EmptyState,
  IconButton,
  Text,
  useCollectionView,
  useViewport,
} from '@ui';
import { buildRouteHash } from '../../utils/appLocation';
import CreateChainModal from './CreateChainModal';
import WorkflowDefinitionsModal from './WorkflowDefinitionsModal';
import ChainCard from './ChainCard';
import {
  useFetchTaskChainGroupsQuery,
  useFetchTaskChainProjectPageQuery,
  useLazyFetchTaskChainProjectPageQuery,
  useUpdateTaskChainMutation,
  type ChainListItem,
  type ChainProjectGroup,
} from '../../api/endpoints/tasks';
import { useListProjectsQuery, type Project } from '../../api/endpoints/projects';
import { useArchivedProjectIds } from '../projects/projectModel';
import { TaskChainOverview } from './TaskChainOverview';
import { useSelector } from 'react-redux';
import { selectIsVaultUnlocked, getActiveVaultKey } from '../../store/vaultSlice';
import { decryptProjectList } from '../../utils/vaultProjects';
import { decryptChainList } from '../../utils/vaultChains';
import { isVaultArmored } from '../../utils/vaultContent';
import { replaceVaultTokens } from '../../utils/vaultCrypto.ts';
import { chainConversationRoute } from '../../utils/paneTarget.ts';

interface TaskChainsPageProps {
  chainId?: string;
  // Optional deep-link target task (from '/chains/:chainId/tasks/:taskId'); the
  // chain view auto-opens + scrolls to it. Undefined for the plain chain route.
  taskId?: string;
  isMobile?: boolean;
}

function shellHash(path: string): string {
  return buildRouteHash(path, '');
}

// Page size for a project's paged list (project filter on). Without the filter
// the grouped endpoint previews up to 5 chains per project.
const PAGE_SIZE = 20;

export type ChainTab = 'all' | 'active' | 'needs-you' | 'completed' | 'archived';

const STATUS_TABS: { value: ChainTab; label: string }[] = [
  { value: 'all', label: 'All' },
  { value: 'active', label: 'Active' },
  { value: 'needs-you', label: 'Needs you' },
  { value: 'completed', label: 'Completed' },
  { value: 'archived', label: 'Archived' },
];

/** Whether a chain belongs under a status tab. "Needs you" is any open chain with tickets waiting for the user. */
export function chainMatchesTab(chain: Pick<ChainListItem, 'status' | 'userValidationCount'>, tab: ChainTab): boolean {
  if (tab === 'needs-you') return chain.status !== 'archived' && (chain.userValidationCount || 0) > 0;
  if (tab === 'all') return true;
  return chain.status === tab;
}

/** Pinned first, then most recently updated. */
export function sortChains(chains: ChainListItem[]): ChainListItem[] {
  return [...chains].sort((a, b) => Number(b.isPinned) - Number(a.isPinned) || String(b.updatedAt).localeCompare(String(a.updatedAt)));
}

/**
 * What a click on a chain row does (Tickets plan REQ-UI-5, supersedes REQ-TCUI-2):
 * a chain with a coordinator opens its chain-addressed conversation
 * (`/conversations/chain:<id>`, REQ-TV2-7), where the aux Tasks tab already
 * shows the chain. On desktop it goes to `?panel=tasks`; on mobile it goes to the
 * plain conversation route and the sidebar closes. A chain without a coordinator
 * has no chat to open, so the card opens the chain's own page.
 */
export function chainRowPrimaryAction(
  chainId: string,
  coordinatorInstanceId: string,
  isMobile: boolean,
): { kind: 'conversation'; href: string; closeSidebar: boolean } | { kind: 'select' } {
  const id = String(coordinatorInstanceId || '').trim();
  if (!id || !String(chainId || '').trim()) return { kind: 'select' };
  const route = chainConversationRoute(chainId);
  return isMobile
    ? { kind: 'conversation', href: shellHash(route), closeSidebar: true }
    : { kind: 'conversation', href: shellHash(`${route}?panel=tasks`), closeSidebar: false };
}


export const TaskChainsPage: React.FC<TaskChainsPageProps> = ({ chainId: routeChainId, taskId: focusTaskId, isMobile }) => {
  const viewport = useViewport();
  const isMobileViewport = isMobile ?? viewport === 'mobile';
  const selectedChainId = routeChainId || '';

  const [tab, setTab] = useState<ChainTab>('active');
  const [filterProjectId, setFilterProjectId] = useState<string>('');
  const [filterKind, setFilterKind] = useState<'all' | 'ticket' | 'workflow'>('all');
  const [pinnedOnly, setPinnedOnly] = useState(false);
  // Roughly half of real chains carry no tickets yet and have nothing to show, so
  // the list hides them by default; the filter brings them back.
  const [onlyWithTasks, setOnlyWithTasks] = useState<boolean>(true);
  const [showArchivedProjects, setShowArchivedProjects] = useState<boolean>(false);
  const [searchQuery, setSearchQuery] = useState<string>('');
  const [showCreateChainModal, setShowCreateChainModal] = useState(false);
  const [showWorkflowDefsModal, setShowWorkflowDefsModal] = useState(false);
  const [view, setView] = useCollectionView('chains');

  const shouldIncludeArchived = showArchivedProjects || tab === 'archived' || tab === 'all';
  const listing = !selectedChainId;

  const groupsQuery = useFetchTaskChainGroupsQuery(
    { hasTasks: onlyWithTasks, includeArchived: shouldIncludeArchived },
    { skip: !listing || Boolean(filterProjectId) },
  );
  const projectPageQuery = useFetchTaskChainProjectPageQuery(
    { projectId: filterProjectId, limit: PAGE_SIZE, hasTasks: onlyWithTasks, includeArchived: shouldIncludeArchived },
    { skip: !listing || !filterProjectId },
  );
  const projectsQuery = useListProjectsQuery(undefined, { skip: !listing });
  const archivedProjectIds = useArchivedProjectIds();
  const [updateTaskChain] = useUpdateTaskChainMutation();

  const setChainStatus = async (chainId: string, status: 'archived' | 'active') => {
    try {
      await updateTaskChain({ chainId, status }).unwrap();
    } catch (err: any) {
      console.error(`Failed to set task chain ${chainId} to ${status}:`, err);
    }
  };

  const projects: Project[] = useMemo(() => {
    const list: Project[] = projectsQuery.data?.projects || [];
    if (showArchivedProjects) return list;
    return list.filter((p) => !archivedProjectIds.has(p.project_id));
  }, [projectsQuery.data, showArchivedProjects, archivedProjectIds]);

  const isUnlocked = useSelector(selectIsVaultUnlocked);
  const [decryptedProjects, setDecryptedProjects] = useState<Project[]>(projects);

  useEffect(() => {
    let active = true;
    const activeKey = getActiveVaultKey();
    if (!isUnlocked || !activeKey) {
      setDecryptedProjects(projects.map((p) => ({ ...p, name: p.name ? replaceVaultTokens(p.name, '[Encrypted]') : p.name })));
      return;
    }
    decryptProjectList(projects, activeKey).then((res) => {
      if (active) setDecryptedProjects(res);
    });
    return () => {
      active = false;
    };
  }, [projects, isUnlocked]);

  /* ---------------- Paging within one project ----------------
   * With a project filter on, the per-project cursor endpoint pages the rest in.
   * Extra pages accumulate here and reset when the first page changes. */
  const [extra, setExtra] = useState<ChainListItem[]>([]);
  const [cursor, setCursor] = useState('');
  const [hasMore, setHasMore] = useState(false);
  const [loadMorePage, { isFetching: loadingMore }] = useLazyFetchTaskChainProjectPageQuery();
  useEffect(() => {
    setExtra([]);
    setCursor(projectPageQuery.data?.nextCursor || '');
    setHasMore(Boolean(projectPageQuery.data?.hasMore));
  }, [filterProjectId, projectPageQuery.data]);

  const onLoadMore = async () => {
    try {
      const res = await loadMorePage({
        projectId: filterProjectId,
        limit: PAGE_SIZE,
        cursor,
        hasTasks: onlyWithTasks,
        includeArchived: shouldIncludeArchived,
      }).unwrap();
      setExtra((prev) => [...prev, ...(res.chains || [])]);
      setCursor(res.nextCursor || '');
      setHasMore(Boolean(res.hasMore));
    } catch {
      // Leave the button in place so the user can retry.
      setHasMore(true);
    }
  };

  const rawGroups: ChainProjectGroup[] = useMemo(() => {
    const raw = filterProjectId
      ? (projectPageQuery.data ? [projectPageQuery.data] : [])
      : (groupsQuery.data?.groups || []);
    if (!showArchivedProjects) {
      return raw.filter((g) => !g.projectId || !archivedProjectIds.has(g.projectId));
    }
    return raw;
  }, [filterProjectId, projectPageQuery.data, groupsQuery.data, showArchivedProjects, archivedProjectIds]);

  const allChains = useMemo(() => [...rawGroups.flatMap((g) => g.chains), ...extra], [rawGroups, extra]);

  // Chain titles are vault-encrypted, so search must match the DECRYPTED title.
  // Titles that cannot be read (vault locked) are absent, so those chains match
  // on chainId only.
  const [titleByChainId, setTitleByChainId] = useState<Record<string, string>>({});
  useEffect(() => {
    let active = true;
    const activeKey = getActiveVaultKey();
    if (!isUnlocked || !activeKey) {
      const plain: Record<string, string> = {};
      for (const chain of allChains) {
        const raw = String(chain.title || '');
        if (raw && !isVaultArmored(raw)) plain[chain.chainId] = raw;
      }
      setTitleByChainId(plain);
      return;
    }
    decryptChainList(allChains, activeKey)
      .then((list) => {
        if (!active) return;
        const next: Record<string, string> = {};
        for (const chain of list) {
          const title = String(chain.title || '');
          if (title && !isVaultArmored(title)) next[chain.chainId] = title;
        }
        setTitleByChainId(next);
      })
      .catch(() => {
        if (active) setTitleByChainId({});
      });
    return () => {
      active = false;
    };
  }, [allChains, isUnlocked]);

  const normalizedQuery = searchQuery.trim().toLowerCase();
  const matchesSearch = useCallback(
    (chain: ChainListItem) => {
      if (!normalizedQuery) return true;
      if (chain.chainId.toLowerCase().includes(normalizedQuery)) return true;
      const title = titleByChainId[chain.chainId];
      return Boolean(title) && title.toLowerCase().includes(normalizedQuery);
    },
    [normalizedQuery, titleByChainId],
  );

  const visible = useMemo(
    () =>
      sortChains(
        allChains.filter(
          (c) =>
            matchesSearch(c) &&
            chainMatchesTab(c, tab) &&
            (!pinnedOnly || c.isPinned) &&
            (filterKind === 'all' || (filterKind === 'workflow') === (c.kind === 'workflow')),
        ),
      ),
    [allChains, matchesSearch, tab, pinnedOnly, filterKind],
  );

  // Projects whose preview holds only part of their chains: offer the full list.
  const truncatedGroups = filterProjectId ? [] : rawGroups.filter((g) => g.hasMore && g.projectId);

  const isLoading = filterProjectId ? projectPageQuery.isLoading : groupsQuery.isLoading;
  const error = filterProjectId ? projectPageQuery.error : groupsQuery.error;

  const openChainPage = (chainId: string) => {
    window.location.hash = shellHash(`/chains/${encodeURIComponent(chainId)}`);
  };
  const openChain = (chain: ChainListItem) => {
    const primary = chainRowPrimaryAction(chain.chainId, chain.coordinatorAgentInstanceId, isMobileViewport);
    if (primary.kind === 'conversation') {
      window.location.hash = primary.href;
      if (primary.closeSidebar) window.dispatchEvent(new CustomEvent('heimdall:close-sidebar'));
      return;
    }
    openChainPage(chain.chainId);
  };

  const modals = (
    <>
      <CreateChainModal
        isOpen={showCreateChainModal}
        onClose={() => setShowCreateChainModal(false)}
        projects={decryptedProjects}
        defaultProjectId={filterProjectId}
        onCreated={(newChainId) => {
          setShowCreateChainModal(false);
          openChainPage(newChainId);
        }}
      />
      <WorkflowDefinitionsModal
        isOpen={showWorkflowDefsModal}
        onClose={() => setShowWorkflowDefsModal(false)}
        onRunCreated={(newChainId) => {
          setShowWorkflowDefsModal(false);
          openChainPage(newChainId);
        }}
      />
    </>
  );

  if (selectedChainId) {
    return (
      <div data-debug-id="task-chains-detail-pane" className="flex h-full min-h-0 w-full min-w-0 flex-1 flex-col">
        <TaskChainOverview
          // Keyed by chain: switching chains only changes the hash, so without a
          // key React reuses the overview and keeps the previous chain's task open.
          key={selectedChainId}
          chainId={selectedChainId}
          focusTaskId={focusTaskId}
          isMobile={isMobile}
          onClose={() => { window.location.hash = shellHash('/chains'); }}
        />
      </div>
    );
  }

  const filterCount = (filterProjectId ? 1 : 0) + (filterKind !== 'all' ? 1 : 0) + (pinnedOnly ? 1 : 0) + (onlyWithTasks ? 0 : 1) + (showArchivedProjects ? 1 : 0);

  return (
    <div data-debug-id="task-chains-page" className="flex w-full min-w-0 flex-1 flex-col">
      <CollectionPage
        title="Task chains"
        debugIdPrefix="task-chains"
        tabs={STATUS_TABS.map((entry) => ({ value: entry.value, label: entry.label, debugId: `task-chains-filter-status-${entry.value}` }))}
        activeTab={tab}
        onTabChange={(next) => setTab(next as ChainTab)}
        tabsLabel="Filter chains by status"
        searchQuery={searchQuery}
        onSearchChange={setSearchQuery}
        searchPlaceholder="Search chains…"
        searchDebugId="task-chains-search-input"
        filters={<>
          <CollectionFilterGroup label="Project">
            {[{ project_id: '', name: 'All projects' } as Project, ...decryptedProjects].map((p) => (
              <CollectionFilterOption key={p.project_id || 'all'} selected={filterProjectId === p.project_id}
                onSelect={() => setFilterProjectId(p.project_id)} data-debug-id={`task-chains-project-filter-${p.project_id || 'all'}`}>
                {p.name || p.project_id}
              </CollectionFilterOption>
            ))}
          </CollectionFilterGroup>
          <CollectionFilterGroup label="Kind">
            {([['all', 'Any'], ['ticket', 'Tickets'], ['workflow', 'Workflows']] as const).map(([value, label]) => (
              <CollectionFilterOption key={value} selected={filterKind === value} onSelect={() => setFilterKind(value)}
                data-debug-id={`task-chains-kind-filter-${value}`}>{label}</CollectionFilterOption>
            ))}
          </CollectionFilterGroup>
          <CollectionFilterGroup label="Show">
            <CollectionFilterOption selected={pinnedOnly} onSelect={() => setPinnedOnly(!pinnedOnly)} data-debug-id="task-chains-pinned-filter">Pinned only</CollectionFilterOption>
            <CollectionFilterOption selected={onlyWithTasks} onSelect={() => setOnlyWithTasks(!onlyWithTasks)} data-debug-id="task-chains-has-tasks-filter">Only chains with tickets</CollectionFilterOption>
            <CollectionFilterOption selected={showArchivedProjects} onSelect={() => setShowArchivedProjects(!showArchivedProjects)} data-debug-id="task-chains-include-archived-filter">Include archived projects</CollectionFilterOption>
          </CollectionFilterGroup>
        </>}
        activeFilterCount={filterCount}
        onClearFilters={() => { setFilterProjectId(''); setFilterKind('all'); setPinnedOnly(false); setOnlyWithTasks(true); setShowArchivedProjects(false); }}
        view={view}
        onViewChange={setView}
        extraActions={
          <IconButton icon="gear" label="Workflows" variant="ghost" size="sm" data-debug-id="task-chains-workflows-btn" onClick={() => setShowWorkflowDefsModal(true)} />
        }
        addLabel="New task chain"
        onAdd={() => setShowCreateChainModal(true)}
        loading={isLoading}
        error={error ? (
          <Alert tone="danger" title="Couldn't load task chains" data-debug-id="task-chains-error">
            {String((error as any)?.error || (error as any)?.message || error)}
          </Alert>
        ) : undefined}
      >
        {visible.length === 0 ? (
          <EmptyState
            data-debug-id="task-chains-empty-state"
            icon="tasks"
            title={normalizedQuery ? 'No task chains match your search' : 'No task chains here'}
            description={normalizedQuery || filterCount || tab !== 'all'
              ? 'Try another tab, or clear the search and filters.'
              : 'Task chains appear here once a coordinator starts a multi-agent workflow.'}
          />
        ) : (
          <CollectionGrid columns="xl" view={view} label="Task chains" data-debug-id="task-chains-list-column">
            {visible.map((chain) => (
              <ChainCard
                key={chain.chainId}
                chain={chain}
                href={shellHash(`/chains/${encodeURIComponent(chain.chainId)}`)}
                onOpen={() => openChain(chain)}
                onOpenBoard={chain.coordinatorAgentInstanceId ? () => openChainPage(chain.chainId) : undefined}
                onArchive={() => void setChainStatus(chain.chainId, 'archived')}
                onRestore={() => void setChainStatus(chain.chainId, 'active')}
              />
            ))}
          </CollectionGrid>
        )}

        {filterProjectId && hasMore ? (
          <div>
            <Button size="sm" variant="secondary" loading={loadingMore} data-debug-id={`task-chains-load-more-${filterProjectId}`} onClick={() => void onLoadMore()}>
              Load more
            </Button>
          </div>
        ) : null}

        {truncatedGroups.length ? (
          <div data-debug-id="task-chains-more-in-projects" className="flex flex-wrap items-center gap-2">
            <Text as="span" role="body-sm" tone="muted">This view shows each project&apos;s latest chains. Show all in</Text>
            {truncatedGroups.map((g) => (
              <Button key={g.projectId} size="sm" variant="ghost" data-debug-id={`task-chains-load-more-${g.projectId}`} onClick={() => setFilterProjectId(g.projectId)}>
                {decryptedProjects.find((p) => p.project_id === g.projectId)?.name || g.projectName || g.projectId}
              </Button>
            ))}
          </div>
        ) : null}
      </CollectionPage>
      {modals}
    </div>
  );
};

export default TaskChainsPage;
