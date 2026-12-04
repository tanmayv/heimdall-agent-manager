/** Scripts of the package: a form made from the manifest, live output, and the history. */
import { useState, type FormEvent } from 'react';
import { skipToken } from '@reduxjs/toolkit/query';
import { useAppPackageQuery, useAppRunsQuery, type App, type AppEnvName, type AppRun, type PackageScript } from '../../api/endpoints/apps';
import { apiErrorText } from '../../api/cookieFetch';
import { runScript, stopRun } from './appsClient';
import { actorNote, envOf, reasonText, runDuration, runIsOpen, scriptRunShown, shortCommit, valuesFromRun, withoutSecrets } from './appsModel';
import { EnvSelect } from './EnvSelect';
import { defaultValues, displayValue, validateInputs } from './inputs';
import type { InputDef, InputValue, InputValues } from './inputTypes';
import { Notice } from './Notice';
import { ago, Fact, FactList, Mono } from './parts';
import { RunOutput } from './RunOutput';
import { BlockedBy, ScriptInputsForm } from './ScriptInputsForm';
import { Button, EmptyState, FormField, Panel, Select, Spinner, StatusPill, Text } from './ui';
import { useAppAction, useMachines, useNow, useToast } from './useApps';

function ScriptRunPill({ run }: { run: AppRun }) {
  const { label, tone } = scriptRunShown(run);
  return <StatusPill tone={tone}>{label}</StatusPill>;
}

/** What the history holds of one input. Secrets never reached it. */
function storedValue(def: InputDef, stored: unknown): string {
  if (def.type === 'file' && Array.isArray(stored)) return stored.map((f) => String((f as { name?: string }).name ?? '')).join(', ') || 'Empty';
  return displayValue(def, stored as InputValue);
}

function RunResult({ run, script }: { run: AppRun; script: PackageScript }) {
  const now = useNow(1000);
  const { nameOf, isOnline } = useMachines();
  return (
    <div className="flex flex-col gap-4" data-debug-id={`apps-run-result-${run.run_id}`}>
      <FactList>
        <Fact label="Status"><ScriptRunPill run={run} /></Fact>
        <Fact label="Exit code">{typeof run.exit_code === 'number' ? run.exit_code : runIsOpen(run) ? 'Still running' : 'None'}</Fact>
        <Fact label="Duration">{runDuration(run, now)}</Fact>
      </FactList>
      {run.reason ? <Notice tone={run.status === 'failed' ? 'danger' : 'info'} role="status">{reasonText(run.reason, run.reason_detail, nameOf)}</Notice> : null}
      {runIsOpen(run) && !isOnline(run.bridge_id) ? <Notice tone="warning" role="status">{nameOf(run.bridge_id)} is offline. The run goes on when it is back.</Notice> : null}
      <RunOutput key={run.run_id} run={run} process={script.name} label={`Output of ${script.name}`} />
    </div>
  );
}

