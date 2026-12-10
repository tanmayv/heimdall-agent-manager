/** Start, Stop, Restart, Open and Share, and how an app is doing. */
import { useState } from 'react';
import type { App, AppPackage, AppRun } from '../../api/endpoints/apps';
import { restartApp, startApp, stopApp, type Started } from './appsClient';
import { appHref, canStop, envOf, openUrl, reasonText, runIsOpen, runShown } from './appsModel';
import { Notice } from './Notice';
import { ConfirmDialog } from './parts';
import { DeleteAppDialog } from './DeleteAppDialog';
import { ShareDialog } from './ShareDialog';
import { Button, StatusPill, type Tone } from './ui';
import { useAppAction, useMachines, useToast } from './useApps';

export function RunPill({ run }: { run: AppRun | null | undefined }) {
  const { label, tone } = runShown(run);
  return <StatusPill tone={tone} data-debug-id="apps-status">{label}</StatusPill>;
}

/** Why a run waits, is degraded or failed; and that a machine is away. */
export function StatusNote({ app, env = 'prod', className }: { app: App; env?: 'prod' | 'dev'; className?: string }) {
  const { nameOf, isOnline } = useMachines();
  const run = envOf(app, env)?.run;
  if (!run) return null;
  const away = runIsOpen(run) && !isOnline(run.bridge_id);
  const text = run.reason ? reasonText(run.reason, run.reason_detail, nameOf) : '';
  if (!away && (!text || (!runIsOpen(run) && run.status !== 'failed'))) return null;
  const tone: Tone = run.status === 'failed' ? 'danger' : away || run.status === 'degraded' ? 'warning' : 'info';
  return (
    <div className={className}>
      <Notice tone={tone} role="status" title={away ? `${nameOf(run.bridge_id)} is offline` : undefined}>
        {away ? 'Nothing here is up to date until it is back. What you ask for is kept and done then.' : text}
      </Notice>
    </div>
  );
}

export function AppActions({ app, pkg, detail = false }: { app: App; pkg: AppPackage | undefined; detail?: boolean }) {
  const { busy, actOrToast } = useAppAction(app.app_id);
  // Cards are compact; the detail page keeps full-size buttons.
  const size = detail ? 'md' : 'sm';
  const toast = useToast();
  const [sharing, setSharing] = useState(false);
  const [restarting, setRestarting] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const deletionPending = app.deleting;
  const env = envOf(app, 'prod');
  const url = openUrl(env);
  const scriptsOnly = Boolean(pkg?.known && pkg.processes.length === 0);
  const started = async (name: string, run: () => Promise<Started>) => {
    const result = await actOrToast(name, run);
    if (result?.note) toast('Started', result.note);
  };
  return (
    <>
      {deletionPending ? null : scriptsOnly ? (
        detail ? null : <Button size={size} variant="secondary" onClick={() => { window.location.hash = appHref(app.slug, 'scripts'); }} data-debug-id={`apps-scripts-${app.app_id}`} aria-label={`Scripts of ${app.name}`}>Scripts</Button>
      ) : canStop(env) ? (
        <>
          <Button key="stop" size={size} variant="secondary" loading={busy === 'stop'} disabled={busy !== ''} onClick={() => void actOrToast('stop', () => stopApp(app, 'prod'))} data-debug-id={`apps-stop-${app.app_id}`} aria-label={`Stop ${app.name}`}>Stop</Button>
          {detail ? <Button size={size} variant="ghost" disabled={busy !== ''} onClick={() => setRestarting(true)} data-debug-id={`apps-restart-${app.app_id}`}>Restart</Button> : null}
        </>
      ) : (
        <Button
          key="start"
          size={size}
          variant={detail ? 'primary' : 'secondary'}
          loading={busy === 'start'}
          disabled={busy !== ''}
          onClick={() => void started('start', () => startApp(app, 'prod'))}
          data-debug-id={`apps-start-${app.app_id}`}
          aria-label={`Start ${app.name}`}
        >
          {env?.run?.status === 'failed' ? 'Start again' : 'Start'}
        </Button>
      )}
      {deletionPending || scriptsOnly ? null : (
        <Button
          size={size}
          variant={detail && url ? 'primary' : 'secondary'}
          disabled={!url}
          onClick={() => { window.open(url, '_blank', 'noopener,noreferrer'); }}
          data-debug-id={`apps-open-${app.app_id}`}
          aria-label={`Open ${app.name}`}
        >
          Open
        </Button>
      )}
      {deletionPending ? null : <Button size={size} variant="ghost" onClick={() => setSharing(true)} data-debug-id={`apps-share-${app.app_id}`} aria-label={`Share ${app.name}`}>Share</Button>}
      {detail ? <Button variant="danger" onClick={() => setDeleting(true)} disabled={busy !== ''} data-debug-id="apps-delete">{deletionPending ? 'Resume deletion' : 'Delete'}</Button> : null}
      {deleting ? <DeleteAppDialog app={app} onClose={() => setDeleting(false)} /> : null}
      {sharing ? <ShareDialog app={app} pkg={pkg} onClose={() => setSharing(false)} /> : null}
      <ConfirmDialog
        open={restarting}
        onOpenChange={setRestarting}
        title={`Restart ${app.name}?`}
        confirmLabel="Restart"
        onConfirm={() => void started('restart', () => restartApp(app, 'prod'))}
      >
        <span>It stops and starts again with the newest version{app.newest_version ? ` (v${app.newest_version.number}, or a newer one)` : ''}. People using it see the stopped page for a moment.</span>
      </ConfirmDialog>
    </>
  );
}
