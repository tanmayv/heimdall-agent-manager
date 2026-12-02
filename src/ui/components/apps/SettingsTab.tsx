/** Settings: the definition, machines, which machines are approved to run it, and secrets. */
import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { useAppPackageQuery, useAppRunsQuery, useAppSecretsQuery, useAppVolumesQuery, type App, type AppEnvName, type AppGrant, type AppPackage, type AppRelease } from '../../api/endpoints/apps';
import { useFetchProjectQuery } from '../../api/endpoints/projects';
import { apiErrorText } from '../../api/cookieFetch';
import { approveGrant, bindRole, putSecret, readGrants, removeSecret, revokeGrant } from './appsClient';
import { defaultGrantPath, envOf, grantShown, isIdle, rolesOf, secretsOf } from './appsModel';
import { EnvSelect } from './EnvSelect';
import { Notice } from './Notice';
import { ago, ConfirmDialog, Fact, FactList, Mono } from './parts';
import { Badge, Button, FormField, Input, Modal, Panel, Radio, Select, StatusPill, Text } from './ui';
import { useAppAction, useMachines, useNow } from './useApps';

/** What is wrong with binding a role to a machine, as far as this page can tell; the Hub decides. */
function bindingProblem(bound: string, pinned: { name: string; bridge_id: string } | undefined, approved: string[], nameOf: (id: string) => string): { error?: string; warning?: string } {
  if (!bound) return {};
  if (pinned && pinned.bridge_id !== bound) return { error: `Its data (${pinned.name}) is on ${nameOf(pinned.bridge_id)}. A start is refused until the role is bound there.` };
  if (!approved.includes(bound)) return { warning: `${nameOf(bound)} is not approved for this app yet. Approve it under Approved machines.` };
  return {};
}

function MachinesPanel({ app, env, pkg }: { app: App; env: AppEnvName; pkg: AppPackage | undefined }) {
  const { machines, nameOf } = useMachines();
  const { busy, act } = useAppAction(app.app_id);
  const { data: runs } = useAppRunsQuery({ appId: app.app_id, env });
  const { data: volumes } = useAppVolumesQuery({ appId: app.app_id, env });
  const [failed, setFailed] = useState<Record<string, string>>({});
  const bindings = envOf(app, env)?.bindings ?? [];
  const approved = envOf(app, env)?.granted_on ?? [];
  const known = rolesOf(pkg);
  const roles = [...known, ...bindings.filter((b) => !known.some((r) => r.role === b.role)).map((b) => ({ role: b.role, names: [] as string[], volumes: [] as string[] }))];
  const idle = runs ? isIdle(runs) : true;
  const bind = async (role: string, id: string) => {
    setFailed((f) => ({ ...f, [role]: '' }));
    const result = await act(`bind-${role}`, () => bindRole(app, env, role, id), 'Machine saved');
    if (!result.ok) setFailed((f) => ({ ...f, [role]: (result as { message: string }).message }));
  };
  return (
    <Panel title="Machines">
      <div className="flex flex-col gap-4">
        <Text role="body-sm" tone="muted">
          Each role runs on the machine it is bound to, and roles may be on different machines: they reach each other through the Hub.
          Every machine needs its own approval and the same commit. A role that is not bound runs where the app starts.
          {idle ? ' Changes count from the next start.' : ' What runs now keeps its machines; changes count from the next start.'}
        </Text>
        {roles.length === 0 ? <Text role="body-sm" tone="muted">Roles appear when a machine has read the manifest. Until then the app runs on the machine you approved.</Text> : null}
        {roles.map(({ role, names, volumes: uses }) => {
          const bound = bindings.find((b) => b.role === role)?.bridge_id ?? '';
          const pinned = volumes?.find((v) => v.state !== 'deleted' && uses.includes(v.name));
          const options = machines.map((m) => ({ value: m.id, label: m.online ? m.name : `${m.name} (offline)` }));
          if (bound && !machines.some((m) => m.id === bound)) options.push({ value: bound, label: nameOf(bound) });
          const problem = bindingProblem(bound, pinned, approved, nameOf);
          const error = failed[role] || problem.error;
          return (
            <FormField
              key={role}
              label={`Role ${role}${names.length > 0 ? ` (${names.join(', ')})` : ''}`}
              error={error || undefined}
              hint={error ? undefined : problem.warning ?? (pinned ? `Its data (${pinned.name}) is on ${nameOf(pinned.bridge_id)}, so the role stays there.` : undefined)}
            >
              <Select width="full" disabled={busy !== ''} value={bound} onChange={(id) => void bind(role, id)} options={[{ value: '', label: 'Not bound: where the app starts' }, ...options]} data-debug-id={`apps-bind-${role}`} />
            </FormField>
          );
        })}
      </div>
    </Panel>
  );
}

