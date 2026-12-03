// ElevenLabs diagnostics have been sanitized and bounded at the speech edge.
export function elevenLabsErrorText(reason: unknown): string | undefined {
  if (typeof reason !== 'string') return;
  const code = 'voice_elevenlabs_provider_error';
  const prefix = code + ': ';
  if (reason === code) return 'ElevenLabs could not generate speech.';
  if (reason.startsWith(prefix)) return 'ElevenLabs could not generate speech. ' + reason.slice(prefix.length);
}
