import { useCallback, useEffect, useRef, useState, type FormEvent, type RefObject } from 'react';
import { flushSync } from 'react-dom';
import { Alert, Icon, Input, Panel, Text, Textarea } from '@ui';
import { apiErrorText } from '../../../api/cookieFetch';
import { voiceApi, voiceProtocols, type VoiceConfig, type VoiceKind, type VoiceProvider, type VoiceProtocol } from '../../../api/voice';
import { firstEmptyRequiredSelect, VoiceButton, VoiceCheckbox, VoiceChoiceField, VoiceField, VoiceIssue, VoiceSection, VoiceSelect, voiceGrid } from './VoiceFields';

const inRange = (value: number, min: number, max: number) => Number.isFinite(value) && value >= min && value <= max;
import { VoiceLocationEditor } from './VoiceLocationEditor';
import { useVoiceChoices } from './useVoiceChoices';
import { configWarnings, defaultConfig, prepareProvider, requiresSecret, type HeaderRow } from './voiceForm';

const protocolNames: Record<VoiceProtocol, string> = {
  'openai-transcriptions': 'OpenAI-compatible transcriptions',
  'openai-realtime-transcription': 'OpenAI realtime transcription (live calls)',
  'deepgram-live': 'Deepgram-compatible streaming (live calls)',
  'elevenlabs-speech-to-text': 'ElevenLabs speech-to-text',
  'elevenlabs-realtime-stt': 'ElevenLabs Scribe realtime (live calls)',
  'openai-speech': 'OpenAI-compatible speech',
  'elevenlabs-stream-input': 'ElevenLabs streaming',
};

const deepgramUrl = 'https://api.deepgram.com';
const elevenLabsUrl = 'https://api.elevenlabs.io';

function vendorUrl(protocol: VoiceProtocol) {
  switch (protocol) {
    case 'deepgram-live': return deepgramUrl;
    case 'elevenlabs-speech-to-text':
    case 'elevenlabs-realtime-stt':
    case 'elevenlabs-stream-input': return elevenLabsUrl;
    default: return '';
  }
}

function vendorLocation(current: VoiceConfig['location'], url: string): Partial<VoiceConfig> {
  if (current.kind === 'app' && !current.app_id) {
    return { location: { kind: 'url', url, run_from_bridge_id: '', allow_plain_http: false } };
  }
  if (current.kind === 'url') {
    // The known root URLs are vendor presets. Keep the selected execution
    // bridge, but don't carry the previous provider's host over to new auth.
    const endpoint = current.url.trim().toLowerCase().replace(/\/+$/, '');
    if (endpoint !== url && (endpoint === deepgramUrl || endpoint === elevenLabsUrl)) {
      return { location: { ...current, url } };
    }
  }
  return {};
}

const toRows = (provider: VoiceProvider | null) => (provider?.config.headers ?? []).map((header, rowId) => ({ ...header, rowId }));

