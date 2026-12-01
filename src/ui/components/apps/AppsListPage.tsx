/** The owner's apps and scripts. */
import { skipToken } from '@reduxjs/toolkit/query';
import { useAppPackageQuery, useListAppsQuery, type App } from '../../api/endpoints/apps';
import { apiErrorText } from '../../api/cookieFetch';
import { Badge, Button, EmptyState, Link, PageShell, Panel, Text } from './ui';
import { AppActions, RunPill, StatusNote } from './AppActions';
import { appHref, envOf, machinesOf } from './appsModel';
import { Notice } from './Notice';
import { Mono } from './parts';
import { useMachines } from './useApps';

function AppRow({ app }: { app: App }) {
  const { nameOf, isOnline } = useMachines();
  const prod = envOf(app, 'prod');
  // Only what the Hub knows already; it asks no machine.
  const { data: pkg } = useAppPackageQuery(prod ? { appId: app.app_id, env: 'prod' } : skipToken);
  const machines = machinesOf(prod);
  const scriptsOnly = Boolean(pkg?.known && pkg.processes.length === 0);
  return (
    <Panel data-debug-id={`apps-row-${app.app_id}`}>
      <div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
        <div className="flex min-w-0 flex-1 flex-col gap-2">
          <div className="flex flex-wrap items-center gap-2">
            <Link href={appHref(app.slug)} variant="standalone" className="text-title" data-debug-id={`apps-open-detail-${app.app_id}`}>{app.name}</Link>
            {scriptsOnly ? <Badge>Scripts</Badge> : <RunPill run={prod?.run} />}
            {prod?.update_available ? <Badge tone="info">Update available</Badge> : null}
          </div>
          {app.description ? <Text role="body-sm" tone="muted" className="break-words">{app.description}</Text> : null}
          <div className="flex flex-wrap items-center gap-x-3 gap-y-2 text-body-sm text-muted">
            <span>{machines.length > 0 ? `On ${machines.map((id) => `${nameOf(id)}${isOnline(id) ? '' : ' (offline)'}`).join(' and ')}` : 'No machine yet'}</span>
            {app.newest_version ? <span>Newest <Mono>v{app.newest_version.number}</Mono></span> : <span>No version yet</span>}
          </div>
        </div>
        <div className="flex flex-wrap items-center gap-2"><AppActions app={app} pkg={pkg} /></div>
      </div>
      <StatusNote app={app} className="mt-3" />
    </Panel>
  );
}

export function AppsListPage() {
  const { data: apps, isLoading, error, refetch } = useListAppsQuery();
  return (
    <PageShell title="Apps" description="Apps keep running on your machines. Scripts run once and exit. Only you can see this page." width="content" rhythm="banded" className="apps-scope" loading={isLoading}>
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
      {apps && apps.length > 0 ? <section className="flex flex-col gap-3" aria-label="Your apps">{apps.map((app) => <AppRow key={app.app_id} app={app} />)}</section> : null}
    </PageShell>
  );
}
