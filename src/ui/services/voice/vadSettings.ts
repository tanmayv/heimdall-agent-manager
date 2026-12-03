export const VAD_SAMPLE_RATE = 16_000;
export const DEFAULT_BARGE_IN_MS = 1500;
export const MAX_BARGE_IN_MS = 10_000;

export interface VadSettings {
  threshold?: number;
  min_speech_ms?: number;
  silence_ms?: number;
  barge_in_ms?: number;
}