function ApproveDialog({ app, env, bridgeId, onClose, onDone }: { app: App; env: AppEnvName; bridgeId: string; onClose: () => void; onDone: () => void }) {
  const { machines, nameOf } = useMachines();
  const { busy, act } = useAppAction(app.app_id);
  const { data: project } = useFetchProjectQuery({ projectId: app.project_id });
  const [machine, setMachine] = useState(bridgeId);
  const [typedPath, setTypedPath] = useState<string | null>(null);
  const [kind, setKind] = useState<AppRelease['kind']>(app.release.kind);
  const [ref, setRef] = useState(app.release.ref);
  const [problem, setProblem] = useState('');
  // The machine's checkout of the project, unless another was typed.
  const path = typedPath ?? defaultGrantPath(project?.bridge_paths, machine);
  const pathError = path && !path.startsWith('/') && !/^[A-Za-z]:[\\/]/.test(path) ? 'Enter the full path.' : undefined;
  const ready = machine !== '' && path !== '' && !pathError && ref.trim() !== '';
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (!ready || busy) return;
    setProblem('');
    const release = env === 'prod' ? app.release : { kind, ref: ref.trim() };
    const result = await act('approve', () => approveGrant(app, env, { bridgeId: machine, path, release }), 'Approved');
    if (result.ok) { onDone(); onClose(); }
    else setProblem((result as { message: string }).message);
  };
  return (
    <Modal className="apps-scope" open onOpenChange={(open) => { if (!open) onClose(); }} title={`Approve ${bridgeId ? nameOf(bridgeId) : 'a machine'}`} size="sm" data-debug-id="apps-approve">
      <form onSubmit={(e) => void submit(e)}>
        <Modal.Body className="flex flex-col gap-3">
          <Notice tone="warning" title="This machine will run it unattended">
            It may build and run {app.name} and its scripts with your user&apos;s access, whenever it is started. Whoever can push to <Mono>{env === 'prod' ? app.release.ref : ref}</Mono> decides what runs.
          </Notice>
          {bridgeId ? null : (
            <FormField label="Machine">
              <Select width="full" value={machine} placeholder="Choose a machine" onChange={setMachine} options={machines.map((m) => ({ value: m.id, label: m.online ? m.name : `${m.name} (offline)`, disabled: !m.online }))} data-debug-id="apps-approve-machine" />
            </FormField>
          )}
          <FormField label="Checkout on that machine" error={pathError} hint="The top of the repository. The app is built from its origin, not from files in it.">
            <Input value={path} onChange={setTypedPath} width="full" autoComplete="off" data-debug-id="apps-approve-path" />
          </FormField>
          {env === 'prod' ? (
            <FactList><Fact label={app.release.kind === 'branch' ? 'Branch' : 'Tags'}><Mono>{app.release.ref}</Mono></Fact></FactList>
          ) : (
            <>
              <div role="radiogroup" aria-label="Dev runs come from" className="flex flex-col gap-2">
                <Radio name="apps-approve-kind" checked={kind === 'branch'} onChange={() => setKind('branch')} label="A branch" data-debug-id="apps-approve-branch" />
                <Radio name="apps-approve-kind" checked={kind === 'tag'} onChange={() => setKind('tag')} label="Tags" data-debug-id="apps-approve-tag" />
              </div>
              <FormField label={kind === 'branch' ? 'Branch' : 'Tag pattern'}><Input value={ref} onChange={setRef} width="full" autoComplete="off" data-debug-id="apps-approve-ref" /></FormField>
            </>
          )}
          <Text role="body-sm" tone="muted">Sealed on this device for that machine. The Hub is trusted: only use a Hub you control.</Text>
          {problem ? <Notice tone="danger" role="alert">{problem}</Notice> : null}
          <div className="flex flex-wrap justify-end gap-2">
            <Button type="button" variant="ghost" onClick={onClose} data-debug-id="apps-approve-cancel">Cancel</Button>
            <Button type="submit" variant="primary" loading={busy === 'approve'} disabled={!ready || busy !== ''} data-debug-id="apps-approve-action">Approve</Button>
          </div>
        </Modal.Body>
      </form>
    </Modal>
  );
}

