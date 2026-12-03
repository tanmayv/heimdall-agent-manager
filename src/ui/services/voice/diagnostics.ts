// Only log scalars selected by the voice client. Never pass wire objects,
// errors, URLs, settings, audio, or text to the console or the ring buffer.
type DiagnosticValues = Record<string, string | number | boolean | undefined>;
export type VoiceLog = (level: 'log' | 'warn', event: string, values?: DiagnosticValues) => void;

const LIMIT = 200;

export class VoiceDiagnostics {
  private readonly lines = new Array<string>(LIMIT);
  private count = 0;
  private next = 0;

  log: VoiceLog = (level, event, values = {}) => {
    const line = '[voice] ' + new Date().toISOString() + (level === 'warn' ? ' WARN ' : ' INFO ') + event + ' ' + JSON.stringify(values);
    this.lines[this.next] = line;
    this.next = (this.next + 1) % LIMIT;
    this.count = Math.min(this.count + 1, LIMIT);
    console[level](line);
  };

  text() {
    return Array.from({ length: this.count }, (_, i) =>
      this.lines[(this.next - this.count + i + LIMIT) % LIMIT]).join('\n');
  }
}

// Session/transport IDs are not useful here. Only report a short portion of
// the Hub-generated voice provider ID and of client-generated UUIDs.
export const shortProviderId = (value: string) =>
  /^vp_[a-f0-9]{8,16}$/.test(value) ? 'vp_…' + value.slice(-8) : undefined;
export const shortVoiceId = (value: unknown) =>
  typeof value === 'string' && /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(value)
    ? value.slice(0, 8) : undefined;

// Older relays can put free-form transport detail in error. Only copy the
// exact known classifications. The raw detail may contain sensitive data.
const bridgeCodes = new Set([
  'voice_audio_outside_utterance', 'voice_backpressure', 'voice_bad_open', 'voice_bad_request',
  'voice_bad_target', 'voice_bridge_capacity', 'voice_bridge_closed', 'voice_bridge_disconnected',
  'voice_bridge_unavailable', 'voice_cancelled', 'voice_credentials_missing', 'voice_credentials_unavailable',
  'voice_duplicate_auth_header', 'voice_duplicate_auth_parameter', 'voice_elevenlabs_audio_limit',
  'voice_elevenlabs_bad_audio', 'voice_elevenlabs_bad_frame', 'voice_elevenlabs_closed',
  'voice_elevenlabs_frame_limit', 'voice_elevenlabs_provider_error', 'voice_elevenlabs_send_failed',
  'voice_elevenlabs_timeout', 'voice_elevenlabs_wire_limit', 'voice_empty_audio', 'voice_encoding_failed',
  'voice_incomplete_pcm_sample', 'voice_invalid_audio', 'voice_invalid_extra_fields', 'voice_invalid_opus',
  'voice_missing_voice', 'voice_provider_http_error', 'voice_queue_full', 'voice_queue_timeout',
  'voice_realtime_bad_frame', 'voice_realtime_closed', 'voice_realtime_commit_failed',
  'voice_realtime_frame_limit', 'voice_realtime_provider_error', 'voice_realtime_send_failed',
  'voice_realtime_timeout', 'voice_realtime_write_failed', 'voice_stt_busy', 'voice_stt_connection_failed',
  'voice_stt_failed', 'voice_stt_invalid_response', 'voice_stt_timeout', 'voice_stt_worker_unavailable',
  'voice_transcript_limit', 'voice_tts_connection_failed', 'voice_tts_failed', 'voice_tts_queue_full',
  'voice_tts_text_limit', 'voice_tts_timeout', 'voice_tts_unavailable', 'voice_tts_worker_unavailable',
  'voice_unsupported_protocol', 'voice_utterance_limit', 'voice_wrong_provider_kind',
]);

export function bridgeVoiceError(value: unknown) {
  if (value === 'connect failed') return { code: 'connect_failed', detail: 'Provider transport connection failed' };
  if (value === 'timeout') return { code: 'timeout', detail: 'Provider operation timed out' };
  if (typeof value !== 'string' || !bridgeCodes.has(value)) {
    return { code: 'unclassified', detail: 'Raw bridge detail omitted' };
  }
  return { code: value, detail: value.slice('voice_'.length).replaceAll('_', ' ') };
}
