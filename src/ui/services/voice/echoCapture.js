// A second, conservative cancellation stage after browser AEC. Use the
// actual post-gain render signal (including ducking), not TTS text or the
// fact that something is queued. The reference stays on the local audio graph.
const MAX_DELAY_SECONDS = 0.32;
const BLOCK_SECONDS = 0.02;
const MIN_REFERENCE_POWER = 1e-8;
const MIN_CORRELATION_SQUARED = 0.81;

export class PlaybackEchoCanceller {
  constructor(rate) {
    this.factor = Math.max(1, Math.round(rate / 8000));
    this.delay = Math.round(rate * MAX_DELAY_SECONDS / this.factor);
    this.block = Math.round(rate * BLOCK_SECONDS / this.factor);
    const length = this.delay + this.block + 4;
    this.reference = new Float32Array(length * this.factor);
    this.downsampled = new Float32Array(length);
    this.mic = new Float32Array(this.block * this.factor);
    this.coarseMic = new Float32Array(this.block);
    this.output = new Float32Array(this.mic.length);
    this.cursor = 0;
    this.index = 0;
    this.micSum = 0;
    this.renderSum = 0;
    this.activeRender = 0;
  }

  process(mic, render, output) {
    for (let i = 0; i < output.length; i++) {
      const input = mic?.[i] ?? 0;
      const reference = render?.[i] ?? 0;
      output[i] = this.output[this.index];
      this.mic[this.index++] = input;
      this.reference[this.cursor % this.reference.length] = reference;
      this.cursor++;
      this.micSum += input;
      this.renderSum += reference;
      if (this.index % this.factor === 0) {
        const position = this.cursor / this.factor - 1;
        const bucket = position % this.downsampled.length;
        this.coarseMic[this.index / this.factor - 1] = this.micSum / this.factor;
        const value = this.renderSum / this.factor;
        if (Math.abs(value) >= 0.0001) this.activeRender = position + this.delay + this.block;
        this.downsampled[bucket] = value;
        this.micSum = this.renderSum = 0;
      }
      if (this.index === this.mic.length) {
        this.finishBlock();
        this.index = 0;
      }
    }
  }

  finishBlock() {
    this.output.set(this.mic);
    const position = this.cursor / this.factor;
    if (position > this.activeRender) return;

    // Coarse lag search on 8 kHz block averages, using every fourth point.
    // Split lookup into a power/correlation scan without allocating on the
    // real-time thread. Full-rate validation below guards against false matches.
    const { downsampled, coarseMic, block, factor } = this;
    const begin = position - block;
    const maxLag = Math.min(position - 1, this.delay);
    let bestLag = 0, bestScore = 0, inputPower = 0;
    for (let j = 0; j < block; j += 4) inputPower += coarseMic[j] ** 2;
    if (inputPower < MIN_REFERENCE_POWER) return;
    for (let lag = 0; lag <= maxLag; lag++) {
      let dot = 0, power = 0;
      let index = (begin - lag + downsampled.length) % downsampled.length;
      for (let j = 0; j < block; j += 4) {
        const value = downsampled[index];
        dot += value * coarseMic[j];
        power += value * value;
        index += 4;
        if (index >= downsampled.length) index -= downsampled.length;
      }
      if (power < MIN_REFERENCE_POWER) continue;
      const score = dot * dot / power;
      if (score > bestScore) { bestScore = score; bestLag = lag; }
    }
    if (bestScore < 0.55 * inputPower) return;

    const { reference, mic, output } = this;
    const start = this.cursor - mic.length;
    const lower = Math.max(0, (bestLag - 1) * factor);
    const upper = Math.min(this.cursor - 1, (bestLag + 1) * factor);
    bestScore = 0;
    inputPower = 0;
    for (const value of mic) inputPower += value * value;
    let gain = 0;
    for (let lag = lower; lag <= upper; lag++) {
      let dot = 0, power = 0;
      let index = (start - lag + reference.length) % reference.length;
      for (let j = 0; j < mic.length; j++) {
        const value = reference[index];
        dot += value * mic[j];
        power += value * value;
        if (++index === reference.length) index = 0;
      }
      if (power < MIN_REFERENCE_POWER * mic.length) continue;
      const scale = dot / power;
      if (Math.abs(scale) > 2) continue;
      const score = dot * scale;
      if (score > bestScore) { bestScore = score; bestLag = lag; gain = scale; }
    }
    if (bestScore < MIN_CORRELATION_SQUARED * inputPower || !gain) return;

    // Remove only the matching component. In double-talk, preserve the
    // residual even if it is quiet. If uncertain, pass the entire mic block.
    let index = (start - bestLag + reference.length) % reference.length;
    for (let j = 0; j < output.length; j++) {
      output[j] -= gain * reference[index];
      if (++index === reference.length) index = 0;
    }
  }
}

if (typeof registerProcessor === 'function') {
  class PlaybackEchoProcessor extends AudioWorkletProcessor {
    canceller = new PlaybackEchoCanceller(sampleRate);
    process(inputs, outputs) {
      this.canceller.process(inputs[0]?.[0], inputs[1]?.[0], outputs[0][0]);
      return true;
    }
  }
  registerProcessor('heimdall-playback-echo', PlaybackEchoProcessor);
}