/** Each machine is asked whether it would run this now; only it knows. */
function GrantsPanel({ app, env }: { app: App; env: AppEnvName }) {
  const { nameOf, isOnline } = useMachines();
  const { busy, actOrToast } = useAppAction(app.app_id);
  const now = useNow();
  const [grants, setGrants] = useState<AppGrant[] | null>(null);
  const [problem, setProblem] = useState('');
  const [approving, setApproving] = useState<string | null>(null);
  const [revoking, setRevoking] = useState<string | null>(null);
  const [asked, setAsked] = useState(0);
  // Not in the store: an answer may take as long as a machine takes, and would hold up other reads.
  // Asked again when the app's record names other machines, not on every status event.
  const named = JSON.stringify([envOf(app, env)?.bindings, envOf(app, env)?.granted_on, app.release]);
  useEffect(() => {
    let gone = false;
    setGrants(null);
    setProblem('');
    readGrants(app.app_id, env).then((list) => { if (!gone) setGrants(list); }, (error) => { if (!gone) setProblem(apiErrorText(error)); });
    return () => { gone = true; };
  }, [app.app_id, env, named, asked]);
  const again = useCallback(() => setAsked((n) => n + 1), []);
  return (
    <Panel
      title="Approved machines"
      actions={<Button variant="ghost" size="sm" onClick={again} data-debug-id="apps-grants-refresh">Ask again</Button>}
    >
      <div className="flex flex-col gap-4">
        <Text role="body-sm" tone="muted">A machine runs this only while you approve it there. The machine keeps the approval.</Text>
        {problem ? <Notice tone="danger" title="The machines could not be asked">{problem}</Notice> : null}
        {grants === null && !problem ? <Text role="body-sm" tone="muted" aria-live="polite">Asking the machines…</Text> : null}
        {grants && grants.length === 0 ? <Text role="body-sm" tone="muted">No machine is approved or chosen yet.</Text> : null}
        {grants && grants.length > 0 ? (
          <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
            {grants.map((g) => {
              const shown = grantShown(g.state);
              return (
                <li key={g.bridge_id} className="flex flex-wrap items-center justify-between gap-3 py-3 first:pt-0 last:pb-0" data-debug-id={`apps-grant-${g.bridge_id}`}>
                  <div className="flex min-w-0 flex-1 basis-48 flex-col gap-1">
                    <div className="flex flex-wrap items-center gap-2"><Text role="title">{nameOf(g.bridge_id)}</Text><StatusPill tone={shown.tone}>{shown.label}</StatusPill></div>
                    <Text role="body-sm" tone="muted">{shown.text}{g.granted_at ? ` Approved ${ago(Date.parse(g.granted_at), now)}.` : ''}</Text>
                  </div>
                  <div className="flex flex-wrap gap-2">
                    <Button variant="secondary" size="sm" disabled={busy !== '' || !isOnline(g.bridge_id)} onClick={() => setApproving(g.bridge_id)} data-debug-id={`apps-grant-approve-${g.bridge_id}`} aria-label={`Approve ${nameOf(g.bridge_id)}`}>{g.granted_at ? 'Approve again' : 'Approve'}</Button>
                    {g.granted_at ? <Button variant="danger" size="sm" disabled={busy !== '' || !isOnline(g.bridge_id)} onClick={() => setRevoking(g.bridge_id)} data-debug-id={`apps-grant-revoke-${g.bridge_id}`} aria-label={`Revoke ${nameOf(g.bridge_id)}`}>Revoke</Button> : null}
                  </div>
                </li>
              );
            })}
          </ul>
        ) : null}
        <div><Button variant="secondary" size="sm" onClick={() => setApproving('')} data-debug-id="apps-grant-add">Approve a machine</Button></div>
      </div>
      {approving !== null ? <ApproveDialog key={approving} app={app} env={env} bridgeId={approving} onClose={() => setApproving(null)} onDone={again} /> : null}
      <ConfirmDialog
        open={revoking !== null}
        onOpenChange={(open) => { if (!open) setRevoking(null); }}
        title={`Revoke ${revoking ? nameOf(revoking) : ''}?`}
        confirmLabel="Revoke"
        variant="danger"
        onConfirm={() => { const id = revoking; if (id) void actOrToast('revoke', () => revokeGrant(app, env, id), 'Revoked').then(again); }}
      >
        <span>It does not start this again until you approve it. What runs now goes on; stop it if it should not.</span>
      </ConfirmDialog>
    </Panel>
  );
}

