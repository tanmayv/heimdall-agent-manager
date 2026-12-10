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
} from '@ui';
import ActionCard from './ActionCard';
import WebhooksSection from './WebhooksSection';
import { getRouteSearch } from '../../utils/appLocation';
import { isVaultArmored } from '../../utils/vaultContent.ts';
import {
  useDeleteActionMutation,
  useListActionsQuery,
  type Action,
} from '../../api/endpoints/actions';
import { bridgeLabel, catalogNote, projectLabel, useActionCatalog, type ActionCatalog, targetLabel } from './actionCatalog';
import {
  ACTION_TABS,
  EMPTY_LIST_URL_STATE,
  STATE_FILTER_OPTIONS,
  actionEditHref,
  actionErrorText,
  actionNewHref,
  actionState,
  actionTitle,
  actionViewHref,
  activeFilterCount,
  deleteConfirmBody,
  hasActiveFilters,
  isScheduled,
  listCrumbs,
  matchesTab,
  navigateTo,
  parseActionListUrl,
  rememberRow,
  replaceListSearch,
  scheduleLabel,
  takeRememberedRow,
  type ActionListUrlState,
  type ActionTab,
  type ActionVerb,
} from './actionModel';

const SEARCH_DEBOUNCE_MS = 250;

type ToastEntry = {
  id: string;
  tone: 'success' | 'danger' | 'info';
  title: string;
  message?: string;
};

/* ------------------------------------------------------------------ *
 * Client-side search
 * ------------------------------------------------------------------ *
 * There is no `action` scope in the hub's search (`domain/search.odin:11`), so this
 * is the whole of it. It is deliberately NOT a scoring fuzzy match: every
 * whitespace-separated term must appear somewhere in the row's searchable text, so
 * the result set is predictable and a user can narrow by adding a word.
 */
function searchableText(row: Action, catalog: ActionCatalog): string {
  return [
    row.prompt_text && !isVaultArmored(row.prompt_text) ? row.prompt_text : '',
    row.id,
    row.name,
    scheduleLabel(row),
    targetLabel(row, catalog),
    JSON.stringify(row.target),
  ]
    .filter(Boolean)
    .join(' ')
    .toLowerCase();
}

function matchesQuery(row: Action, catalog: ActionCatalog, query: string): boolean {
  const terms = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
  if (terms.length === 0) return true;
  const haystack = searchableText(row, catalog);
  return terms.every((term) => haystack.includes(term));
}

