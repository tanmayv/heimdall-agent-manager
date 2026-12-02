import type { CallPlayback, Capture, CaptureEvents, VadSettings } from './browserAudio';
import { audioFrame, FRAME_BYTES, pcm16 } from './pcm';

export interface CallTarget {
  agentId: string;
  conversationId: string;
  name: string;
  href: string;
  writeGeneration?: number;
}
export interface VoiceInput {
  utterance_id: string;
  source: 'call' | 'typed';
  interrupted_reply_id?: string;
  heard_until?: number;
  language?: string;
}
export interface CallFocus {
  session_id: string;
  epoch: number;
  device_id: string;
  agent_instance_id: string;
}
export interface VoiceProfile {
  enabled: boolean;
  stt_provider_id: string;
  tts_provider_id: string;
  language?: string;
  vad?: VadSettings;
}
export interface ReplyObservation {
  conversationId: string;
  inputIds: string[];
  messageId: string;
  sealed: string;
  // Durable replies omit turnId. Live snapshots supply the stable ACP root ID.
  turnId?: string;
  launchEpoch?: string;
  revision?: number;
  final: boolean;
  interrupted?: boolean;
}
type State = 'waking' | 'listening' | 'thinking' | 'speaking' | 'paused';
interface Active {
  target: CallTarget;
  since: number;
  state: State;
  muted: boolean;
  caption: string;
  analyser?: AnalyserNode;
}
interface Conflict { target: CallTarget; focus: CallFocus }
export interface CallSnapshot {
  active?: Active;
  conflict?: Conflict;
  error?: { target: CallTarget; text: string };
  heard: ReadonlyMap<string, number>;
}
export interface CallEnvironment {
  deviceId: string;
  acquire(target: CallTarget, action?: 'move' | 'replace', expected?: CallFocus): Promise<{ focus: CallFocus; conflict: boolean }>;
  release(focus: CallFocus): Promise<void>;
  connect(focus: CallFocus, opus: boolean): Promise<WebSocket>;
  capture(events: CaptureEvents, settings: VadSettings, signal: AbortSignal): Promise<Capture>;
  playback(playing: (playing: boolean) => void): CallPlayback;
  supportsOpus(): Promise<boolean>;
  encodeOpus(frames: Float32Array[], signal: AbortSignal): Promise<Uint8Array[]>;
  send(target: CallTarget, text: string, voice: VoiceInput, signal: AbortSignal): Promise<string>;
  cancel(agentId: string, expected: { turnId: string; launchEpoch: string }): Promise<unknown>;
  decrypt(sealed: string): Promise<string>;
  resolveTarget(focus: CallFocus): Promise<CallTarget | undefined>;
  speakStatus(text: string, language?: string): () => void;
}
const PRE_ROLL = 10; // 10 Silero v5 frames at 32ms, inclusive of the onset frame.
const MAX_UTTERANCE_FRAMES = 1750; // 56s, below the relay cap.
const BUFFER_LIMIT = 256 * 1024;
const PAUSE_GRACE_MS = 120_000;
const PING_TIMEOUT_MS = 65_000;
const STATUS_TIMEOUT_MS = 8_000;
const ACK_WINDOW = 64;

interface Utterance {
  id: string;
  frames: Float32Array[];
  count: number;
  finishing: boolean;
  discarded: boolean;
  final?: string;
  language?: string;
  echoReference?: string;
  bargeTarget?: Turn;
}
interface Turn {
  id: string;
  seq: number;
  status: boolean;
  inputs: Set<string>;
  acpTurnId: string;
  launchEpoch: string;
  replyId: string;
  raw: string;
  heard: number;
  segments: Map<string, { revision: number; text: string }>;
  cancelled: boolean;
  final: boolean;
  playbackDone: boolean;
}
interface Run {
  target: CallTarget;
  playback: CallPlayback;
  abort: AbortController;
  focus?: CallFocus;
  acquisition?: ReturnType<CallEnvironment['acquire']>;
  socket?: WebSocket;
  capture?: Capture;
  captureAbort?: AbortController;
  connectionPending?: boolean;
  codec?: string;
  ready: boolean;
  pausedAt?: number;
  timer?: ReturnType<typeof setTimeout>;
  watchdog?: ReturnType<typeof setTimeout>;
  statusTimer?: ReturnType<typeof setTimeout>;
  statusCancel?: () => void;
  statusQueue: string[];
  ttsUnavailable: boolean;
  wakeFailed: boolean;
  sawWake: boolean;
  up: number;
  down: number;
  turnSeq: number;
  turn?: Turn;
  segment?: { id: string; text: string };
  played: boolean;
  ring: Float32Array[];
  speech?: Utterance;
  held: boolean;
  heard?: { interrupted_reply_id: string; heard_until: number };
  sent: Set<string>;
  pending: ReplyObservation[];
  resolved: Set<string>;
  finalized: Set<string>;
  completedReplies: Set<string>;
  interrupted: Map<string, number>;
  work: Promise<void>;
  opus: boolean;
  cancelWork?: Promise<unknown>;
  typed: Set<string>;
  profile: VoiceProfile;
}
const NO_HEARD = new Map<string, number>();
export const EMPTY_CALL: CallSnapshot = { heard: NO_HEARD };
const id = () => crypto.randomUUID();

