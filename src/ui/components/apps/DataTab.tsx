/** Data: the volumes of an environment, and their deletion. */
import { useState, type FormEvent } from 'react';
import { useAppPackageQuery, useAppRunsQuery, useAppVolumesQuery, type App, type AppEnvName, type AppVolume } from '../../api/endpoints/apps';
import { apiErrorText } from '../../api/cookieFetch';
import { deleteVolume } from './appsClient';
import { isIdle, usersOfVolume } from './appsModel';
import { EnvSelect } from './EnvSelect';
import { Notice } from './Notice';
import { ago, Fact, FactList } from './parts';
import { Button, EmptyState, FormField, Input, Modal, Panel, StatusPill, Text } from './ui';
import { useAppAction, useMachines, useNow } from './useApps';

function DeleteDialog({ app, env, volume, onClose }: { app: App; env: AppEnvName; volume: AppVolume; onClose: () => void }) {
  const { nameOf } = useMachines();
  const { busy, act } = useAppAction(app.app_id);
  const [typed, setTyped] = useState('');
  const [problem, setProblem] = useState('');
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (typed !== volume.name || busy) return;
    const result = await act('delete', () => deleteVolume(app, env, volume, typed), 'Data deleted');
    if (result.ok) onClose();
    else setProblem((result as { message: string }).message);
  };
  return (
    <Modal className="apps-scope" open onOpenChange={(open) => { if (!open) onClose(); }} title={`Delete the data in ${volume.name}?`} size="sm" data-debug-id="apps-delete-volume">
      <form onSubmit={(e) => void submit(e)}>
        <Modal.Body className="flex flex-col gap-3">
          <Notice tone="danger">Everything in this volume is deleted from {nameOf(volume.bridge_id)}. There is no copy, and this cannot be undone.</Notice>
          <FormField label={`Type ${volume.name} to confirm`}><Input value={typed} onChange={setTyped} width="full" autoComplete="off" data-debug-id="apps-delete-volume-confirm" /></FormField>
          {problem ? <Notice tone="danger" role="alert">{problem}</Notice> : null}
          <div className="flex flex-wrap justify-end gap-2">
            <Button type="button" variant="ghost" onClick={onClose} data-debug-id="apps-delete-volume-cancel">Cancel</Button>
            <Button type="submit" variant="danger" loading={busy === 'delete'} disabled={typed !== volume.name || busy !== ''} data-debug-id="apps-delete-volume-action">Delete data</Button>
          </div>
        </Modal.Body>
      </form>
    </Modal>
  );
}

export function DataTab({ app }: { app: App }) {
  const [env, setEnv] = useState<AppEnvName>('prod');
  const [deleting, setDeleting] = useState<AppVolume | null>(null);
  const now = useNow();
  const { nameOf, isOnline } = useMachines();
  const { data: pkg } = useAppPackageQuery({ appId: app.app_id, env });
  const { data: runs } = useAppRunsQuery({ appId: app.app_id, env });
  const { data, isLoading, error } = useAppVolumesQuery({ appId: app.app_id, env });
  const volumes = (data ?? []).filter((v) => v.state !== 'deleted');
  const idle = runs ? isIdle(runs) : false;
  return (
    <div className="flex flex-col gap-4">
      <EnvSelect value={env} onChange={(next) => { setEnv(next); setDeleting(null); }} />
      {error ? <Notice tone="danger" title="The volumes could not be loaded">{apiErrorText(error)}</Notice> : null}
      {isLoading ? <Text role="body-sm" tone="muted">Loading…</Text> : null}
      {data && volumes.length === 0 ? <EmptyState icon="layers" title="No data yet" description="A volume in the manifest appears here after the first run that uses it." /> : null}
      {volumes.length > 0 ? (
        <Notice tone="warning" title="There is no copy of this data">
          Each volume is on one machine. If that machine or its disk is lost, the data is lost. Stopping, updating and rolling back keep it.
        </Notice>
      ) : null}
      {volumes.map((volume) => {
        const users = usersOfVolume(pkg, volume.name);
        const online = isOnline(volume.bridge_id);
        return (
          <Panel key={volume.volume_id} title={`Volume ${volume.name}`} data-debug-id={`apps-volume-${volume.volume_id}`}>
            <div className="flex flex-col gap-4">
              <FactList>
                <Fact label="On">{nameOf(volume.bridge_id)}{online ? '' : ' (offline)'}</Fact>
                <Fact label="Used by">{users.length > 0 ? users.join(', ') : 'Nothing in this version'}</Fact>
                <Fact label="State">{volume.state === 'ready' ? <StatusPill tone="success">In use</StatusPill> : <StatusPill tone="pending">Not written yet</StatusPill>}</Fact>
                <Fact label="Since">{ago(Date.parse(volume.created_at), now)}</Fact>
              </FactList>
              <div className="flex flex-wrap items-center gap-3">
                <Button variant="danger" size="sm" disabled={!idle} onClick={() => setDeleting(volume)} data-debug-id={`apps-volume-delete-${volume.volume_id}`} aria-label={`Delete the data in ${volume.name}`}>Delete data</Button>
                {idle ? (online ? null : <Text role="body-sm" tone="muted">The machine must be online to delete its data.</Text>) : <Text role="body-sm" tone="muted">Stop the app and its scripts to delete data.</Text>}
              </div>
            </div>
          </Panel>
        );
      })}
      {deleting ? <DeleteDialog key={deleting.volume_id} app={app} env={env} volume={deleting} onClose={() => setDeleting(null)} /> : null}
    </div>
  );
}
