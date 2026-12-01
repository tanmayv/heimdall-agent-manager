/** Script inputs: defaults, validation and redaction. Pure; tested in tests/ui_apps_test.ts and ui_apps_mock_test.ts. */
import type { InputDef, InputValue, InputValues, PickedFile } from './inputTypes.ts';

const DATE_RE = /^\d{4}-\d{2}-\d{2}$/;

export function defaultValue(def: InputDef): InputValue {
  switch (def.type) {
    case 'number': return def.default === undefined ? '' : String(def.default);
    case 'toggle': return def.default ?? false;
    case 'multi-choice': return [...(def.default ?? [])];
    case 'file': return [];
    case 'secret': return '';
    default: return def.default ?? '';
  }
}

export function defaultValues(defs: InputDef[]): InputValues {
  return Object.fromEntries(defs.map((d) => [d.name, defaultValue(d)]));
}

/** Whitespace is content: only the required check trims, so it cannot skip the other rules. */
function isEmpty(value: InputValue | undefined): boolean {
  return value === undefined || value === '' || (Array.isArray(value) && value.length === 0);
}

function validateNumber(def: Extract<InputDef, { type: 'number' }>, text: string): string | null {
  const n = Number(text);
  if (text.trim() === '' || !Number.isFinite(n)) return 'Enter a number.';
  const unit = def.unit ? ` ${def.unit}` : '';
  if (def.min !== undefined && n < def.min) return `Must be at least ${def.min}${unit}.`;
  if (def.max !== undefined && n > def.max) return `Must be at most ${def.max}${unit}.`;
  if (def.step !== undefined) {
    const steps = (n - (def.min ?? 0)) / def.step;
    if (Math.abs(steps - Math.round(steps)) > 1e-6) {
      return `Must go up in steps of ${def.step}${unit} from ${def.min ?? 0}.`;
    }
  }
  return null;
}

function validateDate(def: Extract<InputDef, { type: 'date' }>, text: string): string | null {
  const parsed = new Date(`${text}T00:00:00Z`);
  // Round-trip: JS would otherwise roll 2026-02-31 over to March.
  if (!DATE_RE.test(text) || Number.isNaN(parsed.getTime()) || parsed.toISOString().slice(0, 10) !== text) {
    return 'Enter a real date.';
  }
  if (def.min && text < def.min) return `Must be ${def.min} or later.`;
  if (def.max && text > def.max) return `Must be ${def.max} or earlier.`;
  return null;
}

function validateFiles(def: Extract<InputDef, { type: 'file' }>, files: PickedFile[]): string | null {
  if (def.maxFiles !== undefined && files.length > def.maxFiles) {
    return `Choose at most ${def.maxFiles} ${def.maxFiles === 1 ? 'file' : 'files'}.`;
  }
  for (const file of files) {
    const accept = def.accept;
    if (accept && !accept.some((ext) => file.name.toLowerCase().endsWith(ext))) {
      return `${file.name} is not an accepted type (${accept.join(', ')}).`;
    }
    if (def.maxSizeMb !== undefined && file.sizeBytes > def.maxSizeMb * 1024 * 1024) {
      return `${file.name} is larger than ${def.maxSizeMb} MB.`;
    }
  }
  return null;
}

/** The message to show under one field, or null when it is fine. */
export function validateInput(def: InputDef, value: InputValue | undefined): string | null {
  if (def.type === 'toggle') return null;
  const blank = isEmpty(value) || (typeof value === 'string' && value.trim() === '');
  if (isEmpty(value) && !def.required) return null;
  if (blank && def.required) {
    switch (def.type) {
      case 'file': return 'Choose at least one file.';
      case 'multi-choice': return 'Choose at least one option.';
      case 'choice': return 'Choose an option.';
      default: return `${def.label} is required.`;
    }
  }
  switch (def.type) {
    case 'number': return validateNumber(def, value as string);
    case 'date': return validateDate(def, value as string);
    case 'file': return validateFiles(def, value as PickedFile[]);
    case 'choice': return def.options.includes(value as string) ? null : 'Choose one of the options.';
    case 'multi-choice':
      return (value as string[]).every((v) => def.options.includes(v)) ? null : 'Choose from the options.';
    case 'text':
    case 'longtext': {
      const text = value as string;
      if (def.minLength !== undefined && text.length < def.minLength) return `Use at least ${def.minLength} characters.`;
      if (def.maxLength !== undefined && text.length > def.maxLength) return `Use at most ${def.maxLength} characters.`;
      if (def.pattern && !new RegExp(`^(?:${def.pattern})$`).test(text)) return def.patternHint ?? 'Not in the expected format.';
      return null;
    }
    default: return null;
  }
}

export function validateInputs(defs: InputDef[], values: InputValues): Record<string, string> {
  const errors: Record<string, string> = {};
  for (const def of defs) {
    const error = validateInput(def, values[def.name]);
    if (error) errors[def.name] = error;
  }
  return errors;
}

/** Values safe to record with a run: secrets are dropped, not masked. */
export function forHistory(defs: InputDef[], values: InputValues): InputValues {
  return Object.fromEntries(
    defs.filter((d) => d.type !== 'secret' && values[d.name] !== undefined).map((d) => [d.name, values[d.name]]),
  );
}

/** Values safe to save as a preset: no secrets, and no files (they belong to one run). */
export function forPreset(defs: InputDef[], values: InputValues): InputValues {
  return forHistory(defs.filter((d) => d.type !== 'file'), values);
}

/** Defaults overlaid with recorded values: what Run again and presets put in the form. */
export function refill(defs: InputDef[], recorded: InputValues): InputValues {
  return { ...defaultValues(defs), ...forHistory(defs, recorded) };
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

export function displayValue(def: InputDef, value: InputValue | undefined): string {
  if (def.type === 'secret') return 'Not kept';
  if (def.type === 'toggle') return value ? 'On' : 'Off';
  if (isEmpty(value)) return 'Empty';
  if (def.type === 'file') return (value as PickedFile[]).map((f) => f.name).join(', ');
  if (Array.isArray(value)) return (value as string[]).join(', ');
  return def.type === 'number' && def.unit ? `${value} ${def.unit}` : String(value);
}
