import { useCallback, useEffect, useId, useRef, useState, type FormEvent, type RefObject } from 'react';
import { Input, Panel, Text, Textarea } from '@ui';
import { apiErrorText } from '../../../api/cookieFetch';
import { voiceApi, voiceProtocols, type VoiceConfig, type VoiceKind, type VoiceModel, type VoiceProvider, type VoiceProtocol } from '../../../api/voice';
import { VoiceButton, VoiceCheckbox, VoiceDisclosure, VoiceField, VoiceIssue, VoiceSelect, voiceGrid } from './VoiceFields';
import { VoiceLocationEditor } from './VoiceLocationEditor';
import { configWarnings, defaultConfig, prepareProvider, requiresSecret, type HeaderRow } from './voiceForm';

const protocolNames: Record<VoiceProtocol, string> = {
  'openai-transcriptions': 'OpenAI-compatible transcriptions',
  'openai-realtime-transcription': 'OpenAI realtime transcription (live calls)',
  'deepgram-live': 'Deepgram-compatible streaming (live calls)',
  'elevenlabs-speech-to-text': 'ElevenLabs speech-to-text',
  'openai-speech': 'OpenAI-compatible speech',
  'elevenlabs-stream-input': 'ElevenLabs streaming',
};

const toRows = (provider: VoiceProvider | null) => (provider?.config.headers ?? []).map((header, rowId) => ({ ...header, rowId }));

