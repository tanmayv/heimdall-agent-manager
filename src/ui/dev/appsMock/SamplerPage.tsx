/** Every input type in one generated form. A second sample, not one of the three apps. */
import { useState } from 'react';
import { Button, PageShell, Panel } from '../../components/apps/ui';
import { Notice } from '../../components/apps/Notice';
import { Fact, FactList } from './bits';
import { defaultValues, displayValue, forHistory, refill, validateInputs } from '../../components/apps/inputs';
import { BlockedBy, ScriptInputsForm } from '../../components/apps/ScriptInputsForm';
import { SAMPLER_INPUTS } from './seed';
import { InputsPreview } from './SettingsTab';
import type { InputValues } from './types';

export function SamplerPage() {
  const [values, setValues] = useState(() => defaultValues(SAMPLER_INPUTS));
  const [submitted, setSubmitted] = useState<InputValues | null>(null);
  const [formKey, setFormKey] = useState(0);
  const errors = validateInputs(SAMPLER_INPUTS, values);
  const blocked = Object.keys(errors).length > 0;
  return (
    <PageShell
      title="Field sampler"
      breadcrumbs={[{ label: 'Apps', href: '#/apps' }, { label: 'Field sampler' }]}
      description="One of each input type. This is a demo page, not an app."
      width="content"
      rhythm="banded"
    >
      <Panel title="Generated form">
        <form
          noValidate
          className="flex flex-col gap-4"
          onSubmit={(e) => {
            e.preventDefault();
            if (blocked) return;
            setSubmitted(forHistory(SAMPLER_INPUTS, values));
            setValues(refill(SAMPLER_INPUTS, values));
            setFormKey((k) => k + 1);
          }}
        >
          <ScriptInputsForm key={formKey} defs={SAMPLER_INPUTS} values={values} errors={errors} onChange={(name, v) => setValues((prev) => ({ ...prev, [name]: v }))} />
          <BlockedBy defs={SAMPLER_INPUTS} errors={errors} />
          <div className="flex flex-wrap gap-2">
            <Button type="submit" variant="primary" disabled={blocked}>Check values</Button>
            <Button variant="ghost" onClick={() => { setValues(defaultValues(SAMPLER_INPUTS)); setSubmitted(null); setFormKey((k) => k + 1); }}>Reset to defaults</Button>
          </div>
        </form>
      </Panel>
      {submitted ? (
        <Panel title="What a run would record">
          <div className="flex flex-col gap-3">
            <Notice tone="info">The secret was cleared from the form and is not recorded.</Notice>
            <FactList>{SAMPLER_INPUTS.map((d) => <Fact key={d.name} label={d.label}>{displayValue(d, submitted[d.name])}</Fact>)}</FactList>
          </div>
        </Panel>
      ) : null}
      <InputsPreview defs={SAMPLER_INPUTS} />
    </PageShell>
  );
}
