import { useCallback, useEffect, useRef, useState, type RefObject } from 'react';
import { useDispatch } from 'react-redux';
import { Badge, Panel, Spinner, StatusPill, Text } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import { invalidateVoiceCallProfile } from '../../api/endpoints/voiceCall';
import { voiceApi, type VoiceProfile, type VoiceProvider } from '../../api/voice';
import { VoiceButton, VoiceIssue } from './voice/VoiceFields';
import { VoiceDebugSetting } from './voice/VoiceDebugSetting';
import { VoiceProfileEditor } from './voice/VoiceProfileEditor';
import { VoiceProviderEditor } from './voice/VoiceProviderEditor';
import { VoiceTestPanel } from './voice/VoiceTestPanel';
import { configWarnings } from './voice/voiceForm';

const operations: Record<string, string> = { health: 'Connection check', stt: 'STT test', tts: 'TTS test' };

function ProviderLocation({ location }: { location: VoiceProvider['config']['location'] }) {
  const label = location.kind === 'app'
    ? (location.env === 'prod' ? 'Production' : 'Development') + ' Ninjy app'
    : location.kind === 'bridge' ? 'Bridge address' : 'Custom URL';
  const address = location.kind === 'app' ? location.service
    : location.kind === 'bridge' ? location.host + ':' + location.port : location.url;
  return <Text as="p" role="body-sm" tone="muted">
    {label}{address && <> <Text as="code" role="code-sm" tone="muted" className="[overflow-wrap:anywhere]">{address}</Text></>}
  </Text>;
}

export function VoiceSettings({ dismissEditorRef }: { dismissEditorRef?: RefObject<(() => boolean) | null> }) {
  const dispatch = useDispatch();
  const [providers, setProviders] = useState<VoiceProvider[]>([]);
  const [profile, setProfile] = useState<VoiceProfile>();
  const [loadIssue, setLoadIssue] = useState('');
  const [testStatusIssue, setTestStatusIssue] = useState('');
  const [saveStatus, setSaveStatus] = useState('');
  const saveStatusRef = useRef<HTMLElement>(null);
  const [edit, setEdit] = useState<VoiceProvider | null | undefined>(undefined);
  const [reload, setReload] = useState(0);
  const refresh = useRef<AbortController | undefined>(undefined);
  const mutationVersion = useRef(0);

  useEffect(() => {
    const abort = new AbortController();
    setLoadIssue('');
    void Promise.all([voiceApi.list(abort.signal), voiceApi.profile(abort.signal)]).then(([items, saved]) => {
      if (abort.signal.aborted) return;
      setProviders(items);
      setProfile(saved);
    }, error => { if (!abort.signal.aborted) setLoadIssue(apiErrorText(error)); });
    return () => { abort.abort(); refresh.current?.abort(); };
  }, [reload]);

  useEffect(() => {
    if (saveStatus) saveStatusRef.current?.focus();
  }, [saveStatus]);

  const closeEditor = useCallback(() => setEdit(undefined), []);
  const onPersisted = useCallback((provider: VoiceProvider, complete: boolean) => {
    mutationVersion.current++;
    setProviders(previous => previous.some(item => item.id === provider.id)
      ? previous.map(item => item.id === provider.id ? provider : item) : [...previous, provider]);
    if (complete) {
      setSaveStatus('Provider saved.');
      setEdit(undefined);
    }
  }, []);

  function openEditor(provider: VoiceProvider | null) {
    setSaveStatus('');
    setEdit(provider);
  }

  const refreshTests = useCallback(() => {
    refresh.current?.abort();
    const abort = new AbortController();
    refresh.current = abort;
    const version = mutationVersion.current;
    setTestStatusIssue('');
    void voiceApi.list(abort.signal).then(items => {
      if (abort.signal.aborted || version !== mutationVersion.current) return;
      setProviders(items);
    }, () => { if (!abort.signal.aborted) setTestStatusIssue('Couldn’t refresh the last-test badges.'); });
  }, []);

  if (loadIssue) return <div className="space-y-3">
    <VoiceIssue>{loadIssue}</VoiceIssue>
    <VoiceButton onClick={() => setReload(value => value + 1)} data-debug-id="voice-settings-retry">Retry</VoiceButton>
  </div>;

  if (!profile) return <div role="status" className="flex items-center gap-2 text-body-sm text-muted">
    <Spinner size="sm" /> Loading voice settings…
  </div>;

  return <div className="w-full min-w-0 space-y-6" data-debug-id="voice-settings">
    <Panel className="min-w-0 space-y-3" data-debug-id="voice-providers">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <Text as="h3" role="heading">Providers</Text>
          <Text role="body-sm" tone="muted">Connect a speech-to-text or text-to-speech engine.</Text>
        </div>
        <VoiceButton size="sm" variant="primary" disabled={edit !== undefined} data-debug-id="voice-provider-add" onClick={() => openEditor(null)}>Add provider</VoiceButton>
      </div>
      <Text as="p" role="body-sm" tone="success" ref={saveStatusRef} tabIndex={-1} aria-live="polite"
        data-debug-id="voice-provider-save-status"
        className={saveStatus ? undefined : 'sr-only'}>{saveStatus}</Text>
      {testStatusIssue && <Text role="body-sm" tone="muted">{testStatusIssue}</Text>}
      {providers.length === 0 ? <Text role="body-sm" tone="muted">No voice providers configured yet.</Text> :
        <ul className="divide-y divide-subtle rounded-[var(--radius-lg)] border border-subtle">
          {providers.map(provider => {
            const test = provider.last_test;
            const warnings = configWarnings(provider.config);
            return <li key={provider.id} className="flex flex-wrap items-start justify-between gap-2 p-3" data-debug-id={'voice-provider-row-' + provider.id}>
              <div className="min-w-0 flex-1 basis-40 space-y-2 break-words">
                <Text as="p" role="title">{provider.config.name} ({provider.config.kind.toUpperCase()})</Text>
                <ProviderLocation location={provider.config.location} />
                <div className="flex flex-wrap gap-2">
                  <StatusPill tone={test ? test.ok ? 'success' : 'danger' : 'neutral'}
                    title={test ? (operations[test.op] || test.op) + ' on ' + new Date(test.at).toLocaleString() : undefined}>
                    {test ? test.ok ? 'Last test passed' : 'Last test failed' : 'Not tested'}
                  </StatusPill>
                  {provider.secret_version && !provider.secret_bridge_id && <Badge tone="warning">Credentials need replacement</Badge>}
                  {warnings.map(({ label, description }) => <Badge key={label} title={description} tone="warning">{label}</Badge>)}
                </div>
              </div>
              <VoiceButton size="sm" disabled={edit !== undefined} aria-label={'Edit ' + provider.config.name}
                data-debug-id={'voice-provider-edit-' + provider.id} onClick={() => openEditor(provider)}>Edit</VoiceButton>
            </li>;
          })}
        </ul>}
    </Panel>
    {edit !== undefined && <VoiceProviderEditor key={edit?.id || 'new'} initial={edit} onPersisted={onPersisted}
      onClose={closeEditor} dismissEditorRef={dismissEditorRef} />}
    <VoiceProfileEditor initial={profile} providers={providers} onSave={saved => {
      setProfile(saved);
      dispatch(invalidateVoiceCallProfile());
    }} />
    <VoiceDebugSetting />
    <VoiceTestPanel providers={providers} profile={profile} onProbe={refreshTests} />
  </div>;
}