export function VoiceProviderEditor({ initial, onPersisted, onClose, dismissEditorRef }: {
  initial: VoiceProvider | null; onPersisted: (provider: VoiceProvider, complete: boolean) => void;
  onClose: () => void;
  dismissEditorRef?: RefObject<(() => boolean) | null>;
}) {
  const [provider, setProvider] = useState(initial);
  const [config, setConfig] = useState<VoiceConfig>(() => initial?.config ?? defaultConfig());
  const [rows, setRows] = useState(() => toRows(initial));
  const nextRow = useRef(rows.length);
  const [replace, setReplace] = useState(false);
  const [advancedOpen, setAdvancedOpen] = useState(false);
  const [apiKey, setApiKey] = useState('');
  const [issue, setIssue] = useState('');
  const [busy, setBusy] = useState(false);
  const [dirty, setDirty] = useState(false);
  const [targetBridge, setTargetBridge] = useState('');
  const nameRef = useRef<HTMLInputElement>(null);
  useEffect(() => { nameRef.current?.focus(); }, []);
  const choices = useVoiceChoices(config, rows, apiKey, replace, provider);
  const stored = Boolean(provider?.secret_version);
  // Provider metadata can already be saved while the sealed credential write is still pending.
  const credentialsEdited = replace || apiKey !== '' ||
    rows.some(row => row.value !== '' && (row.secret || requiresSecret(config, row.name)));
  const hasChanges = dirty || credentialsEdited;

  useEffect(() => {
    if (!provider?.secret_version) return;
    const abort = new AbortController();
    void voiceApi.target(provider.id, abort.signal).then(target => {
      if (!abort.signal.aborted) setTargetBridge(target.reseal_required ? target.bridge_id : '');
    }, () => { /* An inactive app can be edited. Resolve again on credential save. */ });
    return () => abort.abort();
  }, [provider]);

  const dismiss = useCallback(() => {
    if (busy) return false;
    if (hasChanges && !window.confirm('Discard unsaved voice provider changes?')) return false;
    onClose();
    return true;
  }, [busy, hasChanges, onClose]);
  useEffect(() => {
    if (!dismissEditorRef) return;
    dismissEditorRef.current = dismiss;
    return () => { dismissEditorRef.current = null; };
  }, [dismiss, dismissEditorRef]);

  function changed() { setDirty(true); }

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (busy) return;
    const form = event.currentTarget;
    // Closed sections are not rendered, so their fields cannot be validated: open them first.
    if (!advancedOpen && !inRange(config.sample_rate, 8000, 192000)) flushSync(() => setAdvancedOpen(true));
    const invalid = form.querySelector<HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement>(
      'input:invalid, select:invalid, textarea:invalid',
    );
    if (invalid) {
      const label = invalid.labels?.[0]?.textContent?.trim();
      setIssue(label ? label + '. ' + invalid.validationMessage : invalid.validationMessage);
      invalid.reportValidity();
      return;
    }
    // The DS Select is not a native form control: check required choices here.
    const empty = firstEmptyRequiredSelect(form);
    if (empty) {
      setIssue((empty.label ? empty.label + '. ' : '') + 'Choose an option.');
      empty.control.focus();
      return;
    }
    void save();
  }
  function edit(patch: Partial<VoiceConfig>, resetDraftSecrets = false) {
    if (resetDraftSecrets || patch.auth_style !== undefined || patch.auth_name !== undefined) {
      const next = { ...config, ...patch };
      setRows(prev => prev.map(row => {
        const secret = row.secret || requiresSecret(next, row.name) || (resetDraftSecrets && requiresSecret(config, row.name));
        if (!secret) return row;
        return { ...row, secret: true, value: resetDraftSecrets ? '' : row.value };
      }));
      if (resetDraftSecrets || next.auth_style === 'none') setApiKey('');
    }
    setConfig(prev => ({ ...prev, ...patch }));
    changed();
  }
  function updateRow(rowId: number, patch: Partial<HeaderRow>) {
    setRows(prev => prev.map(row => row.rowId === rowId ? { ...row, ...patch } : row));
    changed();
  }
  async function save() {
    setBusy(true);
    setIssue('');
    let savedConfig: VoiceProvider | undefined;
    let savingCredentials = false;
    try {
      const prepared = prepareProvider(config, rows, apiKey, replace, provider ?? undefined);
      let saved = provider;
      if (!saved || dirty) {
        saved = savedConfig = await voiceApi.save(saved?.id, prepared.config);
        setProvider(saved);
        setDirty(false);
      }
      if (prepared.credentials) {
        savingCredentials = true;
        saved = await voiceApi.credentials(saved.id, saved.connection_revision, prepared.credentials);
      } else if (saved.secret_version && !saved.secret_bridge_id) {
        if (savedConfig) onPersisted(savedConfig, false);
        setIssue('Connection saved. Replace the stored credentials before running tests.');
        return;
      }
      onPersisted(saved, true);
    } catch (error) {
      if (savedConfig) onPersisted(savedConfig, false);
      const prefix = savedConfig ? 'Configuration was saved, but credentials were not stored. '
        : savingCredentials ? 'Couldn’t save credentials. ' : 'Couldn’t save provider. ';
      setIssue(prefix + apiErrorText(error));
    } finally { setBusy(false); }
  }

  const scribeRealtime = config.protocol === 'elevenlabs-realtime-stt';
  const elevenLabs = config.protocol === 'elevenlabs-stream-input';
  const selectedModel = config.model || (choices.models.length === 1 ? choices.models[0].id : '');
  const voices = choices.models.find(model => model.id === selectedModel)?.voices ?? choices.voices;
  const warnings = configWarnings(config);
  return <Panel className="min-w-0 space-y-3" data-debug-id="voice-provider-editor">
    <div className="flex flex-wrap items-start justify-between gap-2">
      <Text as="h3" role="heading">{initial ? 'Edit provider' : 'Add provider'}</Text>
      <VoiceButton size="sm" variant="ghost" disabled={busy} data-debug-id="voice-provider-editor-close" onClick={dismiss}>{hasChanges ? 'Cancel' : 'Close'}</VoiceButton>
    </div>
    <form data-debug-id="voice-provider-form" noValidate onSubmit={submit}>
      <fieldset disabled={busy} className="min-w-0 space-y-4">
        <VoiceField label="Provider name"><Input ref={nameRef} required width="full" maxLength={120} value={config.name}
          onChange={name => edit({ name })} placeholder="e.g. Speaches transcription" data-debug-id="voice-provider-name" /></VoiceField>
        <div className={voiceGrid}>
          <VoiceField label="Kind"><VoiceSelect value={config.kind} disabled={Boolean(provider)} data-debug-id="voice-provider-kind"
            onChange={value => { const kind = value as VoiceKind; edit({ kind, protocol: voiceProtocols[kind][0], ...(config.auth_style === 'token' ? { auth_style: 'none' } : {}) }); }}>
            <option value="stt">Speech to text (STT)</option><option value="tts">Text to speech (TTS)</option>
          </VoiceSelect></VoiceField>
          <VoiceField label="Protocol"><VoiceSelect value={config.protocol} data-debug-id="voice-provider-protocol"
            onChange={value => {
              const protocol = value as VoiceProtocol;
              const vendor = vendorUrl(protocol);
              const location: Partial<VoiceConfig> = vendor ? vendorLocation(config.location, vendor) : {};
              const resetDraftSecrets = vendor !== vendorUrl(config.protocol) || (config.location.kind === 'url' && !!location.location);
              if (vendor) setApiKey('');
              if (protocol === 'elevenlabs-realtime-stt') {
                edit({ protocol, base_path: '/v1', model: 'scribe_v2_realtime', sample_rate: 16000,
                  auth_style: 'header', auth_name: 'xi-api-key', ...location }, resetDraftSecrets);
              } else if (protocol === 'elevenlabs-stream-input' || protocol === 'elevenlabs-speech-to-text') {
                edit({ protocol, auth_style: 'header', auth_name: 'xi-api-key', ...location,
                  ...(protocol === 'elevenlabs-speech-to-text' && (scribeRealtime || !config.model) ? { model: 'scribe_v2' } : {}),
                }, resetDraftSecrets);
              } else if (protocol === 'deepgram-live') {
                edit({ protocol, base_path: '/v1', sample_rate: 16000, auth_style: 'token', auth_name: '', ...location,
                  ...(scribeRealtime ? { model: '' } : {}),
                }, resetDraftSecrets);
              } else {
                edit({ protocol, ...(config.auth_style === 'token' ? { auth_style: 'none', auth_name: '' } : {}) }, resetDraftSecrets);
              }
            }}>
            {voiceProtocols[config.kind].map(protocol => <option key={protocol} value={protocol}>{protocolNames[protocol]}</option>)}
          </VoiceSelect></VoiceField>
        </div>
        <VoiceLocationEditor value={config.location} onChange={location => edit({ location })} />
        {warnings.length > 0 && <div data-debug-id="voice-provider-warnings"><Alert tone="warning">
          <ul className="space-y-1">{warnings.map(({ label, description }) => <li key={label}>{description}</li>)}</ul>
        </Alert></div>}
        <div className="space-y-3 border-t border-subtle pt-3">
          <Text as="h4" role="heading">Connection</Text>
          <div className={voiceGrid}>
            <VoiceField label="Base path"><Input width="full" value={config.base_path} onChange={base_path => edit({ base_path })}
              placeholder="/v1" data-debug-id="voice-provider-base-path" /></VoiceField>
            <VoiceField label="Authentication"><VoiceSelect value={config.auth_style} disabled={scribeRealtime} data-debug-id="voice-provider-auth-style"
              onChange={value => edit({ auth_style: value as VoiceConfig['auth_style'] })}>
              <option value="none">None</option><option value="bearer">Bearer token</option>
              {config.protocol === 'deepgram-live' && <option value="token">Deepgram Token</option>}
              <option value="header">Custom header</option><option value="query">Query parameter</option>
            </VoiceSelect></VoiceField>
            {(config.auth_style === 'header' || config.auth_style === 'query') && <VoiceField label={config.auth_style === 'header' ? 'Authentication header name' : 'Query parameter name'}>
              <Input required disabled={scribeRealtime} width="full" value={config.auth_name} onChange={auth_name => edit({ auth_name })} data-debug-id="voice-provider-auth-name" />
            </VoiceField>}
            {config.auth_style !== 'none' && <VoiceField label="API key"><Input width="full" type="password" autoComplete="off" value={apiKey}
              disabled={stored && !replace} placeholder={stored && !replace ? 'Stored on the bridge' : 'Enter an API key'}
              onChange={setApiKey} data-debug-id="voice-provider-api-key" /></VoiceField>}
          </div>
          {stored && <VoiceCheckbox checked={replace} data-debug-id="voice-provider-replace-credentials"
            onChange={next => {
              setReplace(next);
              if (!next) {
                setApiKey('');
                setRows(prev => prev.map(row => ({ ...row, value: row.secret || requiresSecret(config, row.name) ? '' : row.value })));
              }
            }}>Replace stored credentials</VoiceCheckbox>}
          {stored && !provider?.secret_bridge_id ? <VoiceIssue>The connection changed. Replace the stored credentials to use this provider.</VoiceIssue> :
            targetBridge && <VoiceIssue>Execution moved to {targetBridge}. Replace and re-enter the credentials to use this provider.</VoiceIssue>}
          <Text role="body-sm" tone="muted">
            {replace ? 'Replacement overwrites the full credential bundle. Leave the API key blank to clear it.' :
              'API keys and secret header values are sealed in this browser and stored on the execution bridge.'}
          </Text>
          <fieldset className="min-w-0 space-y-2">
            <legend className="mb-2"><Text as="span" role="label">Custom headers</Text></legend>
            {rows.map(row => {
              const forced = requiresSecret(config, row.name);
              const secret = row.secret || forced;
              const prefix = 'voice-header-' + row.rowId;
              return <div key={row.rowId} className="space-y-2 rounded-[var(--radius-lg)] border border-subtle p-2">
                <div className={voiceGrid}>
                  <VoiceField label="Header name"><Input required width="full" value={row.name}
                    onChange={name => updateRow(row.rowId, { name, secret: row.secret || forced || requiresSecret(config, name) })}
                    data-debug-id={prefix + '-name'} /></VoiceField>
                  <VoiceField label="Header value"><Input width="full" value={row.value} type={secret ? 'password' : 'text'}
                    autoComplete={secret ? 'off' : undefined} disabled={secret && stored && !replace}
                    placeholder={secret && stored && !replace ? 'Stored on the bridge' : undefined}
                    onChange={value => updateRow(row.rowId, { value })} data-debug-id={prefix + '-value'} /></VoiceField>
                </div>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <VoiceCheckbox checked={secret} disabled={forced} data-debug-id={prefix + '-secret'}
                    onChange={next => updateRow(row.rowId, { secret: next, ...(!next ? { value: '' } : {}) })}>Secret</VoiceCheckbox>
                  <VoiceButton size="sm" variant="ghost" data-debug-id={prefix + '-remove'} aria-label={'Remove header ' + (row.name || row.rowId + 1)}
                    onClick={() => { setRows(prev => prev.filter(item => item.rowId !== row.rowId)); changed(); }}>Remove</VoiceButton>
                </div>
              </div>;
            })}
            <VoiceButton size="sm" disabled={rows.length >= 32} data-debug-id="voice-header-add" onClick={() => {
              const rowId = nextRow.current++;
              setRows(prev => [...prev, { rowId, name: '', value: '', secret: false }]);
              changed();
            }}>Add header</VoiceButton>
          </fieldset>
          <VoiceCheckbox checked={config.tls_verify} onChange={tls_verify => edit({ tls_verify })}
            data-debug-id="voice-provider-tls-verify">Verify TLS certificates</VoiceCheckbox>
          <VoiceField label="Custom CA (PEM, optional)"><Textarea width="full" rows={2} value={config.ca_pem}
            onChange={ca_pem => edit({ ca_pem })} data-debug-id="voice-provider-ca" /></VoiceField>
          <div className={voiceGrid}>
            <VoiceField label="Connect timeout (ms)"><Input width="full" required type="number" min={1} max={120000}
              value={String(config.connect_timeout_ms)} data-debug-id="voice-provider-connect-timeout"
              onChange={value => edit({ connect_timeout_ms: Number(value) })} /></VoiceField>
            <VoiceField label="Request timeout (ms)"><Input width="full" required type="number" min={config.connect_timeout_ms} max={600000}
              value={String(config.request_timeout_ms)} data-debug-id="voice-provider-request-timeout"
              onChange={value => edit({ request_timeout_ms: Number(value) })} /></VoiceField>
          </div>
        </div>
        <div className="space-y-3 border-t border-subtle pt-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <Text as="h4" role="heading">Model and audio</Text>
            <VoiceButton size="sm" disabled={!choices.ready} onClick={choices.refresh}
              data-debug-id="voice-model-discover"><Icon name="refresh" size="sm" />Refresh choices</VoiceButton>
          </div>
          {choices.issue ? <VoiceIssue>{choices.issue}</VoiceIssue> :
            <Text role="body-sm" tone="muted" aria-live="polite">{choices.status}</Text>}
          <div className={voiceGrid}>
            <VoiceChoiceField label="Model" value={config.model} onChange={model => edit({ model })}
              options={choices.models.map(model => model.id)} debugId="voice-provider-model" />
            {config.kind === 'tts' && <VoiceChoiceField label={elevenLabs ? 'Default voice ID (optional)' : 'Voice'}
              value={config.voice} onChange={voice => edit({ voice })}
              options={voices} debugId="voice-provider-voice" />}
            <VoiceField label="Language (optional)"><Input width="full" value={config.language} placeholder="auto, en, hi"
              onChange={language => edit({ language })} data-debug-id="voice-provider-language" /></VoiceField>
            <VoiceField label="Speed"><Input type="number" width="full" required min={0.25} max={4} step="any" value={String(config.speed)}
              onChange={value => edit({ speed: Number(value) })} data-debug-id="voice-provider-speed" /></VoiceField>
          </div>
          {elevenLabs && <Text as="p" role="body-sm" tone="muted">
            You can save without a voice ID. Speech needs a default voice ID or a voice set in your voice profile.
          </Text>}
          <VoiceSection title="Advanced audio options" debugId="voice-provider-advanced-summary"
            open={advancedOpen} onOpenChange={setAdvancedOpen}>
            <VoiceField label="Sample rate (Hz)"><Input type="number" width="full" required min={8000} max={192000} value={String(config.sample_rate)}
              onChange={value => edit({ sample_rate: Number(value) })} data-debug-id="voice-provider-sample-rate" /></VoiceField>
            <VoiceField label="Extra request JSON"><Textarea width="full" rows={3} value={config.extra_json}
              onChange={extra_json => edit({ extra_json })} data-debug-id="voice-provider-extra-json" /></VoiceField>
          </VoiceSection>
        </div>
        {issue && <VoiceIssue>{issue}</VoiceIssue>}
        <VoiceButton type="submit" variant="primary" loading={busy} data-debug-id="voice-provider-save">
          {busy ? 'Saving provider…' : 'Save provider'}
        </VoiceButton>
      </fieldset>
    </form>
  </Panel>;
}
