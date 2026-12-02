export const AUDIO_RATE = 24_000;
export const FRAME_BYTES = 4096;

export function pcm16(samples: Float32Array): Uint8Array {
  const out = new Uint8Array(Math.floor(samples.length * 1.5) * 2);
  const view = new DataView(out.buffer);
  for (let i = 0; i < out.length / 2; i++) {
    const offset = i * 2 / 3;
    const index = Math.floor(offset);
    const fraction = offset - index;
    const sample = samples[index] * (1 - fraction) + (samples[index + 1] ?? samples[index]) * fraction;
    view.setInt16(i * 2, Math.round(Math.max(-1, Math.min(1, sample)) * (sample < 0 ? 32768 : 32767)), true);
  }
  return out;
}

export function audioFrame(seq: number, audio: Uint8Array): Uint8Array {
  const frame = new Uint8Array(5 + audio.length);
  frame[0] = 1;
  new DataView(frame.buffer).setUint32(1, seq);
  frame.set(audio, 5);
  return frame;
}
