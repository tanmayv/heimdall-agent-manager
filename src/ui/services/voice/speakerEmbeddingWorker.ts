import * as ort from 'onnxruntime-web/wasm';
import { normalizeSpeakerEmbedding, type SpeakerJob, type SpeakerJobReply } from './speakerEmbeddingCore';
import { activeSeconds, mono16k, SPEAKER_BINS, speakerFbank } from './speakerFeatures';
import { SPEAKER_DIM, SPEAKER_MIN_SECONDS, SPEAKER_MODEL, SPEAKER_RATE, SPEAKER_WINDOW_SECONDS } from './speakerModelConfig';

let session: Promise<ort.InferenceSession> | undefined;
function loadModel(assets: string): Promise<ort.InferenceSession> {
  if (!session) {
    ort.env.wasm.numThreads = 1;
    ort.env.wasm.wasmPaths = assets;
    session = ort.InferenceSession.create(assets + SPEAKER_MODEL + '.onnx', { executionProviders: ['wasm'] })
      .catch(error => { session = undefined; throw error; });
  }
  return session;
}

async function embed(model: ort.InferenceSession, samples: Float32Array) {
  const { frames, values } = speakerFbank(samples);
  const x = new ort.Tensor('float32', values, [1, frames, SPEAKER_BINS]);
  let embedding: ort.Tensor | undefined;
  try {
    ({ embedding } = await model.run({ x }));
    if (!(embedding.data instanceof Float32Array)) throw new Error('Unexpected speaker model output');
    return normalizeSpeakerEmbedding(embedding.data);
  } finally {
    x.dispose();
    embedding?.dispose();
  }
}

async function execute(job: SpeakerJob & { assets: string }) {
  if (job.kind === 'warm') {
    await loadModel(job.assets);
    return;
  }
  const samples = mono16k(job.samples, job.rate);
  if (job.kind === 'embed') {
    if (activeSeconds(samples) < SPEAKER_MIN_SECONDS) throw new Error('Not enough clear speech to verify');
    return { embedding: await embed(await loadModel(job.assets), samples) };
  }
  const span = SPEAKER_WINDOW_SECONDS * SPEAKER_RATE;
  const windows: Float32Array[] = [];
  for (let start = 0; start < samples.length; start += span) {
    const window = samples.subarray(start, start + span);
    if (activeSeconds(window) >= 2) windows.push(window);
  }
  if (windows.length < 3) throw new Error('Not enough clear speech to enroll');
  const model = await loadModel(job.assets);
  const mean = new Float64Array(SPEAKER_DIM);
  for (const window of windows) {
    const vector = await embed(model, window);
    for (let i = 0; i < vector.length; i++) mean[i] += vector[i];
  }
  return { embedding: Array.from(normalizeSpeakerEmbedding(mean)) };
}

// Serialize inference because multiple callers can share one WASM session.
let queue = Promise.resolve();
self.onmessage = ({ data }: MessageEvent<SpeakerJob & { id: number; assets: string }>) => {
  queue = queue.then(async () => {
    let reply: SpeakerJobReply;
    try {
      reply = { id: data.id, result: await execute(data) };
    } catch (error) {
      reply = { id: data.id, error: error instanceof Error ? error.message : 'Speaker inference failed' };
    }
    self.postMessage(reply);
  });
};
