/**
 * ProjectListPage — `/projects`.
 * ------------------------------------------------------------------
 * The collection layout shared with Apps, Actions, Issues, Knowledge and Task
 * chains: serif heading, underline tabs with icon actions on the right, and
 * projects as cards in a grid. A card opens the full project page.
 *
 * What is specific to projects:
 *
 *  1. **The tab and the filter are applied in the BROWSER.** `GET /api/v1/projects`
 *     takes `limit` and `cursor` and nothing else (`project_handlers.odin:15-25`).
 *     When a tab has nothing in the rows loaded so far but the stream has more,
 *     the page keeps pulling (bounded by `FILTER_PAGE_CAP`) and then OFFERS to
 *     keep going, instead of showing an empty state that would be a lie.
 *
 *  2. **Archive confirms; Unarchive does not.** Archive says what it does and
 *     does not do to the project's chains and agents. Unarchive only puts a
 *     project back in the Active list, so it runs at once.
 */
import React from 'react';
import {
  Alert,
  Button,
  CollectionFilterGroup,
  CollectionFilterOption,
  CollectionGrid,
  CollectionPage,
  EmptyState,
  Modal,
  ModalBody,
  ModalFooter,
  Text,
  Toast,
  useCollectionView,
  useInfiniteList,
} from '@ui';
import ProjectCard from './ProjectCard';
import { NewProjectModal } from './NewProjectModal';
import { startProjectCoordinator } from './newProject';
import { getRouteSearch } from '../../utils/appLocation';
import {
  fetchProjectPage,
  searchProjectPage,
  projectErrorText,
  useArchiveProjectMutation,
  useUnarchiveProjectMutation,
  type ProjectHit,
  type ProjectRecord,
} from '../../api/endpoints/projects';
import {
  FILTER_PAGE_CAP,
  PROJECT_TABS,
  archiveConfirmBody,
  hasActiveFilters,
  listCrumbs,
  matchesTab,
  matchesVcsFilter,
  navigateTo,
  parseProjectListUrl,
  projectEditHref,
  projectListHref,
  projectTitle,
  projectViewHref,
  rememberRow,
  replaceListSearch,
  takeRememberedRow,
  type ProjectListUrlState,
  type ProjectTab,
  type ProjectVerb,
} from './projectModel';

/** The list endpoint's default page size, and search's maximum — they agree at 50. */
const PAGE_SIZE = 50;
/** The search box is debounced before the list is replaced. */
const SEARCH_DEBOUNCE_MS = 250;

type ToastEntry = {
  id: string;
  tone: 'success' | 'danger' | 'info';
  title: string;
  message?: string;
};

