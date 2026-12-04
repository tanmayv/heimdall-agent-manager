import {
  SPEAKER_DIM, SPEAKER_ENROLL_MAX_SECONDS, SPEAKER_ENROLL_MIN_SECONDS,
  SPEAKER_MIN_SECONDS, SPEAKER_MODEL, SPEAKER_WINDOW_SECONDS,
} from './speakerModelConfig';
import type { SpeakerSamples } from './speakerFeatures';

import type { SpeakerEnrollment, SpeakerExtraction, SpeakerJob, SpeakerJobReply, SpeakerJobResult } from './speakerEmbeddingCore';
export { speakerCosine } from './speakerEmbeddingCore';
export type { SpeakerEmbedding, SpeakerEnrollment, SpeakerExtraction } from './speakerEmbeddingCore';

let worker: Worker | undefined;
let nextId = 0;
const pending = new Map<number, {
  timer: ReturnType<typeof setTimeout>;
  resolve: (result: SpeakerJobResult) => void;
  reject: (error: Error) => void;
}>();

function reset(instance: Worker, error: Error) {
  if (worker !== instance) return;
  instance.terminate();
  worker = undefined;
  for (const job of pending.values()) {
    clearTimeout(job.timer);
    job.reject(error);
  }
  pending.clear();
}

async function request(job: SpeakerJob): Promise<SpeakerJobResult> {
  if (pending.size >= 4) throw new Error('Speaker model busy');
  const assets = new URL(import.meta.env.BASE_URL + 'voice-assets/', document.baseURI).href;
  if (!worker) {
    const instance = new Worker(new URL('./speakerEmbeddingWorker.ts', import.meta.url), { type: 'module' });
    worker = instance;
    const fail = () => reset(instance, new Error('Speaker worker unavailable'));
    instance.onerror = fail;
    instance.onmessageerror = fail;
    instance.onmessage = ({ data }: MessageEvent<SpeakerJobReply>) => {
      if (worker !== instance) return;
      const entry = pending.get(data.id);
      if (!entry) return;
      pending.delete(data.id);
      clearTimeout(entry.timer);
      if ('error' in data) entry.reject(new Error(data.error));
      else entry.resolve(data.result);
    };
  }
  const instance = worker;
  const id = ++nextId;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reset(instance, new Error('Speaker model timed out')), 20_000);
    pending.set(id, { timer, resolve, reject });
    try {
      // Clone, rather than detach, caller-owned capture buffers.
      instance.postMessage({ ...job, assets, id });
    } catch (error) {
      clearTimeout(timer);
      pending.delete(id);
      reject(error);
    }
  });
}

function checkAudio(samples: SpeakerSamples, rate: number, minSeconds: number, maxSeconds: number) {
  if (!Number.isInteger(rate) || rate < 8000 || rate > 96000) throw new Error('Unsupported speaker audio rate');
  const seconds = samples.length / rate;
  if (seconds < minSeconds || seconds > maxSeconds) throw new Error('Unexpected speaker recording duration');
}

export async function warmSpeakerModel(): Promise<void> {
  await request({ kind: 'warm' });
}

/** Embed 1.2–4 seconds of mono speech. ms measures the full warm worker round trip. */
export async function embedSpeaker(samples: SpeakerSamples, rate: number): Promise<SpeakerExtraction> {
  checkAudio(samples, rate, SPEAKER_MIN_SECONDS, SPEAKER_WINDOW_SECONDS);
  const start = performance.now();
  const result = await request({ kind: 'embed', samples, rate });
  if (!(result?.embedding instanceof Float32Array)) throw new Error('Missing speaker embedding');
  return { embedding: result.embedding, ms: performance.now() - start };
}

export async function enrollSpeaker(samples: SpeakerSamples, rate: number): Promise<SpeakerEnrollment> {
  checkAudio(samples, rate, SPEAKER_ENROLL_MIN_SECONDS, SPEAKER_ENROLL_MAX_SECONDS);
  const result = await request({ kind: 'enroll', samples, rate });
  if (!Array.isArray(result?.embedding)) throw new Error('Missing speaker enrollment');
  return { embedding: result.embedding, model: SPEAKER_MODEL, dim: SPEAKER_DIM, seconds: samples.length / rate };
}
