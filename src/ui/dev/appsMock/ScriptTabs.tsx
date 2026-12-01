/** Script screens: the Run form with live output, and the run history. */
import { useEffect, useState, type FormEvent } from 'react';
import { Button, EmptyState, FormField, Input, Modal, Panel, Select, Text } from '../../components/apps/ui';
import { Notice } from '../../components/apps/Notice';
import { ago, duration, Fact, FactList, OutputBox, RunStatusPill } from './bits';
import { useApps } from './context';
import { defaultValues, displayValue, formatBytes, refill, validateInputs } from '../../components/apps/inputs';
import { BlockedBy, ScriptInputsForm } from '../../components/apps/ScriptInputsForm';
import { activeRun, isOnline } from './store';
import type { App, InputValues, ScriptRun } from './types';

function RunResult({ run }: { run: ScriptRun }) {
  const { state, toast } = useApps();
  return (
    <div className="flex flex-col gap-4" data-debug-id="apps-run-result">
      <FactList>
        <Fact label="Status"><RunStatusPill run={run} /></Fact>
        <Fact label="Exit code">{run.exitCode ?? 'Still running'}</Fact>
        <Fact label="Duration">{duration(run, state.now)}</Fact>
      </FactList>
      <OutputBox label={`Output of run ${run.number}`} lines={run.output} empty="Waiting for output." live={run.status === 'running'} />
      {run.status === 'running' ? null : (
        <div>
          <Text as="h3" role="title" className="m-0">Result files</Text>
          {run.results.length === 0 ? <Text as="p" role="body-sm" tone="muted" className="m-0">None.</Text> : (
            <ul className="m-0 flex list-none flex-col p-0">
              {run.results.map((f) => (
                <li key={f.name} className="flex items-center justify-between gap-2 py-1">
                  <span className="min-w-0 break-all text-body">{f.name} <span className="text-body-sm text-muted">{formatBytes(f.sizeBytes)}</span></span>
                  <Button variant="ghost" size="sm" onClick={() => toast('A mock file, there is nothing to download')} aria-label={`Download ${f.name}`}>Download</Button>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}
    </div>
  );
}

function PresetBar({ app, values, locked, onApply }: { app: App; values: InputValues; locked: boolean; onApply: (v: InputValues) => void }) {
  const { dispatch, toast } = useApps();
  const [picked, setPicked] = useState('');
  const [naming, setNaming] = useState(false);
  const [name, setName] = useState('');
  const preset = app.presets.find((p) => p.id === picked);
  const save = (e: FormEvent) => {
    e.preventDefault();
    if (!name.trim()) return;
    dispatch({ type: 'preset-save', appId: app.id, name: name.trim(), values });
    toast(`Preset ${name.trim()} saved`);
    setNaming(false);
    setName('');
  };
  return (
    <div className="flex flex-wrap items-end gap-2">
      <FormField label="Preset" className="min-w-40 flex-1">
        <Select
          width="full"
          disabled={locked || app.presets.length === 0}
          value={picked}
          placeholder={app.presets.length === 0 ? 'No presets' : 'Choose a preset'}
          onChange={(id) => {
            setPicked(id);
            const next = app.presets.find((p) => p.id === id);
            if (next) onApply(next.values);
          }}
          options={app.presets.map((p) => ({ value: p.id, label: p.name }))}
        />
      </FormField>
      {preset ? (
        <Button variant="ghost" disabled={locked} aria-label={`Delete preset ${preset.name}`} onClick={() => { dispatch({ type: 'preset-delete', appId: app.id, presetId: preset.id }); setPicked(''); }}>Delete</Button>
      ) : null}
      <Button variant="ghost" disabled={locked} onClick={() => setNaming(true)}>Save as preset</Button>
      <Modal open={naming} onOpenChange={setNaming} title="Save as preset" size="sm">
        <form onSubmit={save}>
          <Modal.Body className="flex flex-col gap-3">
            <FormField label="Name" hint="Files and secrets are not saved. An existing preset with this name is replaced."><Input value={name} onChange={setName} width="full" /></FormField>
            <div className="flex justify-end gap-2">
              <Button variant="ghost" onClick={() => setNaming(false)}>Cancel</Button>
              <Button type="submit" variant="primary" disabled={!name.trim()}>Save preset</Button>
            </div>
          </Modal.Body>
        </form>
      </Modal>
    </div>
  );
}

/** Values the Run form should open with, kept while the user is on the History tab. */
export interface RunDraft {
  values: InputValues;
  fromRun?: number;
}

export function newDraft(app: App): RunDraft {
  return { values: defaultValues(app.inputs) };
}

export function RunTab({ app, draft, onDraft }: { app: App; draft: RunDraft; onDraft: (d: RunDraft) => void }) {
  const { state, dispatch } = useApps();
  const [showAll, setShowAll] = useState(false);
  // Remounts the form to clear visited fields after a reset or a refill.
  const [formKey, setFormKey] = useState(0);
  const running = activeRun(app);
  const locked = Boolean(running);
  const machine = app.processes[0].machine;
  const online = isOnline(state, machine);
  const errors = validateInputs(app.inputs, draft.values);
  const blocked = Object.keys(errors).length > 0;
  const latest = app.runs[0];
  const replace = (values: InputValues) => {
    onDraft({ values });
    setShowAll(false);
    setFormKey((k) => k + 1);
  };

  useEffect(() => { setFormKey((k) => k + 1); setShowAll(false); }, [draft.fromRun]);

  const run = (e: FormEvent) => {
    e.preventDefault();
    if (blocked) return setShowAll(true);
    if (locked || !online) return;
    dispatch({ type: 'run', appId: app.id, values: draft.values });
    // Secrets leave the page's memory as soon as the run has them.
    onDraft({ values: refill(app.inputs, draft.values) });
  };

  return (
    <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
      <Panel title="Run">
        {/* Outside the Run form: React bubbles the preset dialog's submit through its portal. */}
        <div className="mb-4"><PresetBar app={app} values={draft.values} locked={locked} onApply={(v) => replace({ ...draft.values, ...refillOnly(app, v) })} /></div>
        <form onSubmit={run} noValidate className="flex flex-col gap-4" aria-label={`Run ${app.name}`} data-debug-id="apps-run-form">
          {draft.fromRun ? <Notice tone="info">Filled from run {draft.fromRun}. Secrets were not kept, so enter them again if needed.</Notice> : null}
          {online ? null : <Notice tone="warning">{machine} is offline, so the script cannot run.</Notice>}
          <fieldset disabled={locked} className="m-0 min-w-0 border-0 p-0">
            <ScriptInputsForm
              key={formKey}
              defs={app.inputs}
              values={draft.values}
              errors={errors}
              disabled={locked}
              showAll={showAll}
              onChange={(name, value) => onDraft({ ...draft, values: { ...draft.values, [name]: value } })}
            />
          </fieldset>
          <div className="flex flex-wrap gap-2">
            {app.demoFills.map((fill) => (
              <Button key={fill.label} variant="ghost" size="sm" disabled={locked} onClick={() => onDraft({ ...draft, values: { ...draft.values, ...fill.values } })}>{`Demo: ${fill.label}`}</Button>
            ))}
          </div>
          <BlockedBy defs={app.inputs} errors={errors} />
          <div className="flex flex-wrap items-center gap-2">
            {/* Keys keep these as two DOM nodes: a reused one would turn into the submit button
                during the click on Stop, and start another run. */}
            {running
              ? <Button key="stop" variant="danger" onClick={() => dispatch({ type: 'run-stop', appId: app.id })}>Stop</Button>
              : <Button key="run" type="submit" variant="primary" disabled={blocked || !online} data-debug-id="apps-run-submit">Run</Button>}
            <Button variant="ghost" disabled={locked} onClick={() => replace(defaultValues(app.inputs))}>Reset to defaults</Button>
            {locked ? <Text role="body-sm" tone="muted">The form is locked while the script runs.</Text> : null}
          </div>
        </form>
      </Panel>
      <Panel title={latest ? `Run ${latest.number}` : 'Output'}>
        {latest ? <RunResult run={latest} /> : <EmptyState icon="terminal" title="Not run yet" description="Output, exit code and result files appear here." />}
      </Panel>
    </div>
  );
}

/** A preset never carries files or secrets; keep whatever the form already has for those. */
function refillOnly(app: App, values: InputValues): InputValues {
  const names = new Set(app.inputs.map((d) => d.name));
  return Object.fromEntries(Object.entries(values).filter(([name]) => names.has(name)));
}

export function HistoryTab({ app, onRunAgain }: { app: App; onRunAgain: (run: ScriptRun) => void }) {
  const { state } = useApps();
  const [openId, setOpenId] = useState(app.runs[0]?.id);
  if (app.runs.length === 0) return <EmptyState icon="clock" title="No runs yet" />;
  const locked = Boolean(activeRun(app));
  return (
    <div className="flex flex-col gap-3">
      {app.runs.map((run) => {
        const open = run.id === openId;
        return (
          <Panel key={run.id} data-debug-id={`apps-history-${run.number}`}>
            <div className="flex flex-wrap items-center justify-between gap-3">
              <div className="flex min-w-0 flex-1 basis-48 flex-wrap items-center gap-2">
                <Text as="h2" role="title" className="m-0">Run {run.number}</Text>
                <RunStatusPill run={run} />
                <Text role="body-sm" tone="muted">
                  v{run.version}, {ago(run.startedAt, state.now)}, {duration(run, state.now)}{run.exitCode === undefined ? '' : `, exit code ${run.exitCode}`}
                </Text>
              </div>
              <div className="flex flex-wrap gap-2">
                <Button variant="ghost" size="sm" aria-expanded={open} onClick={() => setOpenId(open ? undefined : run.id)} aria-label={`${open ? 'Hide' : 'Show'} details of run ${run.number}`}>{open ? 'Hide' : 'Details'}</Button>
                <Button variant="secondary" size="sm" disabled={locked} onClick={() => onRunAgain(run)} aria-label={`Run again with the inputs of run ${run.number}`}>Run again</Button>
              </div>
            </div>
            {open ? (
              <div className="mt-4 flex flex-col gap-4">
                <div>
                  <Text as="h3" role="title" className="m-0">Inputs</Text>
                  <div className="mt-2">
                    <FactList>
                      {app.inputs.map((d) => <Fact key={d.name} label={d.label}>{displayValue(d, run.inputs[d.name])}</Fact>)}
                    </FactList>
                  </div>
                </div>
                <RunResult run={run} />
              </div>
            ) : null}
          </Panel>
        );
      })}
    </div>
  );
}
