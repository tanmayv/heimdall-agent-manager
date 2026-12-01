/** Data: volumes and local snapshots. */
import { useState } from 'react';
import { Button, EmptyState, FormField, Input, Modal, Panel, Text } from '../../components/apps/ui';
import { Notice } from '../../components/apps/Notice';
import { ago, ConfirmDialog, Fact, FactList, Mono } from './bits';
import { useApps } from './context';
import { dataIsIdle } from './store';
import type { App, Snapshot, Volume } from './types';

function DeleteDataDialog({ app, volume, onClose }: { app: App; volume: Volume; onClose: () => void }) {
  const { dispatch, toast } = useApps();
  const [typed, setTyped] = useState('');
  return (
    <Modal open onOpenChange={(open) => { if (!open) onClose(); }} title={`Delete the data in ${volume.name}?`} size="sm">
      <Modal.Body className="flex flex-col gap-3">
        <Notice tone="danger">The volume and its {volume.snapshots.length} local snapshots are deleted from {volume.machine}. This cannot be undone.</Notice>
        <FormField label={`Type ${app.name} to confirm`}><Input value={typed} onChange={setTyped} width="full" autoComplete="off" /></FormField>
      </Modal.Body>
      <Modal.Footer>
        <Button variant="ghost" onClick={onClose}>Cancel</Button>
        <Button
          variant="danger"
          disabled={typed !== app.name}
          onClick={() => {
            dispatch({ type: 'delete-data', appId: app.id, volume: volume.name });
            toast('Data deleted');
            onClose();
          }}
        >
          Delete data
        </Button>
      </Modal.Footer>
    </Modal>
  );
}

function VolumePanel({ app, volume }: { app: App; volume: Volume }) {
  const { state, dispatch, toast } = useApps();
  const [snapshotting, setSnapshotting] = useState(false);
  const [restoring, setRestoring] = useState<Snapshot | null>(null);
  const [deleting, setDeleting] = useState(false);
  const idle = dataIsIdle(app);
  return (
    <Panel
      title={`Volume ${volume.name}`}
      actions={<Button variant="secondary" size="sm" disabled={!idle && app.status !== 'running'} onClick={() => setSnapshotting(true)}>Take snapshot</Button>}
    >
      <div className="flex flex-col gap-4">
        <FactList>
          <Fact label="Pinned to">{volume.machine}</Fact>
          <Fact label="Written by">{volume.writer} only, through <Mono>{volume.envVar}</Mono></Fact>
          <Fact label="Size">{volume.sizeMb} MB</Fact>
        </FactList>
        <div>
          <Text as="h3" role="title" className="m-0">Local snapshots</Text>
          {volume.snapshots.length === 0 ? <Text as="p" role="body-sm" tone="muted">No snapshots.</Text> : (
            <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
              {volume.snapshots.map((s) => (
                <li key={s.id} className="flex flex-wrap items-center justify-between gap-3 py-3">
                  <div className="min-w-0 flex-1 basis-40">
                    <Text as="p" role="body" className="m-0">{s.reason}</Text>
                    <Text as="p" role="body-sm" tone="muted" className="m-0">{ago(s.takenAt, state.now)}, {s.sizeMb} MB, on {volume.machine}</Text>
                  </div>
                  <Button variant="secondary" size="sm" disabled={!idle} onClick={() => setRestoring(s)} aria-label={`Restore snapshot: ${s.reason}, ${ago(s.takenAt, state.now)}`}>Restore</Button>
                </li>
              ))}
            </ul>
          )}
        </div>
        <div className="flex flex-wrap items-center gap-3">
          <Button variant="danger" size="sm" disabled={!idle} onClick={() => setDeleting(true)}>Delete data</Button>
          {idle ? null : <Text role="body-sm" tone="muted">Stop the app to restore or delete data.</Text>}
        </div>
      </div>
      <ConfirmDialog
        open={snapshotting}
        onOpenChange={setSnapshotting}
        title="Take a snapshot?"
        confirmLabel="Take snapshot"
        onConfirm={() => { dispatch({ type: 'snapshot', appId: app.id }); toast(idle ? 'Snapshot taken' : 'Stopping to take a snapshot'); }}
      >
        <span>{idle ? `The copy is stored on ${volume.machine}.` : `The app stops while the data is copied on ${volume.machine}, then starts again.`}</span>
      </ConfirmDialog>
      <ConfirmDialog
        open={restoring !== null}
        onOpenChange={(open) => { if (!open) setRestoring(null); }}
        title="Restore this snapshot?"
        confirmLabel="Restore snapshot"
        variant="danger"
        acknowledge="I understand that newer data is lost"
        onConfirm={() => {
          if (!restoring) return;
          dispatch({ type: 'restore', appId: app.id, volume: volume.name, snapshotId: restoring.id });
          toast('Snapshot restored');
        }}
      >
        <span>Everything written since {restoring ? ago(restoring.takenAt, state.now) : ''} is replaced.</span>
      </ConfirmDialog>
      {deleting ? <DeleteDataDialog app={app} volume={volume} onClose={() => setDeleting(false)} /> : null}
    </Panel>
  );
}

export function DataTab({ app }: { app: App }) {
  if (app.volumes.length === 0) {
    return <EmptyState icon="layers" title="This app keeps no data" description="Add a volume to a process in the manifest to keep data between versions." />;
  }
  const machines = [...new Set(app.volumes.map((v) => v.machine))].join(' and ');
  return (
    <div className="flex flex-col gap-4">
      <Notice tone="warning" title="Snapshots are local only">
        Data and snapshots are both on {machines}. They help with bad upgrades and mistakes. If that machine or its disk is lost, the data is lost.
      </Notice>
      {app.volumes.map((v) => <VolumePanel key={v.name} app={app} volume={v} />)}
    </div>
  );
}
