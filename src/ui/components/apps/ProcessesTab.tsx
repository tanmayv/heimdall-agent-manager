/** Processes: who calls whom and on which machine, health and output. */
import { useState } from 'react';
import { skipToken } from '@reduxjs/toolkit/query';
import { useAppRunQuery, type App, type AppPackage, type AppProcessRow, type PackageProcess } from '../../api/endpoints/apps';
import { envOf, inCallOrder, machineOfProcess, needRoutes, processShown, runActorsText, startMachine, type NeedRoute } from './appsModel';
import { Mono } from './parts';
import { RunOutput } from './RunOutput';
import { Badge, Button, EmptyState, Panel, Select, StatusPill, Text } from './ui';
import { useMachines } from './useApps';

type Row = { name: string; definition?: PackageProcess; state?: AppProcessRow };

function rowsOf(pkg: AppPackage | undefined, states: AppProcessRow[]): Row[] {
  const names = [...new Set([...(pkg ? inCallOrder(pkg.processes).map((p) => p.name) : []), ...states.map((s) => s.name)])];
  return names.map((name) => ({ name, definition: pkg?.processes.find((p) => p.name === name), state: states.find((s) => s.name === name) }));
}

function Pill({ state }: { state?: AppProcessRow }) {
  const { isOnline } = useMachines();
  const { label, tone } = processShown(state?.status, !state || isOnline(state.bridge_id));
  return <StatusPill tone={tone}>{label}</StatusPill>;
}

function routeText(route: NeedRoute, nameOf: (id: string) => string): string {
  if (route.how === 'unknown') return `${route.need}: machine not chosen yet`;
  return route.how === 'direct' ? `${route.need}: on this machine, direct` : `${route.need}: on ${nameOf(route.machine)}, through the Hub`;
}

export function ProcessesTab({ app, pkg }: { app: App; pkg: AppPackage | undefined }) {
  const { nameOf, isOnline } = useMachines();
  const env = envOf(app, 'prod');
  const run = env?.run;
  const { data: detail } = useAppRunQuery(run ? { appId: app.app_id, runId: run.run_id } : skipToken);
  const states = (detail?.run_id === run?.run_id ? detail?.processes : undefined) ?? [];
  const rows = rowsOf(pkg, states);
  const [picked, setPicked] = useState('');
  if (pkg?.known && pkg.processes.length === 0) return <EmptyState icon="terminal" title="This package has only scripts" description="Scripts run once and exit. They are under Scripts." />;
  if (rows.length === 0) return <EmptyState icon="layers" title="No processes known yet" description="They appear when a machine has read the manifest." />;
  const selected = rows.find((r) => r.name === picked) ?? rows[0];
  // Where each process is, or will be at the next start: the run's placement first, then the bindings.
  // The package's first process in manifest order, not the map's call order: that is the role the Hub starts with.
  const fallback = startMachine(env, pkg?.processes[0]?.role ?? '');
  const machineOf = (name: string) => {
    const row = rows.find((r) => r.name === name);
    return machineOfProcess(name, row?.state?.role ?? row?.definition?.role ?? '', states, env?.bindings ?? null, fallback);
  };
  const where = (name: string, state?: AppProcessRow) => {
    const machine = machineOf(name);
    if (!machine) return 'Machine not chosen yet';
    return `${state ? 'On' : 'Runs on'} ${nameOf(machine)}${isOnline(machine) ? '' : ' (offline)'}`;
  };
  const several = new Set(rows.map((r) => machineOf(r.name)).filter(Boolean)).size > 1;
  return (
    <div className="flex flex-col gap-4">
      <Panel title="Service map">
        {several ? <Text role="body-sm" tone="muted" className="mb-3">This app runs on several machines. A call to another machine goes through the Hub; the process sees the same address either way.</Text> : null}
        <ul className="m-0 flex list-none flex-col gap-2 p-0 md:flex-row md:flex-wrap md:items-stretch" data-debug-id="apps-service-map">
          {rows.map(({ name, definition, state }) => (
            <li key={name} className="flex min-w-0 flex-col gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface p-3 md:min-w-48 md:flex-1" data-debug-id={`apps-service-${name}`}>
              <div className="flex flex-wrap items-center gap-2"><Text role="title" className="break-all">{name}</Text><Pill state={state} /></div>
              <Text role="body-sm" tone="muted" className="break-words">{where(name, state)}{definition?.role ? `, role ${definition.role}` : ''}</Text>
              {definition && definition.needs.length > 0 ? (
                <ul className="m-0 flex list-none flex-col gap-1 p-0" aria-label={`What ${name} calls`}>
                  {needRoutes(definition.needs, machineOf(name), machineOf).map((route) => (
                    <li key={route.need} className="min-w-0" data-debug-id={`apps-service-${name}-needs-${route.need}`}>
                      <Text role="body-sm" tone="muted" className="break-words">Calls {routeText(route, nameOf)}</Text>
                    </li>
                  ))}
                </ul>
              ) : null}
              <div><Badge tone={definition?.expose ? 'info' : 'neutral'}>{definition?.expose ? 'Opens at the app address' : 'Internal only'}</Badge></div>
            </li>
          ))}
        </ul>
      </Panel>
      <Panel title="Processes">
        {runActorsText(run) ? <Text role="body-sm" tone="muted" className="mb-3" data-debug-id="apps-run-actors">{runActorsText(run)}</Text> : null}
        <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
          {rows.map(({ name, definition, state }) => (
            <li key={name} className="flex flex-wrap items-center justify-between gap-3 py-3 first:pt-0 last:pb-0" data-debug-id={`apps-process-${name}`}>
              <div className="flex min-w-0 flex-1 basis-48 flex-col gap-1">
                <div className="flex flex-wrap items-center gap-2"><Text role="title" className="break-all">{name}</Text><Pill state={state} /></div>
                <Text role="body-sm" tone="muted" className="break-words">
                  {[
                    where(name, state),
                    definition?.port ? `Port: ${definition.port}` : '',
                    definition?.health ? `Health check ${definition.health}` : '',
                    definition?.restart ? `Restart: ${definition.restart}` : '',
                    state && state.restart_count > 0 ? `Restarted ${state.restart_count} times` : '',
                    state && typeof state.exit_code === 'number' ? `Exit code ${state.exit_code}` : '',
                  ].filter(Boolean).join(', ')}
                </Text>
              </div>
              <Button variant="ghost" size="sm" disabled={!state} onClick={() => setPicked(name)} data-debug-id={`apps-process-logs-${name}`} aria-label={`Show the output of ${name}`}>Output</Button>
            </li>
          ))}
        </ul>
      </Panel>
      <Panel
        title="Output"
        actions={<Select aria-label="Process" size="sm" value={selected.name} onChange={setPicked} options={rows.map((r) => ({ value: r.name, label: r.name }))} data-debug-id="apps-process-select" />}
      >
        {run && selected.state
          ? <RunOutput key={`${run.run_id}-${selected.name}`} run={run} process={selected.name} label={`Output of ${selected.name}`} />
          : <Text role="body-sm" tone="muted">Start the app to see the output of <Mono>{selected.name}</Mono>.</Text>}
      </Panel>
    </div>
  );
}
