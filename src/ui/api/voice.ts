import { SPEAKER_THRESHOLD } from '../services/voice/speakerModelConfig';
import { DEFAULT_BARGE_IN_MS } from '../services/voice/vadSettings';
import { ApiError, cookieJsonFetch, cookieMutation } from './cookieFetch';
import type { AppEnvName } from './endpoints/apps';
import { discoverVoiceChoices, saveVoiceCredentials } from './voiceCredentials';

export type VoiceKind = 'stt' | 'tts';
export const voiceProtocols = {
  stt: ['openai-transcriptions', 'openai-realtime-transcription', 'deepgram-live', 'elevenlabs-speech-to-text', 'elevenlabs-realtime-stt'],
  tts: ['openai-speech', 'elevenlabs-stream-input'],
} as const;
export type VoiceProtocol = typeof voiceProtocols[VoiceKind][number];

export type VoiceLocation =
  | { kind: 'app'; app_id: string; env: AppEnvName; service: string }
  | { kind: 'bridge'; bridge_id: string; port: number; host: string; scheme: 'http' | 'https' }
  | { kind: 'url'; url: string; run_from_bridge_id: string; allow_plain_http: boolean };

export type VoiceHeader = { name: string; value: string; secret: boolean };
export interface VoiceConfig {
  name: string;
  kind: VoiceKind;
  protocol: VoiceProtocol;
  location: VoiceLocation;
  base_path: string;
  auth_style: 'none' | 'bearer' | 'header' | 'query' | 'token';
  auth_name: string;
  headers: VoiceHeader[];
  tls_verify: boolean;
  ca_pem: string;
  connect_timeout_ms: number;
  request_timeout_ms: number;
  model: string;
  voice: string;
  language: string;
  speed: number;
  sample_rate: number;
  response_format: string;
  extra_json: string;
}

export type VoiceLastTest = { at: string; op: string; ok: boolean; error: string };
export type VoiceProvider = {
  id: string;
  config: VoiceConfig;
  secret_version: string;
  secret_bridge_id: string;
  connection_revision: string;
  last_test?: VoiceLastTest;
};

export type VoiceSpeakerLock = {
  enabled: boolean;
  threshold: number;
  model?: string;
  dim?: number;
  embedding?: number[] | null;
  seconds?: number;
  enrolled_at?: string;
};

export type VoiceProfile = {
  enabled: boolean;
  stt_provider_id: string;
  tts_provider_id: string;
  language: string;
  voice_by_language: Record<string, string>;
  vad: { threshold: number; min_speech_ms: number; silence_ms: number; barge_in_ms?: number };
  interrupt_policy: 'cancel' | 'queue';
  tool_cue: boolean;
  auto_hangup_min: number;
  speaker_lock?: VoiceSpeakerLock;
};

export type VoiceModel = { id: string; voices?: string[] };
type VoiceTestInput = { op: 'health' } | { op: 'stt'; audio_b64: string } | { op: 'tts'; text: string };
export type VoiceTestResult = {
  ok: boolean; error: string; text: string; language: string;
  audio_b64: string; audio_format: string; sample_rate: number;
  metrics: Record<string, number> | null;
  models?: VoiceModel[];
};

export const defaultVoiceProfile = (): VoiceProfile => ({
  enabled: false, stt_provider_id: '', tts_provider_id: '', language: 'auto', voice_by_language: {},
  vad: { threshold: 0.5, min_speech_ms: 250, silence_ms: 600, barge_in_ms: DEFAULT_BARGE_IN_MS },
  interrupt_policy: 'cancel', tool_cue: false, auto_hangup_min: 30,
  speaker_lock: { enabled: false, threshold: SPEAKER_THRESHOLD },
});

const providersPath = '/voice/providers';
const providerPath = (id: string) => providersPath + '/' + encodeURIComponent(id);
export const voiceApi = {
  discover: discoverVoiceChoices,
  list: async (signal?: AbortSignal): Promise<VoiceProvider[]> =>
    (await cookieJsonFetch(providersPath, { signal }))?.providers ?? [],
  save: (id: string | undefined, config: VoiceConfig): Promise<VoiceProvider> =>
    cookieMutation(id ? providerPath(id) : providersPath, id ? 'PUT' : 'POST', {
      ...config,
      headers: config.headers.map(({ name, secret, value }) => ({ name, secret, value: secret ? '' : value })),
    }),
  target: (id: string, signal?: AbortSignal): Promise<{ bridge_id: string; reseal_required: boolean }> =>
    cookieJsonFetch(providerPath(id) + '/target', { signal }),
  credentials: saveVoiceCredentials as (id: string, revision: string, credentials: Parameters<typeof saveVoiceCredentials>[2]) => Promise<VoiceProvider>,
  remove: (id: string) => cookieMutation(providerPath(id), 'DELETE'),
  async profile(signal?: AbortSignal): Promise<VoiceProfile> {
    try {
      const data = await cookieJsonFetch('/voice/profile', { signal });
      return {
        ...data,
        voice_by_language: data.voice_by_language ?? {},
        speaker_lock: data.speaker_lock ?? defaultVoiceProfile().speaker_lock,
      };
    } catch (error) {
      if (error instanceof ApiError && error.status === 404) return defaultVoiceProfile();
      throw error;
    }
  },
  async saveProfile(profile: VoiceProfile): Promise<VoiceProfile> {
    const data = await cookieMutation('/voice/profile', 'PUT', profile);
    return { ...data, voice_by_language: data.voice_by_language ?? {} };
  },
  test: (id: string, input: VoiceTestInput): Promise<VoiceTestResult> =>
    cookieMutation(providerPath(id) + '/test', 'POST', input),
  playback: (providerId: string, text: string, offset: number, signal: AbortSignal):
    Promise<{ audio_b64: string; next_offset: number }> =>
      cookieJsonFetch('/voice/playback', {
        method: 'POST', cache: 'no-store', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ provider_id: providerId, text, offset }), signal,
      }),
};
