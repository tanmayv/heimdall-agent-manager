/** Apps list: what you own, and what other people shared with you. */
import { Badge, Button, EmptyState, Link, PageShell, Panel, SectionHeader, Text } from '../../components/apps/ui';
import { shareBadge, sharedWith, VIEWER_LABEL } from './access';
import { AppActions, AppStatusPill, Mono, StatusNote } from './bits';
import { useApps } from './context';
import { machinesOf, newestVersion, updateAvailable } from './store';
import type { App } from './types';

function AppRow({ app }: { app: App }) {
  const { state } = useApps();
  const version = app.runningVersion ?? newestVersion(app);
  return (
    <Panel data-debug-id={`apps-row-${app.id}`}>
      <div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
        <div className="flex min-w-0 flex-1 flex-col gap-2">
          <div className="flex flex-wrap items-center gap-2">
            <Link href={`#/apps/${app.id}`} variant="standalone" className="text-title">{app.name}</Link>
            <AppStatusPill app={app} />
            {updateAvailable(app) ? <Badge tone="info">Update available</Badge> : null}
          </div>
          <Text role="body-sm" tone="muted">{app.shape}. {app.description}</Text>
          <div className="flex flex-wrap items-center gap-x-3 gap-y-2 text-body-sm text-muted">
            <span>On {machinesOf(app).join(' and ')}</span>
            <span><Mono>v{version}</Mono>{app.runningVersion === null ? ` on next ${app.kind === 'script' ? 'run' : 'start'}` : ''}</span>
            <Badge tone={app.share.mode === 'public' ? 'warning' : 'neutral'}>{shareBadge(app, state.now)}</Badge>
          </div>
        </div>
        <div className="flex flex-wrap items-center gap-2"><AppActions app={app} /></div>
      </div>
      {app.statusNote ? <div className="mt-3"><StatusNote app={app} /></div> : null}
    </Panel>
  );
}

function SharedRow({ app }: { app: App }) {
  return (
    <Panel data-debug-id={`apps-shared-${app.id}`}>
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="min-w-0 flex-1 basis-48">
          <Text role="title">{app.name}</Text>
          <Text as="p" role="body-sm" tone="muted" className="m-0">{app.description} Shared by the owner. You can open it.</Text>
        </div>
        <Button variant="secondary" onClick={() => { location.hash = `#/visit/${app.id}`; }} aria-label={`Open ${app.name}`}>Open</Button>
      </div>
    </Panel>
  );
}

export function AppsListPage() {
  const { state, dispatch, viewer } = useApps();
  if (viewer === 'signed-out') {
    return (
      <PageShell title="Apps" width="content" rhythm="banded">
        <EmptyState icon="lock" title="Sign in to see your apps" description="Public apps and secret links open without signing in." />
      </PageShell>
    );
  }
  const mine = viewer === 'owner' && !state.showEmpty ? state.apps : [];
  const shared = sharedWith(state.apps, viewer);
  return (
    <PageShell
      title="Apps"
      description={viewer === 'owner' ? 'Apps keep running on your machines. Scripts run once and exit.' : `Signed in as ${VIEWER_LABEL[viewer]}.`}
      width="content"
      rhythm="banded"
    >
      <section className="flex flex-col gap-3" aria-label="Your apps">
        <SectionHeader title="Your apps" />
        {mine.length === 0 ? (
          <EmptyState
            icon="rocket"
            title="No apps yet"
            description={<>Add a manifest such as <Mono>.ninjy/apps/my-app.json</Mono> to a project to see it here.</>}
            action={viewer === 'owner' && state.showEmpty
              ? <Button variant="primary" onClick={() => dispatch({ type: 'empty', empty: false })}>Show the example apps</Button>
              : undefined}
          />
        ) : mine.map((app) => <AppRow key={app.id} app={app} />)}
      </section>
      <section className="flex flex-col gap-3" aria-label="Shared with me">
        <SectionHeader title="Shared with me" />
        {shared.length === 0
          ? <EmptyState title="Nothing shared with you" description="Apps that other people share with you by name appear here." />
          : shared.map((app) => <SharedRow key={app.id} app={app} />)}
      </section>
    </PageShell>
  );
}
