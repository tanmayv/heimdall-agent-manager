import type { AppEnvName } from '../../api/endpoints/apps';
import { FormField, Select } from './ui';

/** Published and Dev have their own machines, approvals, secrets and data. */
export function EnvSelect({ value, onChange }: { value: AppEnvName; onChange: (env: AppEnvName) => void }) {
  return (
    <FormField label="Environment" className="max-w-xs" hint="Published and Dev each have their own machine, approval, secrets and data.">
      <Select width="full" value={value} onChange={(v) => onChange(v as AppEnvName)} options={[{ value: 'prod', label: 'Published' }, { value: 'dev', label: 'Dev' }]} data-debug-id="apps-env-select" />
    </FormField>
  );
}
