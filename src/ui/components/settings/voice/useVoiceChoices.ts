import { useEffect, useMemo, useState } from 'react';
import { apiErrorText } from '../../../api/cookieFetch';
import { voiceApi, type VoiceConfig, type VoiceLocation, type VoiceModel, type VoiceProvider } from '../../../api/voice';
import { defaultConfig, prepareProvider, type HeaderRow } from './voiceForm';

function locationReady(location: VoiceLocation) {
  switch (location.kind) {
    case 'app': return Boolean(location.app_id && location.service);
    case 'bridge': return Boolean(location.bridge_id && Number.isInteger(location.port) && location.port >= 1 && location.port <= 65535);
    case 'url': return Boolean(location.run_from_bridge_id && /^https?:\/\/[^/]/.test(location.url.trim()));
  }
}

const failureText: Record<string, string> = {
  voice_credentials_missing: 'Enter the required credential values.',
  voice_credentials_unavailable: 'The bridge could not open the stored credentials.',
  voice_locked: 'Unlock the execution bridge and refresh choices.',
  voice_stale_boot: 'The bridge restarted. Refresh choices.',
  voice_wrong_target: 'The execution target changed. Refresh choices.',
  voice_draft_config_mismatch: 'The connection changed. Refresh choices.',
  voice_provider_http_error: 'The provider rejected the discovery request. Check the connection and authentication.',
  voice_invalid_model_listing: 'The provider did not return a valid model list.',
};

export function useVoiceChoices(config: VoiceConfig, rows: HeaderRow[], apiKey: string, replace: boolean, provider: VoiceProvider | null) {
  const { kind, protocol, location, base_path, auth_style, auth_name, tls_verify, ca_pem, connect_timeout_ms, request_timeout_ms } = config;
  const draft = useMemo(() => {
    if (!locationReady(location)) return { ready: false } as const;
    if ((auth_style === 'query' || auth_style === 'header') && !auth_name.trim()) return { ready: false } as const;
    if (rows.some(row => !row.name.trim())) return { ready: false } as const;
    try {
      const prepared = prepareProvider({
        ...defaultConfig(), kind, protocol, location, base_path, auth_style, auth_name,
        tls_verify, ca_pem, connect_timeout_ms, request_timeout_ms,
      }, rows, apiKey, replace, provider ?? undefined);
      return { ready: true, ...prepared, json: JSON.stringify(prepared.config) } as const;
    } catch (error) {
      return { ready: false, issue: apiErrorText(error) } as const;
    }
  }, [kind, protocol, location, base_path, auth_style, auth_name, tls_verify, ca_pem,
    connect_timeout_ms, request_timeout_ms, rows, apiKey, replace, provider]);
  const [revision, setRevision] = useState(0);
  // Tag responses without storing a copy of the draft credentials in result state.
  const requestKey = useMemo(() => ({}), [draft, revision]);
  const [result, setResult] = useState<{
    key: object; models?: VoiceModel[]; voices?: string[]; issue?: string;
  }>();
  const providerId = provider?.id;
  useEffect(() => {
    if (!draft.ready) return;
    const controller = new AbortController();
    const timer = setTimeout(async () => {
      try {
        const next = await voiceApi.discover(draft.json, providerId, draft.credentials, controller.signal);
        if (!next.ok) throw new Error(failureText[next.error] ?? 'Check the connection and try refreshing.');
        if (!controller.signal.aborted) setResult({ key: requestKey, models: next.models, voices: next.voices });
      } catch (error) {
        if (!controller.signal.aborted) setResult({ key: requestKey, issue: 'Couldn’t load choices. ' + apiErrorText(error) });
      }
    }, 350);
    return () => { clearTimeout(timer); controller.abort(); };
  }, [draft, requestKey, providerId]);
  const current = result?.key === requestKey ? result : undefined;
  return {
    ready: draft.ready,
    refresh: () => setRevision(value => value + 1),
    models: current?.models ?? [],
    voices: current?.voices ?? [],
    issue: current?.issue ?? (!draft.ready && 'issue' in draft ? draft.issue : undefined),
    status: !draft.ready ? 'Complete the connection to load choices, or enter values manually.' :
      !current ? 'Loading choices…' :
      current.models?.length || current.voices?.length ? 'Choose an advertised value or enter your own.' :
      'No choices were advertised. Enter values manually.',
  };
}
