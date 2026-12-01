/**
 * Form generated from a manifest's `inputs`. Controlled: the caller owns the values and
 * the errors. A field's error shows once it was visited, or for all after `showAll`.
 */
import { useId, useRef, useState } from 'react';
import { Button, Checkbox, FormField, Input, Select, Text, Textarea, Toggle } from './ui';
import { formatBytes } from './inputs';
import type { InputDef, InputValue, InputValues, PickedFile } from './inputTypes';

export interface ScriptInputsFormProps {
  defs: InputDef[];
  values: InputValues;
  errors: Record<string, string>;
  onChange: (name: string, value: InputValue) => void;
  disabled?: boolean;
  showAll?: boolean;
}

/** A group control (files, checkboxes) labelled as a whole; FormField fits single controls. */
function GroupField({ def, error, children }: { def: InputDef; error?: string; children: (ids: { describedBy?: string }) => React.ReactNode }) {
  const id = useId();
  const noteId = `${id}-note`;
  const noteText = error ?? def.help;
  return (
    <div role="group" aria-labelledby={`${id}-label`} aria-describedby={noteText ? noteId : undefined} className="flex flex-col gap-1">
      <span id={`${id}-label`} className="text-label text-primary">
        {labelOf(def)}
        {def.required ? <span className="text-danger" aria-hidden="true"> *</span> : null}
        {def.required ? <span className="sr-only"> (required)</span> : null}
      </span>
      {children({ describedBy: noteText ? noteId : undefined })}
      {noteText ? <p id={noteId} className={`m-0 text-caption ${error ? 'text-danger' : 'text-muted'}`}>{noteText}</p> : null}
    </div>
  );
}

function labelOf(def: InputDef): string {
  const unit = def.type === 'number' && def.unit ? ` (${def.unit})` : '';
  return `${def.label}${unit}${def.required ? '' : ' (optional)'}`;
}

function FileField({ def, value, error, disabled, onChange }: {
  def: Extract<InputDef, { type: 'file' }>; value: PickedFile[]; error?: string; disabled?: boolean; onChange: (v: PickedFile[]) => void;
}) {
  const ref = useRef<HTMLInputElement>(null);
  const many = def.maxFiles !== 1;
  return (
    <GroupField def={def} error={error}>
      {({ describedBy }) => (
        <div className="flex flex-col items-start gap-2">
          <input
            ref={ref}
            type="file"
            className="hidden"
            tabIndex={-1}
            multiple={many}
            accept={def.accept?.join(',')}
            data-debug-id={`apps-input-${def.name}`}
            onChange={(e) => {
              // The contents are read only when a run is started (appsClient.ts).
              const picked = Array.from(e.target.files ?? []).map((f) => ({ name: f.name, sizeBytes: f.size, file: f }));
              e.target.value = '';
              if (picked.length > 0) onChange(many ? [...value.filter((v) => !picked.some((p) => p.name === v.name)), ...picked] : picked);
            }}
          />
          <Button variant="secondary" disabled={disabled} aria-describedby={describedBy} onClick={() => ref.current?.click()}>
            {many ? 'Choose files' : 'Choose a file'}
          </Button>
          {value.length > 0 ? (
            <ul className="m-0 flex w-full list-none flex-col gap-1 p-0">
              {value.map((f) => (
                <li key={f.name} className="flex items-center justify-between gap-2">
                  <span className="min-w-0 break-all text-body-sm text-primary">{f.name} <span className="text-muted">{formatBytes(f.sizeBytes)}</span></span>
                  <Button variant="ghost" size="sm" disabled={disabled} onClick={() => onChange(value.filter((v) => v !== f))} aria-label={`Remove ${f.name}`}>Remove</Button>
                </li>
              ))}
            </ul>
          ) : null}
        </div>
      )}
    </GroupField>
  );
}

export function ScriptInputsForm({ defs, values, errors, onChange, disabled = false, showAll = false }: ScriptInputsFormProps) {
  const [touched, setTouched] = useState<Set<string>>(new Set());
  const touch = (name: string) => setTouched((prev) => (prev.has(name) ? prev : new Set(prev).add(name)));
  return (
    <div className="flex flex-col gap-4">
      {defs.map((def) => {
        const error = showAll || touched.has(def.name) ? errors[def.name] : undefined;
        const value = values[def.name];
        const set = (v: InputValue) => { touch(def.name); onChange(def.name, v); };
        const shared = { disabled, 'data-debug-id': `apps-input-${def.name}`, onBlur: () => touch(def.name) };
        const field = { label: labelOf(def), hint: def.help, error, required: def.required };
        switch (def.type) {
          case 'longtext':
            return <FormField key={def.name} {...field}><Textarea {...shared} value={String(value ?? '')} onChange={set} width="full" rows={4} /></FormField>;
          case 'choice':
            return (
              <FormField key={def.name} {...field}>
                <Select {...shared} value={String(value ?? '')} onChange={set} width="full" placeholder="Choose an option" options={def.options.map((o) => ({ value: o, label: o }))} />
              </FormField>
            );
          case 'multi-choice': {
            const chosen = (value as string[] | undefined) ?? [];
            return (
              <GroupField key={def.name} def={def} error={error}>
                {() => (
                  <div className="flex flex-wrap gap-x-4 gap-y-2">
                    {def.options.map((o) => (
                      <Checkbox key={o} disabled={disabled} checked={chosen.includes(o)} label={o} onChange={(on) => set(def.options.filter((x) => (x === o ? on : chosen.includes(x))))} />
                    ))}
                  </div>
                )}
              </GroupField>
            );
          }
          case 'toggle':
            return <FormField key={def.name} {...field} label={def.label}><Toggle {...shared} checked={Boolean(value)} onChange={set} /></FormField>;
          case 'file':
            return <FileField key={def.name} def={def} value={(value as PickedFile[] | undefined) ?? []} error={error} disabled={disabled} onChange={set} />;
          default:
            return (
              <FormField key={def.name} {...field}>
                <Input
                  {...shared}
                  type={def.type === 'secret' ? 'password' : def.type}
                  value={String(value ?? '')}
                  onChange={set}
                  width="full"
                  autoComplete={def.type === 'secret' ? 'new-password' : 'off'}
                  {...(def.type === 'number' ? { min: def.min, max: def.max, step: def.step, inputMode: 'decimal' as const } : {})}
                  {...(def.type === 'date' ? { min: def.min, max: def.max } : {})}
                />
              </FormField>
            );
        }
      })}
    </div>
  );
}

/** Says which fields still block Run, in words, next to the button. */
export function BlockedBy({ defs, errors }: { defs: InputDef[]; errors: Record<string, string> }) {
  const labels = defs.filter((d) => errors[d.name]).map((d) => d.label);
  return (
    <Text role="body-sm" tone="muted" aria-live="polite" data-debug-id="apps-run-blocked">
      {labels.length > 0 ? `Before you can run: ${labels.join(', ')}.` : ''}
    </Text>
  );
}