export function VoiceProviderEditor({ initial, onPersisted, onClose, onProbe, dismissEditorRef }: {
  initial: VoiceProvider | null; onPersisted: (provider: VoiceProvider, complete: boolean) => void;
  onClose: () => void; onProbe: () => void;
  dismissEditorRef?: RefObject<(() => boolean) | null>;
}) {
  const [provider, setProvider] = useState(initial);
  const [config, setConfig] = useState<VoiceConfig>(() => initial?.config ?? defaultConfig());
  const [rows, setRows] = useState(() => toRows(initial));
  const nextRow = useRef(rows.length);
  const [replace, setReplace] = useState(false);
  const [apiKey, setApiKey] = useState('');
  const [issue, setIssue] = useState('');
  const [status, setStatus] = useState('');
  const [operation, setOperation] = useState<'save' | 'discover'>();
  const busy = operation !== undefined;
  const [dirty, setDirty] = useState(false);
  const [models, setModels] = useState<VoiceModel[]>([]);
  const [targetBridge, setTargetBridge] = useState('');
  const nameRef = useRef<HTMLInputElement>(null);
  useEffect(() => { nameRef.current?.focus(); }, []);
  const modelList = useId();
  const voiceList = useId();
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

  function changed() { setDirty(true); setStatus(''); }

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (busy) return;
    const invalid = event.currentTarget.querySelector<HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement>(
      'input:invalid, select:invalid, textarea:invalid',
    );
    if (invalid) {
      const label = invalid.labels?.[0]?.querySelector('span')?.textContent;
      setStatus('');
      setIssue(label ? label + '. ' + invalid.validationMessage : invalid.validationMessage);
      const details = invalid.closest('details');
      if (details) details.open = true;
      invalid.reportValidity();
      return;
    }
    void save();
  }
  function edit(patch: Partial<VoiceConfig>) {
    if (patch.auth_style !== undefined || patch.auth_name !== undefined) {
      const next = { ...config, ...patch };
      setRows(prev => prev.map(row => requiresSecret(next, row.name) ? { ...row, secret: true } : row));
      if (next.auth_style === 'none') setApiKey('');
    }
    setConfig(prev => ({ ...prev, ...patch }));
    changed();
  }
  function updateRow(rowId: number, patch: Partial<HeaderRow>) {
    setRows(prev => prev.map(row => row.rowId === rowId ? { ...row, ...patch } : row));
    changed();
  }
  async function save() {
    setOperation('save');
    setIssue('');
    setStatus('');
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
    } finally { setOperation(undefined); }
  }
  async function discover() {
    if (!provider) return;
    setOperation('discover');
    setModels([]);
    setIssue('');
    setStatus('');
    try {
      const result = await voiceApi.test(provider.id, { op: 'health' });
      if (!result.ok) throw new Error(result.error || 'Connection check failed.');
      setModels(result.models ?? []);
      setStatus(result.models?.length ? 'Choose a model or enter your own.' : 'No choices were advertised. Enter a model or voice manually.');
    } catch (error) {
      setIssue('Couldn’t load model choices. ' + apiErrorText(error));
    } finally { setOperation(undefined); onProbe(); }
  }

  const elevenLabs = config.protocol === 'elevenlabs-stream-input';
  const voices = models.find(model => model.id === config.model)?.voices ?? [];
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
            onChange={e => { const kind = e.target.value as VoiceKind; edit({ kind, protocol: voiceProtocols[kind][0], ...(config.auth_style === 'token' ? { auth_style: 'none' } : {}) }); }}>
            <option value="stt">Speech to text (STT)</option><option value="tts">Text to speech (TTS)</option>
          </VoiceSelect></VoiceField>
          <VoiceField label="Protocol"><VoiceSelect value={config.protocol} data-debug-id="voice-provider-protocol"
            onChange={e => {
              const protocol = e.target.value as VoiceProtocol;
              setModels([]);
              if (protocol === 'elevenlabs-stream-input' || protocol === 'elevenlabs-speech-to-text') {
                setApiKey('');
                const emptyLocation = !provider && config.location.kind === 'app' && !config.location.app_id;
                edit({ protocol, auth_style: 'header', auth_name: 'xi-api-key',
                  ...(protocol === 'elevenlabs-speech-to-text' && !config.model ? { model: 'scribe_v2' } : {}),
                  ...(emptyLocation ? { location: { kind: 'url', url: 'https://api.elevenlabs.io', run_from_bridge_id: '', allow_plain_http: false } } : {}) });
              } else if (protocol === 'deepgram-live') {
                setApiKey('');
                const emptyLocation = !provider && config.location.kind === 'app' && !config.location.app_id;
                edit({ protocol, base_path: '/v1', sample_rate: 16000, auth_style: 'token', auth_name: '',
                  ...(emptyLocation ? { location: { kind: 'url', url: 'https://api.deepgram.com', run_from_bridge_id: '', allow_plain_http: false } } : {}) });
              } else edit({ protocol, ...(config.auth_style === 'token' ? { auth_style: 'none', auth_name: '' } : {}) });
            }}>
            {voiceProtocols[config.kind].map(protocol => <option key={protocol} value={protocol}>{protocolNames[protocol]}</option>)}
          </VoiceSelect></VoiceField>
        </div>
        <VoiceLocationEditor value={config.location} onChange={location => { setModels([]); edit({ location }); }} />
        {warnings.length > 0 && <ul className="rounded-[var(--radius-lg)] border border-warning-soft bg-warning-soft p-3 text-body-sm text-warning" data-debug-id="voice-provider-warnings">
          {warnings.map(({ label, description }) => <li key={label}>{description}</li>)}
        </ul>}
        <div className="space-y-3 border-t border-subtle pt-3">
          <Text as="h4" role="heading">Connection</Text>
          <div className={voiceGrid}>
            <VoiceField label="Base path"><Input width="full" value={config.base_path} onChange={base_path => { setModels([]); edit({ base_path }); }}
              placeholder="/v1" data-debug-id="voice-provider-base-path" /></VoiceField>
            <VoiceField label="Authentication"><VoiceSelect value={config.auth_style} data-debug-id="voice-provider-auth-style"
              onChange={e => edit({ auth_style: e.target.value as VoiceConfig['auth_style'] })}>
              <option value="none">None</option><option value="bearer">Bearer token</option>
              {config.protocol === 'deepgram-live' && <option value="token">Deepgram Token</option>}
              <option value="header">Custom header</option><option value="query">Query parameter</option>
            </VoiceSelect></VoiceField>
            {(config.auth_style === 'header' || config.auth_style === 'query') && <VoiceField label={config.auth_style === 'header' ? 'Authentication header name' : 'Query parameter name'}>
              <Input required width="full" value={config.auth_name} onChange={auth_name => edit({ auth_name })} data-debug-id="voice-provider-auth-name" />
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
            <legend className="mb-2 text-label text-primary">Custom headers</legend>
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
            <VoiceButton size="sm" disabled={!provider || hasChanges}
              onClick={() => void discover()} data-debug-id="voice-model-discover">Load choices</VoiceButton>
          </div>
          {!provider || hasChanges ? <Text role="body-sm" tone="muted">Save the connection to load provider choices, or enter values manually.</Text> : null}
          <div className={voiceGrid}>
            <VoiceField label="Model"><Input width="full" value={config.model} onChange={model => edit({ model })}
              list={models.length ? modelList : undefined} data-debug-id="voice-provider-model" /></VoiceField>
            <datalist id={modelList}>{models.map(item => <option key={item.id} value={item.id} />)}</datalist>
            {config.kind === 'tts' && <VoiceField label={elevenLabs ? 'Default voice ID (optional)' : 'Voice'}>
              <Input width="full" value={config.voice} onChange={voice => edit({ voice })}
                list={voices.length ? voiceList : undefined} data-debug-id="voice-provider-voice" />
            </VoiceField>}
            <datalist id={voiceList}>{voices.map(voice => <option key={voice} value={voice} />)}</datalist>
            <VoiceField label="Language (optional)"><Input width="full" value={config.language} placeholder="auto, en, hi"
              onChange={language => edit({ language })} data-debug-id="voice-provider-language" /></VoiceField>
            <VoiceField label="Speed"><Input type="number" width="full" required min={0.25} max={4} step="any" value={String(config.speed)}
              onChange={value => edit({ speed: Number(value) })} data-debug-id="voice-provider-speed" /></VoiceField>
          </div>
          {elevenLabs && <Text as="p" role="body-sm" tone="muted">
            You can save without a voice ID. Speech needs a default voice ID or a voice set in your voice profile.
          </Text>}
          <details className="group/voice space-y-3" data-debug-id="voice-provider-advanced">
            <VoiceDisclosure data-debug-id="voice-provider-advanced-summary">Advanced audio options</VoiceDisclosure>
            <VoiceField label="Sample rate (Hz)"><Input type="number" width="full" required min={8000} max={192000} value={String(config.sample_rate)}
              onChange={value => edit({ sample_rate: Number(value) })} data-debug-id="voice-provider-sample-rate" /></VoiceField>
            <VoiceField label="Extra request JSON"><Textarea width="full" rows={3} value={config.extra_json}
              onChange={extra_json => edit({ extra_json })} data-debug-id="voice-provider-extra-json" /></VoiceField>
          </details>
        </div>
        {issue && <VoiceIssue>{issue}</VoiceIssue>}
        {status && <p role="status" className="break-words text-body-sm text-muted">{status}</p>}
        <VoiceButton type="submit" variant="primary" loading={operation === 'save'} data-debug-id="voice-provider-save">
          {operation === 'save' ? 'Saving provider…' : 'Save provider'}
        </VoiceButton>
      </fieldset>
    </form>
  </Panel>;
}
