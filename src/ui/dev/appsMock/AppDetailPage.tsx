/** One app or script, with its tabs. Owner only. */
import { useState } from 'react';
import { Badge, PageShell, Tabs } from '../../components/apps/ui';
import { shareBadge } from './access';
import { AccessTab } from './AccessTab';
import { AppActions, AppStatusPill, StatusNote } from './bits';
import { useApps } from './context';
import { DataTab } from './DataTab';
import { refill } from '../../components/apps/inputs';
import { ProcessesTab } from './ProcessesTab';
import { HistoryTab, newDraft, RunTab } from './ScriptTabs';
import { SettingsTab } from './SettingsTab';
import { machinesOf, newestVersion, updateAvailable } from './store';
import type { App } from './types';
import { VersionsTab } from './VersionsTab';

const APP_TABS = [['processes', 'Processes'], ['versions', 'Versions'], ['data', 'Data'], ['access', 'Share & access'], ['settings', 'Settings']] as const;
const SCRIPT_TABS = [['run', 'Run'], ['history', 'History'], ['versions', 'Versions'], ['access', 'Share & access'], ['settings', 'Settings']] as const;

export function AppDetailPage({ app, tab }: { app: App; tab?: string }) {
  const { state } = useApps();
  const [draft, setDraft] = useState(() => newDraft(app));
  const tabs: ReadonlyArray<readonly [string, string]> = app.kind === 'script' ? SCRIPT_TABS : APP_TABS;
  const current = tabs.some(([id]) => id === tab) ? tab! : tabs[0][0];
  const go = (next: string) => { location.hash = `#/apps/${app.id}/${next}`; };
  return (
    <PageShell
      title={app.name}
      breadcrumbs={[{ label: 'Apps', href: '#/apps' }, { label: app.name }]}
      description={`${app.shape}. ${app.description}`}
      actions={<AppActions app={app} detail />}
      width="content"
      rhythm="banded"
    >
      <div className="flex flex-wrap items-center gap-x-3 gap-y-2 text-body-sm text-muted">
        <AppStatusPill app={app} />
        {updateAvailable(app) ? <Badge tone="info">Update available: v{newestVersion(app)}</Badge> : null}
        <span>v{app.runningVersion ?? newestVersion(app)}{app.runningVersion === null ? ` on next ${app.kind === 'script' ? 'run' : 'start'}` : ''}</span>
        <span>On {machinesOf(app).join(' and ')}</span>
        <Badge tone={app.share.mode === 'public' ? 'warning' : 'neutral'}>{shareBadge(app, state.now)}</Badge>
      </div>
      <StatusNote app={app} />
      <Tabs value={current} onChange={go}>
        <Tabs.List label={`${app.name} sections`} className="overflow-x-auto overflow-y-hidden">
          {tabs.map(([id, label]) => <Tabs.Tab key={id} value={id} className="shrink-0 whitespace-nowrap" data-debug-id={`apps-tab-${id}`}>{label}</Tabs.Tab>)}
        </Tabs.List>
        {tabs.map(([id]) => (
          <Tabs.Panel key={id} value={id} className="pt-4 outline-none focus-visible:shadow-focus">
            {id === 'processes' ? <ProcessesTab app={app} /> : null}
            {id === 'versions' ? <VersionsTab app={app} /> : null}
            {id === 'data' ? <DataTab app={app} /> : null}
            {id === 'access' ? <AccessTab app={app} /> : null}
            {id === 'settings' ? <SettingsTab app={app} /> : null}
            {id === 'run' ? <RunTab app={app} draft={draft} onDraft={setDraft} /> : null}
            {id === 'history' ? (
              <HistoryTab app={app} onRunAgain={(run) => { setDraft({ values: refill(app.inputs, run.inputs), fromRun: run.number }); go('run'); }} />
            ) : null}
          </Tabs.Panel>
        ))}
      </Tabs>
    </PageShell>
  );
}
