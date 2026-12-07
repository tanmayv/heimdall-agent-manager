// Shared pieces of the shared-browser setup (REQ-BRW-CFG-3/4): the per-OS
// "Install a browser" and "Find the executable path" steps, and the
// "Browser executable path" field that saves the path on the bridge. Used by
// the Browser tab's setup card and Settings -> Bridges.
import { useEffect, useRef, useState, type KeyboardEvent } from 'react';
import { Button, FormField, Icon, IconButton, Input, Text } from '@ui';
import { saveBridgeBrowserConfig } from './browserApi.ts';
import {
  bridgeBrowserErrorText,
  bridgeBrowserSavedText,
  cleanBrowserPath,
  type BridgeBrowserConfig,
  type BrowserSetupGuide,
  type BrowserSetupOption,
} from './browserSetupGuide.ts';

/** A command or path in a code block, with a copy button. */
export function SetupCode({ value, debugId, copyLabel }: { value: string; debugId?: string; copyLabel: string }) {
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const timer = setTimeout(() => setCopied(false), 2000);
    return () => clearTimeout(timer);
  }, [copied]);
  return (
    <div className="flex items-start gap-1">
      <pre
        data-debug-id={debugId}
        className="min-w-0 flex-1 overflow-x-auto whitespace-pre rounded-[var(--radius-md)] border border-subtle bg-canvas px-3 py-2 font-mono text-[length:var(--text-code-sm-size)] text-primary"
      >
        {value}
      </pre>
      <IconButton
        icon={copied ? 'check' : 'copy'}
        label={copied ? 'Copied' : copyLabel}
        size="sm"
        data-debug-id={debugId ? `${debugId}-copy` : undefined}
        onClick={() => {
          void navigator.clipboard?.writeText(value).then(() => setCopied(true), () => undefined);
        }}
      />
    </div>
  );
}

function OptionList({ options, idPrefix, verb }: { options: BrowserSetupOption[]; idPrefix: string; verb: string }) {
  return (
    <ul className="space-y-1.5">
      {options.map((option, index) => (
        <li key={option.command} className="space-y-1">
          <Text role="caption" tone="muted" className="block">{option.label}</Text>
          <SetupCode value={option.command} debugId={`${idPrefix}-${index}`} copyLabel={`${verb} ${option.label}`} />
        </li>
      ))}
    </ul>
  );
}

/**
 * "Install a browser" and "Find the executable path" for one OS. `idPrefix`
 * scopes the debug ids (`<prefix>-install-<n>`, `<prefix>-find-<n>`).
 */
export function BrowserSetupSteps({ guide, idPrefix }: { guide: BrowserSetupGuide; idPrefix: string }) {
  return (
    <ol className="space-y-3" data-debug-id={`${idPrefix}-steps`}>
      <li className="space-y-1.5">
        <Text role="label" className="block">1. Install a Chromium-based browser</Text>
        <Text role="body-sm" tone="muted">Skip this if Chrome, Chromium or Edge is already installed.</Text>
        <OptionList options={guide.install} idPrefix={`${idPrefix}-install`} verb="Copy the command for" />
      </li>
      <li className="space-y-1.5">
        <Text role="label" className="block">2. Find the executable path</Text>
        <OptionList options={guide.findPath} idPrefix={`${idPrefix}-find`} verb="Copy" />
        <Text role="body-sm" tone="muted">{guide.findPathTip}</Text>
      </li>
    </ol>
  );
}

/**
 * The "Browser executable path" field: Save sends the path to the bridge,
 * "Use auto-detect" clears it. The bridge checks the path before saving; its
 * refusal shows as the field error. Enter saves without submitting an
 * enclosing form (the Browser tab's picker is one).
 */
export function BrowserPathField({ bridgeId, configuredBinary = '', placeholder, disabled = false, debugId, onSaved }: {
  bridgeId: string;
  /** The saved path; empty while the bridge auto-detects or before it is known. */
  configuredBinary?: string;
  placeholder: string;
  disabled?: boolean;
  debugId: string;
  onSaved?: (config: BridgeBrowserConfig) => void;
}) {
  const [value, setValue] = useState(configuredBinary);
  // The path the bridge holds: the prop until a save here replaces it.
  const [saved, setSaved] = useState(configuredBinary);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [result, setResult] = useState<{ tone: 'success' | 'warning'; text: string }>();
  // A reply answers for the bridge it was sent to; ignore it once the field shows another.
  const bridgeRef = useRef(bridgeId);
  bridgeRef.current = bridgeId;
  const savingRef = useRef(false);

  // Typed but not saved yet: a late-arriving configuredBinary (the setup card
  // reads it after rendering) must not overwrite what the person typed.
  const dirtyRef = useRef(false);
  const shownBridgeRef = useRef(bridgeId);
  useEffect(() => {
    if (shownBridgeRef.current !== bridgeId) { shownBridgeRef.current = bridgeId; dirtyRef.current = false; }
    setSaved(configuredBinary);
    if (!dirtyRef.current) setValue(configuredBinary);
  }, [bridgeId, configuredBinary]);
  useEffect(() => { setError(''); setResult(undefined); }, [bridgeId]);

  const path = cleanBrowserPath(value);
  const canSave = !disabled && !saving && path !== '' && path !== saved;

  async function save(next: string) {
    if (savingRef.current) return;
    savingRef.current = true;
    const target = bridgeId;
    setSaving(true);
    setError('');
    setResult(undefined);
    try {
      const config = await saveBridgeBrowserConfig(target, next);
      if (bridgeRef.current !== target) return;
      dirtyRef.current = false;
      setValue(config.configuredBinary);
      setSaved(config.configuredBinary);
      setResult(bridgeBrowserSavedText(config));
      onSaved?.(config);
    } catch (failure) {
      if (bridgeRef.current === target) setError(bridgeBrowserErrorText(failure as { status?: number; message?: string }, 'The path could not be saved.'));
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  }

  const onKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key !== 'Enter') return;
    event.preventDefault();
    if (canSave) void save(path);
  };

  return (
    <div className="space-y-2" data-debug-id={debugId}>
      <FormField
        label="Browser executable path"
        hint="Saved on the bridge and used the next time it starts the shared browser. No restart needed."
        error={error ? <span role="alert" data-debug-id={`${debugId}-error`}>{error}</span> : undefined}
      >
        <Input
          value={value}
          onChange={(next) => { dirtyRef.current = true; setValue(next); setError(''); setResult(undefined); }}
          onKeyDown={onKeyDown}
          placeholder={placeholder}
          width="full"
          disabled={disabled || saving}
          autoComplete="off"
          autoCapitalize="off"
          spellCheck={false}
          className="font-mono"
          data-debug-id={`${debugId}-input`}
        />
      </FormField>
      <div className="flex flex-wrap items-center gap-2">
        <Button size="sm" variant="primary" loading={saving} disabled={!canSave} data-debug-id={`${debugId}-save`}
          onClick={() => void save(path)}>
          Save path
        </Button>
        {saved ? (
          <Button size="sm" variant="ghost" disabled={disabled || saving} data-debug-id={`${debugId}-auto`}
            onClick={() => void save('')}>
            Use auto-detect
          </Button>
        ) : null}
      </div>
      {result ? (
        <Text as="p" role="body-sm" tone={result.tone} data-debug-id={`${debugId}-result`}>
          <span role="status" className="inline-flex items-start gap-1.5">
            <Icon name={result.tone === 'success' ? 'check' : 'alert'} size="sm" className="mt-0.5 shrink-0" />
            <span className="min-w-0 break-words">{result.text}</span>
          </span>
        </Text>
      ) : null}
    </div>
  );
}
