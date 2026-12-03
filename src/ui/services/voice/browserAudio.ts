import type { MicVAD } from '@ricky0123/vad-web';
import { AUDIO_RATE } from './pcm';
import type { VadSettings } from './vadSettings';
import type { VoiceLog } from './diagnostics';

export interface CaptureEvents {
  frame(samples: Float32Array, speech: boolean): void;
  start(onsetSamples?: number): void;
  end(valid: boolean): void;
  lost(): void;
  log?: VoiceLog;
  debugLevels?(kind: 'vad_start' | 'vad_end' | 'vad_misfire', probability?: number, rms?: number): void;
}

export interface Capture {
  mute(muted: boolean): void;
  close(): void;
}

export async function openCapture(events: CaptureEvents, settings: VadSettings, signal: AbortSignal,
  audioContext?: AudioContext, playbackReference?: AudioNode): Promise<Capture> {
  let vad: MicVAD | undefined;
  let stream: MediaStream | undefined;
  let disconnectEcho: (() => void) | undefined;
  const close = () => {
    disconnectEcho?.();
    disconnectEcho = undefined;
    for (const track of stream?.getTracks() ?? []) { track.onended = null; track.stop(); }
    const current = vad;
    vad = undefined;
    stream = undefined;
    if (current) void current.destroy().catch(() => {});
  };
  signal.addEventListener('abort', close, { once: true });
  try {
    const { MicVAD } = await import('@ricky0123/vad-web');
    signal.throwIfAborted();
    const assets = new URL(import.meta.env.BASE_URL + 'voice-assets/', document.baseURI).href;
    const threshold = settings.threshold || 0.55;
    let latestSpeechSamples = 0;
    let latestLevel: { probability: number; frame: Float32Array } | undefined;
    const reportLevel = (kind: 'vad_start' | 'vad_end' | 'vad_misfire') => {
      if (!events.debugLevels) return;
      const frame = latestLevel?.frame;
      let sum = 0;
      if (frame) for (const sample of frame) sum += sample * sample;
      events.debugLevels(kind, latestLevel?.probability, frame?.length ? Math.sqrt(sum / frame.length) : undefined);
    };
    vad = await MicVAD.new({
      audioContext, model: 'v5', baseAssetPath: assets, onnxWASMBasePath: assets, startOnLoad: false,
      ortConfig: ort => { ort.env.wasm.numThreads = 1; },
      positiveSpeechThreshold: threshold,
      negativeSpeechThreshold: Math.max(0.05, threshold - 0.15),
      minSpeechMs: settings.min_speech_ms || 128,
      redemptionMs: settings.silence_ms || 500,
      async getStream() {
        signal.throwIfAborted();
        stream = await navigator.mediaDevices.getUserMedia({
          audio: { echoCancellation: true, noiseSuppression: true, channelCount: 1 },
        });
        if (signal.aborted) { for (const track of stream.getTracks()) track.stop(); signal.throwIfAborted(); }
        for (const track of stream.getAudioTracks()) {
          track.onended = events.lost;
          if (events.log) {
            const { sampleRate, channelCount } = track.getSettings?.() ?? {};
            events.log('log', 'capture.track_open', { inputRate: sampleRate, channels: channelCount });
          }
        }
        if (audioContext?.audioWorklet && playbackReference) {
          // If a browser cannot run the extra graph, keep its native AEC
          // and the existing transcript fallback rather than losing the mic.
          try {
            await audioContext.audioWorklet.addModule(new URL('./echoCapture.js', import.meta.url));
            signal.throwIfAborted();
            const mic = audioContext.createMediaStreamSource(stream);
            const echo = new AudioWorkletNode(audioContext, 'heimdall-playback-echo', {
              numberOfInputs: 2, numberOfOutputs: 1, outputChannelCount: [1],
              channelCount: 1, channelCountMode: 'explicit',
            });
            const clean = audioContext.createMediaStreamDestination();
            const detachReference = () => {
              try { playbackReference.disconnect(echo); } catch { /* not connected */ }
            };
            const bypass = () => {
              events.log?.('warn', 'capture.echo_processor_failed');
              // A worklet crash emits silence. Keep Silero on the same
              // stream and restore the browser-AEC mic path immediately.
              detachReference();
              mic.disconnect();
              echo.disconnect();
              mic.connect(clean);
            };
            disconnectEcho = () => {
              echo.removeEventListener('processorerror', bypass);
              mic.disconnect();
              detachReference();
              echo.disconnect();
              clean.stream.getTracks().forEach(track => track.stop());
            };
            echo.addEventListener('processorerror', bypass, { once: true });
            playbackReference.connect(echo, 0, 1);
            mic.connect(echo, 0, 0);
            echo.connect(clean);
            return clean.stream;
          } catch {
            disconnectEcho?.();
            disconnectEcho = undefined;
            signal.throwIfAborted();
            events.log?.('warn', 'capture.echo_setup_failed');
          }
        }
        return stream;
      },
      onFrameProcessed: (probability, frame) => {
        const speech = probability.isSpeech >= threshold;
        latestSpeechSamples = speech ? frame.length : 0;
        if (events.debugLevels) latestLevel = { probability: probability.isSpeech, frame };
        events.frame(frame, speech);
      },
      // The VAD reports the onset frame just before reporting speech start.
      onSpeechStart: () => { reportLevel('vad_start'); events.start(latestSpeechSamples); },
      onSpeechEnd: () => { reportLevel('vad_end'); events.end(true); },
      onVADMisfire: () => { reportLevel('vad_misfire'); events.end(false); },
    });
    signal.throwIfAborted();
    await vad.start();
    signal.throwIfAborted();
    if (!vad || vad.errored || !stream) throw new Error('Microphone capture did not start.');
    return {
      mute(muted) { for (const track of stream?.getAudioTracks() ?? []) track.enabled = !muted; },
      close() { signal.removeEventListener('abort', close); close(); },
    };
  } catch (error) {
    signal.removeEventListener('abort', close);
    close();
    throw error;
  }
}