function statusCaption(event: any, fallback: string, sawWake: boolean, language?: string) {
  const name = event.agent || fallback;
  const model = [event.provider, event.model].filter(Boolean).join(' ');
  const error = event.error ? ' (' + event.error + ')' : '';
  const hindi = /^(?:hi)(?:-|$)/i.test(language && language !== 'auto' ? language : navigator.language);
  if (hindi) {
    const identity = [name, event.machine ? '— ' + event.machine + ' पर' : '', model].filter(Boolean).join(' ');
    if (event.phase === 'waking') return identity + ' को शुरू कर रहे हैं।';
    if (event.phase === 'failed') return name + ' शुरू नहीं हुआ' + error + '। फिर कोशिश करें।';
    return sawWake ? 'तैयार है।' : identity + ' से जुड़ गए हैं।';
  }
  const identity = [name, event.machine ? 'on ' + event.machine : '', model].filter(Boolean).join(' ');
  if (event.phase === 'waking') return 'Waking up ' + identity + '.';
  if (event.phase === 'failed') return 'Could not start ' + name + error + '. Try again.';
  return sawWake ? 'Ready.' : 'Connected to ' + identity + '.';
}
const word = /[\p{L}\p{N}]+/gu;
function tokens(text: string): string[] { return text.toLocaleLowerCase().match(word) ?? []; }
function realSpeech(text: string, reply: string): boolean {
  const words = tokens(text);
  if (!words.length) return false;
  const candidate = words.join(' ');
  const reference = ' ' + tokens(reply).join(' ') + ' ';
  if (reference.includes(' ' + candidate + ' ')) return false;
  return words.some(value => !/^(?:um+|uh+|hmm+|mm+|ah+|erm+)$/.test(value));
}

export class CallManager {
  private state = EMPTY_CALL;
  private listeners = new Set<() => void>();
  private run?: Run;
  private releasePending?: Promise<void>;
  constructor(private readonly env: CallEnvironment) {}
  subscribe = (listener: () => void) => { this.listeners.add(listener); return () => { this.listeners.delete(listener); }; };
  snapshot = () => this.state;
  private update(value: Partial<CallSnapshot>) {
    this.state = { ...this.state, ...value };
    for (const listener of this.listeners) listener();
  }
  private view(r: Run, value: Partial<Active>) {
    if (this.run === r && this.state.active) this.update({ active: { ...this.state.active, ...value } });
  }
  private isCurrent(r: Run, socket?: WebSocket) {
    return r === this.run && !r.abort.signal.aborted && (!socket || r.socket === socket);
  }
  private error(r: Run, text: string) {
    if (this.isCurrent(r)) this.update({ error: { target: r.target, text } });
  }
  private setPhase(r: Run) {
    const state = r.pausedAt ? 'paused' : !r.ready ? 'waking' : r.played ? 'speaking' :
      r.speech?.finishing || r.sent.size > 0 ? 'thinking' : 'listening';
    this.view(r, { state });
  }

