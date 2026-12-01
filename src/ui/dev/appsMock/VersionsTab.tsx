/** Versions: published commits, update, roll back, publish rule and the Dev run. */
import { useState } from 'react';
import { Badge, Button, Checkbox, FormField, Input, Panel, Radio, Select, StatusPill, Text } from '../../components/apps/ui';
import { Notice } from '../../components/apps/Notice';
import { ago, ConfirmDialog, Fact, FactList, Mono } from './bits';
import { useApps } from './context';
import { APPS_DOMAIN } from './seed';
import { canStart, canStop, machinesOf, migrationBetween, newestVersion, snapshotsBefore, updateAvailable } from './store';
import type { App, AppVersion, DevRun } from './types';

function PublishRulePanel({ app }: { app: App }) {
  const { dispatch, toast } = useApps();
  const [mode, setMode] = useState(app.publish.mode);
  const [ref, setRef] = useState(app.publish.ref);
  const changed = mode !== app.publish.mode || ref !== app.publish.ref;
  const error = ref.trim() === '' ? `Enter a ${mode === 'branch' ? 'branch name' : 'tag pattern'}.` : undefined;
  return (
    <Panel title="Published from">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (error) return;
          dispatch({ type: 'publish-rule', appId: app.id, rule: { mode, ref: ref.trim() } });
          toast('Publish rule saved');
        }}
      >
        <div role="radiogroup" aria-label="Publish rule" className="flex flex-col gap-2">
          <Radio name={`publish-${app.id}`} checked={mode === 'branch'} onChange={() => { setMode('branch'); setRef('main'); }} label="A branch: each new tip is a version" />
          <Radio name={`publish-${app.id}`} checked={mode === 'tag'} onChange={() => { setMode('tag'); setRef(`${app.urlLabel || app.id}-v*`); }} label="Tags: each matching tag is a version" />
        </div>
        <FormField label={mode === 'branch' ? 'Branch' : 'Tag pattern'} error={error} hint="Anyone who can push here can change what runs on your machines at the next start.">
          <Input value={ref} onChange={setRef} width="full" />
        </FormField>
        <div className="flex flex-wrap gap-2">
          <Button type="submit" variant="secondary" disabled={!changed || Boolean(error)}>Save rule</Button>
          <Button
            variant="ghost"
            onClick={() => {
              toast(app.unpublished ? `Found v${app.unpublished.number}` : 'No newer version found');
              dispatch({ type: 'check-updates', appId: app.id });
            }}
          >
            Check for updates
          </Button>
        </div>
      </form>
    </Panel>
  );
}

function DevRunPanel({ app }: { app: App }) {
  const { dispatch } = useApps();
  const machines = machinesOf(app);
  const multi = machines.length > 1;
  const hasData = app.volumes.length > 0;
  const [source, setSource] = useState<DevRun['source']>('branch');
  const [ref, setRef] = useState('feature/new-layout');
  const [data, setData] = useState<DevRun['data']>('empty');
  const needsRef = source !== 'working-tree';
  const error = needsRef && ref.trim() === '' ? `Enter a ${source}.` : undefined;
  if (app.dev) {
    const { dev } = app;
    return (
      <Panel
        title="Dev run"
        actions={<Button variant="secondary" size="sm" disabled={dev.status === 'stopping'} onClick={() => dispatch({ type: 'dev-stop', appId: app.id })}>Stop Dev run</Button>}
      >
        <div className="flex flex-col gap-4">
          <div className="flex flex-wrap items-center gap-2">
            <StatusPill tone={dev.status === 'running' ? 'success' : 'pending'}>{{ starting: 'Starting', running: 'Running', stopping: 'Stopping' }[dev.status]}</StatusPill>
            {dev.dirty ? <Badge tone="warning">Uncommitted changes</Badge> : null}
          </div>
          <FactList>
            <Fact label="Source">{dev.source === 'working-tree' ? `Working tree on ${machines[0]}` : <Mono>{dev.ref}</Mono>}</Fact>
            <Fact label="URL"><Mono>{`https://${app.urlLabel}-dev.${APPS_DOMAIN}`}</Mono></Fact>
            <Fact label="Data">{hasData ? (dev.data === 'empty' ? 'Dev data, started empty' : 'Dev data, copied from a published snapshot') : 'No data'}</Fact>
          </FactList>
          <Text role="body-sm" tone="muted">Only you can open it. The published app and its data are not touched.</Text>
        </div>
      </Panel>
    );
  }
  return (
    <Panel title="Dev run">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (!error) dispatch({ type: 'dev-start', appId: app.id, dev: { source, ref: ref.trim(), data } });
        }}
      >
        <Text role="body-sm" tone="muted">Runs other code beside the published app, with its own URL and its own data.</Text>
        <FormField label="Code" hint={multi ? 'This app uses 2 machines, so every machine must be able to fetch the commit.' : undefined}>
          <Select
            width="full"
            value={source}
            onChange={(v) => setSource(v as DevRun['source'])}
            options={[
              { value: 'branch', label: 'Branch' },
              { value: 'commit', label: 'Commit' },
              { value: 'working-tree', label: multi ? 'Working tree (one machine only)' : `Working tree on ${machines[0]}`, disabled: multi },
            ]}
          />
        </FormField>
        {needsRef ? <FormField label={source === 'branch' ? 'Branch' : 'Commit'} error={error}><Input value={ref} onChange={setRef} width="full" /></FormField> : null}
        {hasData ? (
          <FormField label="Data">
            <Select
              width="full"
              value={data}
              onChange={(v) => setData(v as DevRun['data'])}
              options={[
                { value: 'empty', label: 'Start empty' },
                { value: 'prod-snapshot', label: 'Copy from the newest snapshot', disabled: !app.volumes.some((v) => v.snapshots.length > 0) },
              ]}
            />
          </FormField>
        ) : null}
        <div><Button type="submit" variant="secondary" disabled={Boolean(error)}>Start Dev run</Button></div>
      </form>
    </Panel>
  );
}