export interface CallPlayback {
  readonly analyser?: AnalyserNode;
  readonly audioContext?: AudioContext;
  activate?(): Promise<void>;
  suspend?(): void;
  /** False means the PCM would exceed the queue budget. No audio or marks are changed. */
  push(pcm: Uint8Array, scheduled?: (hasStarted: () => boolean) => void): boolean;
  /** Runs once the audio already accepted (including deferred PCM) has played. */
  afterQueued(callback: () => void): void;
  duck(ducking: boolean): void;
  clear(): void;
  close(): void;
}

export function phoneAudioRoute(): boolean {
  return /Android|iPhone|iPad|iPod/i.test(navigator.userAgent) ||
    (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
}

const PLAYBACK_LOOKAHEAD_SECONDS = 15;
const MAX_PENDING_PCM_BYTES = 180 * AUDIO_RATE * 2;
const MAX_PENDING_PCM_CHUNKS = 8192; // Bound queue bookkeeping even for very small chunks.
const MAX_BUFFER_BYTES = AUDIO_RATE * 2; // Split unusually large frames so each piece fits the horizon.

interface PendingPCM {
  pcm: Uint8Array;
  offset: number;
  scheduled?: (hasStarted: () => boolean) => void;
  after?: (() => void)[];
}

export function openPlayback(onPlaying: (playing: boolean) => void, useElement = phoneAudioRoute(), log?: VoiceLog): CallPlayback {
  const context = new AudioContext();
  const gain = context.createGain();
  const analyser = context.createAnalyser();
  analyser.fftSize = 256;
  gain.connect(analyser);
  const sink = useElement && typeof context.createMediaStreamDestination === 'function'
    ? context.createMediaStreamDestination() : undefined;
  const element = sink ? document.createElement('audio') : undefined;
  if (element && sink) {
    element.setAttribute('playsinline', '');
    element.hidden = true;
    element.srcObject = sink.stream;
    document.body.append(element);
    analyser.connect(sink);
  } else analyser.connect(context.destination);
  const sources = new Set<AudioBufferSourceNode>();
  const marks = new Set<ReturnType<typeof setTimeout>>();
  const pending: PendingPCM[] = [];
  let pendingBytes = 0;
  let drainTimer: ReturnType<typeof setTimeout> | undefined;
  let nextAt = 0;
  let tail: number | undefined;
  let disposed = false;
  let activation = 0;
  let direct = !element;
  const reportState = () => log?.('log', 'playback.context_state', {
    state: context.state, contextRate: context.sampleRate, playbackRate: AUDIO_RATE,
    route: direct ? 'destination' : 'media_element',
    pendingBytes, pendingChunks: pending.length, scheduledBuffers: sources.size,
  });
  if (log) {
    context.addEventListener('statechange', reportState);
    if (element) element.onerror = () => {
      if (!disposed) log('warn', 'playback.media_element_error', { mediaErrorCode: element.error?.code });
    };
    reportState();
  }
  async function activate() {
    const revision = ++activation;
    // Both calls must start in the click stack. Keep the Web Audio route as
    // a fallback if this browser rejects MediaStream-backed element playback.
    const audio = context.resume();
    const media = element && !direct ? element.play().catch(() => {
      if (disposed || revision !== activation || direct) return;
      log?.('warn', 'playback.media_element_rejected');
      analyser.disconnect(sink!);
      analyser.connect(context.destination);
      direct = true;
      reportState();
    }) : undefined;
    await Promise.all([audio, media]);
  }
  function suspend() {
    activation++;
    element?.pause();
    void context.suspend().catch(() => log?.('warn', 'playback.suspend_failed'));
  }
  void activate().catch(() => {
    if (!disposed) log?.('warn', 'playback.initial_resume_failed', { state: context.state });
  });
  function clear() {
    clearTimeout(drainTimer);
    drainTimer = undefined;
    pending.length = 0;
    pendingBytes = 0;
    for (const mark of marks) clearTimeout(mark);
    marks.clear();
    for (const source of sources) {
      source.onended = null;
      source.stop();
      source.disconnect();
    }
    sources.clear();
    nextAt = 0;
    tail = undefined;
    onPlaying(false);
  }
  function markAtTail(callback: () => void) {
    const end = nextAt;
    if (!sources.size) { callback(); return; }
    // AudioContext time stops when suspended, unlike setTimeout.
    const schedule = () => {
      const timer = setTimeout(() => {
        marks.delete(timer);
        if (disposed) return;
        if (context.currentTime >= end) callback();
        else schedule();
      }, Math.max(16, (end - context.currentTime) * 1000));
      marks.add(timer);
    };
    schedule();
  }
  function drain() {
    try { drainPending(); }
    catch (error) {
      log?.('warn', 'playback.schedule_failed', {
        state: context.state, pendingBytes, pendingChunks: pending.length, scheduledBuffers: sources.size,
      });
      throw error;
    }
  }
  function drainPending() {
    drainTimer = undefined;
    while (pending.length) {
      const item = pending[0];
      const length = Math.min(item.pcm.length - item.offset, MAX_BUFFER_BYTES);
      const prepend = tail === undefined ? 0 : 1;
      const total = length + prepend;
      const samples = total >> 1;
      const empty = sources.size === 0;
      const now = context.currentTime;
      const start = Math.max(now + (empty ? 0.045 : 0.002), nextAt);
      const wait = start + samples / AUDIO_RATE - (now + PLAYBACK_LOOKAHEAD_SECONDS);
      if (samples && wait > 0) {
        // A single wake-up advances the FIFO as the audio clock frees space.
        drainTimer = setTimeout(drain, Math.max(context.state === 'running' ? 16 : 250, wait * 1000));
        return;
      }

      const byte = (i: number) => prepend && i === 0 ? tail! : item.pcm[item.offset + i - prepend];
      const buffer = samples ? context.createBuffer(1, samples, AUDIO_RATE) : undefined;
      const channel = buffer?.getChannelData(0);
      for (let i = 0; channel && i < samples; i++) {
        const word = byte(i * 2) | (byte(i * 2 + 1) << 8);
        channel[i] = ((word << 16) >> 16) / 32768;
      }
      tail = total % 2 ? byte(total - 1) : undefined;
      item.offset += length;
      const finished = item.offset === item.pcm.length;
      if (finished) {
        pending.shift();
        pendingBytes -= item.pcm.length;
      }
      if (buffer) {
        const source = context.createBufferSource();
        source.buffer = buffer;
        source.connect(gain);
        sources.add(source);
        source.onended = () => {
          source.onended = null;
          sources.delete(source);
          source.disconnect();
          if (!sources.size && !pending.length) onPlaying(false);
        };
        source.start(start);
        nextAt = start + buffer.duration;
        const scheduled = item.scheduled;
        item.scheduled = undefined;
        scheduled?.(() => context.currentTime >= start);
      }
      if (finished) for (const callback of item.after ?? []) markAtTail(callback);
      if (buffer && empty) onPlaying(true);
    }
  }
  return {
    analyser, audioContext: context, activate, suspend,
    push(pcm, scheduled) {
      if (disposed) return false;
      if (!pcm.length) return true;
      if (pendingBytes + pcm.length > MAX_PENDING_PCM_BYTES || pending.length >= MAX_PENDING_PCM_CHUNKS) {
        log?.('warn', 'playback.queue_full', {
          pendingBytes, pendingChunks: pending.length, incomingBytes: pcm.length,
          scheduledBuffers: sources.size, maxPendingBytes: MAX_PENDING_PCM_BYTES, maxPendingChunks: MAX_PENDING_PCM_CHUNKS,
        });
        return false;
      }
      pending.push({ pcm: pcm.slice(), offset: 0, scheduled });
      pendingBytes += pcm.length;
      if (drainTimer === undefined) drain();
      return true;
    },
    afterQueued(callback) {
      const last = pending.at(-1);
      // Attach to the current FIFO tail, not to subsequently accepted PCM.
      if (last) (last.after ??= []).push(callback);
      else markAtTail(callback);
    },
    duck(on) {
      gain.gain.setTargetAtTime(on ? 0.12 : 1, context.currentTime, 0.01);
    },
    clear,
    close() {
      disposed = true;
      activation++;
      element?.pause();
      if (element) { element.onerror = null; element.srcObject = null; element.remove(); }
      sink?.stream.getTracks().forEach(track => track.stop());
      clear();
      gain.disconnect();
      analyser.disconnect();
      if (log) context.removeEventListener('statechange', reportState);
      void context.close().then(reportState, () => log?.('warn', 'playback.close_failed'));
    },
  };
}
