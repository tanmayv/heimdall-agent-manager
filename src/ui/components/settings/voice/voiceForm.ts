import { voiceProtocols, type VoiceConfig, type VoiceHeader, type VoiceLocation, type VoiceProvider } from '../../../api/voice';
import type { VoiceCredentials } from '../../../api/voiceCredentials';

export const defaultLocation = (kind: VoiceLocation['kind']): VoiceLocation => {
  switch (kind) {
    case 'app': return { kind, app_id: '', env: 'prod', service: '' };
    case 'bridge': return { kind, bridge_id: '', host: '127.0.0.1', port: 0, scheme: 'http' };
    case 'url': return { kind, url: '', run_from_bridge_id: '', allow_plain_http: false };
  }
};

export const defaultConfig = (): VoiceConfig => ({
  name: '', kind: 'stt', protocol: voiceProtocols.stt[0], location: defaultLocation('app'),
  base_path: '/v1', auth_style: 'none', auth_name: '', headers: [], tls_verify: true, ca_pem: '',
  connect_timeout_ms: 5000, request_timeout_ms: 30000, model: '', voice: '', language: '', speed: 1,
  sample_rate: 24000, response_format: 'pcm', extra_json: '{}',
});

export type HeaderRow = VoiceHeader & { rowId: number };
export const requiresSecret = (config: VoiceConfig, name: string) => {
  const key = name.trim().toLowerCase();
  return ['authorization', 'cookie', 'x-api-key', 'xi-api-key'].includes(key) ||
    (config.auth_style === 'header' && key !== '' && key === config.auth_name.trim().toLowerCase());
};

export function configWarnings(config: VoiceConfig) {
  const loc = config.location;
  const warnings: { label: string; description: string }[] = [];
  if (loc.kind === 'app') warnings.push({ label: 'Bridge-local HTTP', description: 'The app service uses HTTP on its execution bridge.' });
  else if (loc.kind === 'bridge' ? loc.scheme === 'http' : /^http:\/\//i.test(loc.url.trim())) {
    warnings.push({ label: 'Plain HTTP', description: 'Plain HTTP does not encrypt audio or credentials in transit to your provider.' });
  }
  if (!config.tls_verify) warnings.push({ label: 'TLS verification off', description: 'TLS verification is off. The provider’s identity will not be checked.' });
  return warnings;
}

export function prepareProvider(config: VoiceConfig, rows: HeaderRow[], apiKey: string,
                                replace: boolean, current?: VoiceProvider): { config: VoiceConfig; credentials?: VoiceCredentials } {
  const headers = rows.map(({ name, value, secret }) => ({
    name: name.trim(), value, secret: secret || requiresSecret(config, name),
  }));
  const oldNames = (current?.config.headers ?? []).filter(h => h.secret).map(h => h.name.toLowerCase()).sort();
  const newNames = headers.filter(h => h.secret).map(h => h.name.toLowerCase()).sort();
  const update = replace || (!current?.secret_version && (apiKey !== '' || newNames.length > 0));
  if (current?.secret_version && !update && JSON.stringify(oldNames) !== JSON.stringify(newNames)) {
    throw new Error('Replace the stored credentials to change the secret headers.');
  }
  if (update && headers.some(h => h.secret && !h.value)) {
    throw new Error('Enter every secret header value, or remove the headers you no longer use.');
  }
  let location = config.location;
  if (location.kind === 'url') {
    const url = location.url.trim();
    let parsed: URL;
    try { parsed = new URL(url); }
    catch { throw new Error('Enter a valid HTTP or HTTPS provider URL.'); }
    if (parsed.username || parsed.password || /[?#]/.test(url) || /^https?:\/\/[^/]*@/i.test(url)) {
      throw new Error('Remove credentials, queries and fragments from the provider URL. Use the sealed authentication fields for credentials.');
    }
    if (!/^https?:\/\//.test(url) || url.includes('\\')) throw new Error('Enter a valid HTTP or HTTPS provider URL.');
    location = { ...location, url };
  }
  return {
    config: {
      ...config, location, name: config.name.trim(),
      auth_name: ['header', 'query'].includes(config.auth_style) ? config.auth_name.trim() : '',
      headers: headers.map(h => ({ ...h, value: h.secret ? '' : h.value })),
    },
    credentials: update ? {
      api_key: apiKey, secret_headers: headers.filter(h => h.secret).map(({ name, value }) => ({ name, value })),
    } : undefined,
  };
}