  async start(target: CallTarget, profile: VoiceProfile, choice?: 'move' | 'replace') {
    const conflict = this.state.conflict;
    if (this.run && !choice) return;
    if (choice && !conflict) return;
    this.update({ conflict: undefined, error: undefined });
    if (this.run) this.dispose(this.run, false);
    let r!: Run;
    let playback: CallPlayback;
    try {
      playback = this.env.playback(playing => {
        if (this.run === r) { r.played = playing; this.setPhase(r); }
      });
    } catch {
      this.update({ error: { target, text: 'Audio playback is unavailable in this browser.' } });
      return;
    }
    r = { target, playback, abort: new AbortController(), ready: false, statusQueue: [], ttsUnavailable: false,
      wakeFailed: false, sawWake: false, up: 0, down: 0, turnSeq: 0, played: false, ring: [], held: false,
      sent: new Set(), pending: [], resolved: new Set(), finalized: new Set(), completedReplies: new Set(), interrupted: new Map(), work: Promise.resolve(),
      opus: false, profile, typed: new Set() };
    this.run = r;
    this.update({ active: { target, since: Date.now(), state: 'waking', muted: false, caption: '', analyser: playback.analyser } });
    try {
      if (choice === 'move' && conflict && target.agentId !== conflict.focus.agent_instance_id) {
        const resolved = await this.env.resolveTarget(conflict.focus);
        if (!resolved) throw new Error('The active call’s conversation is unavailable.');
        if (!this.isCurrent(r)) return;
        target = r.target = resolved;
        this.view(r, { target });
      }
      // A redial must not race a preceding Hang up, including one whose
      // focus selection is still in flight.
      if (this.releasePending) await this.releasePending;
      if (!this.isCurrent(r)) return;
      const opus = this.env.supportsOpus().catch(() => false);
      r.acquisition = this.env.acquire(target, choice, conflict?.focus);
      const result = await r.acquisition;
      if (!this.isCurrent(r)) return;
      if (result.conflict) {
        this.dispose(r, false);
        this.update({ conflict: { target, focus: result.focus } });
        return;
      }
      r.focus = result.focus;
      r.opus = await opus;
      await this.attach(r);
    } catch (error) {
      this.error(r, error instanceof Error ? error.message : 'Could not start the call.');
      this.dispose(r, Boolean(r.focus));
    }
  }

  dismiss = () => this.update({ conflict: undefined, error: undefined });
  hangup = () => { if (this.run) this.dispose(this.run, true); };
  destroy = () => { if (this.run) this.dispose(this.run, false); };
  private send(r: Run, data: object | Uint8Array): boolean {
    if (!this.isCurrent(r) || r.socket?.readyState !== 1) return false;
    if (r.socket.bufferedAmount > BUFFER_LIMIT) { this.pause(r); return false; }
    try { r.socket.send(data instanceof Uint8Array ? data : JSON.stringify(data)); return true; }
    catch { this.pause(r); return false; }
  }
  private closeAttachment(r: Run) {
    clearTimeout(r.watchdog);
    clearTimeout(r.statusTimer);
    r.statusTimer = undefined;
    const socket = r.socket;
    r.socket = undefined;
    if (socket) { socket.onopen = socket.onclose = socket.onmessage = socket.onerror = null; socket.close(); }
    r.captureAbort?.abort();
    r.capture = undefined;
    r.captureAbort = undefined;
    r.playback.clear();
    r.playback.duck(false);
    r.statusCancel?.();
    r.statusCancel = undefined;
    r.statusQueue = [];
    r.segment = undefined;
    r.turn = undefined;
    r.ready = r.held = false;
    r.speech = undefined;
    r.ring = [];
    r.codec = undefined;
    r.sent.clear();
    r.finalized.clear();
    r.cancelWork = undefined;
    r.typed.clear();
    r.pending = [];
    r.up = r.down = r.turnSeq = 0;
  }
  private dispose(r: Run, hangup: boolean) {
    if (!this.isCurrent(r)) return;
    if (hangup && r.acquisition) {
      const work = r.acquisition.catch(() => undefined).then(async result => {
        if (result && !result.conflict) await this.env.release(result.focus);
      });
      this.releasePending = work;
      const clear = () => { if (this.releasePending === work) this.releasePending = undefined; };
      void work.then(clear, () => {
        clear();
        if (!this.run) this.update({ error: { target: r.target, text: 'Could not release the call. Try again when connected.' } });
      });
    }
    this.run = undefined;
    r.abort.abort();
    clearTimeout(r.timer);
    this.closeAttachment(r);
    r.playback.close();
    this.update({ active: undefined });
  }
  private pause(r: Run) {
    if (!this.isCurrent(r)) return;
    this.closeAttachment(r);
    r.pausedAt ??= Date.now();
    this.view(r, { caption: '' });
    this.setPhase(r);
    clearTimeout(r.timer);
    if (Date.now() - r.pausedAt >= PAUSE_GRACE_MS) {
      this.error(r, 'The call could not reconnect. Start a new call to try again.');
      this.dispose(r, false);
    } else r.timer = setTimeout(() => { void this.attach(r); }, 1250);
  }
  private watch(r: Run) {
    clearTimeout(r.watchdog);
    r.watchdog = setTimeout(() => this.pause(r), PING_TIMEOUT_MS);
  }
  private async attach(r: Run) {
    if (!this.isCurrent(r) || !r.focus || r.connectionPending) return;
    r.connectionPending = true;
    try {
      const socket = await this.env.connect(r.focus, r.opus);
      if (!this.isCurrent(r)) { socket.close(); return; }
      r.socket = socket;
      socket.binaryType = 'arraybuffer';
      socket.onopen = () => {
        if (!this.isCurrent(r, socket)) return;
        this.watch(r);
      };
      socket.onclose = () => {
        if (!this.isCurrent(r, socket)) return;
        if (r.wakeFailed) {
          if (r.ttsUnavailable) this.speakFallback(r, this.state.active?.caption ?? '');
          this.finishFailed(r);
        } else this.pause(r);
      };
      socket.onmessage = event => {
        if (!this.isCurrent(r, socket)) return;
        if (typeof event.data === 'string') this.control(r, event.data);
        else if (event.data instanceof ArrayBuffer) this.audio(r, event.data);
      };
      this.watch(r);
    } catch { this.pause(r); }
    finally { r.connectionPending = false; }
  }

