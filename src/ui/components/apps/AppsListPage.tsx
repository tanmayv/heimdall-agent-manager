/** The owner's apps and scripts, as cards. */
import { useMemo, useState } from 'react';
import { useSelector } from 'react-redux';
import { skipToken } from '@reduxjs/toolkit/query';
import { appsApi, useAppPackageQuery, useListAppsQuery, type App, type AppPackage } from '../../api/endpoints/apps';
import { apiErrorText } from '../../api/cookieFetch';
import {
  Badge,
  Button,
  CollectionCard,
  CollectionCardFooter,
  CollectionCardTitle,
  CollectionFilterGroup,
  CollectionFilterOption,
  CollectionGrid,
  CollectionPage,
  EmptyState,
  Icon,
  useCollectionView,
} from '@ui';
import { AppActions, RunPill, StatusNote } from './AppActions';
import { appHref, envOf, machinesOf } from './appsModel';
import { Notice } from './Notice';
import { Mono, ago } from './parts';
import { useMachines, useNow } from './useApps';

type AppsTab = '' | 'running' | 'stopped' | 'failed' | 'scripts';
const TABS: { value: AppsTab; label: string }[] = [
  { value: '', label: 'All' },
  { value: 'running', label: 'Running' },
  { value: 'stopped', label: 'Stopped' },
  { value: 'failed', label: 'Failed' },
  { value: 'scripts', label: 'Scripts' },
];
const LIVE = ['preparing', 'starting', 'running', 'degraded', 'stopping'];

/** An app with no processes in its package is a set of scripts. Unknown until the package is read. */
function isScriptsOnly(pkg: AppPackage | undefined): boolean {
  return Boolean(pkg?.known && pkg.processes.length === 0);
}

export function appMatchesTab(app: App, scriptsOnly: boolean, tab: AppsTab): boolean {
  if (!tab) return true;
  if (tab === 'scripts') return scriptsOnly;
  if (scriptsOnly) return false;
  const status = envOf(app, 'prod')?.run?.status ?? 'stopped';
  if (tab === 'running') return LIVE.includes(status);
  if (tab === 'failed') return status === 'failed';
  return !LIVE.includes(status) && status !== 'failed';
}

function AppCard({ app, hidden }: { app: App; hidden?: boolean }) {
  const { nameOf, isOnline } = useMachines();
  const now = useNow();
  const prod = envOf(app, 'prod');
  // Only what the Hub knows already; it asks no machine.
  const { data: pkg } = useAppPackageQuery(prod ? { appId: app.app_id, env: 'prod' } : skipToken);
  const machines = machinesOf(prod);
  const scriptsOnly = isScriptsOnly(pkg);
  const kind = scriptsOnly
    ? `Scripts · ${pkg!.scripts.length}`
    : pkg?.known ? `App · ${pkg.processes.length} ${pkg.processes.length === 1 ? 'process' : 'processes'}` : 'App';
  const version = app.newest_version;
  return (
    <CollectionCard href={appHref(app.slug)} hidden={hidden} data-debug-id={`apps-row-${app.app_id}`}>
      <div className="flex min-w-0 items-center gap-3">
        <span aria-hidden="true" className="grid h-9 w-9 shrink-0 place-items-center rounded-[var(--radius-md)] bg-neutral-soft text-primary">
          <Icon name={scriptsOnly ? 'terminal' : 'rocket'} size="md" />
        </span>
        <div className="flex min-w-0 flex-1 flex-col">
          <CollectionCardTitle data-debug-id={`apps-open-detail-${app.app_id}`}>{app.name}</CollectionCardTitle>
          <span className="text-caption text-muted">{kind}</span>
        </div>
        {scriptsOnly ? <Badge>Scripts</Badge> : <RunPill run={prod?.run} />}
      </div>
      <p className="m-0 min-h-[calc(2*var(--text-body-sm-size)*var(--text-body-sm-leading))] overflow-hidden text-body-sm text-muted [display:-webkit-box] [-webkit-box-orient:vertical] [-webkit-line-clamp:2]">
        {app.description || <span className="italic text-faint">No description</span>}
      </p>
      <div className="flex min-w-0 flex-wrap items-center gap-1.5">
        <span className="max-w-full truncate rounded-[var(--radius-sm)] bg-neutral-soft px-1.5 py-0.5 text-caption text-primary">
          {machines.length > 0 ? machines.map((id) => `${nameOf(id)}${isOnline(id) ? '' : ' (offline)'}`).join(', ') : 'No machine yet'}
        </span>
        <span className="rounded-[var(--radius-sm)] bg-neutral-soft px-1.5 py-0.5 text-caption text-primary">
          {app.release.kind} <Mono>{app.release.ref}</Mono>
        </span>
        {prod?.update_available ? <Badge tone="info">Update available</Badge> : null}
        {app.check_error ? <Badge tone="warning">Check failed</Badge> : null}
      </div>
      <StatusNote app={app} />
      <CollectionCardFooter>
        <span className="min-w-0 truncate">
          {version ? <>v{version.number} · {ago(Date.parse(version.created_at), now)}</> : 'No version yet'}
        </span>
        <div data-row-control className="flex shrink-0 flex-wrap items-center justify-end gap-1.5"><AppActions app={app} pkg={pkg} /></div>
      </CollectionCardFooter>
    </CollectionCard>
  );
}

