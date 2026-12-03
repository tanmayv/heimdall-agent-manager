import type { VoiceConfig, VoiceProfile, VoiceProvider, VoiceTestResult } from '../../src/ui/api/voice.ts';

export const voiceFixtureBridge = 'brg_speech_fixture';
export const voiceFixtureBoot = 'voice-fixture-boot';

const engine = {
  base_path: '/v1', auth_style: 'none', auth_name: '', headers: [], tls_verify: true, ca_pem: '',
  connect_timeout_ms: 5000, request_timeout_ms: 30000, model: '', voice: '', language: '',
  speed: 1, sample_rate: 24000, response_format: 'pcm', extra_json: '{}',
} satisfies Omit<VoiceConfig, 'name' | 'kind' | 'protocol' | 'location'>;

export const voiceFixtureProviders: VoiceProvider[] = [
  { id: 'vp_stt', secret_version: '', secret_bridge_id: '', connection_revision: 'vpc_stt', config: { ...engine, name: 'Speaches transcription',
    kind: 'stt', protocol: 'openai-transcriptions', model: 'whisper-large-v3-turbo',
    location: { kind: 'app', app_id: 'app_speech', env: 'prod', service: 'speech' } },
    last_test: { at: '2026-12-02T10:00:00Z', op: 'stt', ok: true, error: '' } },
  { id: 'vp_tts', secret_version: '', secret_bridge_id: '', connection_revision: 'vpc_tts', config: { ...engine, name: 'Speaches synthesis',
    kind: 'tts', protocol: 'openai-speech', model: 'kokoro', voice: 'af_heart',
    location: { kind: 'bridge', bridge_id: voiceFixtureBridge, host: '127.0.0.1', port: 8770, scheme: 'http' } },
    last_test: { at: '2026-12-02T10:00:00Z', op: 'tts', ok: true, error: '' } },
  { id: 'vp_custom', secret_version: '', secret_bridge_id: '', connection_revision: 'vpc_custom', config: { ...engine, name: 'Studio voice',
    kind: 'tts', protocol: 'openai-speech', location: { kind: 'url', url: 'https://speech.example.test',
      run_from_bridge_id: voiceFixtureBridge, allow_plain_http: false } } },
];

export const voiceFixtureProfile: VoiceProfile = {
  enabled: true, stt_provider_id: 'vp_stt', tts_provider_id: 'vp_tts',
  language: 'auto', voice_by_language: { hi: 'hf_alpha' },
  vad: { threshold: 0.5, min_speech_ms: 250, silence_ms: 600 },
  interrupt_policy: 'cancel', tool_cue: false, auto_hangup_min: 30,
};

function mockPreviewPcm() {
  // A quiet one-second tone gives the browser a real, finite preview without an engine.
  const samples = 24000;
  const pcm = new Uint8Array(samples * 2);
  const view = new DataView(pcm.buffer);
  for (let i = 0; i < samples; i++) {
    const envelope = Math.min(i, samples - 1 - i, 120) / 120;
    view.setInt16(i * 2, Math.sin(2 * Math.PI * 440 * i / samples) * 1200 * envelope, true);
  }
  return btoa(String.fromCharCode(...pcm));
}