  toggleMute = () => {
    const r = this.run;
    const active = this.state.active;
    if (!r || !active) return;
    const muted = !active.muted;
    this.view(r, { muted });
    r.capture?.mute(muted);
    if (muted) {
      r.ring = [];
      r.held = false;
      if (r.speech) { r.speech.discarded = true; r.speech.finishing = true; r.speech.frames = []; }
      r.playback.duck(false);
    }
    this.send(r, { type: muted ? 'mute' : 'unmute' });
  };
  private ensureCapture(r: Run) {
    if (!this.isCurrent(r) || !r.ready || !r.codec || r.captureAbort) return;
    const abort = new AbortController();
    r.captureAbort = abort;
    const events: CaptureEvents = {
      frame: frame => { if (r.captureAbort === abort) this.frame(r, frame); },
      start: () => { if (r.captureAbort === abort) this.speechStart(r); },
      end: valid => { if (r.captureAbort === abort) void this.speechEnd(r, valid); },
      lost: () => { if (r.captureAbort === abort) this.pause(r); },
    };
    void this.env.capture(events, r.profile.vad ?? {}, abort.signal).then(capture => {
      if (!this.isCurrent(r) || r.captureAbort !== abort || abort.signal.aborted) capture.close();
      else { r.capture = capture; capture.mute(Boolean(this.state.active?.muted)); }
    }).catch(() => {
      if (!abort.signal.aborted && this.isCurrent(r)) {
        this.error(r, 'Could not start the microphone. Check microphone permissions and try again.');
        this.dispose(r, true);
      }
    });
  }
  private frame(r: Run, frame: Float32Array) {
    if (!this.isCurrent(r) || !r.ready || this.state.active?.muted) return;
    r.ring.push(frame);
    if (r.ring.length > PRE_ROLL) r.ring.shift();
    const current = r.speech;
    if (!current || current.finishing) return;
    if (++current.count >= MAX_UTTERANCE_FRAMES) { void this.speechEnd(r, true); return; }
    if (r.codec === 'ogg-opus') current.frames.push(frame);
    else this.sendAudio(r, pcm16(frame));
  }
  private sendAudio(r: Run, bytes: Uint8Array) {
    for (let i = 0; i < bytes.length; i += FRAME_BYTES) {
      if (!this.send(r, audioFrame(r.up, bytes.subarray(i, i + FRAME_BYTES)))) break;
      r.up++;
    }
  }
  private speechStart(r: Run) {
    if (!this.isCurrent(r) || !r.ready || this.state.active?.muted) return;
    r.held = true;
    if (r.played && r.turn && !r.turn.status) r.playback.duck(true);
    if (r.speech) return;
    const speech: Utterance = { id: id(), frames: [], count: 0, finishing: false, discarded: false,
      echoReference: r.played ? r.turn?.raw : undefined, bargeTarget: r.played ? r.turn : undefined };
    if (!this.send(r, { type: 'speech.start', utterance_id: speech.id })) return;
    r.speech = speech;
    if (r.codec === 'ogg-opus') speech.frames = [...r.ring];
    else for (const frame of r.ring) this.sendAudio(r, pcm16(frame));
  }
  private async speechEnd(r: Run, valid: boolean) {
    r.held = false;
    const speech = r.speech;
    if (!speech || speech.finishing) { r.playback.duck(false); return; }
    const capture = r.captureAbort;
    speech.finishing = true;
    speech.discarded = !valid;
    this.setPhase(r);
    try {
      if (valid && speech.frames.length && capture) {
        const pages = await this.env.encodeOpus(speech.frames, capture.signal);
        const clip = new Uint8Array(pages.reduce((size, page) => size + page.length, 0));
        let offset = 0;
        for (const page of pages) { clip.set(page, offset); offset += page.length; }
        const batch = 4 * FRAME_BYTES;
        for (let i = 0; i < clip.length; i += batch) {
          if (!this.isCurrent(r) || r.speech !== speech || speech.discarded) return;
          this.sendAudio(r, clip.subarray(i, i + batch));
          if (i + batch < clip.length) await new Promise<void>(resolve => setTimeout(resolve, 16));
        }
      }
    } catch { speech.discarded = true; this.error(r, 'Could not encode this utterance.'); }
    finally { speech.frames = []; }
    if (this.isCurrent(r) && r.speech === speech && !this.state.active?.muted) {
      this.send(r, { type: speech.discarded ? 'speech.discard' : 'speech.end', utterance_id: speech.id });
    }
    if (speech.discarded) r.playback.duck(false);
  }
  private confirm(r: Run, speech: Utterance, text: string): boolean {
    const turn = speech.bargeTarget;
    if (!realSpeech(text, speech.echoReference || '')) return false;
    if (!turn || turn !== r.turn || turn.status || turn.cancelled || !r.played) return true;
    if (!realSpeech(text, turn.raw)) return false;
    turn.cancelled = true;
    r.heard = { interrupted_reply_id: turn.replyId, heard_until: turn.heard };
    for (const input of turn.inputs) {
      r.interrupted.set(input, turn.heard);
      if (r.interrupted.size > ACK_WINDOW) r.interrupted.delete(r.interrupted.keys().next().value!);
    }
    this.rememberHeard(turn.replyId, turn.heard);
    r.playback.clear();
    r.playback.duck(false);
    this.send(r, { type: 'barge_in', stage: 'confirm', turn_id: turn.id, turn_seq: turn.seq });
    // Queued PCM can outlive model generation. Only a live, observed
    // ACP turn can be cancelled, and its server handle is always required.
    if (this.isCurrent(r) && !turn.final && turn.acpTurnId && turn.launchEpoch) {
      r.cancelWork = this.env.cancel(r.target.agentId, { turnId: turn.acpTurnId, launchEpoch: turn.launchEpoch })
        .catch(() => this.error(r, 'Could not stop the previous agent turn.'));
    }
    this.drainReplies(r);
    return true;
  }
  private rememberHeard(replyId: string, heard: number) {
    if (!replyId) return;
    const values = new Map(this.state.heard);
    values.set(replyId, heard);
    if (values.size > ACK_WINDOW) values.delete(values.keys().next().value!);
    this.update({ heard: values });
  }