/** Keyed by script and environment: leaving it lets go of everything that was typed. */
function ScriptRunner({ app, env, script }: { app: App; env: AppEnvName; script: PackageScript }) {
  const toast = useToast();
  const now = useNow();
  const { busy, act, actOrToast } = useAppAction(app.app_id);
  const { data: allRuns, error } = useAppRunsQuery({ appId: app.app_id, env });
  const [values, setValues] = useState<InputValues>(() => defaultValues(script.inputs));
  const [filledFrom, setFilledFrom] = useState('');
  const [showAll, setShowAll] = useState(false);
  const [formKey, setFormKey] = useState(0); // remounts the form: no field was visited
  const [problem, setProblem] = useState('');
  const [openId, setOpenId] = useState('');
  const runs = (allRuns ?? []).filter((r) => r.script === script.name);
  const active = runs.find(runIsOpen);
  const latest = runs[0];
  const errors = validateInputs(script.inputs, values);
  const blocked = Object.keys(errors).length > 0;
  const locked = busy !== '';
  const appRuns = runIsOpen(envOf(app, env)?.run);
  const conflict = script.stops_app && appRuns ? 'This script uses data of the running app. Stop the app first.'
    : script.needs.length > 0 && !appRuns ? `This script needs ${script.needs.join(', ')}. Start the app first.` : '';
  const fill = (next: InputValues, from = '') => { setValues(next); setFilledFrom(from); setShowAll(false); setProblem(''); setFormKey((k) => k + 1); };

  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (blocked) return setShowAll(true);
    if (locked || active || conflict) return;
    const submitted = values;
    // Secrets and files leave the form before anything is sent.
    fill(withoutSecrets(script.inputs, values));
    const result = await act('run', () => runScript(app, env, script.name, script.inputs, submitted));
    if (!result.ok) return setProblem((result as { message: string }).message);
    if (result.value.note) toast('Started', result.value.note);
  };

  return (
    <div className="flex flex-col gap-4">
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
        <Panel title={`Run ${script.name}`}>
          <form onSubmit={(e) => void submit(e)} noValidate className="flex flex-col gap-4" aria-label={`Run ${script.name}`} data-debug-id="apps-run-form">
            {filledFrom ? <Notice tone="info">Filled from an earlier run. Secrets and files were not kept: enter them again if needed.</Notice> : null}
            {conflict ? <Notice tone="warning">{conflict}</Notice> : null}
            <fieldset disabled={locked} className="m-0 min-w-0 border-0 p-0">
              {script.inputs.length === 0 ? <Text role="body-sm" tone="muted">This script has no inputs.</Text> : (
                <ScriptInputsForm key={formKey} defs={script.inputs} values={values} errors={errors} disabled={locked} showAll={showAll} onChange={(name, value) => setValues((prev) => ({ ...prev, [name]: value }))} />
              )}
            </fieldset>
            <BlockedBy defs={script.inputs} errors={errors} />
            {problem ? <Notice tone="danger" role="alert">{problem}</Notice> : null}
            <div className="flex flex-wrap items-center gap-2">
              {/* Two keys, two DOM nodes: a reused one would submit the form during the click on Stop. */}
              {active
                ? <Button key="stop" type="button" variant="danger" loading={busy === 'stop'} disabled={locked || active.desired === 'stopped'} onClick={() => void actOrToast('stop', () => stopRun(active.run_id))} data-debug-id="apps-run-stop">Stop</Button>
                : <Button key="run" type="submit" variant="primary" loading={busy === 'run'} disabled={blocked || locked || Boolean(conflict)} data-debug-id="apps-run-submit">Run</Button>}
              {script.inputs.length > 0 ? <Button type="button" variant="ghost" disabled={locked} onClick={() => fill(defaultValues(script.inputs))} data-debug-id="apps-run-reset">Reset to defaults</Button> : null}
            </div>
            <Text role="body-sm" tone="muted">Values are kept with the run. Secrets and files are sealed on this device for the machine and not kept at the Hub.</Text>
          </form>
        </Panel>
        <Panel title={latest ? 'Latest run' : 'Output'}>
          {latest ? <RunResult run={latest} script={script} /> : <EmptyState icon="terminal" title="Not run yet" description="Output and exit code appear here." />}
        </Panel>
      </div>
      <Panel title="History">
        {error ? <Notice tone="danger">{apiErrorText(error)}</Notice> : null}
        {allRuns && runs.length === 0 ? <Text role="body-sm" tone="muted">No runs yet.</Text> : null}
        <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
          {runs.map((run) => {
            const open = run.run_id === openId;
            const when = ago(Date.parse(run.created_at), now);
            return (
              <li key={run.run_id} className="flex flex-col gap-4 py-3 first:pt-0 last:pb-0" data-debug-id={`apps-history-${run.run_id}`}>
                <div className="flex flex-wrap items-center justify-between gap-3">
                  <div className="flex min-w-0 flex-1 basis-48 flex-wrap items-center gap-2">
                    <ScriptRunPill run={run} />
                    <Text role="body-sm" tone="muted">
                      {when}, {runDuration(run, now)}{typeof run.exit_code === 'number' ? `, exit code ${run.exit_code}` : ''}, <Mono>{shortCommit(run.commit)}</Mono>{actorNote(run.started_by) ? `, by ${actorNote(run.started_by)}` : ''}
                    </Text>
                  </div>
                  <div className="flex flex-wrap gap-2">
                    <Button variant="ghost" size="sm" aria-expanded={open} onClick={() => setOpenId(open ? '' : run.run_id)} data-debug-id={`apps-history-details-${run.run_id}`} aria-label={`${open ? 'Hide' : 'Show'} the run from ${when}`}>{open ? 'Hide' : 'Details'}</Button>
                    <Button variant="secondary" size="sm" disabled={locked} onClick={() => fill(valuesFromRun(script.inputs, run.inputs), run.run_id)} data-debug-id={`apps-history-again-${run.run_id}`} aria-label={`Run again with the inputs from ${when}`}>Run again</Button>
                  </div>
                </div>
                {open ? (
                  <>
                    {script.inputs.length > 0 ? <FactList>{script.inputs.map((d) => <Fact key={d.name} label={d.label}>{storedValue(d, run.inputs?.[d.name])}</Fact>)}</FactList> : null}
                    <RunResult run={run} script={script} />
                  </>
                ) : null}
              </li>
            );
          })}
        </ul>
      </Panel>
    </div>
  );
}

export function ScriptsTab({ app }: { app: App }) {
  const [env, setEnv] = useState<AppEnvName>('prod');
  const [picked, setPicked] = useState('');
  // A script uses the running app's version, else what a start would use.
  const run = envOf(app, env)?.run;
  const commit = runIsOpen(run) && run!.commit ? run!.commit : undefined;
  const { data: pkg, isLoading, error } = useAppPackageQuery(envOf(app, env) ? { appId: app.app_id, env, commit } : skipToken);
  const script = pkg?.scripts.find((s) => s.name === picked) ?? pkg?.scripts[0];
  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-col gap-4 sm:flex-row">
        <EnvSelect value={env} onChange={setEnv} />
        {pkg && pkg.scripts.length > 1 && script ? (
          <FormField label="Script" className="max-w-xs flex-1">
            <Select width="full" value={script.name} onChange={setPicked} options={pkg.scripts.map((s) => ({ value: s.name, label: s.name }))} data-debug-id="apps-script-select" />
          </FormField>
        ) : null}
      </div>
      {isLoading ? <Spinner label="Loading scripts" /> : null}
      {error ? <Notice tone="danger" title="The scripts could not be loaded">{apiErrorText(error)}</Notice> : null}
      {pkg && !script ? <EmptyState icon="terminal" title={pkg.known ? 'This package has no scripts' : 'No scripts known yet'} description={pkg.known ? 'Add one under "scripts" in the manifest.' : 'They appear when a machine has read the manifest.'} /> : null}
      {script ? <ScriptRunner key={`${env}-${script.name}`} app={app} env={env} script={script} /> : null}
    </div>
  );
}
