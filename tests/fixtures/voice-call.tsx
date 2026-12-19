import React, { useEffect, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { handleUserWsEvent } from '../../src/ui/api/wsInvalidation';
import { store } from '../../src/ui/store/store';
import { CallProvider } from '../../src/ui/components/voice/CallProvider';
import { CallButton, CallConflictDialog, CallStrip } from '../../src/ui/components/voice/CallControls';
import ChatMessageList from '../../src/ui/components/chat/ChatMessageList';
import { FloatingComposerCard, FloatingComposerDock, FloatingComposerForm } from '../../src/ui/components/chat/FloatingComposerDock';
import { useComposerExpanded } from '../../src/ui/components/chat/MessageComposer';
import type { ChatMessage } from '../../src/ui/components/chat/types';
import { StatusBar } from '../../src/ui/components/shell/statusBar/StatusBar';
import { STATUS_BAR_MODULES } from '../../src/ui/components/shell/statusBar/modules';
import { CallManager, type CallEnvironment, type CallFocus, type CallTarget, type VoiceInput } from '../../src/ui/services/voice/CallManager';
import { openCapture, openPlayback, type CaptureEvents } from '../../src/ui/services/voice/browserAudio';
import { encodeOggOpus, supportsOggOpus } from '../../src/ui/services/voice/oggOpus';
import { SPEAKER_DIM, SPEAKER_MODEL, SPEAKER_THRESHOLD } from '../../src/ui/services/voice/speakerModelConfig';
import '../../src/ui/styles.css';

const targets: Record<string, CallTarget> = {
  atlas: { agentId: 'inst_atlas', conversationId: 'chat_atlas', name: 'Atlas', href: '#atlas' },
  scout: { agentId: 'inst_scout', conversationId: 'chat_scout', name: 'Scout', href: '#scout' },
};
const params = new URLSearchParams(location.search);
const mobileScenario = params.get('mobile');
const transcripts: Array<{ device: string; conversationId: string; body: string; voice?: VoiceInput; id: string }> = [];
const activity: string[] = [];
const captions: string[] = [];
const ducks: boolean[] = [];
const uplink: number[] = [];
let calls = 0;
let focus: CallFocus | undefined;
let heldTurn: any;
let goLong = false;
let holdTail = false;
let releasePrefix: (() => void) | undefined;
let releaseTail: (() => void) | undefined;
let goQuiet = false;
let holdStop = false;
let holdPost = false;
let resolvePost: (() => void) | undefined;
let resolveStop: (() => void) | undefined;
let finalSpeech = '';
let wireSegment = '';
const segmentStarts = new Map<string, () => boolean>();
const drainedSegments = new Set<string>();
let capture: CaptureEvents | undefined;
const sockets = new Map<string, FakeSocket>();
const frame = new Float32Array(512).fill(0.4);
const speakerReference = (axis: number) => Float32Array.from({ length: SPEAKER_DIM }, (_, i) => Number(i === axis));
let speakerAxis = 0;
let speakerChecks = 0;

class FakeSocket {
  readyState = 0;
  bufferedAmount = 0;
  binaryType = 'arraybuffer';
  onopen: (() => void) | null = null;
  onclose: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onmessage: ((event: { data: string | ArrayBuffer }) => void) | null = null;
  down = 0;
  constructor(readonly device: string, readonly agent: string, readonly fresh: boolean, readonly opus: boolean) {
    setTimeout(() => {
      if (this.readyState !== 0) return;
      this.readyState = 1;
      this.onopen?.();
      const name = this.agent === targets.atlas.agentId ? 'Atlas' : 'Scout';
      if (fresh) this.emit({ type: 'voice_status', phase: 'waking', agent: name, machine: 'Dawnstar', provider: 'Codex', model: 'GPT-6.2' });
      else this.ready();
    }, 0);
  }
  close() { this.readyState = 3; this.onclose?.(); }
  emit(value: Record<string, unknown>) { this.onmessage?.({ data: JSON.stringify(value) }); }
  ready() {
    this.emit({ type: 'voice_status', phase: 'ready', agent: this.agent === targets.atlas.agentId ? 'Atlas' : 'Scout', machine: 'Dawnstar', provider: 'Codex' });
    this.emit({ type: 'voice_codec', codec: this.opus ? 'ogg-opus' : 'pcm16' });
  }
  chunk(event: any, length: number, suffix: string, text: string, end: boolean) {
    const segment_id = event.turn_id + suffix;
    const info = { turn_id: event.turn_id, turn_seq: event.turn_seq, segment_id };
    this.emit({ type: 'tts.segment', ...info, text });
    // Send a short synthetic tone to the production Web Audio playback graph.
    const samples = new Uint8Array(length * 2);
    const view = new DataView(samples.buffer);
    for (let i = 0; i < length; i++) {
      view.setInt16(i * 2, Math.round(Math.sin(i * 2 * Math.PI * 220 / 24000) * Math.sin(i / 1000) * 7500), true);
    }
    for (let i = 0; i < samples.length; i += 4096) {
      const part = samples.subarray(i, i + 4096);
      const wire = new Uint8Array(5 + part.length);
      wire[0] = 2;
      new DataView(wire.buffer).setUint32(1, this.down++);
      wire.set(part, 5);
      wireSegment = segment_id;
      this.onmessage?.({ data: wire.buffer });
      wireSegment = '';
    }
    if (end) this.endChunk(event, suffix, text);
  }
  endChunk(event: any, suffix: string, text: string) {
    const segment_id = event.turn_id + suffix;
    wireSegment = segment_id;
    this.emit({ type: 'tts.segment.end', turn_id: event.turn_id, turn_seq: event.turn_seq, segment_id, text });
    wireSegment = '';
  }
  speech = '';
  send(value: string | Uint8Array) {
    if (typeof value !== 'string') { uplink.push(value.length); return; }
    const event = JSON.parse(value);
    activity.push(this.device + ':' + event.type);
    if (event.type === 'speech.start') this.speech = event.utterance_id;
    if (event.type === 'speech.end' || event.type === 'speech.discard') queueMicrotask(() => {
      if (event.type === 'speech.end') {
        this.emit({ type: 'transcript.final', utterance_id: this.speech, text: finalSpeech || 'Check the build status' });
        finalSpeech = '';
      }
      this.emit({ type: 'speech.ready', utterance_id: this.speech });
    });
    if (event.type === 'tts.text' && (event.final || goLong)) queueMicrotask(() => {
      const status = /^(?:Waking up|Connected|Ready)/.test(event.text);
      if (!status) activity.push(this.device + ':tts:' + this.agent + ':' + event.text);
      if (status) {
        captions.push(event.text);
        this.chunk(event, 640, 'status', event.text, true);
        this.emit({ type: 'tts.turn.end', turn_seq: event.turn_seq, turn_id: event.turn_id });
      } else if (goLong) {
        goLong = false;
        heldTurn = event;
        this.chunk(event, 2400, 'first', 'You heard this.', !holdTail);
        const sendTail = () => this.chunk(event, 48_000, 'second', 'This tail was not heard.', false);
        if (holdTail) {
          releasePrefix = () => this.endChunk(event, 'first', 'You heard this.');
          releaseTail = sendTail;
        } else sendTail();
      } else {
        this.chunk(event, 14400, 'reply', event.text, true);
        this.emit({ type: 'tts.turn.end', turn_seq: event.turn_seq, turn_id: event.turn_id });
      }
    });
  }
}

const initialChat: ChatMessage = {
  key: 'welcome', messageId: 'welcome', body: 'I can check the build or review the work with you.',
  isUser: false, createdUnixMs: 0, deliveredUnixMs: 0, readUnixMs: 0, deliveryFailedUnixMs: 0,
  deliveryError: '', sending: false, authorLabel: 'Atlas',
};
const rows: Record<string, ChatMessage[]> = { chat_atlas: [initialChat], chat_scout: [] };
const listeners = new Set<() => void>();
function addRow(target: CallTarget, mid: string, body: string, voice: VoiceInput | { reply: boolean; interrupted?: boolean } | undefined, isUser: boolean) {
  const row = { ...initialChat, key: mid, messageId: mid,
    body, isUser, authorLabel: isUser ? 'You' : target.name, metadata: voice ? { voice } : {} };
  const previous = rows[target.conversationId] ?? [];
  rows[target.conversationId] = previous.some(entry => entry.messageId === mid)
    ? previous.map(entry => entry.messageId === mid ? row : entry)
    : [...previous, row];
  for (const listener of listeners) listener();
}

function makeDevice(device: string) {
  let manager!: CallManager;
  async function post(target: CallTarget, body: string, voice?: VoiceInput) {
    const mid = 'input_' + (transcripts.length + 1);
    const reply = 'reply_' + (transcripts.length + 1);
    const quiet = goQuiet;
    goQuiet = false;
    const response = quiet ? 'This entire reply was unheard.' : goLong
      ? 'You heard this. This tail was not heard.' + (holdTail ? '\n\n~~~sh\nprivate-command\n~~~' : '') :
      voice?.source === 'call' ? (target.agentId === targets.scout.agentId ? 'Scout has your update.' : 'The build is green.') : 'I will check the logs.';
    const stream = () => manager.observe({ conversationId: target.conversationId, inputIds: [mid],
      sealed: response, messageId: reply, turnId: 'ham:fixture:' + mid, launchEpoch: 'fixture', revision: 1, final: !goLong });
    activity.push(device + ':post:' + body);
    transcripts.push({ device, conversationId: target.conversationId, body, voice, id: mid });
    addRow(target, mid, body, voice, true);
    if (voice && !quiet) stream(); // deliberately before POST ack
    if (goLong || quiet) {
      if (goLong) addRow(target, reply, response, { reply: true }, false);
      pendingReply = (interrupted = true) => {
        addRow(target, reply, response, { reply: true, interrupted }, false);
        manager.observe({ conversationId: target.conversationId, inputIds: [mid], messageId: reply, sealed: response, final: true, interrupted });
      };
    } else {
      addRow(target, reply, response, voice ? { reply: true } : undefined, false);
      if (voice) manager.observe({ conversationId: target.conversationId, inputIds: [mid], messageId: reply, sealed: response, final: true });
    }
    if (holdPost) {
      holdPost = false;
      await new Promise<void>(resolve => { resolvePost = resolve; });
    }
    activity.push(device + ':post-ack:' + mid);
    return mid;
  }
  const env: CallEnvironment = {
    deviceId: device,
    async acquire(target, action, expected) {
      if (focus && !action) return { focus, conflict: true };
      if (focus && expected) {
        if (focus.session_id !== expected.session_id || focus.epoch !== expected.epoch) return { focus, conflict: true };
        const previous = sockets.get(focus.device_id);
        const original = focus;
        focus = { session_id: action === 'move' ? original.session_id : 'call_' + ++calls,
          agent_instance_id: target.agentId, device_id: device, epoch: action === 'move' ? original.epoch + 1 : 1 };
        previous?.emit({ type: 'voice_device_revoked' });
      } else focus = { session_id: 'call_' + ++calls, device_id: device, epoch: 1, agent_instance_id: target.agentId };
      return { focus, conflict: false };
    },
    async release(selected) {
      if (focus?.session_id === selected.session_id && focus.device_id === selected.device_id &&
          focus.epoch === selected.epoch) focus = undefined;
    },
    async connect(selected, opus) {
      activity.push(device + ':attach:' + (opus ? 'opus' : 'pcm'));
      const first = !sockets.has(device);
      const socket = new FakeSocket(device, selected.agent_instance_id, selected.epoch === 1 && first, opus);
      sockets.set(device, socket);
      return socket as unknown as WebSocket;
    },
    async capture(events, _settings, signal) {
      capture = events;
      activity.push(device + ':capture.open');
      signal.addEventListener('abort', () => {
        if (capture === events) capture = undefined;
        activity.push(device + ':capture.close');
      }, { once: true });
      return { close() {}, mute(value) { activity.push(device + ':capture.muted=' + value); } };
    },
    playback(playing, log) {
      const graph = openPlayback(value => { activity.push(device + ':playing=' + value); playing(value); }, undefined, log);
      return { ...graph, afterQueued(cb) {
          const segment = wireSegment;
          graph.afterQueued(() => {
            activity.push(device + ':playback.mark');
            if (segment) drainedSegments.add(segment);
            cb();
          });
        },
        push(pcm, scheduled) {
          const segment = wireSegment;
          return graph.push(pcm, scheduled && (hasStarted => {
            if (mobileScenario && segment) segmentStarts.set(segment, hasStarted);
            scheduled(hasStarted);
          }));
        },
        duck(on) { ducks.push(on); graph.duck(on); } };
    },
    supportsOpus: mobileScenario === 'legacy-queue-profile' ? supportsOggOpus : async () => mobileScenario === 'opus-failure',
    encodeOpus: async () => { throw new Error('Unsupported Opus encoder'); },
    send: post,
    async cancel(_agent, expected) {
      activity.push(device + ':cancelAgent');
      activity.push(device + ':stop-target:' + (expected?.turnId ?? 'current'));
      if (holdStop) await new Promise<void>(resolve => { resolveStop = resolve; });
      pendingReply?.();
      pendingReply = undefined;
    },
    decrypt: async input => input,
    speakStatus: () => () => {},
    // A stub speaker model: the browser test chooses whether the voice matches.
    speakerModel: {
      async warm() {},
      async embed() { speakerChecks++; return { embedding: speakerReference(speakerAxis), ms: 5 }; },
    },
  };
  manager = new CallManager(env);
  return { manager, post };
}
let pendingReply: ((interrupted?: boolean) => void) | undefined;
const devices = { desktop: makeDevice('desktop'), laptop: makeDevice('laptop') };
let evaluateMic: AbortController | undefined;
Object.assign(window, {
  fixture: {
    activity, captions, ducks, uplink, transcripts,
    ready: (device: keyof typeof devices) => sockets.get(device)?.ready(),
    reportVoiceError: (device: keyof typeof devices) => sockets.get(device)?.emit({
      type: 'error', error: 'voice_tts_connection_failed', detail: 'Bearer private-voice-fixture-token',
    }),
    idle: () => { for (let i = 0; i < 12; i++) capture?.frame(frame); },
    speak: () => { capture?.start(); capture?.frame(frame); capture?.end(true); },
    startBarge: () => { capture?.start(); capture?.frame(frame); },
    partial: (text: string, stage?: string) => {
      const socket = focus && sockets.get(focus.device_id);
      socket?.emit({ type: 'transcript.partial', utterance_id: socket.speech, text, stage });
    },
    discardSpeech: () => capture?.end(false),
    finishBarge: (text = 'Stop and let me continue') => { finalSpeech = text; capture?.end(true); },
    visibility: (state: DocumentVisibilityState) => {
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: state });
      document.dispatchEvent(new Event('visibilitychange'));
    },
    longReply: (delayTail = false) => { goLong = true; holdTail = delayTail; },
    tailHeld: () => Boolean(releaseTail),
    finishHeldPrefix: () => {
      const release = releasePrefix;
      releasePrefix = undefined;
      release?.();
    },
    playHeldTail: () => {
      const release = releaseTail;
      releaseTail = undefined;
      holdTail = false;
      release?.();
    },
    quietReply: () => { goQuiet = true; holdStop = true; },
    workingTool: () => {
      const input = transcripts.at(-1)!.id;
      devices.desktop.manager.observeDelivery(targets.atlas.conversationId, input, 'ham:fixture:' + input, 'fixture');
    },
    holdDeliveryPost: () => { goQuiet = true; holdStop = true; holdPost = true; },
    reportDelivery: () => {
      handleUserWsEvent(store.dispatch, { type: 'chat_event', event: 'messages_delivery',
        conversation_id: targets.atlas.conversationId, message_ids: [transcripts.at(-1)!.id] });
    },
    awaitsDelivery: (input: string) => devices.desktop.manager.expectsEarlyDelivery(targets.atlas.conversationId, input),
    acknowledgePost: () => { resolvePost?.(); resolvePost = undefined; },
    acknowledgeStop: () => {
      holdStop = false;
      resolveStop?.();
      resolveStop = undefined;
    },
    heldPrefixDrained: () => !!heldTurn && drainedSegments.has(heldTurn.turn_id + 'first'),
    heldTailAudible: () => !!heldTurn && !!segmentStarts.get(heldTurn.turn_id + 'second')?.(),
    activeDevice: () => focus?.device_id,
    // Speaker lock: start a locked call on the laptop and choose the stub score.
    speakerMatch: (match: boolean) => { speakerAxis = match ? 0 : 1; },
    speakerChecks: () => speakerChecks,
    startSpeakerLockCall: (lock: 'valid' | 'unusable') => devices.laptop.manager.start(targets.scout, {
      enabled: true, stt_provider_id: 'stt', tts_provider_id: 'tts',
      speaker_lock: { enabled: true, threshold: SPEAKER_THRESHOLD, model: SPEAKER_MODEL, dim: SPEAKER_DIM,
        embedding: lock === 'valid' ? Array.from(speakerReference(0)) : null },
    }),
    // 1.5 s of voiced PCM: enough for a speaker check.
    speakLong: () => {
      capture?.start();
      for (let i = 0; i < 47; i++) capture?.frame(frame, true);
      capture?.end(true);
    },
    laptopDiagnostics: () => devices.laptop.manager.diagnosticsText(),
    async probeSilero() {
      evaluateMic = new AbortController();
      const playback = openPlayback(() => {});
      const Worklet = window.AudioWorkletNode;
      let echoNode: AudioWorkletNode | undefined;
      window.AudioWorkletNode = class extends Worklet {
        constructor(...args: ConstructorParameters<typeof AudioWorkletNode>) {
          super(...args);
          if (args[1] === 'heimdall-playback-echo') echoNode = this;
        }
      };
      try {
        await playback.activate?.();
        let frameSeen!: () => void;
        const frame = new Promise<void>(resolve => { frameSeen = resolve; });
        const result = await openCapture({ frame: frameSeen, start() {}, end() {}, lost() {} }, {},
          evaluateMic.signal, playback.audioContext, playback.analyser);
        try {
          await frame;
          return Boolean(echoNode);
        } finally { result.close(); }
      } finally {
        window.AudioWorkletNode = Worklet;
        playback.close();
      }
    },
    async probeOpus() {
      if (!await supportsOggOpus()) return null;
      const parts = await encodeOggOpus(Array.from({ length: 12 }, () => frame), new AbortController().signal);
      const audio = new AudioContext();
      try {
        const buffer = await audio.decodeAudioData(await new Blob(parts).arrayBuffer());
        return { samples: buffer.length, seconds: buffer.duration, pages: parts.length };
      } finally { await audio.close(); }
    },
  },
});