  typed(conversationId: string): VoiceInput | undefined {
    const r = this.run;
    if (!r?.ready || r.target.conversationId !== conversationId || r.wakeFailed) return;
    const utterance_id = id();
    r.typed.add(utterance_id);
    if (r.typed.size > ACK_WINDOW) r.typed.delete(r.typed.values().next().value!);
    return { utterance_id, source: 'typed' };
  }
  register(conversationId: string, voice: VoiceInput, messageId: string) {
    const r = this.run;
    if (!r?.ready || r.target.conversationId !== conversationId || !messageId || r.resolved.has(messageId)) return;
    if (voice.source === 'typed' && !r.typed.delete(voice.utterance_id)) return;
    r.sent.add(messageId);
    if (r.sent.size > ACK_WINDOW) r.sent.delete(r.sent.values().next().value!);
    if (voice.interrupted_reply_id === r.heard?.interrupted_reply_id) r.heard = undefined;
    this.setPhase(r);
    if (r.statusTimer) return;
    const ready = r.pending.filter(item => item.inputIds.includes(messageId));
    r.pending = r.pending.filter(item => !item.inputIds.includes(messageId));
    for (const item of ready) this.observe(item);
  }
  private async submit(r: Run, speech: Utterance) {
    const text = speech.final?.trim();
    if (!text || speech.discarded || !this.confirm(r, speech, text)) return;
    const socket = r.socket;
    r.playback.duck(false);
    const voice: VoiceInput = { utterance_id: speech.id, source: 'call', ...r.heard,
      ...(speech.language ? { language: speech.language } : {}) };
    try {
      await r.cancelWork;
      if (!socket || !this.isCurrent(r, socket)) return;
      const mid = await this.env.send(r.target, text, voice, r.captureAbort?.signal ?? r.abort.signal);
      if (this.isCurrent(r, socket)) this.register(r.target.conversationId, voice, mid);
    } catch { this.error(r, 'The transcript could not be sent.'); }
  }

