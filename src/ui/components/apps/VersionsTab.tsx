/** Versions: published commits, update, roll back, the publish rule and the Dev run. */
import { useState } from 'react';
import { useAppVersionsQuery, type App, type AppPackage, type AppRelease, type AppVersion } from '../../api/endpoints/apps';
import { apiErrorText } from '../../api/cookieFetch';
import { RunPill, StatusNote } from './AppActions';
import { checkForUpdates, restartApp, rollbackApp, startApp, stopApp, updateRelease, type Started } from './appsClient';
import { appHref, canStop, envOf, openUrl, reasonText, runIsOpen, runMachinesOf, shortCommit } from './appsModel';
import { Notice } from './Notice';
import { ago, ConfirmDialog, Fact, FactList, Mono } from './parts';
import { Badge, Button, FormField, Input, Link, Panel, Radio, StatusPill, Text } from './ui';
import { useAppAction, useMachines, useNow, useToast } from './useApps';

function PublishRulePanel({ app }: { app: App }) {
  const { busy, act, actOrToast } = useAppAction(app.app_id);
  const toast = useToast();
  const now = useNow();
  const [kind, setKind] = useState<AppRelease['kind']>(app.release.kind);
  const [ref, setRef] = useState(app.release.ref);
  const [saved, setSaved] = useState(false);
  const changed = kind !== app.release.kind || ref.trim() !== app.release.ref;
  const error = ref.trim() === '' ? `Enter a ${kind === 'branch' ? 'branch name' : 'tag pattern'}.` : undefined;
  const save = async () => {
    const result = await act('rule', () => updateRelease(app, { kind, ref: ref.trim() }));
    if (result.ok) setSaved(true);
    else toast('The rule was not saved', (result as { message: string }).message, 'error');
  };
  const check = async () => {
    const found = await actOrToast('check', () => checkForUpdates(app, 'prod'));
    if (!found) return;
    if (found.found) toast('Checked', `The newest commit is ${shortCommit(found.commit)}.`);
    else toast('Could not check', found.message || reasonText(found.reason), 'error');
  };
  return (
    <Panel title="Published from">
      <form className="flex flex-col gap-3" onSubmit={(e) => { e.preventDefault(); if (!error && changed) void save(); }}>
        <div role="radiogroup" aria-label="Publish rule" className="flex flex-col gap-2">
          <Radio name={`publish-${app.app_id}`} checked={kind === 'branch'} onChange={() => { setKind('branch'); setRef(app.release.kind === 'branch' ? app.release.ref : 'main'); }} label="A branch: each new tip is a version" data-debug-id="apps-rule-branch" />
          <Radio name={`publish-${app.app_id}`} checked={kind === 'tag'} onChange={() => { setKind('tag'); setRef(app.release.kind === 'tag' ? app.release.ref : `${app.slug}-v*`); }} label="Tags: each matching tag is a version" data-debug-id="apps-rule-tag" />
        </div>
        <FormField label={kind === 'branch' ? 'Branch' : 'Tag pattern'} error={error} hint="Anyone who can push here can change what runs on your machines at the next start.">
          <Input value={ref} onChange={setRef} width="full" data-debug-id="apps-rule-ref" />
        </FormField>
        {saved && !changed ? <Notice tone="info">Approve the machine again under <Link href={appHref(app.slug, 'settings')}>Settings</Link>: an approval names the rule.</Notice> : null}
        <div className="flex flex-wrap items-center gap-2">
          <Button type="submit" variant="secondary" loading={busy === 'rule'} disabled={!changed || Boolean(error) || busy !== ''} data-debug-id="apps-rule-save">Save rule</Button>
          <Button type="button" variant="ghost" loading={busy === 'check'} disabled={busy !== ''} onClick={() => void check()} data-debug-id="apps-check-updates">Check for updates</Button>
        </div>
        <Text role="body-sm" tone="muted">{app.checked_at ? `Last checked ${ago(Date.parse(app.checked_at), now)}.` : 'Not checked yet.'}</Text>
        {app.check_error ? <Notice tone="warning" title="The last check failed">{reasonText(app.check_error)}</Notice> : null}
      </form>
    </Panel>
  );
}

function DevRunPanel({ app }: { app: App }) {
  const { busy, actOrToast } = useAppAction(app.app_id);
  const toast = useToast();
  const { nameOf } = useMachines();
  const [commit, setCommit] = useState('');
  const env = envOf(app, 'dev');
  const run = env?.run;
  const running = canStop(env);
  const url = openUrl(env);
  const error = commit.trim() && !/^[0-9a-f]{40}([0-9a-f]{24})?$/.test(commit.trim()) ? 'Enter a full commit id.' : undefined;
  const start = async () => {
    const result = await actOrToast('dev-start', () => startApp(app, 'dev', commit.trim() ? { commit: commit.trim() } : {}));
    if (result?.note) toast('Started', result.note);
  };
  return (
    <Panel title="Dev run">
      <div className="flex flex-col gap-4">
        <div className="flex flex-wrap items-center gap-2"><RunPill run={run} /></div>
        {runIsOpen(run) ? (
          <FactList>
            <Fact label="Commit">{run!.commit ? <Mono>{shortCommit(run!.commit)}</Mono> : 'The newest of the approved rule'}</Fact>
            <Fact label="Runs on">{runMachinesOf(env).map(nameOf).join(', ')}</Fact>
          </FactList>
        ) : null}
        <StatusNote app={app} env="dev" />
        {running ? (
          <div className="flex flex-wrap gap-2">
            <Button key="dev-stop" variant="secondary" loading={busy === 'dev-stop'} disabled={busy !== ''} onClick={() => void actOrToast('dev-stop', () => stopApp(app, 'dev'))} data-debug-id="apps-dev-stop">Stop Dev run</Button>
            <Button variant="secondary" disabled={!url} onClick={() => { window.open(url, '_blank', 'noopener,noreferrer'); }} data-debug-id="apps-dev-open">Open Dev run</Button>
          </div>
        ) : (
          <form className="flex flex-col gap-3" onSubmit={(e) => { e.preventDefault(); if (!error) void start(); }}>
            <FormField label="Commit (optional)" error={error} hint="Empty is the newest commit of the branch or tag that the Dev approval names.">
              <Input value={commit} onChange={setCommit} width="full" autoComplete="off" data-debug-id="apps-dev-commit" />
            </FormField>
            <div><Button key="dev-start" type="submit" variant="secondary" loading={busy === 'dev-start'} disabled={Boolean(error) || busy !== ''} data-debug-id="apps-dev-start">Start Dev run</Button></div>
          </form>
        )}
        <Text role="body-sm" tone="muted">Only you can open it. It has its own address, approval, secrets and data; the published app is not touched.</Text>
      </div>
    </Panel>
  );
}

