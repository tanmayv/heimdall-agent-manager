import type { CallCommand } from '../voice/callCommands.ts';
import type { UiSoundPreferences } from './preferences.ts';

// Unlike the bundled notifications, this is a pair of short, soft notes.
// Falling/rising intervals confirm mute/unmute. A low repeated note ends the call.
const NOTES: Record<CallCommand, readonly [number, number]> = {
  mute: [784, 494],
  unmute: [494, 784],
  hangup: [330, 330],
};
const NOTE_SECONDS = 0.064;
const SECOND_NOTE_START = 0.086;
const CUE_SECONDS = SECOND_NOTE_START + NOTE_SECONDS;
// Allow three 32 ms Silero frames for buffered capture, after the output tail.
const CAPTURE_TAIL_MS = 96;

export function createVoiceCommandCuePlayer(audioContext: () => AudioContext | undefined, now = () => performance.now()) {
  let playing: { source: AudioBufferSourceNode; outputTail: number } | undefined;
  let tailUntil = 0;

  function finish() {
    if (!playing) return;
    const { source, outputTail } = playing;
    playing = undefined;
    tailUntil = now() + outputTail;
    source.onended = null;
    source.disconnect();
  }

  function stop() {
    if (!playing) return;
    const { source } = playing;
    try { source.stop(); } catch { /* already ended */ }
    finish();
  }

  return {
    stop,
    play(command: CallCommand, prefs: UiSoundPreferences) {
      const audio = audioContext();
      if (!prefs.enabled || !prefs.voiceCommandEnabled || audio?.state !== 'running') return;
      try {
        const buffer = audio.createBuffer(1, Math.ceil(audio.sampleRate * CUE_SECONDS), audio.sampleRate);
        const samples = buffer.getChannelData(0);
        NOTES[command].forEach((frequency, index) => {
          const start = Math.round(index * SECOND_NOTE_START * audio.sampleRate);
          const length = Math.floor(NOTE_SECONDS * audio.sampleRate);
          for (let i = 0; i < length; i++) {
            // Ease both edges to avoid clicks and keep the output quiet.
            const envelope = Math.sin(Math.PI * i / length) ** 2;
            samples[start + i] = 0.13 * envelope * Math.sin(2 * Math.PI * frequency * i / audio.sampleRate);
          }
        });
        stop();
        const source = audio.createBufferSource();
        source.buffer = buffer;
        source.connect(audio.destination);
        const outputTail = CAPTURE_TAIL_MS + 1000 * ((audio.baseLatency || 0) + (audio.outputLatency || 0));
        playing = { source, outputTail };
        source.onended = () => { if (playing?.source === source) finish(); };
        try { source.start(); }
        catch {
          playing = undefined;
          source.onended = null;
          source.disconnect();
        }
      } catch { /* Feedback must never affect call controls. */ }
    },
    capturingCue: () => (playing !== undefined && audioContext()?.state === 'running') || now() < tailUntil,
  };
}
