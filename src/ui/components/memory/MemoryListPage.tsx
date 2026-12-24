/**
 * MemoryListPage — `/memory`.
 * ------------------------------------------------------------------
 * The collection layout shared with Apps, Actions, Projects, Knowledge, Issues
 * and Task chains: tabs and icon actions on one row, memories as cards. Three
 * tabs, five server-backed filters, a server-scoped search that replaces (rather
 * than filters) the list, and keyset infinite scroll. A card opens the memory's
 * own page.
 *
 * Spec: the retired Memory UI plan, revision 3 + Amendment 1 (`docs/ui-rebuild/memory.md`
 * in git history at 0b3302289) — §1 tabs, §2 filters, §3 search, §6 actions, §10 states,
 * §11 URL. Section numbers below refer to it.
 */
import React from 'react';
import {
  Alert,
  Button,
  CollectionFilterGroup,
  CollectionFilterOption,
  CollectionGrid,
  CollectionPage,
  Combobox,
  EmptyState,
  Modal,
  ModalBody,
  ModalFooter,
  Text,
  Toast,
  useCollectionView,
  useInfiniteList,
} from '@ui';
import {
  ScopeCatalogNote,
  SCOPE_DIMS,
  scopeCatalogEmptyLabel,
  useMemoryScopeCatalog,
} from '@ui';
import MemoryCard from './MemoryCard';
import { getRouteSearch } from '../../utils/appLocation';
import { normalizeMemory } from '../../api/memoryCatalog';
import {
  fetchMemoryPage,
  searchMemoryPage,
  maskVaultArmored,
  memoryErrorText,
  useApproveMemoryMutation,
  useArchiveMemoryMutation,
  useRejectMemoryMutation,
  type MemoryHit,
} from '../../api/endpoints/memory';
import {
  EMPTY_LIST_URL_STATE,
  MEMORY_TABS,
  MEMORY_TYPE_OPTIONS,
  VERB_LABEL,
  hasActiveFilters,
  isMemoryExpired,
  listCrumbs,
  memoryEditHref,
  memoryListSearch,
  memoryNewHref,
  memoryTitle,
  memoryViewHref,
  navigateTo,
  parseMemoryListUrl,
  rememberRow,
  replaceListSearch,
  statusForTab,
  takeRememberedRow,
  type ArchivedView,
  type Memory,
  type MemoryListUrlState,
  type MemoryTab,
  type MemoryVerb,
} from './memoryModel';

/** The list endpoint's default page size, and search's maximum — they agree at 50. */
const PAGE_SIZE = 50;
/** §3: the search box is debounced before the list is replaced. */
const SEARCH_DEBOUNCE_MS = 250;
/** §6: how long the single-reject undo stays up. */
const UNDO_MS = 5000;

type ToastEntry = {
  id: string;
  tone: 'success' | 'danger' | 'info';
  title: string;
  message?: string;
  undo?: () => void;
  duration?: number;
};