export function VersionsTab({ app, pkg }: { app: App; pkg: AppPackage | undefined }) {
  const now = useNow();
  const toast = useToast();
  const { busy, actOrToast } = useAppAction(app.app_id);
  const { data: versions, isLoading, error } = useAppVersionsQuery({ appId: app.app_id });
  const [target, setTarget] = useState<AppVersion | null>(null);
  const [updating, setUpdating] = useState(false);
  const env = envOf(app, 'prod');
  const live = runIsOpen(env?.run) ? versions?.find((v) => v.version_id === env!.run!.version_id) : undefined;
  const scriptsOnly = Boolean(pkg?.known && pkg.processes.length === 0);
  const started = async (name: string, run: () => Promise<Started>) => {
    const result = await actOrToast(name, run);
    if (result?.note) toast('Started', result.note);
  };
  return (
    <div className="flex flex-col gap-4">
      {env?.update_available && app.newest_version ? (
        <Notice tone="info" title={`Update available: v${app.newest_version.number}`}>
          <div className="flex flex-col items-start gap-2">
            <span>{live ? `v${live.number}` : 'The running version'} keeps running. The next start uses v{app.newest_version.number}.</span>
            <Button variant="secondary" size="sm" loading={busy === 'update'} disabled={busy !== ''} onClick={() => setUpdating(true)} data-debug-id="apps-update">Restart to update</Button>
          </div>
        </Notice>
      ) : null}
      <Panel title="Published versions">
        {isLoading ? <Text role="body-sm" tone="muted">Loading…</Text> : null}
        {error ? <Notice tone="danger">{apiErrorText(error)}</Notice> : null}
        {versions && versions.length === 0 ? <Text role="body-sm" tone="muted">None yet. Approve a machine under Settings, then check for updates.</Text> : null}
        <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
          {(versions ?? []).map((v) => (
            <li key={v.version_id} className="flex flex-wrap items-center justify-between gap-3 py-3 first:pt-0 last:pb-0" data-debug-id={`apps-version-${v.number}`}>
              <div className="flex min-w-0 flex-1 basis-56 flex-col gap-1">
                <div className="flex flex-wrap items-center gap-2">
                  <Text role="title">v{v.number}</Text>
                  {v.version_id === live?.version_id ? <StatusPill tone="success">Live</StatusPill> : null}
                  {v.newest ? <Badge>Newest, used on the next start</Badge> : null}
                </div>
                <Text role="body-sm" tone="muted"><Mono>{shortCommit(v.commit)}</Mono> from <Mono>{v.source_ref}</Mono>, found {ago(Date.parse(v.created_at), now)}</Text>
              </div>
              {!scriptsOnly && !v.newest && v.version_id !== live?.version_id ? (
                <Button variant="secondary" size="sm" disabled={busy !== ''} onClick={() => setTarget(v)} data-debug-id={`apps-rollback-${v.number}`} aria-label={`Run v${v.number} instead`}>Roll back</Button>
              ) : null}
            </li>
          ))}
        </ul>
      </Panel>
      <div className={`grid grid-cols-1 gap-4 ${scriptsOnly ? '' : 'lg:grid-cols-2'}`}>
        <PublishRulePanel app={app} />
        {scriptsOnly ? null : <DevRunPanel app={app} />}
      </div>
      <ConfirmDialog open={updating} onOpenChange={setUpdating} title={`Restart ${app.name} with v${app.newest_version?.number}?`} confirmLabel="Restart to update" onConfirm={() => void started('update', () => restartApp(app, 'prod'))}>
        <span>The app stops and starts again. People using it see the stopped page for a moment. Its data stays.</span>
      </ConfirmDialog>
      <ConfirmDialog
        open={target !== null}
        onOpenChange={(open) => { if (!open) setTarget(null); }}
        title={`Roll back to v${target?.number}?`}
        confirmLabel="Roll back"
        variant="danger"
        onConfirm={() => { if (target) void started('rollback', () => rollbackApp(app, target.number)); }}
      >
        <span>{app.name} restarts with v{target?.number}. Its data stays as it is now, which an older version may not understand. A later start uses the newest version again.</span>
      </ConfirmDialog>
    </div>
  );
}
