// A second, conservative cancellation stage after browser AEC. Use the
// actual post-gain render signal (including ducking), not TTS text or the
// fact that something is queued. The reference stays on the local audio graph.
const MAX_DELAY_SECONDS = 0.32;
const BLOCK_SECONDS = 0.02;
const MIN_REFERENCE_POWER = 1e-8;
const MIN_CORRELATION_SQUARED = 0.81;
const MIN_PRIMARY_CANDIDATE_SQUARED = 0.42;
const MIN_REFLECTION_CORRELATION_SQUARED = 0.65;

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
    this.reflectionWindow = Math.round(rate * 0.04 / this.factor);
    this.minSeparation = Math.ceil(rate * 0.001 / this.factor);
    this.matchLag = 0;
    this.matchGain = 0;
    this.matchStrength = 0;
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
      this.renderSum += reference;
      if (this.index % this.factor === 0) {
        const position = this.cursor / this.factor - 1;
        const bucket = position % this.downsampled.length;
        const value = this.renderSum / this.factor;
        if (Math.abs(value) >= 0.0001) this.activeRender = position + this.delay + this.block;
        this.downsampled[bucket] = value;
        this.renderSum = 0;
      }
      if (this.index === this.mic.length) {
        this.finishBlock();
        this.index = 0;
      }
    }
  }

  finishBlock() {
    this.output.set(this.mic);
    if (this.cursor / this.factor > this.activeRender) return;
    if (!this.findPath(this.mic, 0, this.delay, MIN_PRIMARY_CANDIDATE_SQUARED)) return;

    const primary = this.matchLag, primaryGain = this.matchGain;
    const primaryConfirmed = this.matchStrength >= MIN_CORRELATION_SQUARED;
    this.subtract(primary, primaryGain);
    const center = Math.round(primary / this.factor);
    // A near reflection makes the otherwise recognizable direct path
    // leave a second speech-shaped copy. Search locally and require a
    // strong single- or two-path fit before releasing the residual. Two
    // similarly loud paths don't need to pass the single-path threshold.
    const left = Math.max(0, center - this.reflectionWindow);
    const right = Math.min(this.delay, center + this.reflectionWindow);
    const confirmedPair = this.findPath(this.output, left, right, MIN_REFLECTION_CORRELATION_SQUARED, center) &&
      this.subtractReflection(primary, primaryGain, this.matchLag, this.matchGain);
    if (!confirmedPair && !primaryConfirmed) this.output.set(this.mic);
  }

  findPath(input, left, right, threshold, exclude = -Infinity) {
    const position = this.cursor / this.factor;
    // Coarse lag search on 8 kHz block averages, using every fourth point.
    // Split lookup into a power/correlation scan without allocating on the
    // real-time thread. Full-rate validation below guards against false matches.
    const { downsampled, coarseMic, block, factor } = this;
    const begin = position - block;
    const maxLag = Math.min(position - 1, right);
    let bestLag = 0, bestScore = 0, inputPower = 0;
    for (let j = 0; j < block; j += 4) {
      let sum = 0;
      for (let k = j * factor; k < (j + 1) * factor; k++) sum += input[k];
      coarseMic[j] = sum / factor;
      inputPower += coarseMic[j] ** 2;
    }
    if (inputPower < MIN_REFERENCE_POWER) return false;
    for (let lag = left; lag <= maxLag; lag++) {
      if (Math.abs(lag - exclude) < this.minSeparation) continue;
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
    if (bestScore < Math.min(0.55, threshold) * inputPower) return false;

    const { reference } = this;
    const start = this.cursor - input.length;
    const lower = Math.max(0, (bestLag - 1) * factor);
    const upper = Math.min(this.cursor - 1, (bestLag + 1) * factor);
    bestScore = 0;
    inputPower = 0;
    for (const value of input) inputPower += value * value;
    let gain = 0;
    for (let lag = lower; lag <= upper; lag++) {
      if (Math.abs(lag - exclude * factor) < this.minSeparation * factor) continue;
      let dot = 0, power = 0;
      let index = (start - lag + reference.length) % reference.length;
      for (let j = 0; j < input.length; j++) {
        const value = reference[index];
        dot += value * input[j];
        power += value * value;
        if (++index === reference.length) index = 0;
      }
      if (power < MIN_REFERENCE_POWER * input.length) continue;
      const scale = dot / power;
      if (Math.abs(scale) > 2) continue;
      const score = dot * scale;
      if (score > bestScore) { bestScore = score; bestLag = lag; gain = scale; }
    }
    if (bestScore < threshold * inputPower || !gain) return false;
    this.matchLag = bestLag;
    this.matchGain = gain;
    this.matchStrength = bestScore / inputPower;
    return true;
  }

  subtract(lag, gain) {
    const { reference, output } = this;
    const start = this.cursor - output.length;
    let index = (start - lag + reference.length) % reference.length;
    for (let j = 0; j < output.length; j++) {
      output[j] -= gain * reference[index];
      if (++index === reference.length) index = 0;
    }
  }

  subtractReflection(primary, primaryGain, reflection, reflectionGain) {
    // Refit the two gains together so a correlated delayed tap doesn't
    // leave a biased copy of the direct path. If the two references are
    // effectively the same signal, keep the conservative one-path result.
    const { reference, mic } = this;
    const start = this.cursor - mic.length;
    let a = (start - primary + reference.length) % reference.length;
    let b = (start - reflection + reference.length) % reference.length;
    let aa = 0, bb = 0, ab = 0, ma = 0, mb = 0, mm = 0;
    for (let j = 0; j < mic.length; j++) {
      const direct = reference[a], reflected = reference[b];
      aa += direct * direct;
      bb += reflected * reflected;
      ab += direct * reflected;
      ma += mic[j] * direct;
      mb += mic[j] * reflected;
      mm += mic[j] * mic[j];
      if (++a === reference.length) a = 0;
      if (++b === reference.length) b = 0;
    }
    const determinant = aa * bb - ab * ab;
    if (determinant <= 0.15 * aa * bb) return false;
    const directGain = (ma * bb - mb * ab) / determinant;
    const reflectedGain = (mb * aa - ma * ab) / determinant;
    if (Math.abs(directGain) > 2 || Math.abs(reflectedGain) > 2 ||
        directGain * primaryGain <= 0 || reflectedGain * reflectionGain <= 0 ||
        directGain * ma + reflectedGain * mb < MIN_CORRELATION_SQUARED * mm) return false;
    this.subtract(primary, directGain - primaryGain);
    this.subtract(reflection, reflectedGain);
    return true;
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