export default function MemoryListPage() {
  const catalog = useMemoryScopeCatalog();
  const [view, setView] = useCollectionView('memory');

  /* ---------------- URL state (§11) ---------------- */
  const [urlState, setUrlState] = React.useState<MemoryListUrlState>(() =>
    parseMemoryListUrl(getRouteSearch()),
  );
  // The probe's answer, used only while the URL names no tab.
  const [probedTab, setProbedTab] = React.useState<MemoryTab | ''>('');
  const tab: MemoryTab = urlState.tab || probedTab || 'active';
  const archivedView: ArchivedView = urlState.archivedView;
  const listStatus = statusForTab(tab, archivedView);
  const searching = Boolean(urlState.q);

  /** Writes state to React AND to the URL, which is replaced, never pushed. */
  const applyUrlState = React.useCallback((next: MemoryListUrlState) => {
    setUrlState(next);
    replaceListSearch(next);
  }, []);

  /* ---------------- Landing tab (§1 / A1.2) ----------------
   * Precedence: an explicit `?tab=` always wins, else Proposals when its first page
   * has a row, else Active. The probe runs ONCE per page load and never re-applies,
   * so the tab cannot move under the user; it never blocks first paint (Active's
   * skeleton renders while it is in flight); and a failure lands on Active in
   * silence, because a failed probe is not worth an error banner. */
  const probedRef = React.useRef(false);
  React.useEffect(() => {
    if (probedRef.current) return;
    probedRef.current = true;
    if (urlState.tab) return;
    // Deliberately NOT abortable. The probe is a one-shot guarded by a ref, and
    // under StrictMode's double-invoke an abort-on-cleanup would cancel the only
    // request the guard will ever allow — leaving every load on Active even when
    // proposals are waiting. A late answer is harmless: it is applied only while
    // the URL still names no tab, and never re-applied.
    void (async () => {
      try {
        const page = await fetchMemoryPage({ status: 'pending', limit: 10 });
        const unexpired = (page.items || []).filter((m: any) => !isMemoryExpired(m));
        if (unexpired.length > 0) setProbedTab('proposals');
      } catch {
        /* Silent: Active is the fallback, and it is already on screen. */
      }
    })();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  /* ---------------- Search (§3) ---------------- */
  const [queryInput, setQueryInput] = React.useState(urlState.q);
  React.useEffect(() => {
    if (queryInput === urlState.q) return undefined;
    const timer = window.setTimeout(() => {
      applyUrlState({ ...urlState, q: queryInput });
    }, SEARCH_DEBOUNCE_MS);
    return () => window.clearTimeout(timer);
  }, [queryInput, urlState, applyUrlState]);
  // While the debounce is pending the loaded rows stay put and dim, so the list
  // never blinks between two different data paths.
  const querySettling = queryInput.trim() !== urlState.q.trim();

  /* ---------------- The two data paths (§3) ----------------
   * A query does not filter the list — it REPLACES it: different rows, bm25 order
   * instead of `updated_at`, and a reduced row shape. Two hooks rather than one
   * keeps each path's item type honest; only one is ever enabled. */
  const list = useInfiniteList<any>({
    fetchPage: async ({ cursor, signal }) => {
      const page = await fetchMemoryPage({
        status: listStatus || undefined,
        type: urlState.type || undefined,
        projectId: urlState.project || undefined,
        agentId: urlState.agent || undefined,
        bridgeId: urlState.bridge || undefined,
        templateId: urlState.template || undefined,
        limit: PAGE_SIZE,
        cursor,
        signal,
      });
      const items = (tab === 'proposals' || listStatus === 'pending')
        ? (page.items || []).filter((m: any) => !isMemoryExpired(m))
        : (page.items || []);
      return {
        ...page,
        items,
      };
    },
    getItemId: (row) => String(row.memoryId || row.id || ''),
    // Memory's cursor column is `updated_at` — this is what lets a probe tell
    // "changed" from "same" for the N-new pill.
    getCursorValue: (row) => String(row.updatedAt || ''),
    resetKey: [listStatus, urlState.type, urlState.project, urlState.agent, urlState.bridge, urlState.template].join('|'),
    enabled: !searching,
  });

  const search = useInfiniteList<MemoryHit>({
    fetchPage: ({ cursor, signal }) =>
      searchMemoryPage({ q: urlState.q, limit: PAGE_SIZE, cursor, signal }),
    getItemId: (hit) => hit.id,
    resetKey: urlState.q,
    enabled: searching,
  });

  const active = searching ? search : list;

  /* ---------------- Live updates (§11, REQ-UI-20) ----------------
   * Memory has no WS stream, so the list re-probes on refocus. Rendered rows hold
   * their position; anything new or changed surfaces as a pill the user applies. */
  React.useEffect(() => {
    if (searching) return undefined;
    const onFocus = () => list.refresh();
    window.addEventListener('focus', onFocus);
    return () => window.removeEventListener('focus', onFocus);
  }, [list, searching]);

  /* ---------------- Scroll restoration (§11) ----------------
   * Capped at 5 pages / 250 rows by the hook. Found → scroll to the row; not found
   * → land at the top with a note, because landing somewhere unexplained is worse. */
  const restoredRef = React.useRef(false);
  React.useEffect(() => {
    if (restoredRef.current) return;
    restoredRef.current = true;
    const rowId = takeRememberedRow();
    if (!rowId || searching) return;
    void list.restoreToId(rowId).then((outcome) => {
      if (outcome !== 'found') return;
      window.requestAnimationFrame(() => {
        const node = document.querySelector(`[data-memory-row="${CSS.escape(rowId)}"]`);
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

  /* ---------------- Toasts (§6) ----------------
   * The app's global toast store carries no action slot, and the single-reject undo
   * needs one, so the page renders its own small stack with `@ui` Toast. */
  const [toasts, setToasts] = React.useState<ToastEntry[]>([]);
  const pushToast = React.useCallback((entry: Omit<ToastEntry, 'id'>) => {
    const id = `memory-toast-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
    setToasts((prev) => [...prev.slice(-2), { ...entry, id }]);
  }, []);
  const dismissToast = React.useCallback((id: string) => {
    setToasts((prev) => prev.filter((entry) => entry.id !== id));
  }, []);

  /* ---------------- Mutations (§6) ---------------- */
  const [approveMemory] = useApproveMemoryMutation();
  const [rejectMemory] = useRejectMemoryMutation();
  const [archiveMemory] = useArchiveMemoryMutation();

  /**
   * Runs one verb against one memory and patches the row IN PLACE with the server's
   * own record, so its new status badge appears where the row already sits. The row
   * never jumps, even though the write moves it to the top of the server's order.
   */
  const runVerb = React.useCallback(
    async (memoryId: string, verb: MemoryVerb) => {
      const call =
        verb === 'reject'
          ? rejectMemory({ memoryId }).unwrap()
          : verb === 'archive'
            ? archiveMemory({ memoryId }).unwrap()
            : approveMemory({ memoryId }).unwrap();
      const saved = await call;
      const record = saved && typeof saved === 'object' ? normalizeMemory(saved) : null;
      if (record?.memoryId) list.patchItem(memoryId, record);
      return record;
    },
    [approveMemory, archiveMemory, rejectMemory, list],
  );

  const [busyRow, setBusyRow] = React.useState('');

  const singleVerb = React.useCallback(
    async (row: any, verb: MemoryVerb) => {
      const memoryId = String(row.memoryId || row.id || '');
      if (!memoryId) return;
      setBusyRow(memoryId);
      try {
        await runVerb(memoryId, verb);
        if (verb === 'reject') {
          // §6: reject a single proposal with an UNDO, not a confirm — one row, and
          // the reverse call exists. Archive is the one that confirms, because it
          // changes what agents receive.
          pushToast({
            tone: 'info',
            title: 'Proposal rejected',
            message: maskVaultArmored(memoryTitle(row)),
            duration: UNDO_MS,
            undo: () => {
              void runVerb(memoryId, 'approve').catch((err) =>
                pushToast({ tone: 'danger', title: "Couldn't undo", message: memoryErrorText(err) }),
              );
            },
          });
        }
      } catch (err) {
        // A system memory 403s here in the server's own words (BACKEND-DEP-1's
        // degraded path): the payload carries no read-only signal, so the page
        // attempts the write and surfaces what the hub says rather than guessing.
        pushToast({ tone: 'danger', title: `Couldn't ${VERB_LABEL[verb].toLowerCase()} this memory`, message: memoryErrorText(err) });
      } finally {
        setBusyRow('');
      }
    },
    [pushToast, runVerb],
  );

  /* ---------------- Archive confirm (§6) ----------------
   * Archive always confirms: it changes what agents receive. */
  const [confirmId, setConfirmId] = React.useState('');

  /* ---------------- Filters (§2) ---------------- */
  const filtersActive = hasActiveFilters(urlState);
  /** How many filters are actually applied — the number on the Filters button. */
  const activeFilterCount = [urlState.type, urlState.project, urlState.agent, urlState.bridge, urlState.template]
    .filter(Boolean).length;
  const clearFilters = () =>
    applyUrlState({ ...urlState, type: '', project: '', agent: '', bridge: '', template: '' });

  const scopeFilterControls = SCOPE_DIMS.map((dim) => {
    const current =
      dim.key === 'projectIds' ? urlState.project
        : dim.key === 'agentIds' ? urlState.agent
          : dim.key === 'bridgeIds' ? urlState.bridge
            : urlState.template;
    const anyLabel = `Any ${dim.label.toLowerCase().replace(/s$/, '')}`;
    return (
      <div key={dim.key} className="w-full">
        <Combobox
          // Single-select, deliberately: the hub honours only the FIRST token of a
          // dimension filter (content_handlers.odin:690-698), so a multi-select
          // control would show three chips and filter by one.
          options={[{ value: '', title: anyLabel }, ...catalog[dim.key].options]}
          value={current}
          onChange={(next) => {
            const key = dim.key === 'projectIds' ? 'project' : dim.key === 'agentIds' ? 'agent' : dim.key === 'bridgeIds' ? 'bridge' : 'template';
            applyUrlState({ ...urlState, [key]: next } as MemoryListUrlState);
          }}
          placeholder={anyLabel}
          loading={catalog[dim.key].loading}
          // Same catalog as the form, so the same three states: a filter whose
          // catalog is empty or failed says which, rather than opening on nothing.
          emptyLabel={scopeCatalogEmptyLabel(catalog[dim.key], dim.label.toLowerCase())}
          size="sm"
          debugId={`memory-filter-${dim.debug}`}
          searchPlaceholder={`Search ${dim.label.toLowerCase()}…`}
        />
        <ScopeCatalogNote
          entry={catalog[dim.key]}
          noun={dim.label.toLowerCase()}
          debugId={`memory-filter-${dim.debug}-state`}
        />
      </div>
    );
  });

  /* ---------------- Empty states (§10) ---------------- */
  function emptyState(): React.ReactNode {
    if (searching) {
      return (
        <EmptyState
          data-debug-id="memory-empty-query"
          icon="search"
          title={`No memories match “${urlState.q}”`}
          description="Search covers memory titles and bodies. Try a shorter phrase."
          action={<Button variant="secondary" onClick={() => { setQueryInput(''); applyUrlState({ ...urlState, q: '' }); }}>Clear search</Button>}
        />
      );
    }
    if (filtersActive) {
      return (
        <EmptyState
          data-debug-id="memory-empty-filters"
          icon="layers"
          title="No memories match these filters"
          description="Try a broader type, or clear the scope filters — global memories show under every scope."
          action={<Button variant="secondary" onClick={clearFilters}>Clear filters</Button>}
        />
      );
    }
    if (tab === 'proposals') {
      return (
        <EmptyState
          data-debug-id="memory-empty-proposals"
          icon="check"
          title="No proposals waiting"
          description="When an agent proposes a memory, it lands here for you to approve."
        />
      );
    }
    if (tab === 'archived') {
      return archivedView === 'rejected' ? (
        <EmptyState
          data-debug-id="memory-empty-rejected"
          icon="close"
          title="No rejected proposals"
          description="Proposals you turn down are kept here, and can still be approved later."
        />
      ) : (
        <EmptyState
          data-debug-id="memory-empty-archived"
          icon="folder"
          title="Nothing archived"
          description="Archiving takes a memory out of force without deleting it. Archived memories wait here until you restore them."
        />
      );
    }
    return (
      <EmptyState
        data-debug-id="memory-empty-first-run"
        icon="spark"
        title="No memories yet"
        description="Memories are durable facts, habits and skills your agents carry between sessions. Create one, or let an agent propose it."
        action={<Button variant="primary" onClick={() => navigateTo(memoryNewHref(urlState.project))}>New memory</Button>}
      />
    );
  }

  /* ---------------- The list foot: sentinel, paging skeleton, retry ---------------- */
  const footer = (
    <div>
      {active.isPaging ? (
        <div data-debug-id="memory-paging-skeleton" aria-hidden="true" className="flex flex-col gap-2 py-3">
          {[0, 1, 2].map((i) => (
            <div key={i} className="h-5 w-full animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
          ))}
        </div>
      ) : null}
      {active.pagingError ? (
        // A paging failure never destroys the rows already loaded.
        <div data-debug-id="memory-paging-error" className="py-3">
          <Alert tone="danger" title="Couldn't load more memories">
            <div className="flex items-center gap-3">
              <span>{memoryErrorText(active.pagingError)}</span>
              <Button size="sm" variant="secondary" onClick={() => active.loadMore()}>Retry</Button>
            </div>
          </Alert>
        </div>
      ) : null}
      {active.hasMore && !active.pagingError ? (
        <div ref={active.sentinelRef} data-debug-id="memory-scroll-sentinel" className="h-px w-full" />
      ) : null}
    </div>
  );

  /* ---------------- Cards ---------------- */
  const activeTab = searching ? '' : tab;
  const rows = searching ? search.items : list.items;
  const visibleRows = activeTab === 'proposals' ? rows.filter((m: any) => !isMemoryExpired(m)) : rows;

  const openMemory = React.useCallback(
    (memoryId: string) => {
      if (!memoryId) return;
      rememberRow(memoryId);
      navigateTo(memoryViewHref(memoryId, urlState));
    },
    [urlState],
  );

  const onVerb = (target: any, verb: MemoryVerb) => {
    const memoryId = String(target.memoryId || target.id || '');
    if (verb === 'edit') {
      rememberRow(memoryId);
      navigateTo(memoryEditHref(memoryId));
      return;
    }
    if (verb === 'archive') {
      setConfirmId(memoryId);
      return;
    }
    void singleVerb(target, verb);
  };

  let body: React.ReactNode;
  if (active.isLoadingInitial) {
    body = (
      <div role="status" aria-live="polite" aria-busy="true" data-debug-id="memory-list-skeleton">
        <span className="sr-only">Loading memories…</span>
        <CollectionGrid columns="md" view={view}>
          {[0, 1, 2, 3, 4, 5].map((i) => (
            <li key={i} aria-hidden="true" className="ui-collection-card">
              <div className="h-4 w-1/3 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
              <div className="h-4 w-2/3 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
              <div className="h-3 w-5/6 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
            </li>
          ))}
        </CollectionGrid>
      </div>
    );
  } else if (visibleRows.length === 0) {
    body = emptyState();
  } else {
    body = (
      <CollectionGrid
        columns="md"
        view={view}
        label={searching ? 'Memory search results' : 'Memories'}
        data-debug-id="memory-rows"
        className={querySettling ? 'opacity-60' : undefined}
      >
        {visibleRows.map((row: any) => {
          const memoryId = String(row.memoryId || row.id || '');
          return (
            <MemoryCard
              key={memoryId}
              row={row}
              catalog={catalog}
              href={memoryViewHref(memoryId, urlState)}
              busy={busyRow === memoryId}
              onOpen={() => openMemory(memoryId)}
              // A search hit carries no reliable status, so it is a navigation
              // target only, with no verbs that need a status.
              onVerb={searching ? undefined : onVerb}
            />
          );
        })}
      </CollectionGrid>
    );
  }

  const filters = (
    <>
      <CollectionFilterGroup label="Type">
        {['', ...MEMORY_TYPE_OPTIONS].map((type) => (
          <CollectionFilterOption
            key={type || 'any'}
            selected={urlState.type === type}
            disabled={searching}
            onSelect={() => applyUrlState({ ...urlState, type })}
            data-debug-id={`memory-filter-type-${type || 'any'}`}
          >
            {type || 'Any type'}
          </CollectionFilterOption>
        ))}
      </CollectionFilterGroup>
      <CollectionFilterGroup
        label="Applies to"
        hint="Includes global memories."
      >
        <div className="flex w-full flex-col gap-2">{scopeFilterControls}</div>
      </CollectionFilterGroup>
    </>
  );

  // The Archived tab's second level. Both options are terminal, so neither can
  // misdescribe what is under the tab. The Rejected view requests nothing until chosen.
  const archivedSwitch = tab === 'archived' && !searching ? (
    <div role="group" aria-label="Archived memories" data-debug-id="memory-archived-view" className="flex items-center gap-2">
      {(['archived', 'rejected'] as ArchivedView[]).map((entry) => (
        <Button
          key={entry}
          size="sm"
          variant={archivedView === entry ? 'secondary' : 'ghost'}
          aria-pressed={archivedView === entry}
          data-debug-id={`memory-archived-view-${entry}`}
          onClick={() => applyUrlState({ ...urlState, archivedView: entry })}
        >
          {entry === 'archived' ? 'Archived' : 'Rejected'}
        </Button>
      ))}
    </div>
  ) : null;

  const confirmRow = confirmId ? visibleRows.find((row: any) => String(row.memoryId || row.id || '') === confirmId) : null;

  return (
    <div data-debug-id="memory-list-page" className="flex w-full min-w-0 flex-1 flex-col">
      <CollectionPage
        title="Memory"
        debugIdPrefix="memory"
        breadcrumbs={listCrumbs()}
        tabs={MEMORY_TABS.map((entry) => ({ value: entry.value, label: entry.label, disabled: searching, debugId: `memory-tab-${entry.value}` }))}
        activeTab={activeTab}
        onTabChange={(next) => applyUrlState({ ...urlState, tab: next as MemoryTab })}
        tabsLabel="Memory status"
        searchQuery={queryInput}
        onSearchChange={(next) => {
          setQueryInput(next);
          if (!next) applyUrlState({ ...urlState, q: '' });
        }}
        searchPlaceholder="Search titles and bodies…"
        searchDebugId="memory-search-input"
        filters={filters}
        activeFilterCount={activeFilterCount}
        onClearFilters={clearFilters}
        view={view}
        onViewChange={setView}
        addLabel="New memory"
        onAdd={() => navigateTo(memoryNewHref(urlState.project))}
        notice={<>
          {archivedSwitch}
          {/* REQ-UI-20: nothing re-sorts under the user. Changes from elsewhere wait
              behind this pill and are applied only on tap. */}
          {!searching && list.pendingCount > 0 ? (
            <div>
              <Button size="sm" variant="secondary" data-debug-id="memory-pending-pill" onClick={() => list.applyPending()}>
                {list.pendingCount} new or updated — refresh
              </Button>
            </div>
          ) : null}
          {list.restoreNotice ? (
            <Text role="body-sm" tone="muted" data-debug-id="memory-restore-notice">
              Couldn&apos;t find where you were — showing the top of the list.
            </Text>
          ) : null}
        </>}
        error={active.status === 'error' ? (
          <Alert tone="danger" title="Couldn't load memories">
            <div className="flex flex-col items-start gap-3">
              <span>{memoryErrorText(active.error)}</span>
              <Button size="sm" variant="secondary" data-debug-id="memory-list-retry" onClick={() => active.reload()}>Retry</Button>
            </div>
          </Alert>
        ) : undefined}
      >
        {body}
        {footer}
      </CollectionPage>

      {confirmId ? (
        <Modal open onOpenChange={(next) => { if (!next) setConfirmId(''); }} title="Archive this memory?" size="sm" data-debug-id="memory-confirm-modal">
          <ModalBody>
            <Text role="body">
              Archive “{confirmRow ? maskVaultArmored(memoryTitle(confirmRow)) : 'this memory'}”? Agents will stop receiving it. You can restore it from the Archived tab.
            </Text>
          </ModalBody>
          <ModalFooter>
            <Button variant="secondary" data-debug-id="memory-confirm-cancel" onClick={() => setConfirmId('')}>Cancel</Button>
            <Button
              variant="danger"
              data-debug-id="memory-confirm-accept"
              onClick={() => {
                const row = confirmRow || { memoryId: confirmId };
                setConfirmId('');
                void singleVerb(row, 'archive');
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
              <Toast tone={entry.tone} title={entry.title} duration={entry.duration ?? 4000} onDismiss={() => dismissToast(entry.id)}>
                <div className="flex items-center gap-3">
                  {entry.message ? <span>{entry.message}</span> : null}
                  {entry.undo ? (
                    <Button size="sm" variant="secondary" data-debug-id="memory-toast-undo" onClick={() => { entry.undo?.(); dismissToast(entry.id); }}>
                      Undo
                    </Button>
                  ) : null}
                </div>
              </Toast>
            </div>
          ))}
        </div>
      ) : null}
    </div>
  );
}

/** Re-exported for the shell's route table. */
export { memoryListSearch, EMPTY_LIST_URL_STATE };