function SecretDialog({ app, env, name: given, onClose }: { app: App; env: AppEnvName; name: string; onClose: () => void }) {
  const { busy, act } = useAppAction(app.app_id);
  const [name, setName] = useState(given);
  const [value, setValue] = useState('');
  const [problem, setProblem] = useState('');
  const nameError = name && !/^[A-Z_][A-Z0-9_]*$/.test(name) ? 'Use A-Z, 0-9 and underscores.' : undefined;
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (!name || nameError || !value || busy) return;
    const secret = value;
    setValue(''); // it leaves the form before anything is sent
    setProblem('');
    const result = await act('secret', () => putSecret(app, env, name, secret), 'Secret saved');
    if (result.ok) onClose();
    else setProblem(`${(result as { message: string }).message} Enter the value again.`);
  };
  return (
    <Modal className="apps-scope" open onOpenChange={(open) => { if (!open) onClose(); }} title={given ? `Set ${given}` : 'Add a secret'} size="sm" data-debug-id="apps-secret">
      <form onSubmit={(e) => void submit(e)} autoComplete="off">
        <Modal.Body className="flex flex-col gap-3">
          {given ? null : <FormField label="Name" error={nameError} hint="The environment variable, as the manifest declares it."><Input value={name} onChange={setName} width="full" autoComplete="off" data-debug-id="apps-secret-name" /></FormField>}
          <FormField label="Value" hint="Sealed on this device. It cannot be shown again. A running process keeps the old value until it starts again.">
            <Input type="password" value={value} onChange={setValue} width="full" autoComplete="new-password" data-debug-id="apps-secret-value" />
          </FormField>
          {problem ? <Notice tone="danger" role="alert">{problem}</Notice> : null}
          <div className="flex flex-wrap justify-end gap-2">
            <Button type="button" variant="ghost" onClick={onClose} data-debug-id="apps-secret-cancel">Cancel</Button>
            <Button type="submit" variant="primary" loading={busy === 'secret'} disabled={!name || Boolean(nameError) || !value || busy !== ''} data-debug-id="apps-secret-save">Save secret</Button>
          </div>
        </Modal.Body>
      </form>
    </Modal>
  );
}