function Device({ device, visible, route }: { device: keyof typeof devices; visible: boolean; route: string }) {
  const local = devices[device];
  const target = targets[route] ?? targets.atlas;
  const [draft, setDraft] = useState('');
  const expansion = useComposerExpanded({ draft });
  const [, refresh] = useState(0);
  useEffect(() => {
    const render = () => refresh(n => n + 1);
    listeners.add(render);
    return () => { listeners.delete(render); };
  }, []);
  return <div hidden={!visible} data-debug-id={device + '-device'} className="h-full min-h-0">
    <CallProvider manager={local.manager}>
      <div className="flex h-full flex-col" style={{ height: '100vh' }}>
        <header className="flex items-center gap-3 border-b border-subtle px-5 py-3">
          <div className="flex items-center gap-3" data-debug-id="fixture-call-header">
            <h1 className="font-semibold">{target.name}</h1>
            <CallButton target={target} />
          </div>
          <nav className="ml-auto flex gap-4 text-sm text-muted">
            <a href="#atlas" data-debug-id="fixture-route-atlas">Atlas</a>
            <a href="#scout" data-debug-id="fixture-route-scout">Scout</a>
          </nav>
        </header>
        <main className="relative flex min-h-0 w-full flex-1 flex-col">
          <ChatMessageList conversationKey={target.conversationId} debugPrefix="fixture"
            messages={rows[target.conversationId] ?? []} />
          <FloatingComposerDock data-debug-id="fixture-composer-dock">
            <FloatingComposerForm mobile={false} onSubmit={event => {
              event.preventDefault();
              void local.manager.typed(target.conversationId).then(async voice => {
                const mid = await local.post(target, draft, voice);
                if (voice) local.manager.register(target.conversationId, voice, mid);
              });
              setDraft('');
            }}>
              <div className="mx-auto w-full max-w-4xl">
                <CallStrip conversationId={target.conversationId} />
                <FloatingComposerCard expansion={expansion} debugPrefix="fixture" debugId="fixture-composer-card">
                  <div className="flex items-center gap-2 py-2">
                    <input aria-label="Message" className="min-w-0 flex-1 bg-transparent p-2 outline-none" value={draft} onChange={event => setDraft(event.target.value)} />
                    <button className="rounded-md bg-accent px-2 py-1 text-accent-fg">Send</button>
                  </div>
                </FloatingComposerCard>
              </div>
            </FloatingComposerForm>
          </FloatingComposerDock>
        </main>
        <StatusBar compact={Boolean(mobileScenario) || params.get('layout') === 'compact'} modules={STATUS_BAR_MODULES} data={{
          runningInstances: 2,
          shortcutMode: 'normal', renderVaultToggle: () => null,
        }} />
        {visible && <CallConflictDialog />}
      </div>
    </CallProvider>
  </div>;
}

function App() {
  const [route, setRoute] = useState(() => location.hash.slice(1) || 'atlas');
  const [device, setDevice] = useState<keyof typeof devices>('desktop');
  useEffect(() => {
    const handler = () => setRoute(location.hash.slice(1) || 'atlas');
    window.addEventListener('hashchange', handler);
    return () => window.removeEventListener('hashchange', handler);
  }, []);
  return <>
    {!mobileScenario && <div data-debug-id="fixture-device-switcher" style={{ position: 'absolute', bottom: 44, right: 12, zIndex: 50 }} className="flex gap-2 text-xs text-muted">
      <button data-debug-id="fixture-device-desktop" onClick={() => setDevice('desktop')}>Desktop</button>
      <button data-debug-id="fixture-device-laptop" onClick={() => setDevice('laptop')}>Laptop</button>
    </div>}
    <Device device="desktop" visible={device === 'desktop'} route={route} />
    <Device device="laptop" visible={device === 'laptop'} route={route} />
  </>;
}
createRoot(document.getElementById('root')!).render(<Provider store={store}><App /></Provider>);