export function AppsListPage() {
  const { data: apps, isLoading, error, refetch } = useListAppsQuery();
  const { machines } = useMachines();
  const [tab, setTab] = useState<AppsTab>('');
  const [search, setSearch] = useState('');
  const [machine, setMachine] = useState('');
  const [updatesOnly, setUpdatesOnly] = useState(false);
  const [view, setView] = useCollectionView('apps');
  // Cards read each app's package; the list reads the same cache to sort scripts from apps.
  const scripts = useSelector((state: any) => {
    const ids = new Set<string>();
    for (const app of apps ?? []) {
      const pkg = appsApi.endpoints.appPackage.select({ appId: app.app_id, env: 'prod' })(state)?.data;
      if (isScriptsOnly(pkg)) ids.add(app.app_id);
    }
    return [...ids].sort().join(',');
  });
  const visible = useMemo(() => {
    const scriptIds = new Set(scripts.split(','));
    const term = search.trim().toLocaleLowerCase();
    return (apps ?? []).filter((app) =>
      appMatchesTab(app, scriptIds.has(app.app_id), tab) &&
      (!machine || machinesOf(envOf(app, 'prod')).includes(machine)) &&
      (!updatesOnly || Boolean(envOf(app, 'prod')?.update_available)) &&
      (!term || [app.name, app.description, app.slug].some((text) => text.toLocaleLowerCase().includes(term))));
  }, [apps, scripts, tab, machine, updatesOnly, search]);

  const filterCount = Number(Boolean(machine)) + Number(updatesOnly);
  return (
    <CollectionPage
      title="Apps"
      debugIdPrefix="apps"
      className="apps-scope"
      tabs={TABS}
      activeTab={tab}
      onTabChange={(value) => setTab(value as AppsTab)}
      searchQuery={search}
      onSearchChange={setSearch}
      searchPlaceholder="Search apps"
      filters={
        <>
          <CollectionFilterGroup label="Machine">
            {machines.length === 0 ? <span className="px-2 py-1 text-body-sm text-muted">No machines yet</span> : machines.map((m) => (
              <CollectionFilterOption key={m.id} selected={machine === m.id} onSelect={() => setMachine(machine === m.id ? '' : m.id)} data-debug-id={`apps-filter-machine-${m.id}`}>
                {m.name}
              </CollectionFilterOption>
            ))}
          </CollectionFilterGroup>
          <CollectionFilterGroup label="Show">
            <CollectionFilterOption selected={updatesOnly} onSelect={() => setUpdatesOnly(!updatesOnly)} data-debug-id="apps-filter-updates">
              Update available
            </CollectionFilterOption>
          </CollectionFilterGroup>
        </>
      }
      activeFilterCount={filterCount}
      onClearFilters={() => { setMachine(''); setUpdatesOnly(false); }}
      view={view}
      onViewChange={setView}
      loading={isLoading}
    >
      {error ? (
        <Notice tone="danger" title="Apps could not be loaded">
          <div className="flex flex-col items-start gap-2">
            <span>{apiErrorText(error)}</span>
            <Button variant="secondary" size="sm" onClick={() => void refetch()} data-debug-id="apps-list-retry">Try again</Button>
          </div>
        </Notice>
      ) : null}
      {apps && apps.length === 0 ? (
        <EmptyState
          icon="rocket"
          title="No apps yet"
          description={<>Add a manifest such as <Mono>.ninjy/apps/my-app.json</Mono> to a project&apos;s repository, then run <Mono>ham-ctl app create</Mono> or ask an agent to.</>}
        />
      ) : null}
      {apps && apps.length > 0 && visible.length === 0 ? (
        <EmptyState icon="rocket" title="No apps match" description="Try another tab, search or filter." />
      ) : null}
      {/* Every app stays mounted so each card reads its package; the tab only hides the rest. */}
      {apps && apps.length > 0 ? (
        <CollectionGrid columns="md" view={view} label="Your apps">
          {apps.map((app) => (
            <AppCard key={app.app_id} app={app} hidden={!visible.includes(app)} />
          ))}
        </CollectionGrid>
      ) : null}
    </CollectionPage>
  );
}
