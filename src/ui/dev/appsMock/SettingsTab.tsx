/** Settings: manifest, machines, secrets, and (for scripts) the inputs beside their form. */
import { useState } from 'react';
import { Badge, Button, FormField, Input, Link, Modal, Panel, Select, Text } from '../../components/apps/ui';
import { Notice } from '../../components/apps/Notice';
import { ConfirmDialog, Fact, FactList, Mono } from './bits';
import { useApps } from './context';
import { defaultValues } from '../../components/apps/inputs';
import { ScriptInputsForm } from '../../components/apps/ScriptInputsForm';
import { APPS_DOMAIN } from './seed';
import { isIdle } from './store';
import type { App, InputDef, SecretSetting } from './types';

export function InputsPreview({ defs }: { defs: InputDef[] }) {
  return (
    <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
      <Panel title="inputs in the manifest">
        <pre
          tabIndex={0}
          aria-label="inputs as JSON, read-only"
          className="m-0 max-h-[40rem] overflow-auto rounded-[var(--radius-md)] border border-subtle bg-canvas p-3 font-mono text-code-sm text-primary outline-none focus-visible:shadow-focus"
        >
          {JSON.stringify({ inputs: defs }, null, 2)}
        </pre>
      </Panel>
      <Panel title="The form it produces">
        <fieldset disabled className="m-0 min-w-0 border-0 p-0" aria-label="Form preview, read-only">
          <ScriptInputsForm defs={defs} values={defaultValues(defs)} errors={{}} onChange={() => {}} disabled />
        </fieldset>
      </Panel>
    </div>
  );
}

function SecretDialog({ app, secret, onClose }: { app: App; secret: SecretSetting; onClose: () => void }) {
  const { dispatch, toast } = useApps();
  const [value, setValue] = useState('');
  return (
    <Modal open onOpenChange={(open) => { if (!open) onClose(); }} title={`Set ${secret.name}`} size="sm">
      <form onSubmit={(e) => {
        e.preventDefault();
        if (!value) return;
        // Only "a value is set" is stored; the mock drops the value itself.
        dispatch({ type: 'secret-set', appId: app.id, name: secret.name });
        toast(`${secret.name} set`);
        onClose();
      }}
      >
        <Modal.Body className="flex flex-col gap-3">
          <FormField label="Value" hint={`Sealed to ${secret.machine}. It cannot be shown again.`}><Input type="password" value={value} onChange={setValue} width="full" autoComplete="new-password" /></FormField>
          <div className="flex justify-end gap-2">
            <Button variant="ghost" onClick={onClose}>Cancel</Button>
            <Button type="submit" variant="primary" disabled={!value}>Set secret</Button>
          </div>
        </Modal.Body>
      </form>
    </Modal>
  );
}

export function SettingsTab({ app }: { app: App }) {
  const { state, dispatch, toast } = useApps();
  const [secret, setSecret] = useState<SecretSetting | null>(null);
  const [removing, setRemoving] = useState(false);
  const script = app.kind === 'script';
  const idle = isIdle(app);
  return (
    <div className="flex flex-col gap-4">
      <Panel title="Definition">
        <FactList>
          <Fact label="Repository"><Mono>{app.repo}</Mono></Fact>
          <Fact label="Manifest"><Mono>{app.manifestPath}</Mono></Fact>
          <Fact label={script ? 'Processes' : 'URL'}>{script ? app.processes.map((p) => p.name).join(', ') : <Mono>{`https://${app.urlLabel}.${APPS_DOMAIN}`}</Mono>}</Fact>
        </FactList>
      </Panel>
      <Panel title="Machines">
        <div className="flex flex-col gap-4">
          {[...new Set(app.processes.map((p) => p.role))].map((role) => {
            const processes = app.processes.filter((p) => p.role === role);
            const pinned = app.volumes.some((v) => processes.some((p) => p.name === v.writer));
            return (
              <FormField
                key={role}
                label={`Role ${role} (${processes.map((p) => p.name).join(', ')})`}
                hint={pinned ? 'Fixed: its data is on this machine.' : idle ? 'Used at the next start or run.' : script ? 'Wait for the run to finish to change this.' : 'Stop the app to change this.'}
              >
                <Select
                  width="full"
                  disabled={pinned || !idle}
                  value={processes[0].machine}
                  onChange={(machine) => dispatch({ type: 'bind', appId: app.id, role, machine })}
                  options={state.machines.map((m) => ({ value: m.name, label: m.online ? m.name : `${m.name} (offline)` }))}
                />
              </FormField>
            );
          })}
        </div>
      </Panel>
      {app.secrets.length > 0 ? (
        <Panel title="Secrets">
          <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
            {app.secrets.map((s) => (
              <li key={s.name} className="flex flex-wrap items-center justify-between gap-2 py-3 first:pt-0 last:pb-0">
                <div className="flex flex-wrap items-center gap-2"><Mono>{s.name}</Mono><Badge tone={s.set ? 'success' : 'warning'}>{s.set ? 'Set' : 'Not set'}</Badge></div>
                <Button variant="secondary" size="sm" onClick={() => setSecret(s)} aria-label={`${s.set ? 'Replace' : 'Set'} ${s.name}`}>{s.set ? 'Replace' : 'Set'}</Button>
              </li>
            ))}
          </ul>
        </Panel>
      ) : null}
      {script ? (
        <>
          <Notice tone="info" title="How values reach the script">
            Proposed: as environment variables and one JSON file, never placed into a shell command. Files go to a folder for that run.
          </Notice>
          <InputsPreview defs={app.inputs} />
          <Link href="#/sampler">See every field type</Link>
        </>
      ) : null}
      <Panel title="Remove">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <Text role="body-sm" tone="muted">{app.volumes.length > 0 ? 'Data stays on its machine. Delete it separately under Data.' : 'The code in the repository is not touched.'}</Text>
          <Button variant="danger" size="sm" disabled={!idle} onClick={() => setRemoving(true)}>{`Remove ${script ? 'script' : 'app'}`}</Button>
        </div>
      </Panel>
      {secret ? <SecretDialog app={app} secret={secret} onClose={() => setSecret(null)} /> : null}
      <ConfirmDialog
        open={removing}
        onOpenChange={setRemoving}
        title={`Remove ${app.name}?`}
        confirmLabel="Remove"
        variant="danger"
        onConfirm={() => {
          dispatch({ type: 'remove', appId: app.id });
          toast(`${app.name} removed`);
          location.hash = '#/apps';
        }}
      >
        <span>It leaves the list, and its URL and sharing stop working. Use Demo controls, Reset, to bring it back.</span>
      </ConfirmDialog>
    </div>
  );
}
