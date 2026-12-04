import { SPEAKER_DIM } from './speakerModelConfig';
import type { SpeakerSamples } from './speakerFeatures';

export type SpeakerEmbedding = Float32Array;
export type SpeakerExtraction = { embedding: SpeakerEmbedding; ms: number };
export type SpeakerEnrollment = { model: string; dim: number; embedding: number[]; seconds: number };
export type SpeakerJob = { kind: 'warm' } | { kind: 'embed' | 'enroll'; samples: SpeakerSamples; rate: number };
export type SpeakerJobResult = Omit<SpeakerExtraction, 'ms'> | Pick<SpeakerEnrollment, 'embedding'> | undefined;
export type SpeakerJobReply = { id: number; result: SpeakerJobResult } | { id: number; error: string };

export function normalizeSpeakerEmbedding(values: ArrayLike<number>): SpeakerEmbedding {
  if (values.length !== SPEAKER_DIM) throw new Error('Invalid speaker embedding dimension');
  let sum = 0;
  for (let i = 0; i < values.length; i++) sum += values[i] ** 2;
  if (!Number.isFinite(sum) || sum <= 0) throw new Error('Invalid speaker embedding');
  const length = Math.sqrt(sum);
  return Float32Array.from(values, v => v / length);
}

export function speakerCosine(left: ArrayLike<number>, right: ArrayLike<number>): number {
  const a = normalizeSpeakerEmbedding(left);
  const b = normalizeSpeakerEmbedding(right);
  let sum = 0;
  for (let i = 0; i < SPEAKER_DIM; i++) sum += a[i] * b[i];
  return Math.max(-1, Math.min(1, sum));
}