export function VersionsTab({ app }: { app: App }) {
  const { state, dispatch } = useApps();
  const [target, setTarget] = useState<AppVersion | null>(null);
  const [restoreData, setRestoreData] = useState(false);
  const [updating, setUpdating] = useState(false);
  const newest = newestVersion(app);
  const switchable = canStart(app) || canStop(app);
  // Data the target cannot read has been migrated past it; offer the newest snapshot it can.
  const migratedPast = target !== null && app.dataVersion !== null
    && app.dataVersion > target.number && migrationBetween(app, target.number, app.dataVersion);
  const snapshot = migratedPast
    ? app.volumes.flatMap((v) => v.snapshots.map((s) => ({ volume: v.name, snap: s })))
      .find(({ snap }) => !migrationBetween(app, snap.dataVersion, target.number))
    : undefined;
  return (
    <div className="flex flex-col gap-4">
      {updateAvailable(app) ? (
        <Notice tone="info" title={`Update available: v${newest}`}>
          <div className="flex flex-col items-start gap-2">
            <span>v{app.runningVersion} keeps running. The next start uses v{newest}.</span>
            <Button variant="secondary" size="sm" onClick={() => setUpdating(true)}>Restart to update</Button>
          </div>
        </Notice>
      ) : null}
      <Panel title="Published versions">
        <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
          {app.versions.map((v) => (
            <li key={v.number} className="flex flex-wrap items-center justify-between gap-3 py-3 first:pt-0 last:pb-0">
              <div className="flex min-w-0 flex-1 basis-56 flex-col gap-1">
                <div className="flex flex-wrap items-center gap-2">
                  <Text role="title">v{v.number}</Text>
                  {v.number === app.runningVersion ? <StatusPill tone="success">In use</StatusPill> : null}
                  {v.number === newest ? <Badge>Newest, used on next start</Badge> : null}
                  {v.migrates ? <Badge>Changes data</Badge> : null}
                </div>
                <Text role="body-sm">{v.message}</Text>
                <Text role="body-sm" tone="muted"><Mono>{v.commit}</Mono> from <Mono>{v.ref}</Mono>, {ago(v.publishedAt, state.now)}</Text>
              </div>
              {app.kind === 'app' && v.number < (app.runningVersion ?? newest) ? (
                <Button variant="secondary" size="sm" disabled={!switchable} onClick={() => { setRestoreData(false); setTarget(v); }} aria-label={`Roll back to v${v.number}`}>Roll back</Button>
              ) : null}
            </li>
          ))}
        </ul>
      </Panel>
      <div className={`grid grid-cols-1 gap-4 ${app.kind === 'app' ? 'lg:grid-cols-2' : ''}`}>
        <PublishRulePanel key={`${app.id}-${app.publish.mode}-${app.publish.ref}`} app={app} />
        {app.kind === 'app' ? <DevRunPanel app={app} /> : null}
      </div>

      <ConfirmDialog
        open={updating}
        onOpenChange={setUpdating}
        title={`Restart ${app.name} with v${newest}?`}
        confirmLabel="Restart to update"
        onConfirm={() => dispatch({ type: 'restart', appId: app.id })}
      >
        <span>The app stops and starts again. People using it see the stopped page for a moment.</span>
        {snapshotsBefore(app, newest) ? <span>v{newest} changes the data, so a local snapshot is taken first.</span> : null}
      </ConfirmDialog>
      <ConfirmDialog
        open={target !== null}
        onOpenChange={(open) => { if (!open) setTarget(null); }}
        title={`Roll back to v${target?.number}?`}
        confirmLabel="Roll back"
        variant="danger"
        onConfirm={() => {
          if (!target) return;
          dispatch({ type: 'restart', appId: app.id, version: target.number, restore: restoreData && snapshot ? { volume: snapshot.volume, snapshotId: snapshot.snap.id } : undefined });
        }}
      >
        <span>{app.name} restarts with v{target?.number}. A later start uses the newest version again.</span>
        {app.volumes.length > 0 && !snapshot ? <span>Data stays as it is now.{migratedPast ? ' There is no snapshot from before the upgrade.' : ''}</span> : null}
        {snapshot ? (
          <>
            <Checkbox checked={restoreData} onChange={setRestoreData} label={`Also restore the data from ${ago(snapshot.snap.takenAt, state.now)}`} />
            {restoreData ? <Notice tone="warning">Everything written since that snapshot is lost.</Notice> : <span className="text-muted">Otherwise the older version runs on today&apos;s data, which it may not understand.</span>}
          </>
        ) : null}
      </ConfirmDialog>
    </div>
  );
}