function SecretsPanel({ app, env, pkg }: { app: App; env: AppEnvName; pkg: AppPackage | undefined }) {
  const now = useNow();
  const { busy, actOrToast } = useAppAction(app.app_id);
  const { data: secrets, isLoading, error } = useAppSecretsQuery({ appId: app.app_id, env });
  const [editing, setEditing] = useState<string | null>(null);
  const [removing, setRemoving] = useState<string | null>(null);
  const declared = secretsOf(pkg);
  const rows = [...declared.map((name) => ({ name, declared: true })), ...(secrets ?? []).filter((s) => s.set && !declared.includes(s.name)).map((s) => ({ name: s.name, declared: false }))];
  return (
    <Panel title="Secrets" actions={<Button variant="ghost" size="sm" onClick={() => setEditing('')} data-debug-id="apps-secret-add">Add a secret</Button>}>
      {isLoading ? <Text role="body-sm" tone="muted">Loading…</Text> : null}
      {error ? <Notice tone="danger">{apiErrorText(error)}</Notice> : null}
      {secrets && rows.length === 0 ? <Text role="body-sm" tone="muted">The manifest declares none.</Text> : null}
      <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
        {rows.map(({ name, declared: used }) => {
          const secret = secrets?.find((s) => s.name === name);
          const set = Boolean(secret?.set);
          return (
            <li key={name} className="flex flex-wrap items-center justify-between gap-2 py-3 first:pt-0 last:pb-0" data-debug-id={`apps-secret-row-${name}`}>
              <div className="flex min-w-0 flex-1 basis-48 flex-col gap-1">
                <div className="flex flex-wrap items-center gap-2"><Mono>{name}</Mono><Badge tone={set ? 'success' : 'warning'}>{set ? 'Set' : 'Not set'}</Badge>{used ? null : <Badge>Not declared</Badge>}</div>
                {secret && set ? <Text role="body-sm" tone="muted">{secret.from ? `Uses ${secret.from.name} of another environment or app. ` : ''}Changed {ago(Date.parse(secret.changed_at), now)}{secret.changed_by.kind === 'agent' ? ' by an agent' : ''}</Text> : null}
              </div>
              <div className="flex flex-wrap gap-2">
                <Button variant="secondary" size="sm" disabled={busy !== ''} onClick={() => setEditing(name)} data-debug-id={`apps-secret-set-${name}`} aria-label={`${set ? 'Replace' : 'Set'} ${name}`}>{set ? 'Replace' : 'Set'}</Button>
                {set ? <Button variant="ghost" size="sm" disabled={busy !== ''} onClick={() => setRemoving(name)} data-debug-id={`apps-secret-remove-${name}`} aria-label={`Remove ${name}`}>Remove</Button> : null}
              </div>
            </li>
          );
        })}
      </ul>
      {editing !== null ? <SecretDialog key={editing} app={app} env={env} name={editing} onClose={() => setEditing(null)} /> : null}
      <ConfirmDialog
        open={removing !== null}
        onOpenChange={(open) => { if (!open) setRemoving(null); }}
        title={`Remove ${removing}?`}
        confirmLabel="Remove"
        variant="danger"
        onConfirm={() => { const name = removing; if (name) void actOrToast('remove', () => removeSecret(app, env, name), 'Secret removed'); }}
      >
        <span>What needs it does not start until it is set again. A running process keeps its value until it stops.</span>
      </ConfirmDialog>
    </Panel>
  );
}

export function SettingsTab({ app, pkg }: { app: App; pkg: AppPackage | undefined }) {
  const [env, setEnv] = useState<AppEnvName>('prod');
  const { data: devPkg } = useAppPackageQuery({ appId: app.app_id, env: 'dev' }, { skip: env !== 'dev' });
  const { data: project } = useFetchProjectQuery({ projectId: app.project_id });
  const shown = env === 'dev' && devPkg?.known ? devPkg : pkg;
  const address = envOf(app, env)?.url;
  return (
    <div className="flex flex-col gap-4">
      <EnvSelect value={env} onChange={setEnv} />
      <Panel title="Definition">
        <FactList>
          <Fact label="Project">{project?.project?.name || app.project_id}</Fact>
          <Fact label="Manifest"><Mono>{app.manifest_path}</Mono></Fact>
          <Fact label="Address">{address ? <Mono>{address}</Mono> : 'Apps have no addresses on this Hub'}</Fact>
        </FactList>
      </Panel>
      <GrantsPanel key={`grants-${env}`} app={app} env={env} />
      <MachinesPanel key={`machines-${env}`} app={app} env={env} pkg={shown} />
      <SecretsPanel key={`secrets-${env}`} app={app} env={env} pkg={shown} />
    </div>
  );
}
