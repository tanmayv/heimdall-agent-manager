const MAX_SECONDS = 10;
const sampleUrl = new URL('./voice-test-sample.ogg', import.meta.url);
const workletUrl = new URL('./voice-test-capture.js', import.meta.url);

export async function getVoiceSample(signal?: AbortSignal) {
  const response = await fetch(sampleUrl, { signal });
  if (!response.ok) throw new Error('The built-in sample could not be loaded.');
  return new Uint8Array(await response.arrayBuffer());
}

export function bytesToBase64(bytes: Uint8Array): string {
  const chunks: string[] = [];
  for (let offset = 0; offset < bytes.length; offset += 16384) {
    chunks.push(String.fromCharCode(...bytes.subarray(offset, offset + 16384)));
  }
  return btoa(chunks.join(''));
}

export function monoWav(pcm: Uint8Array, rate: number): Uint8Array<ArrayBuffer> {
  const bytes = new Uint8Array(44 + pcm.length);
  const view = new DataView(bytes.buffer);
  const tag = (offset: number, text: string) => bytes.set(Array.from(text, char => char.charCodeAt(0)), offset);
  tag(0, 'RIFF');
  view.setUint32(4, 36 + pcm.length, true);
  tag(8, 'WAVEfmt ');
  view.setUint32(16, 16, true);
  view.setUint16(20, 1, true); // PCM
  view.setUint16(22, 1, true);
  view.setUint32(24, rate, true);
  view.setUint32(28, rate * 2, true);
  view.setUint16(32, 2, true);
  view.setUint16(34, 16, true);
  tag(36, 'data');
  view.setUint32(40, pcm.length, true);
  bytes.set(pcm, 44);
  return bytes;
}

export function testAudioBlob(encoded: string, format: string, rate: number): Blob {
  if (format !== 'pcm' || !Number.isInteger(rate) || rate < 8000 || rate > 192000) throw new Error('The provider returned an unsupported preview format.');
  const raw = atob(encoded);
  if (!raw.length || raw.length % 2 !== 0 || raw.length > rate * 2 * MAX_SECONDS) {
    throw new Error('The provider returned invalid preview audio.');
  }
  return new Blob([monoWav(Uint8Array.from(raw, char => char.charCodeAt(0)), rate)], { type: 'audio/wav' });
}

export async function recordVoiceTest(signal: AbortSignal, onRecording: (stop: () => void) => void): Promise<Uint8Array> {
  if (!navigator.mediaDevices?.getUserMedia || !globalThis.AudioContext || !globalThis.AudioWorkletNode) {
    throw new Error('Microphone recording is not available here. Use the built-in sample.');
  }
  signal.throwIfAborted();
  const stream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: true } });
  let context: AudioContext | undefined;
  let capture: AudioWorkletNode | undefined;
  const releaseMic = () => stream.getTracks().forEach(track => track.stop());
  const abortCapture = () => {
    releaseMic();
    if (context && context.state !== 'closed') void context.close().catch(() => {});
  };
  signal.addEventListener('abort', abortCapture, { once: true });
  try {
    signal.throwIfAborted();
    context = new AudioContext();
    const rate = context.sampleRate;
    if (!Number.isInteger(rate) || rate < 8000 || rate > 192000 || !context.audioWorklet) throw new Error('This browser cannot record a compatible WAV clip.');
    await context.audioWorklet.addModule(workletUrl.href);
    signal.throwIfAborted();
    await context.resume();
    signal.throwIfAborted();
    capture = new AudioWorkletNode(context, 'voice-test-capture', {
      channelCount: 1, channelCountMode: 'explicit',
      processorOptions: { frames: rate * MAX_SECONDS }, numberOfOutputs: 1, outputChannelCount: [1],
    });
    const node = capture;
    const source = context.createMediaStreamSource(stream);
    return await new Promise<Uint8Array>((resolve, reject) => {
      let drain: number | undefined;
      let completed = false;
      const aborted = () => finish(signal.reason);
      const finish = (error?: unknown, buffer?: ArrayBuffer) => {
        if (completed) return;
        completed = true;
        window.clearTimeout(timer);
        window.clearTimeout(drain);
        signal.removeEventListener('abort', aborted);
        if (error) reject(error);
        else if (!buffer?.byteLength) reject(new Error('No microphone audio was captured.'));
        else resolve(monoWav(new Uint8Array(buffer), rate));
      };
      const stop = () => {
        if (completed || drain !== undefined) return;
        releaseMic();
        node.port.postMessage('stop');
        drain = window.setTimeout(() => finish(new Error('Microphone did not return a clip.')), 500);
      };
      const timer = window.setTimeout(stop, MAX_SECONDS * 1000);
      signal.addEventListener('abort', aborted, { once: true });
      node.port.onmessage = (event: MessageEvent<ArrayBuffer>) => finish(undefined, event.data);
      node.onprocessorerror = () => finish(new Error('Microphone recording failed.'));
      // The worklet writes no output. Connecting it keeps capture running without monitoring the mic.
      try {
        source.connect(node).connect(context!.destination);
        onRecording(stop);
      } catch (error) { finish(error); }
    });
  } finally {
    signal.removeEventListener('abort', abortCapture);
    releaseMic();
    capture?.port.close();
    capture?.disconnect();
    if (context && context.state !== 'closed') await context.close().catch(() => {});
  }
}

// The Deepgram-compatible and ElevenLabs live adapters use 16 kHz mono linear16.
export async function linear16VoiceTest(bytes: Uint8Array): Promise<Uint8Array> {
  const rate = 16000;
  const context = new OfflineAudioContext(1, MAX_SECONDS * rate, rate);
  // decodeAudioData resamples to the owning context's rate.
  const decoded = await context.decodeAudioData(Uint8Array.from(bytes).buffer);
  const frames = Math.min(decoded.length, MAX_SECONDS * rate);
  const pcm = new Uint8Array(frames * 2);
  const view = new DataView(pcm.buffer);
  const channels = Array.from({ length: decoded.numberOfChannels }, (_, channel) => decoded.getChannelData(channel));
  for (let i = 0; i < frames; i++) {
    const sample = Math.max(-1, Math.min(1, channels.reduce((sum, channel) => sum + channel[i], 0) / channels.length));
    view.setInt16(i * 2, Math.round(sample * (sample < 0 ? 32768 : 32767)), true);
  }
  return monoWav(pcm, rate);
}