  observe = (event: ReplyObservation) => {
    const r = this.run;
    if (!r?.ready || r.target.conversationId !== event.conversationId || !event.inputIds.length) return;
    if (r.completedReplies.has(event.messageId)) return;
    const belongsHere = () => event.inputIds.some(input => r.sent.has(input));
    if (!belongsHere() || r.statusTimer) { this.deferReply(r, event); return; }
    const socket = r.socket;
    r.work = r.work.then(async () => {
      if (!socket || !this.isCurrent(r, socket) || !belongsHere() || r.completedReplies.has(event.messageId)) return;
      const root = event.turnId?.replace(/:s\d+$/, '') ?? '';
      const previous = r.turn;
      const same = previous && !previous.status &&
        (Boolean(root && previous.acpTurnId === root) ||
          event.messageId === previous.replyId || event.inputIds.some(id => previous.inputs.has(id)));
      if (same) for (const id of event.inputIds) previous.inputs.add(id);
      const inputs = same ? previous.inputs : event.inputIds;

      if (!event.turnId) {
        for (const id of inputs) {
          const heard = r.interrupted.get(id);
          if (heard !== undefined) { this.rememberHeard(event.messageId, heard); break; }
        }
        if ((same && (previous.cancelled || previous.final)) || [...inputs].some(id => r.finalized.has(id))) {
          this.finishReply(r, event.messageId, inputs);
          return;
        }
      }
      if (previous && !previous.status && !same && !previous.cancelled && !previous.playbackDone) {
        this.deferReply(r, event);
        return;
      }
      if (same && (previous.cancelled || previous.final)) return;
      const text = event.sealed ? await this.env.decrypt(event.sealed) : '';
      if (!this.isCurrent(r, socket)) return;
      const turn = r.turn === previous && same ? previous : this.newTurn(r, event.inputIds, event.messageId, false, root, event.launchEpoch);
      if (turn.cancelled || turn.final) return;
      if (event.turnId) {
        if (root === turn.acpTurnId && event.launchEpoch) turn.launchEpoch = event.launchEpoch;
        const old = turn.segments.get(event.messageId);
        if (old && (event.revision ?? 0) <= old.revision) return;
        if (old && !text.startsWith(old.text)) return;
        turn.segments.set(event.messageId, { revision: event.revision ?? 0, text });
        this.sendText(r, turn, text.slice(old?.text.length ?? 0), event.final);
        if (event.final) for (const id of turn.inputs) this.remember(r.finalized, id);
      } else {
        turn.replyId = event.messageId;
        if (text.startsWith(turn.raw)) {
          this.sendText(r, turn, text.slice(turn.raw.length), true);
        } else {
          // Without a stable overlap we cannot splice the new text into
          // already-played speech. Leave the authoritative reply in chat.
          this.error(r, 'The final reply differed from the streamed text. Read the complete reply in chat.');
          this.sendText(r, turn, '', true);
        }
        this.finishReply(r, event.messageId, turn.inputs);
      }
    }).catch(() => {});
  };
  private deferReply(r: Run, event: ReplyObservation) {
    if (r.completedReplies.has(event.messageId) || event.inputIds.every(value => r.resolved.has(value))) return;
    // Fast output can precede the normal POST ack or the previous turn's playback tail.
    r.pending = [...r.pending.filter(item => item.messageId !== event.messageId ||
      item.turnId !== event.turnId || (item.revision ?? 0) > (event.revision ?? 0)), event].slice(-ACK_WINDOW);
  }
  private drainReplies(r: Run) {
    const ready = r.pending.filter(item => item.inputIds.some(input => r.sent.has(input)));
    r.pending = r.pending.filter(item => !ready.includes(item));
    for (const item of ready) this.observe(item);
  }
  private remember(ids: Set<string>, id: string) {
    ids.add(id);
    if (ids.size > ACK_WINDOW) ids.delete(ids.values().next().value!);
  }
  private finishReply(r: Run, messageId: string, inputs: Iterable<string>) {
    this.remember(r.completedReplies, messageId);
    this.resolve(r, inputs);
  }
  private resolve(r: Run, inputs: Iterable<string>) {
    // A reply can reach us before the HTTP acknowledgement for every input
    // in the batch. Remember all of them during the normal ack window.
    for (const input of inputs) {
      r.sent.delete(input);
      r.finalized.delete(input);
      r.interrupted.delete(input);
      this.remember(r.resolved, input);
    }
    this.setPhase(r);
  }
  private newTurn(r: Run, inputs: readonly string[], replyId: string, status: boolean, acpTurnId = '', launchEpoch = ''): Turn {
    // Relay switches to the newer sequence. Buffered audio from the older one
    // is only kept for status transitions, where the same audio queue is intentional.
    if (r.turn && !r.turn.status) r.playback.clear();
    clearTimeout(r.statusTimer);
    r.segment = undefined;
    return r.turn = { id: id(), seq: ++r.turnSeq, inputs: new Set(inputs), acpTurnId, launchEpoch, replyId, status, raw: '', heard: 0,
      cancelled: false, final: false, playbackDone: false, segments: new Map() };
  }
  private sendText(r: Run, turn: Turn, delta: string, final: boolean) {
    turn.raw += delta;
    turn.final = final;
    // At most 4 KB UTF-8 on the wire. Use code point boundaries.
    const chars = Array.from(delta);
    const chunk = 900;
    if (!chars.length && !final) return;
    for (let i = 0; i < Math.max(1, chars.length); i += chunk) {
      if (!this.send(r, { type: 'tts.text', turn_id: turn.id, turn_seq: turn.seq,
        text: chars.slice(i, i + chunk).join(''), final: final && i + chunk >= chars.length })) break;
    }
  }
  private audio(r: Run, frame: ArrayBuffer) {
    if (frame.byteLength <= 5 || frame.byteLength > 5 + FRAME_BYTES) return;
    const view = new DataView(frame);
    if (view.getUint8(0) !== 2 || view.getUint32(1) !== r.down) { this.pause(r); return; }
    r.down++;
    const turn = r.turn;
    if (!r.segment || !turn || turn.cancelled) return;
    if (!r.playback.push(new Uint8Array(frame, 5))) this.playbackOverflow(r, turn);
  }
  private playbackOverflow(r: Run, turn: Turn) {
    // Fail the complete spoken turn. Never resume at a later segment, and
    // invalidate playback markers before clearing the queue.
    turn.cancelled = true;
    r.segment = undefined;
    r.playback.clear();
    r.playback.duck(false);
    this.error(r, turn.status
      ? 'Status audio playback could not keep up.'
      : 'Audio playback could not keep up. Read the complete reply in chat.');
    this.send(r, { type: 'tts.cancel', turn_id: turn.id, turn_seq: turn.seq });
    if (turn.status) this.statusNext(r);
    else { this.resolve(r, turn.inputs); this.drainReplies(r); }
  }
  private statusNext(r: Run) {
    clearTimeout(r.statusTimer);
    r.statusTimer = undefined;
    const text = r.statusQueue.shift();
    if (!text) {
      if (r.wakeFailed) this.finishFailed(r);
      else this.drainReplies(r);
      return;
    }
    if (r.ttsUnavailable) {
      this.speakFallback(r, text);
      if (r.wakeFailed) this.finishFailed(r);
      return;
    }
    this.sendText(r, this.newTurn(r, [], '', true), text, true);
    r.statusTimer = setTimeout(() => this.statusNext(r), STATUS_TIMEOUT_MS);
  }
  private speakFallback(r: Run, text: string) {
    r.statusCancel?.();
    r.statusCancel = this.env.speakStatus(text, r.profile.language);
  }
  private finishFailed(r: Run) {
    this.error(r, this.state.active?.caption || 'The agent did not start. Try again.');
    // A failed call ends in the relay. Do not cancel the last browser status line.
    if (r.ttsUnavailable) r.statusCancel = undefined;
    this.dispose(r, true);
  }
  private control(r: Run, raw: string) {
    let event: any;
    try { event = JSON.parse(raw); } catch { return; }
    switch (event?.type) {
      case 'ping': this.watch(r); this.send(r, { type: 'pong' }); break;
      case 'voice_tts_unavailable':
        r.ttsUnavailable = true;
        if (r.turn?.status) this.speakFallback(r, r.turn.raw);
        break;
      case 'voice_status': {
        const phase = event.phase;
        if (phase !== 'waking' && phase !== 'ready' && phase !== 'failed') break;
        const caption = statusCaption(event, r.target.name, r.sawWake, r.profile.language);
        r.sawWake ||= phase === 'waking';
        r.wakeFailed = phase === 'failed';
        this.view(r, { caption });
        r.statusQueue.push(caption);
        if (!r.statusTimer || r.ttsUnavailable) this.statusNext(r);
        if (phase === 'ready' && this.isCurrent(r)) {
          r.ready = true;
          r.pausedAt = undefined;
          if (this.state.active?.muted) this.send(r, { type: 'mute' });
          this.setPhase(r);
          this.ensureCapture(r);
        }
        break;
      }
      case 'voice_codec':
        if (event.codec === 'pcm16' || event.codec === 'ogg-opus' && r.opus) {
          r.codec = event.codec;
          this.ensureCapture(r);
        }
        break;
      case 'voice_device_revoked':
        this.error(r, 'The call moved to another device.');
        this.dispose(r, false);
        break;
      case 'voice_call_state':
        if (event.state === 'ended') this.dispose(r, false);
        break;
      case 'transcript.partial':
        if (r.speech?.id === event.utterance_id && !r.speech?.discarded && typeof event.text === 'string') this.confirm(r, r.speech, event.text);
        break;
      case 'transcript.final':
        if (r.speech?.id === event.utterance_id && typeof event.text === 'string' && r.speech) {
          r.speech.final = event.text;
          r.speech.language = typeof event.language === 'string' ? event.language : undefined;
          if (!r.speech.discarded) r.speech.discarded = !this.confirm(r, r.speech, event.text);
        }
        break;
      case 'speech.ready':
      case 'speech.busy':
        if (r.speech && r.speech.id === event.utterance_id) {
          const speech = r.speech;
          r.speech = undefined;
          if (event.type === 'speech.ready') void this.submit(r, speech);
          else this.send(r, { type: 'speech.discard', utterance_id: speech.id });
          r.playback.duck(false);
          if (r.held) this.speechStart(r);
          this.setPhase(r);
        }
        break;
      case 'tts.segment':
        if (r.turn && !r.turn.cancelled && event.turn_seq === r.turn.seq && event.turn_id === r.turn.id) {
          r.segment = { id: event.segment_id, text: typeof event.text === 'string' ? event.text : '' };
        }
        break;
      case 'tts.segment.end':
        if (r.turn && event.turn_seq === r.turn.seq && event.turn_id === r.turn.id && r.segment?.id === event.segment_id) {
          const turn = r.turn;
          const text = typeof event.text === 'string' ? event.text : r.segment!.text;
          r.segment = undefined;
          r.playback.afterQueued(() => {
            if (this.run !== r || r.turn !== turn || turn.cancelled) return;
            if (!turn.status && text) {
              // Conservative boundary. Do not claim filtered or transformed text was heard.
              const index = turn.raw.indexOf(text, turn.heard);
              if (index >= 0) turn.heard = index + text.length;
            }
          });
        }
        break;
      case 'tts.turn.end':
        if (r.turn && event.turn_seq === r.turn.seq && event.turn_id === r.turn.id) {
          const turn = r.turn;
          r.playback.afterQueued(() => {
            if (this.run !== r || r.turn !== turn || turn.cancelled) return;
            turn.playbackDone = true;
            if (turn.status) this.statusNext(r);
            else this.drainReplies(r);
          });
        }
        break;
      case 'error':
        this.error(r, 'The speech service reported an error. Affected audio was not sent.');
        break;
    }
  }
}