/** `startNew` is the `/projects/new` link: the list with the New project form open over it. */
export default function ProjectListPage({ startNew = false }: { startNew?: boolean }) {
  const [creating, setCreating] = React.useState(startNew);
  const [view, setView] = useCollectionView('projects');

  /* ---------------- URL state ---------------- */
  const [urlState, setUrlState] = React.useState<ProjectListUrlState>(() =>
    parseProjectListUrl(getRouteSearch()),
  );
  const tab: ProjectTab = urlState.tab || 'active';
  const searching = Boolean(urlState.q);

  const applyUrlState = React.useCallback((next: ProjectListUrlState) => {
    setUrlState(next);
    replaceListSearch(next);
  }, []);

  /* ---------------- Legacy deep links ----------------
   * The old surface addressed a project as `#/projects?projectId=<id>` rather than
   * as a route. Those links are in the wild (and were in the app until this page
   * replaced it), so the query form is translated to the real route once, on
   * mount, with `replace` — a redirect the user can back out of would trap them. */
  React.useEffect(() => {
    const legacy = new URLSearchParams(getRouteSearch().replace(/^\?/, '')).get('projectId');
    if (!legacy) return;
    window.location.replace(`${window.location.pathname}${window.location.search}#${projectViewHref(legacy).replace(/^#/, '')}`);
  }, []);

  /* ---------------- Search ---------------- */
  const [queryInput, setQueryInput] = React.useState(urlState.q);
  React.useEffect(() => {
    if (queryInput === urlState.q) return undefined;
    const timer = window.setTimeout(() => {
      applyUrlState({ ...urlState, q: queryInput });
    }, SEARCH_DEBOUNCE_MS);
    return () => window.clearTimeout(timer);
  }, [queryInput, urlState, applyUrlState]);
  const querySettling = queryInput.trim() !== urlState.q.trim();

  /* ---------------- The two data paths ----------------
   * A query does not filter the list — it REPLACES it: different rows, score order
   * instead of `created_at`, and a reduced row shape with no state on it. Only one
   * hook is ever enabled.
   *
   * Note the list's `resetKey`: it is CONSTANT. The tab and the VCS filter are
   * applied client-side, so changing either must not throw away rows that are
   * already loaded and correct. */
  const list = useInfiniteList<ProjectRecord>({
    fetchPage: ({ cursor, signal }) => fetchProjectPage({ limit: PAGE_SIZE, cursor, signal }),
    getItemId: (row) => row.projectId,
    // Projects key on `created_at` server-side, but that field is never serialised
    // (`project_handlers.odin:77-79`) — so the hook is given `updated_at`, the one
    // timestamp on the wire, purely to tell "this row changed" from "this row is
    // the same" when probing for the N-new pill. The CURSOR itself comes from the
    // page envelope, so paging is unaffected.
    getCursorValue: (row) => row.updatedAt,
    resetKey: 'projects',
    enabled: !searching,
  });

  const search = useInfiniteList<ProjectHit>({
    fetchPage: ({ cursor, signal }) => searchProjectPage({ q: urlState.q, limit: PAGE_SIZE, cursor, signal }),
    getItemId: (hit) => hit.id,
    resetKey: urlState.q,
    enabled: searching,
  });

  const active = searching ? search : list;

  /* ---------------- Client-side tab + filter ---------------- */
  const visibleRows = React.useMemo(
    () => list.items.filter((row) => matchesTab(row, tab) && matchesVcsFilter(row, urlState.vcs)),
    [list.items, tab, urlState.vcs],
  );

  /**
   * Chase rows for the current tab/filter.
   *
   * Because the filter is client-side, "no rows" and "no rows YET" look identical
   * after one page: an archived project could be the 300th row of the stream. So
   * while the filtered view is empty and the stream has more, keep pulling — up to
   * `FILTER_PAGE_CAP` pages, after which the user is offered the choice rather
   * than the page spending their bandwidth silently.
   */
  const [autoPages, setAutoPages] = React.useState(0);
  React.useEffect(() => {
    setAutoPages(0);
  }, [tab, urlState.vcs]);
  React.useEffect(() => {
    if (searching) return;
    if (visibleRows.length > 0) return;
    if (!list.hasMore || list.isPaging || list.isLoadingInitial || list.pagingError) return;
    if (autoPages >= FILTER_PAGE_CAP) return;
    setAutoPages((prev) => prev + 1);
    list.loadMore();
  }, [autoPages, list, searching, visibleRows.length]);

  /** True when the tab looks empty only because the stream has not been walked. */
  const moreToSearch = !searching && visibleRows.length === 0 && list.hasMore;

  /* ---------------- Live updates ----------------
   * Projects have no WS stream, so the list re-probes on refocus. Loaded rows hold
   * their position; anything new or changed surfaces as a pill the user applies. */
  React.useEffect(() => {
    if (searching) return undefined;
    const onFocus = () => list.refresh();
    window.addEventListener('focus', onFocus);
    return () => window.removeEventListener('focus', onFocus);
  }, [list, searching]);

  /* ---------------- Scroll restoration ---------------- */
  const restoredRef = React.useRef(false);
  React.useEffect(() => {
    if (restoredRef.current) return;
    restoredRef.current = true;
    const rowId = takeRememberedRow();
    if (!rowId || searching) return;
    void list.restoreToId(rowId).then((outcome) => {
      if (outcome !== 'found') return;
      window.requestAnimationFrame(() => {
        const node = document.querySelector(`[data-project-row="${CSS.escape(rowId)}"]`);
        node?.scrollIntoView({ block: 'center' });
      });
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  React.useEffect(() => {
    if (!list.restoreNotice) return undefined;
    const dismiss = () => list.dismissRestoreNotice();
    window.addEventListener('scroll', dismiss, { capture: true, once: true });
    return () => window.removeEventListener('scroll', dismiss, { capture: true });
  }, [list]);

  /* ---------------- Toasts ---------------- */
  const [toasts, setToasts] = React.useState<ToastEntry[]>([]);
  const pushToast = React.useCallback((entry: Omit<ToastEntry, 'id'>) => {
    const id = `project-toast-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
    setToasts((prev) => [...prev.slice(-2), { ...entry, id }]);
  }, []);
  const dismissToast = React.useCallback((id: string) => {
    setToasts((prev) => prev.filter((entry) => entry.id !== id));
  }, []);

  /* ---------------- Archive ---------------- */
  const [confirm, setConfirm] = React.useState<{ id: string } | null>(null);
  const [busyRow, setBusyRow] = React.useState('');

  const [archiveProject] = useArchiveProjectMutation();
  const [unarchiveProject] = useUnarchiveProjectMutation();

  // Unarchive is the safe direction, so it runs at once with no confirm.
  const runUnarchive = React.useCallback(
    async (projectId: string) => {
      setBusyRow(projectId);
      try {
        const saved = await unarchiveProject({ projectId }).unwrap();
        list.patchItem(projectId, (prev) => ({ ...prev, state: 'active', updatedAt: String((saved as any)?.updated_at || prev.updatedAt) }));
        pushToast({ tone: 'success', title: 'Project unarchived' });
      } catch (err) {
        pushToast({ tone: 'danger', title: "Couldn't unarchive this project", message: projectErrorText(err) });
      } finally {
        setBusyRow('');
      }
    },
    [unarchiveProject, list, pushToast],
  );

  const runArchive = React.useCallback(
    async (projectId: string) => {
      const saved = await archiveProject({ projectId }).unwrap();
      const record = saved && typeof saved === 'object' ? saved : null;
      if (record) {
        // Patch IN PLACE with the server's own record, so the new Archived pill
        // appears where the row already sits. The row does not jump, even though
        // the write moved it in the server's order.
        list.patchItem(projectId, (prev) => ({ ...prev, state: 'archived', updatedAt: String((record as any).updated_at || prev.updatedAt) }));
      }
    },
    [archiveProject, list],
  );

  /* ---------------- Filters ---------------- */
  const filtersActive = hasActiveFilters(urlState);
  const activeFilterCount = urlState.vcs ? 1 : 0;
  const clearFilters = () => applyUrlState({ ...urlState, vcs: '' });

  /* ---------------- Empty states ---------------- */
  function emptyState(): React.ReactNode {
    if (searching) {
      return (
        <EmptyState
          data-debug-id="project-empty-query"
          icon="search"
          title={`No projects match “${urlState.q}”`}
          // Says what IS searched, so a miss reads as a miss rather than as a
          // broken search: the index covers name, id, slug, repo URL and vcs kind
          // — but NOT the description (`search_repo_sqlite.odin:708-722`).
          description="Search covers project names, paths and repository URLs — not descriptions."
          action={<Button variant="secondary" onClick={() => { setQueryInput(''); applyUrlState({ ...urlState, q: '' }); }}>Clear search</Button>}
        />
      );
    }
    if (filtersActive) {
      return (
        <EmptyState
          data-debug-id="project-empty-filters"
          icon="layers"
          title="No projects match this filter"
          description="Try a different version-control kind, or clear the filter."
          action={<Button variant="secondary" onClick={clearFilters}>Clear filter</Button>}
        />
      );
    }
    if (tab === 'archived') {
      return (
        <EmptyState
          data-debug-id="project-empty-archived"
          icon="folder"
          title="Nothing archived"
          description="Archiving takes a project out of the Active list without deleting it or touching its chains and agents."
        />
      );
    }
    return (
      <EmptyState
        data-debug-id="project-empty-first-run"
        icon="grid"
        title="No projects yet"
        description="A project points Ninjy at a folder on your machines. Everything an agent does — chains, conversations, memory — hangs off one."
        action={<Button variant="primary" onClick={() => setCreating(true)}>New project</Button>}
      />
    );
  }

  /* ---------------- The list foot ---------------- */
  const footer = (
    <div>
      {active.isPaging ? (
        <div data-debug-id="project-paging-skeleton" aria-hidden="true" className="flex flex-col gap-2 py-3">
          {[0, 1, 2].map((i) => (
            <div key={i} className="h-5 w-full animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
          ))}
        </div>
      ) : null}
      {active.pagingError ? (
        // A paging failure never destroys the rows already loaded.
        <div data-debug-id="project-paging-error" className="py-3">
          <Alert tone="danger" title="Couldn't load more projects">
            <div className="flex items-center gap-3">
              <span>{projectErrorText(active.pagingError)}</span>
              <Button size="sm" variant="secondary" onClick={() => active.loadMore()}>Retry</Button>
            </div>
          </Alert>
        </div>
      ) : null}
      {active.hasMore && !active.pagingError ? (
        <div ref={active.sentinelRef} data-debug-id="project-scroll-sentinel" className="h-px w-full" />
      ) : null}
    </div>
  );

  /* ---------------- Cards ---------------- */
  const openProject = React.useCallback(
    (projectId: string) => {
      if (!projectId) return;
      rememberRow(projectId);
      navigateTo(projectViewHref(projectId, urlState));
    },
    [urlState],
  );

  const onVerb = React.useCallback(
    (target: ProjectRecord, verb: ProjectVerb) => {
      if (verb === 'edit') {
        rememberRow(target.projectId);
        navigateTo(projectEditHref(target.projectId));
        return;
      }
      if (verb === 'unarchive') {
        void runUnarchive(target.projectId);
        return;
      }
      setConfirm({ id: target.projectId });
    },
    [runUnarchive],
  );

  let body: React.ReactNode;
  if (active.isLoadingInitial) {
    body = (
      <div role="status" aria-live="polite" aria-busy="true" data-debug-id="project-list-skeleton">
        <span className="sr-only">Loading projects…</span>
        <CollectionGrid columns="md" view={view}>
          {[0, 1, 2, 3, 4, 5].map((i) => (
            <li key={i} className="ui-collection-card">
              <div className="h-4 w-2/3 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
              <div className="h-3 w-5/6 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
              <div className="h-3 w-1/3 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
            </li>
          ))}
        </CollectionGrid>
      </div>
    );
  } else if (searching) {
    body = search.items.length === 0 ? emptyState() : (
      <CollectionGrid
        columns="md"
        view={view}
        label="Project search results"
        data-debug-id="project-search-rows"
        className={querySettling ? 'opacity-60' : undefined}
      >
        {search.items.map((hit) => (
          // A search hit carries a label, slug and VCS kind and nothing else, so
          // it renders through the same card with only the fields it has.
          <ProjectCard
            key={hit.id}
            row={{
              projectId: hit.id,
              name: hit.label,
              slug: hit.slug,
              description: '',
              repoUrl: '',
              vcsKind: hit.vcsKind,
              defaultPath: '',
              state: 'active',
              updatedAt: '',
              bridgePaths: [],
            }}
            href={projectViewHref(hit.id, urlState)}
            onOpen={() => openProject(hit.id)}
          />
        ))}
      </CollectionGrid>
    );
  } else if (visibleRows.length === 0) {
    body = moreToSearch ? (
      <div className="flex flex-col items-start gap-3 py-6" data-debug-id="project-more-to-search">
        <Text role="body" tone="muted" className="ui-measure">
          Nothing under {PROJECT_TABS.find((entry) => entry.value === tab)?.label} in the projects loaded so far.
          This list loads in pages, and older projects may still be further down.
        </Text>
        <Button size="sm" variant="secondary" loading={list.isPaging} data-debug-id="project-load-more" onClick={() => list.loadMore()}>
          Keep loading
        </Button>
      </div>
    ) : emptyState();
  } else {
    body = (
      <CollectionGrid columns="md" view={view} label="Projects" data-debug-id="project-rows">
        {visibleRows.map((row) => (
          <ProjectCard
            key={row.projectId}
            row={row}
            href={projectViewHref(row.projectId, urlState)}
            busy={busyRow === row.projectId}
            onOpen={() => openProject(row.projectId)}
            onVerb={onVerb}
          />
        ))}
      </CollectionGrid>
    );
  }

  const confirmName = React.useMemo(() => {
    if (!confirm) return '';
    const row = list.items.find((item) => item.projectId === confirm.id);
    return row ? projectTitle(row) : confirm.id;
  }, [confirm, list.items]);

  const filters = (
    <CollectionFilterGroup label="Version control" hint="Read from each project's own setting, not detected on disk.">
      {[
        { value: '', label: 'Any' },
        { value: 'git', label: 'git' },
        { value: 'jj', label: 'jj' },
        { value: 'none', label: 'No VCS' },
      ].map((entry) => (
        <CollectionFilterOption
          key={entry.value || 'any'}
          selected={urlState.vcs === entry.value}
          disabled={searching}
          onSelect={() => applyUrlState({ ...urlState, vcs: entry.value })}
          data-debug-id={`project-filter-vcs-${entry.value || 'any'}`}
        >
          {entry.label}
        </CollectionFilterOption>
      ))}
    </CollectionFilterGroup>
  );

  const notice = (
    <>
      {/* REQ-UI-20: nothing re-sorts under the user. Changes from elsewhere wait
          behind this pill and are applied only on tap. */}
      {!searching && list.pendingCount > 0 ? (
        <div>
          <Button size="sm" variant="secondary" data-debug-id="project-pending-pill" onClick={() => list.applyPending()}>
            {list.pendingCount} new or updated — refresh
          </Button>
        </div>
      ) : null}
      {list.restoreNotice ? (
        <Text role="body-sm" tone="muted" data-debug-id="project-restore-notice">
          Couldn&apos;t find where you were — showing the top of the list.
        </Text>
      ) : null}
    </>
  );

  return (
    <CollectionPage
      title="Projects"
      debugIdPrefix="project"
      breadcrumbs={listCrumbs()}
      tabs={PROJECT_TABS.map((entry) => ({
        value: entry.value,
        label: entry.label,
        disabled: searching,
        debugId: `project-tab-${entry.value}`,
      }))}
      activeTab={searching ? '' : tab}
      onTabChange={(next) => applyUrlState({ ...urlState, tab: next as ProjectTab })}
      tabsLabel="Project state"
      searchQuery={queryInput}
      onSearchChange={setQueryInput}
      searchPlaceholder="Search names, paths and repos…"
      searchDebugId="project-search-input"
      filters={filters}
      activeFilterCount={activeFilterCount}
      onClearFilters={clearFilters}
      view={view}
      onViewChange={setView}
      addLabel="New project"
      onAdd={() => setCreating(true)}
      notice={notice}
      error={active.status === 'error' ? (
        <Alert tone="danger" title="Couldn't load projects">
          <div className="flex flex-col items-start gap-3">
            <span>{projectErrorText(active.error)}</span>
            <Button size="sm" variant="secondary" data-debug-id="project-list-retry" onClick={() => active.reload()}>Retry</Button>
          </div>
        </Alert>
      ) : undefined}
    >
      {body}
      {footer}

      <NewProjectModal
        open={creating}
        onOpenChange={(next) => {
          setCreating(next);
          if (!next && startNew) navigateTo(projectListHref());
        }}
        onCreated={startProjectCoordinator}
      />

      {confirm ? (
        <Modal
          open
          onOpenChange={(next) => { if (!next) setConfirm(null); }}
          title={`Archive “${confirmName}”?`}
          size="sm"
          data-debug-id="project-archive-modal"
        >
          <ModalBody>
            <Text role="body">{archiveConfirmBody([confirmName])}</Text>
          </ModalBody>
          <ModalFooter>
            <Button variant="secondary" data-debug-id="project-archive-cancel" onClick={() => setConfirm(null)}>Cancel</Button>
            <Button
              variant="danger"
              data-debug-id="project-archive-confirm"
              onClick={() => {
                const id = confirm.id;
                setConfirm(null);
                setBusyRow(id);
                void runArchive(id)
                  .then(() => pushToast({ tone: 'success', title: 'Project archived' }))
                  .catch((err) => pushToast({ tone: 'danger', title: "Couldn't archive this project", message: projectErrorText(err) }))
                  .finally(() => setBusyRow(''));
              }}
            >
              Archive
            </Button>
          </ModalFooter>
        </Modal>
      ) : null}

      {toasts.length ? (
        <div className="pointer-events-none fixed inset-x-0 app-viewport-bottom z-toast flex flex-col items-center gap-2 p-4 sm:items-end">
          {toasts.map((entry) => (
            <div key={entry.id} className="pointer-events-auto">
              <Toast tone={entry.tone} title={entry.title} duration={4000} onDismiss={() => dismissToast(entry.id)}>
                {entry.message ? <span>{entry.message}</span> : null}
              </Toast>
            </div>
          ))}
        </div>
      ) : null}
    </CollectionPage>
  );
}