export default function ActionListPage() {
  const listQuery = useListActionsQuery();
  const catalog = useActionCatalog(Boolean(listQuery.data?.actions.some(action => action.target.kind === 'bot')));
  const [view, setView] = useCollectionView('actions');

  /* ---------------- URL state ---------------- */
  const [urlState, setUrlState] = React.useState<ActionListUrlState>(() => parseActionListUrl(getRouteSearch()));
  const tab: ActionTab = urlState.tab || 'all';
  const searching = Boolean(urlState.q);
  const filtersActive = hasActiveFilters(urlState);

  const applyUrlState = React.useCallback((next: ActionListUrlState) => {
    setUrlState(next);
    replaceListSearch(next);
  }, []);

  const clearFilters = React.useCallback(() => {
    applyUrlState({ ...urlState, state: '', project: '', bridge: '' });
  }, [applyUrlState, urlState]);

  /* ---------------- Search ---------------- */
  const [queryInput, setQueryInput] = React.useState(urlState.q);
  React.useEffect(() => {
    if (queryInput === urlState.q) return undefined;
    const timer = window.setTimeout(() => applyUrlState({ ...urlState, q: queryInput }), SEARCH_DEBOUNCE_MS);
    return () => window.clearTimeout(timer);
  }, [queryInput, urlState, applyUrlState]);

  /* ---------------- The one data path ---------------- */
  const allRows: Action[] = React.useMemo(() => (listQuery.data?.actions || []) as Action[], [listQuery.data]);

  /* Re-read on focus. The refetch goes through a ref because RTK hands back a NEW
     query object every render. */
  const refetchRef = React.useRef(listQuery.refetch);
  refetchRef.current = listQuery.refetch;
  React.useEffect(() => {
    const onFocus = () => { void refetchRef.current(); };
    window.addEventListener('focus', onFocus);
    return () => window.removeEventListener('focus', onFocus);
  }, []);

  /* REQ-UI-5: a query disregards tab AND filters. */
  const visibleRows = React.useMemo(() => {
    if (searching) return allRows.filter((row) => matchesQuery(row, catalog, urlState.q));
    return allRows.filter((row) => {
      if (!matchesTab(row, tab)) return false;
      if (urlState.state && actionState(row) !== urlState.state) return false;
      if (urlState.project && (row.target.kind === 'agent' ? row.target.project_id || '' : '') !== urlState.project) return false;
      if (urlState.bridge && !(row.target.kind === 'agent' && row.target.rules.some(r => r.bridge_id === urlState.bridge))) return false;
      return true;
    });
  }, [allRows, catalog, searching, tab, urlState.bridge, urlState.project, urlState.q, urlState.state]);

  /* Filter options come from the rows actually loaded, so a filter never offers a value that matches nothing. */
  const projectOptions = React.useMemo(() => {
    const ids = new Set(allRows.map((row) => (row.target.kind === 'agent' ? row.target.project_id || '' : '')).filter(Boolean));
    return Array.from(ids).map((id) => ({ id, label: projectLabel(id, catalog) })).sort((l, r) => l.label.localeCompare(r.label));
  }, [allRows, catalog]);

  const bridgeOptions = React.useMemo(() => {
    const ids = new Set(allRows.flatMap((row) => row.target.kind === 'agent' ? row.target.rules.map(r => r.bridge_id).filter(id => id !== '*') : []).filter(Boolean));
    return Array.from(ids).map((id) => ({ id, label: bridgeLabel(id, catalog) })).sort((l, r) => l.label.localeCompare(r.label));
  }, [allRows, catalog]);

  /* ---------------- Scroll restoration ---------------- */
  const restoredRef = React.useRef(false);
  React.useEffect(() => {
    if (restoredRef.current) return;
    if (listQuery.isLoading || allRows.length === 0) return;
    restoredRef.current = true;
    const rowId = takeRememberedRow();
    if (!rowId) return;
    window.requestAnimationFrame(() => {
      document.querySelector(`[data-action-row="${CSS.escape(rowId)}"]`)?.scrollIntoView({ block: 'center' });
    });
  }, [allRows.length, listQuery.isLoading]);

  /* ---------------- Toasts ---------------- */
  const [toasts, setToasts] = React.useState<ToastEntry[]>([]);
  const pushToast = React.useCallback((entry: Omit<ToastEntry, 'id'>) => {
    const id = `action-toast-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
    setToasts((prev) => [...prev.slice(-2), { ...entry, id }]);
  }, []);
  const dismissToast = React.useCallback((id: string) => setToasts((prev) => prev.filter((entry) => entry.id !== id)), []);

  /* ---------------- Delete ---------------- */
  const [confirm, setConfirm] = React.useState<Action | null>(null);
  const [deleteAction, deleteState] = useDeleteActionMutation();

  /* ---------------- Empty states (REQ-UI-16: each reads differently) -------- */
  function emptyState(): React.ReactNode {
    if (searching) {
      return (
        <EmptyState
          data-debug-id="action-empty-query"
          icon="search"
          title={`No actions match "${urlState.q}"`}
          description="Search covers the prompt, the schedule, the target's name, and the project, bridge and action IDs."
          action={<Button variant="secondary" onClick={() => { setQueryInput(''); applyUrlState({ ...urlState, q: '' }); }}>Clear search</Button>}
        />
      );
    }
    if (filtersActive) {
      return (
        <EmptyState
          data-debug-id="action-empty-filtered"
          icon="search"
          title="No actions match these filters"
          description="Nothing under this tab matches the filters you have applied."
          action={<Button variant="secondary" onClick={clearFilters}>Clear filters</Button>}
        />
      );
    }
    if (allRows.length > 0) {
      return tab === 'scheduled' ? (
        <EmptyState data-debug-id="action-empty-scheduled" icon="clock" title="Nothing on a schedule"
          description="Every action you have runs only when you run it. Give one a cron schedule and it will appear here." />
      ) : (
        <EmptyState data-debug-id="action-empty-on-demand" icon="zap" title="No matching triggers"
          description="Choose another tab to see other actions." />
      );
    }
    return (
      <EmptyState
        data-debug-id="action-empty-first-run"
        icon="clock"
        title="No actions yet"
        description="An action sends a prompt when a schedule or event trigger matches."
        action={<Button variant="primary" onClick={() => navigateTo(actionNewHref())}>New action</Button>}
      />
    );
  }

  const openAction = (row: Action) => {
    rememberRow(row.id);
    navigateTo(actionViewHref(row.id, urlState));
  };
  const onVerb = (row: Action, verb: ActionVerb) => {
    if (verb === 'edit') {
      rememberRow(row.id);
      navigateTo(actionEditHref(row.id));
      return;
    }
    setConfirm(row);
  };

  const catalogNotes = [catalogNote(catalog.projects.state, 'projects'), catalogNote(catalog.bridges.state, 'bridges')].filter(Boolean);
  const filters = (
    <>
      <CollectionFilterGroup label="State">
        {STATE_FILTER_OPTIONS.map((entry) => (
          <CollectionFilterOption key={entry.value} selected={urlState.state === entry.value} disabled={searching}
            onSelect={() => applyUrlState({ ...urlState, state: urlState.state === entry.value ? '' : entry.value })}
            data-debug-id={`action-filter-state-${entry.value}`}>
            {entry.label}
          </CollectionFilterOption>
        ))}
      </CollectionFilterGroup>
      {projectOptions.length > 0 ? (
        <CollectionFilterGroup label="Project">
          {projectOptions.map((entry) => (
            <CollectionFilterOption key={entry.id} selected={urlState.project === entry.id} disabled={searching}
              onSelect={() => applyUrlState({ ...urlState, project: urlState.project === entry.id ? '' : entry.id })}
              data-debug-id={`action-filter-project-${entry.id}`}>
              {entry.label}
            </CollectionFilterOption>
          ))}
        </CollectionFilterGroup>
      ) : null}
      {bridgeOptions.length > 0 ? (
        <CollectionFilterGroup label="Machine">
          {bridgeOptions.map((entry) => (
            <CollectionFilterOption key={entry.id} selected={urlState.bridge === entry.id} disabled={searching}
              onSelect={() => applyUrlState({ ...urlState, bridge: urlState.bridge === entry.id ? '' : entry.id })}
              data-debug-id={`action-filter-bridge-${entry.id}`}>
              {entry.label}
            </CollectionFilterOption>
          ))}
        </CollectionFilterGroup>
      ) : null}
      {searching ? <p className="m-0 px-2 py-1.5 text-caption text-muted">Filters don&apos;t apply while you&apos;re searching.</p> : null}
      {catalogNotes.length ? <p className="m-0 px-2 py-1.5 text-caption text-muted">{catalogNotes.join(' ')}</p> : null}
    </>
  );

  return (
    <CollectionPage
      title="Actions"
      debugIdPrefix="action"
      breadcrumbs={listCrumbs()}
      tabs={ACTION_TABS.map((entry) => ({ value: entry.value, label: entry.label, disabled: searching, debugId: `action-tab-${entry.value}` }))}
      tabsLabel="Action triggers"
      activeTab={searching ? '' : tab}
      onTabChange={(next) => applyUrlState({ ...urlState, tab: next as ActionTab })}
      searchQuery={queryInput}
      onSearchChange={setQueryInput}
      searchPlaceholder="Search prompts, schedules and targets"
      filters={filters}
      activeFilterCount={activeFilterCount(urlState)}
      onClearFilters={clearFilters}
      view={view}
      onViewChange={setView}
      addLabel="New action"
      onAdd={() => navigateTo(actionNewHref())}
      loading={listQuery.isLoading}
    >
      {listQuery.error ? (
        <Alert tone="danger" title="Couldn't load actions">
          <div className="flex flex-col items-start gap-3">
            <span>{actionErrorText(listQuery.error)}</span>
            <Button size="sm" variant="secondary" onClick={() => void listQuery.refetch()}>Retry</Button>
          </div>
        </Alert>
      ) : visibleRows.length === 0 ? (
        emptyState()
      ) : (
        <CollectionGrid
          columns="md"
          view={view}
          label={searching ? 'Action search results' : 'Actions'}
          data-debug-id={searching ? 'action-search-rows' : 'action-rows'}
        >
          {visibleRows.map((row) => (
            <ActionCard key={row.id} row={row} catalog={catalog} href={actionViewHref(row.id, urlState)} onOpen={openAction} onVerb={onVerb} />
          ))}
        </CollectionGrid>
      )}
      <WebhooksSection />

      {confirm ? (
        <Modal open onOpenChange={(next) => { if (!next) setConfirm(null); }} title={`Delete "${actionTitle(confirm)}"?`} size="sm" data-debug-id="action-delete-modal">
          <ModalBody>
            <Text role="body">{deleteConfirmBody([actionTitle(confirm)])}</Text>
          </ModalBody>
          <ModalFooter>
            <Button variant="secondary" data-debug-id="action-delete-cancel" onClick={() => setConfirm(null)}>Cancel</Button>
            <Button
              variant="danger"
              loading={deleteState.isLoading}
              data-debug-id="action-delete-confirm"
              onClick={() => {
                const pending = confirm;
                setConfirm(null);
                void deleteAction({ id: pending.id })
                  .unwrap()
                  .then(() => pushToast({ tone: 'success', title: 'Action deleted' }))
                  .catch((err) => pushToast({ tone: 'danger', title: "Couldn't delete this action", message: actionErrorText(err) }));
              }}
            >
              Delete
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

/** Re-exported for the shell's route table. */
export { EMPTY_LIST_URL_STATE, isScheduled };
