import type { ComponentProps, ReactElement, ReactNode } from 'react';
import { useState } from 'react';
import { Accordion, Alert, Button, Checkbox, FormField, Input, Select, Text } from '@ui';

export const voiceGrid = 'grid min-w-0 grid-cols-1 gap-3 md:grid-cols-2';
const voiceFocus = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-focus';
// Phone-size targets for the DS controls inside the voice editors.
const voiceSelectSize = 'min-w-0 [&>button]:min-h-11 md:[&>button]:min-h-9';

export function VoiceButton({ className, ...props }: ComponentProps<typeof Button>) {
  return <Button {...props} className={['min-h-11 max-w-full whitespace-normal md:min-h-7', voiceFocus, className].filter(Boolean).join(' ')} />;
}

export function VoiceCheckbox({ className, ...props }: ComponentProps<typeof Checkbox>) {
  return <Checkbox {...props} className={['min-h-11 min-w-0 items-center break-words md:min-h-7', className].filter(Boolean).join(' ')} />;
}

/** A labelled voice setting: the DS FormField around one control (Input, VoiceSelect, Textarea, …). */
export function VoiceField({ label, children }: { label: string; children: ReactElement }) {
  return <FormField label={label} className="min-w-0 [&_input]:min-h-11 md:[&_input]:min-h-9">{children}</FormField>;
}

type VoiceSelectProps = Omit<ComponentProps<typeof Select>, 'width'> & {
  /** The DS Select is not a native form control: `required` sets aria-required and marks an empty choice for `firstEmptyRequiredSelect`. */
  required?: boolean;
};

/** The DS Select, full width, for the voice editors. `onChange` gets the value. */
export function VoiceSelect({ required, className, children, ...props }: VoiceSelectProps) {
  return <Select {...props} width="full" aria-required={required || props['aria-required'] || undefined}
    data-voice-required-empty={required && !props.value ? 'true' : undefined}
    className={[voiceSelectSize, className].filter(Boolean).join(' ')}>
    {children}
  </Select>;
}

/**
 * The first required VoiceSelect in `root` that has no choice yet, with its label text.
 * Native `select:invalid` validation does not apply to the DS Select, so forms call this.
 */
export function firstEmptyRequiredSelect(root: ParentNode): { control: HTMLElement; label: string } | null {
  const control = root.querySelector<HTMLElement>('[role="combobox"][data-voice-required-empty="true"]');
  if (!control) return null;
  const label = control.id ? root.querySelector(`label[for="${CSS.escape(control.id)}"]`)?.textContent?.trim() : '';
  return { control, label: label || '' };
}

export function VoiceChoiceField({ label, value, options, onChange, required, debugId }: {
  label: string; value: string; options: readonly string[]; onChange: (value: string) => void;
  required?: boolean; debugId: string;
}) {
  const [custom, setCustom] = useState(false);
  const manual = custom || options.length === 0 || (value !== '' && !options.includes(value));
  return <div className="min-w-0 space-y-2">
    {options.length > 0 && <>
      <Text role="label" as="div">{label}</Text>
      <Select width="full" mobileSheet aria-label={label} aria-required={required || undefined} data-debug-id={debugId + '-select'}
        className={voiceSelectSize}
        value={manual ? 'custom' : value ? 'value:' + value : ''}
        onChange={next => {
          setCustom(next === 'custom');
          if (next !== 'custom') onChange(next === '' ? '' : next.slice(6));
        }}>
        <option value="" disabled={required}>Choose {label.toLowerCase()}</option>
        {options.map(option => <option key={option} value={'value:' + option}>{option}</option>)}
        <option value="custom">Custom</option>
      </Select>
    </>}
    {manual && <VoiceField label={options.length > 0 ? 'Custom ' + label.toLowerCase() : label}>
      <Input width="full" value={value} onChange={onChange} onFocus={() => { if (options.length === 0) setCustom(true); }}
        required={required} maxLength={512} data-debug-id={debugId} />
    </VoiceField>}
  </div>;
}

/**
 * A collapsible group of voice settings (the DS Accordion with one item). Controlled, so a
 * form can open it before validating: closed content is not rendered.
 */
export function VoiceSection({ title, debugId, open, onOpenChange, className, children }: {
  title: string; debugId: string; open: boolean; onOpenChange: (open: boolean) => void;
  className?: string; children: ReactNode;
}) {
  return <Accordion type="multiple" value={open ? ['section'] : []} onChange={values => onOpenChange(values.includes('section'))} className={className}>
    <Accordion.Item value="section" title={title} debugId={debugId}>
      <div className="space-y-3">{children}</div>
    </Accordion.Item>
  </Accordion>;
}

export function VoiceIssue({ children }: { children: ReactNode }) {
  return <Alert tone="danger" className="break-words">{children}</Alert>;
}
