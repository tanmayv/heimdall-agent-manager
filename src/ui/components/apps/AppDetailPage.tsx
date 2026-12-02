/** One package: its app and its scripts, versions, data and settings. */
import { skipToken } from '@reduxjs/toolkit/query';
import { useAppLinksQuery, useAppPackageQuery, useAppVersionsQuery, useFetchAppQuery, type App, type AppPackage } from '../../api/endpoints/apps';
import { apiErrorText, queryErrorStatus } from '../../api/cookieFetch';
import { AppActions, RunPill, StatusNote } from './AppActions';
import { APPS_ROUTE, appHref, APP_TABS, envOf, machinesOf, runIsOpen, type AppTab } from './appsModel';
import { DataTab } from './DataTab';
import { Notice } from './Notice';
import { Fact, FactList } from './parts';
import { ProcessesTab } from './ProcessesTab';
import { ScriptsTab } from './ScriptsTab';
import { SettingsTab } from './SettingsTab';
import { Badge, Button, EmptyState, Link, PageShell, Tabs } from './ui';
import { useMachines } from './useApps';
import { VersionsTab } from './VersionsTab';

/** Who can open it, and which version is live, are separate questions with separate controls. */
function Facts({ app, pkg }: { app: App; pkg: AppPackage | undefined }) {
  const { nameOf, isOnline } = useMachines();
  const { data: links } = useAppLinksQuery({ appId: app.app_id });
  const live = useLiveVersion(app);
  const env = envOf(app, 'prod');
  const scriptsOnly = Boolean(pkg?.known && pkg.processes.length === 0);
  const active = links?.filter((l) => l.state === 'active').length ?? 0;
  return (
    <FactList>
      <Fact label="Status"><span className="flex flex-wrap items-center gap-2">{scriptsOnly ? <Badge>Scripts only</Badge> : <RunPill run={env?.run} />}</span></Fact>
      <Fact label="Runs on">{machinesOf(env).map((id) => `${nameOf(id)}${isOnline(id) ? '' : ' (offline)'}`).join(', ') || 'No machine yet'}</Fact>
      {scriptsOnly ? null : (
        <Fact label="Which version is live">
          <span className="flex flex-wrap items-center gap-2" data-debug-id="apps-live-version">
            {live}
            {env?.update_available && app.newest_version ? <Badge tone="info">Update available: v{app.newest_version.number}</Badge> : null}
            <Link href={appHref(app.slug, 'versions')} data-debug-id="apps-live-version-change">Versions</Link>
          </span>
        </Fact>
      )}
      <Fact label="Who can open it">
        <span data-debug-id="apps-who-can-open">{scriptsOnly ? 'Nobody else: scripts have no link' : links === undefined ? 'Only you, unless links are active' : active === 0 ? 'Only you' : `You, and anyone with one of ${active} active ${active === 1 ? 'link' : 'links'}`}</span>
      </Fact>
    </FactList>
  );
}

function useLiveVersion(app: App): string {
  const run = envOf(app, 'prod')?.run;
  const { data: versions } = useAppVersionsQuery({ appId: app.app_id });
  if (!runIsOpen(run)) return app.newest_version ? `None. v${app.newest_version.number} on the next start` : 'None yet';
  const version = versions?.find((v) => v.version_id === run!.version_id);
  return version ? `v${version.number}` : 'An unknown version';
}

export function AppDetailPage({ appRef, tab }: { appRef: string; tab?: AppTab }) {
  const { data: app, isLoading, error, refetch } = useFetchAppQuery({ ref: appRef });
  const run = app ? envOf(app, 'prod')?.run : undefined;
  const { data: pkg } = useAppPackageQuery(app ? { appId: app.app_id, env: 'prod', commit: runIsOpen(run) && run!.commit ? run!.commit : undefined } : skipToken);
  if (!app) {
    const missing = queryErrorStatus(error) === 404;
    return (
      <PageShell title={missing ? 'App not found' : 'App'} breadcrumbs={[{ label: 'Apps', href: `#${APPS_ROUTE}` }, { label: appRef }]} width="content" rhythm="banded" className="apps-scope" loading={isLoading}>
        {error ? (
          <EmptyState
            icon="alert"
            title={missing ? 'There is no such app' : 'The app could not be loaded'}
            description={missing ? 'It may belong to another account.' : apiErrorText(error)}
            action={<Button variant="secondary" onClick={() => { if (missing) window.location.hash = APPS_ROUTE; else void refetch(); }} data-debug-id="apps-detail-retry">{missing ? 'Back to Apps' : 'Try again'}</Button>}
          />
        ) : null}
      </PageShell>
    );
  }
  const scriptsOnly = Boolean(pkg?.known && pkg.processes.length === 0);
  const current = tab ?? (scriptsOnly ? 'scripts' : 'processes');
  return (
    <PageShell
      title={app.name}
      breadcrumbs={[{ label: 'Apps', href: `#${APPS_ROUTE}` }, { label: app.name }]}
      description={app.description || undefined}
      actions={<AppActions app={app} pkg={pkg} detail />}
      width="content"
      rhythm="banded"
      className="apps-scope"
    >
      {error ? <Notice tone="warning" title="This may be out of date">{apiErrorText(error)}</Notice> : null}
      {app.deleting ? <Notice tone="warning" title="Deletion pending">This app cannot start. Use Resume deletion to finish removing it.</Notice> : null}
      <Facts app={app} pkg={pkg} />
      <StatusNote app={app} />
      {pkg && !pkg.known ? (
        <Notice tone="info" title="The package was not read yet">
          Approve a machine under <Link href={appHref(app.slug, 'settings')}>Settings</Link>, then check for updates under <Link href={appHref(app.slug, 'versions')}>Versions</Link>. The machine reads the manifest; the Hub never does.
        </Notice>
      ) : null}
      <Tabs value={current} onChange={(next) => { window.location.hash = appHref(app.slug, next as AppTab); }}>
        <Tabs.List label={`${app.name} sections`} className="overflow-x-auto overflow-y-hidden">
          {APP_TABS.map(([id, text]) => <Tabs.Tab key={id} value={id} className="shrink-0 whitespace-nowrap" data-debug-id={`apps-tab-${id}`}>{text}</Tabs.Tab>)}
        </Tabs.List>
        {APP_TABS.map(([id]) => (
          <Tabs.Panel key={id} value={id} className="pt-4 outline-none focus-visible:shadow-focus">
            {id !== current ? null
              : id === 'processes' ? <ProcessesTab app={app} pkg={pkg} />
                : id === 'scripts' ? <ScriptsTab app={app} />
                  : id === 'versions' ? <VersionsTab app={app} pkg={pkg} />
                    : id === 'data' ? <DataTab app={app} />
                      : <SettingsTab app={app} pkg={pkg} />}
          </Tabs.Panel>
        ))}
      </Tabs>
    </PageShell>
  );
}
