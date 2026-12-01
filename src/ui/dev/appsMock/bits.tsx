/** Small shared pieces for the Apps screens. */
import { Button, StatusPill, type Tone } from '../../components/apps/ui';
import { Notice } from '../../components/apps/Notice';
import { isOpenable } from './access';
import { useApps } from './context';
import { activeRun, canStart, canStop, isOnline } from './store';
import type { App, AppStatus, ProcessState, ScriptRun } from './types';

export { ago, ConfirmDialog, copyText, Fact, FactList, Mono, OutputBox } from '../../components/apps/parts';

const APP_STATUS: Record<AppStatus, { label: string; tone: Tone }> = {
  stopped: { label: 'Stopped', tone: 'neutral' },
  starting: { label: 'Starting', tone: 'pending' },
  running: { label: 'Running', tone: 'success' },
  degraded: { label: 'Degraded', tone: 'warning' },
  failed: { label: 'Failed', tone: 'danger' },
  stopping: { label: 'Stopping', tone: 'pending' },
};

export function AppStatusPill({ app }: { app: App }) {
  if (app.kind === 'script') {
    const last = app.runs[0];
    return last ? <RunStatusPill run={last} prefix={last.status === 'running' ? '' : 'Last run '} /> : <StatusPill tone="neutral">Never run</StatusPill>;
  }
  const { label, tone } = APP_STATUS[app.status];
  return <StatusPill tone={tone} data-debug-id={`apps-status-${app.id}`}>{label}</StatusPill>;
}

const PROCESS_STATE: Record<ProcessState, { label: string; tone: Tone }> = {
  stopped: { label: 'Stopped', tone: 'neutral' },
  waiting: { label: 'Waiting', tone: 'pending' },
  starting: { label: 'Starting', tone: 'pending' },
  running: { label: 'Healthy', tone: 'success' },
  offline: { label: 'Machine offline', tone: 'warning' },
  failed: { label: 'Failed', tone: 'danger' },
  stopping: { label: 'Stopping', tone: 'pending' },
};

export function ProcessStatePill({ state }: { state: ProcessState }) {
  const { label, tone } = PROCESS_STATE[state];
  return <StatusPill tone={tone}>{label}</StatusPill>;
}

const RUN_STATUS: Record<ScriptRun['status'], { label: string; tone: Tone }> = {
  running: { label: 'Running', tone: 'info' },
  succeeded: { label: 'Succeeded', tone: 'success' },
  failed: { label: 'Failed', tone: 'danger' },
  stopped: { label: 'Stopped', tone: 'neutral' },
};

export function RunStatusPill({ run, prefix = '' }: { run: ScriptRun; prefix?: string }) {
  const { label, tone } = RUN_STATUS[run.status];
  return <StatusPill tone={tone}>{prefix ? `${prefix}${label.toLowerCase()}` : label}</StatusPill>;
}

export function duration(run: ScriptRun, now: number): string {
  return `${(((run.endedAt ?? now) - run.startedAt) / 1000).toFixed(1)} s`;
}

/** Start / Stop / Open / Share for an app; Run / Share for a script. Owner only. */
export function AppActions({ app, detail = false }: { app: App; detail?: boolean }) {
  const { state, dispatch, openShare } = useApps();
  if (app.kind === 'script') {
    const running = Boolean(activeRun(app));
    return (
      <>
        {/* The detail page has the real Run button in its form. */}
        {detail ? null : (
          <Button
            variant="secondary"
            disabled={!isOnline(state, app.processes[0].machine)}
            onClick={() => { location.hash = `#/apps/${app.id}/run`; }}
            data-debug-id={`apps-run-${app.id}`}
            aria-label={`${running ? 'View run of' : 'Run'} ${app.name}`}
          >
            {running ? 'View run' : 'Run'}
          </Button>
        )}
        <Button variant="ghost" onClick={() => openShare(app)} aria-label={`Share ${app.name}`}>Share</Button>
      </>
    );
  }
  const openable = isOpenable(app);
  return (
    <>
      {canStop(app) ? (
        <Button variant="secondary" onClick={() => dispatch({ type: 'stop', appId: app.id })} aria-label={`Stop ${app.name}`}>Stop</Button>
      ) : (
        <Button
          variant={detail ? 'primary' : 'secondary'}
          disabled={!canStart(app)}
          onClick={() => dispatch({ type: 'start', appId: app.id })}
          aria-label={`Start ${app.name}`}
        >
          Start
        </Button>
      )}
      {app.status === 'failed' ? (
        <Button variant={detail ? 'primary' : 'secondary'} onClick={() => dispatch({ type: 'start', appId: app.id })} aria-label={`Start ${app.name} again`}>Start again</Button>
      ) : null}
      <Button
        variant={detail && openable ? 'primary' : 'secondary'}
        disabled={!openable}
        onClick={() => { location.hash = `#/visit/${app.id}`; }}
        aria-label={`Open ${app.name}`}
      >
        Open
      </Button>
      <Button variant="ghost" onClick={() => openShare(app)} aria-label={`Share ${app.name}`}>Share</Button>
    </>
  );
}

export function StatusNote({ app }: { app: App }) {
  if (!app.statusNote) return null;
  const tone: Tone = app.status === 'failed' ? 'danger' : app.status === 'degraded' ? 'warning' : 'info';
  return <Notice tone={tone} role="status">{app.statusNote}</Notice>;
}