export function voiceSettingsFixture({
  seed = [], initialProfile, sample, fallback,
}: {
  seed?: VoiceProvider[]; initialProfile?: VoiceProfile; sample?: Uint8Array<ArrayBuffer>; fallback?: typeof fetch;
} = {}) {
  const providers = new Map(seed.map(provider => [provider.id, structuredClone(provider)]));
  let profile = initialProfile;
  let next = 0;
  let revision = 0;
  let secretFailure = false;
  let secretReceipt: Promise<void> | undefined;
  let testFailure = false;
  let discoveryFailure = false;
  type WireRequest = { path: string; method: string; body: string };
  const requests: WireRequest[] = [];
  const listeners = new Set<() => void>();
  function whenRequest(method: string, path: string, count = 1): Promise<void> {
    return new Promise(resolve => {
      function check() {
        if (requests.filter(item => item.method === method && item.path === path).length >= count) {
          listeners.delete(check);
          resolve();
        }
      }
      listeners.add(check);
      check();
    });
  }
  const reply = (data: unknown, status = 200) => Response.json({ data }, { status });
  const error = (message: string, status = 404) => Response.json({ error: { message } }, { status });
  const fetchMock: typeof fetch = async (input, init) => {
    const href = input instanceof Request ? input.url : String(input);
    const path = new URL(href, 'https://fixture.test/').pathname;
    if (!path.startsWith('/api/v1/')) {
      if (sample && path.endsWith('/voice-test-sample.ogg')) return new Response(sample);
      if (fallback) return fallback(input, init);
      throw new Error('Unexpected fixture request ' + path);
    }
    const method = init?.method || 'GET';
    const body = typeof init?.body === 'string' ? init.body : '';
    requests.push({ path, method, body });
    listeners.forEach(listener => listener());
    const payload = body ? JSON.parse(body) : undefined;
    const route = path.slice('/api/v1'.length);
    if (route === '/voice/discovery/target') {
      const draft: VoiceConfig = JSON.parse(payload.config_json);
      return reply({ bridge_id: voiceFixtureBridge,
        ...(draft.location.kind === 'app' ? { run_id: 'apprun_fixture', generation: 3 } : {}) });
    }
    if (route === '/voice/discovery') {
      if (discoveryFailure) {
        discoveryFailure = false;
        return reply({ ok: false, error: 'voice_provider_http_error' });
      }
      const draft: VoiceConfig = JSON.parse(payload.config_json);
      return reply({ ok: true, models: draft.kind === 'tts'
        ? [{ id: 'fixture-kokoro', voices: ['af_heart', 'hf_alpha'] }]
        : [{ id: 'fixture-whisper' }] });
    }
    if (route === '/voice/providers') {
      if (method === 'GET') return reply({ providers: [...providers.values()] });
      const id = 'vp_added_' + ++next;
      const provider = { id, config: payload, secret_version: '', secret_bridge_id: '', connection_revision: 'vpc_' + ++revision };
      providers.set(id, provider);
      return reply(provider, 201);
    }
    if (route === '/voice/profile') {
      if (method === 'PUT') profile = payload;
      return profile ? reply(profile) : error('No voice profile');
    }
    if (route === '/bridges') return reply({ bridges: [{ bridge_id: voiceFixtureBridge, label: 'Riverwood', status: 'online' }] });
    if (route === '/bridges/' + voiceFixtureBridge + '/public-key') return reply({ unseal_boot_id: voiceFixtureBoot });
    if (route === '/apps') return reply({ apps: [
      { app_id: 'app_speech', name: 'Speaches', slug: 'speaches', envs: [{ name: 'prod' }, { name: 'dev' }] },
      { app_id: 'app_other', name: 'Other app', slug: 'other-app', envs: [{ name: 'prod' }] },
    ] });
    if (/^\/apps\/app_speech\/envs\/(prod|dev)\/package$/.test(route)) {
      return reply({ known: true, processes: [
        { name: route.includes('/dev/') ? 'speech-dev' : 'speech', port: 'http' },
        { name: 'other-http', port: 'http' }, { name: 'not-http', port: 'tcp' },
      ] });
    }
    if (route === '/experiments' || route === '/settings/experiments') return reply({ flags: [] });
    const match = /^\/voice\/providers\/([^/]+)(?:\/(target|secrets|test))?$/.exec(route);
    if (!match) return error('Unexpected fixture request ' + route);
    const [, id, action] = match;
    const existing = providers.get(id);
    if (!existing) return error('Unknown fixture provider');
    const pending = Boolean(existing.secret_version && existing.secret_bridge_id !== voiceFixtureBridge);
    if (action === 'target') return reply({ bridge_id: voiceFixtureBridge, reseal_required: pending, connection_revision: existing.connection_revision });
    if (action === 'secrets') {
      const receipt = secretReceipt;
      secretReceipt = undefined;
      if (receipt) await receipt;
      if (payload.connection_revision !== existing.connection_revision) return error('Voice connection changed', 409);
      if (secretFailure) { secretFailure = false; return error('Fixture bridge is locked', 409); }
      const updated = { ...existing, secret_version: payload.version, secret_bridge_id: payload.bridge_id };
      providers.set(id, updated);
      return reply(updated);
    }
    if (action === 'test') {
      if (pending) return error('Voice connection changed; re-enter voice credentials', 409);
      const result: VoiceTestResult = { ok: !testFailure, error: testFailure ? 'voice_provider_http_error' : '',
        text: '', language: '', audio_b64: '', audio_format: '', sample_rate: 0, metrics: { elapsed_ms: 27 } };
      testFailure = false;
      if (result.ok) switch (payload.op) {
        case 'health': result.models = [{ id: 'fixture-kokoro', voices: ['af_heart', 'hf_alpha'] }, { id: 'fixture-whisper' }]; break;
        case 'stt': result.text = 'Heimdall test transcript'; result.language = 'en'; break;
        case 'tts': result.audio_b64 = mockPreviewPcm(); result.audio_format = 'pcm'; result.sample_rate = 24000; break;
      }
      providers.set(id, { ...existing, last_test: { at: '2026-12-02T10:00:00Z', op: payload.op, ok: result.ok, error: result.error } });
      return reply(result);
    }
    if (method === 'PUT') {
      const changed = JSON.stringify(existing.config.location) !== JSON.stringify(payload.location);
      const updated = { ...existing, config: payload, ...(changed ? { secret_bridge_id: '', connection_revision: 'vpc_' + ++revision } : {}) };
      providers.set(id, updated);
      return reply(updated);
    }
    return reply(existing);
  };
  return { fetchMock, requests, whenRequest, failNextDiscovery: () => { discoveryFailure = true; }, pauseNextSecretUntil: (receipt: Promise<void>) => { secretReceipt = receipt; }, failNextSecret: () => { secretFailure = true; }, failNextTest: () => { testFailure = true; } };
}
