import { SPEAKER_RATE } from './speakerModelConfig';

export type SpeakerSamples = Int16Array | Float32Array;

const frameSize = 400;
const frameShift = 160;
const fftSize = 512;
export const SPEAKER_BINS = 80;
const epsilon = 2 ** -23;

const povey = Float64Array.from({ length: frameSize },
  (_, i) => (0.5 - 0.5 * Math.cos(2 * Math.PI * i / (frameSize - 1))) ** 0.85);
const reversed = Uint16Array.from({ length: fftSize }, (_, i) => {
  let j = 0;
  for (let step = fftSize; step > 1; step >>= 1, i >>= 1) j = (j << 1) | (i & 1);
  return j;
});
const cos = Float64Array.from({ length: fftSize / 2 }, (_, i) => Math.cos(2 * Math.PI * i / fftSize));
const sin = Float64Array.from({ length: fftSize / 2 }, (_, i) => -Math.sin(2 * Math.PI * i / fftSize));

const mel = (hz: number) => 1127 * Math.log1p(hz / 700);
const low = mel(20);
const step = (mel(7600) - low) / (SPEAKER_BINS + 1);
const bins = Array.from({ length: fftSize / 2 }, (_, i) => mel(i * SPEAKER_RATE / fftSize));
const filters = Array.from({ length: SPEAKER_BINS }, (_, i) => {
  const center = low + (i + 1) * step;
  const start = bins.findIndex(value => value > center - step);
  const end = bins.findIndex(value => value >= center + step);
  return { start, weights: bins.slice(start, end).map(value => Math.max(0, 1 - Math.abs(value - center) / step)) };
});

export function mono16k(samples: SpeakerSamples, rate: number): Float32Array {
  const scale = samples instanceof Int16Array ? 1 / 32768 : 1;
  const mono = Float32Array.from(samples, v => {
    if (!Number.isFinite(v)) throw new Error('Invalid speaker audio sample');
    return Math.max(-1, Math.min(1, v * scale));
  });
  if (rate === SPEAKER_RATE) return mono;

  // Windowed sinc with a low-pass cutoff below the destination Nyquist.
  // Use the same phase weights across the repeated positions at 24/48 kHz.
  const ratio = rate / SPEAKER_RATE;
  const cutoff = 0.95 * Math.min(1, 1 / ratio);
  const radius = Math.ceil(6 / cutoff);
  const phases = 256;
  const weights = Array.from({ length: phases }, (_, phase) => {
    return Float64Array.from({ length: 2 * radius + 1 }, (_, tap) => {
      const d = tap - radius - phase / phases;
      if (Math.abs(d) >= radius) return 0;
      const x = Math.PI * cutoff * d;
      return (x === 0 ? cutoff : cutoff * Math.sin(x) / x) * (0.5 + 0.5 * Math.cos(Math.PI * d / radius));
    });
  });
  return Float32Array.from({ length: Math.floor(samples.length / ratio) }, (_, i) => {
    const position = i * ratio;
    const start = Math.floor(position);
    const taps = weights[Math.floor((position - start) * phases)];
    let sum = 0;
    let total = 0;
    for (let tap = 0; tap < taps.length; tap++) {
      const j = start + tap - radius;
      if (j >= 0 && j < mono.length) {
        sum += mono[j] * taps[tap];
        total += taps[tap];
      }
    }
    return sum / total;
  });
}

export function activeSeconds(samples: Float32Array): number {
  const span = SPEAKER_RATE / 25;
  let active = 0;
  for (let i = 0; i + span <= samples.length; i += span) {
    let sum = 0;
    for (let j = i; j < i + span; j++) sum += samples[j] ** 2;
    if (sum >= span * 0.005 ** 2) active++;
  }
  return active / 25;
}

// The sherpa-onnx 3D-Speaker frontend uses Kaldi-style log-mel features with
// no dithering, reflected edges and utterance-wide mean subtraction per bin.
export function speakerFbank(samples: Float32Array): { frames: number; values: Float32Array } {
  const frames = Math.floor((samples.length + frameShift / 2) / frameShift);
  const values = new Float32Array(frames * SPEAKER_BINS);
  const means = new Float64Array(SPEAKER_BINS);
  const re = new Float64Array(fftSize);
  const im = new Float64Array(fftSize);
  const power = new Float64Array(fftSize / 2);
  const frame = new Float64Array(frameSize);

  for (let i = 0; i < frames; i++) {
    const start = i * frameShift + (frameShift - frameSize) / 2;
    let mean = 0;
    for (let j = 0; j < frameSize; j++) {
      const k = start + j;
      frame[j] = samples[k < 0 ? -k - 1 : k >= samples.length ? 2 * samples.length - k - 1 : k];
      mean += frame[j];
    }
    mean /= frameSize;
    re.fill(0);
    im.fill(0);
    for (let j = 0; j < frameSize; j++) {
      re[reversed[j]] = povey[j] * (frame[j] - mean - 0.97 * (frame[Math.max(0, j - 1)] - mean));
    }
    for (let width = 2; width <= fftSize; width *= 2) {
      const half = width / 2;
      const stride = fftSize / width;
      for (let offset = 0; offset < fftSize; offset += width) {
        for (let j = 0; j < half; j++) {
          const a = offset + j;
          const b = a + half;
          const c = cos[j * stride], s = sin[j * stride];
          const r = c * re[b] - s * im[b];
          const q = s * re[b] + c * im[b];
          re[b] = re[a] - r;
          im[b] = im[a] - q;
          re[a] += r;
          im[a] += q;
        }
      }
    }
    for (let j = 0; j < power.length; j++) power[j] = re[j] ** 2 + im[j] ** 2;
    for (let j = 0; j < filters.length; j++) {
      const { start, weights } = filters[j];
      let energy = 0;
      for (let k = 0; k < weights.length; k++) energy += weights[k] * power[start + k];
      const idx = i * SPEAKER_BINS + j;
      values[idx] = Math.log(Math.max(epsilon, energy));
      means[j] += values[idx];
    }
  }
  for (let j = 0; j < values.length; j++) values[j] -= means[j % SPEAKER_BINS] / frames;
  return { frames, values };
}
