/** Processes: service map, health and logs. */
import { useState } from 'react';
import { Badge, Button, Icon, Panel, Select, Text } from '../../components/apps/ui';
import { Mono, OutputBox, ProcessStatePill } from './bits';
import { useApps } from './context';
import { isOnline } from './store';
import type { App, AppProcess } from './types';

/** Callers first, so the map reads in the direction of the calls. */
function inCallOrder(processes: AppProcess[]): AppProcess[] {
  const depth = (p: AppProcess, seen: string[] = []): number => {
    const callers = processes.filter((x) => x.needs.includes(p.name) && !seen.includes(x.name));
    return callers.length === 0 ? 0 : 1 + Math.max(...callers.map((c) => depth(c, [...seen, p.name])));
  };
  return [...processes].sort((a, b) => depth(a) - depth(b));
}

function ServiceMap({ app }: { app: App }) {
  const { state } = useApps();
  const ordered = inCallOrder(app.processes);
  return (
    <ol className="m-0 flex list-none flex-col gap-2 p-0 md:flex-row md:items-stretch" data-debug-id="apps-service-map">
      {ordered.map((p, i) => {
        const next = ordered[i + 1];
        const calls = next && p.needs.includes(next.name);
        return (
          <li key={p.name} className="flex min-w-0 flex-col gap-2 md:flex-1 md:flex-row md:items-center">
            <div className="flex min-w-0 flex-1 flex-col gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface p-3">
              <div className="flex flex-wrap items-center gap-2">
                <Text role="title">{p.name}</Text>
                <ProcessStatePill state={p.state} />
              </div>
              <Text role="body-sm" tone="muted">
                {p.machine}{isOnline(state, p.machine) ? '' : ' (offline)'}
              </Text>
              <div><Badge tone={p.exposed ? 'info' : 'neutral'}>{p.exposed ? 'Exposed at the app URL' : 'Internal only'}</Badge></div>
            </div>
            {calls ? (
              <div className="flex items-center gap-2 self-center text-caption text-muted md:w-16 md:flex-col md:text-center">
                <span className="md:hidden"><Icon name="arrow-down" size="md" /></span>
                <span className="hidden md:inline"><Icon name="arrow-right" size="md" /></span>
                <span>calls {next.name}{p.machine === next.machine ? '' : ' through the Hub'}</span>
              </div>
            ) : null}
          </li>
        );
      })}
    </ol>
  );
}

export function ProcessesTab({ app }: { app: App }) {
  const { dispatch } = useApps();
  const [logsOf, setLogsOf] = useState(app.processes[0].name);
  const selected = app.processes.find((p) => p.name === logsOf) ?? app.processes[0];
  return (
    <div className="flex flex-col gap-4">
      <Panel title="Service map"><ServiceMap app={app} /></Panel>
      <Panel title="Processes">
        <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
          {app.processes.map((p) => (
            <li key={p.name} className="flex flex-wrap items-center justify-between gap-3 py-3 first:pt-0 last:pb-0">
              <div className="flex min-w-0 flex-1 basis-48 flex-col gap-1">
                <div className="flex flex-wrap items-center gap-2"><Text role="title">{p.name}</Text><ProcessStatePill state={p.state} /></div>
                <Text role="body-sm" tone="muted"><Mono>{p.run}</Mono> on {p.machine}</Text>
              </div>
              <div className="flex flex-wrap gap-2">
                <Button variant="ghost" size="sm" onClick={() => setLogsOf(p.name)} aria-label={`Show logs of ${p.name}`}>Logs</Button>
                <Button
                  variant="secondary"
                  size="sm"
                  disabled={!['running', 'failed'].includes(app.status) || !['running', 'failed'].includes(p.state)}
                  onClick={() => dispatch({ type: 'restart-process', appId: app.id, process: p.name })}
                  aria-label={`Restart ${p.name}`}
                >
                  Restart
                </Button>
              </div>
            </li>
          ))}
        </ul>
      </Panel>
      <Panel
        title="Logs"
        actions={(
          <Select
            aria-label="Process"
            size="sm"
            value={selected.name}
            onChange={setLogsOf}
            options={app.processes.map((p) => ({ value: p.name, label: p.name }))}
          />
        )}
      >
        <OutputBox label={`Logs of ${selected.name}`} lines={selected.logs} empty="No log lines yet." />
      </Panel>
    </div>
  );
}
