import type { VoiceSpeakerLock } from '../../api/voice';
import { reconnectBackoffMs } from '../../api/reconnectBackoff';
import type { CallPlayback, Capture, CaptureEvents } from './browserAudio';
import { DEFAULT_BARGE_IN_MS, MAX_BARGE_IN_MS, VAD_SAMPLE_RATE, type VadSettings } from './vadSettings';
import { buildConversationHash } from '../../utils/conversationUrl';
import { AUDIO_RATE, audioFrame, FRAME_BYTES, pcm16 } from './pcm';
import { callCommand, couldBeCallCommand, type CallCommand } from './callCommands';
import { bridgeVoiceError, shortProviderId, shortVoiceId, VoiceDiagnostics, type VoiceLog } from './diagnostics';
import { debugStack, VoiceDebugRecorder, type DebugFields, type VoiceDebugReport } from './debugReport';
import { embedSpeaker, speakerCosine, warmSpeakerModel } from './speakerEmbedding';
import { activeSeconds } from './speakerFeatures';
import { SPEAKER_DIM, SPEAKER_MIN_SECONDS, SPEAKER_MODEL, SPEAKER_THRESHOLD, SPEAKER_WINDOW_SECONDS } from './speakerModelConfig';

export interface CallTarget {
  agentId: string;
  conversationId: string;
  name: string;
  href: string;
  writeGeneration?: number;
  transferred?: boolean;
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
  conversation_id?: string;
  agent_name?: string;
}
export interface VoiceProfile {
  enabled: boolean;
  stt_provider_id: string;
  tts_provider_id: string;
  language?: string;
  // Older saved profiles can still carry this value. Calls always interrupt.
  interrupt_policy?: 'cancel' | 'queue';
  vad?: VadSettings;
  speaker_lock?: VoiceSpeakerLock;
}
export interface ReplyObservation {
  conversationId: string;
  inputIds: string[];
  messageId: string;
  sealed: string;
  // Durable replies omit turnId. Live IDs use the ACP root plus an optional segment suffix.
  turnId?: string;
  launchEpoch?: string;
  revision?: number;
  segmentComplete?: boolean;
  final: boolean;
  interrupted?: boolean;
}
type State = 'waking' | 'listening' | 'thinking' | 'speaking' | 'paused';
type TranscriptNotSentReason = 'no speech' | 'filtered as echo' | 'call muted' | 'transcription failed' | 'delivery failed';
export type TranscriptCaption =
  | { state: 'preview' | 'sending' | 'sent'; text: string }
  | { state: 'command'; text: 'Muted' | 'Unmuted' }
  | { state: 'not-sent'; reason: TranscriptNotSentReason }
  /** Walkie-talkie mode: what you said so far, kept until you say "over". */
  | { state: 'held'; text: string };
/** Why a saved Speaker lock enrollment cannot be used by this client. */
export type SpeakerEnrollmentProblem = 'missing embedding' | 'model mismatch' | 'dimension mismatch' | 'invalid threshold';
/**
 * Speaker lock feedback under the call controls. `rejected`: the lock ignored
 * an utterance (rate-limited, cleared on the next accepted one). `unusable`:
 * the enrollment cannot be used, so this call runs unlocked.
 */
export type SpeakerLockNotice =
  | { kind: 'rejected'; reason: 'below threshold' | 'speaker verification failed' }
  | { kind: 'unusable'; reason: SpeakerEnrollmentProblem };
export function speakerEnrollmentProblem(lock: VoiceSpeakerLock | undefined): SpeakerEnrollmentProblem | undefined {
  const threshold = lock?.threshold ?? SPEAKER_THRESHOLD;
  if (!lock?.embedding?.length) return 'missing embedding';
  if (lock.model !== SPEAKER_MODEL) return 'model mismatch';
  if (lock.dim !== SPEAKER_DIM || lock.embedding.length !== SPEAKER_DIM) return 'dimension mismatch';
  if (!Number.isFinite(threshold) || threshold <= 0 || threshold > 1) return 'invalid threshold';
}
interface Active {
  target: CallTarget;
  since: number;
  state: State;
  muted: boolean;
  caption: string;
  transcript?: TranscriptCaption;
  analyser?: AnalyserNode;
  /** Walkie-talkie mode: speech is held and sent when you say "over"; "over and out" also ends the call. */
  walkieTalkie?: boolean;
  /** Held speech has waited WALKIE_HINT_MS in silence: remind the user to say "over". */
  walkieHint?: boolean;
  speakerNotice?: SpeakerLockNotice;
}
export interface SpokenReply {
  conversationId: string;
  turnId: string;
  replyIds: readonly string[];
  chunks: readonly string[];
  heard: number;
  preview: boolean;
}
interface Conflict { target: CallTarget; focus: CallFocus }
export interface CallSnapshot {
  active?: Active;
  conflict?: Conflict;
  error?: { target: CallTarget; text: string; retrySpeech?: boolean };
  heard: ReadonlyMap<string, number>;
  debugging?: string;
  debugReport?: VoiceDebugReport;
}
interface StatusSpeechEvents {
  start(): void;
  end(): void;
  error(): void;
}
export interface CallEnvironment {
  deviceId: string;
  debugEnabled?(): boolean;
  playCommandCue?(command: CallCommand): void;
  capturingCommandCue?(): boolean;
  acquire(target: CallTarget, action?: 'move' | 'replace', expected?: CallFocus): Promise<{ focus: CallFocus; conflict: boolean }>;
  release(focus: CallFocus): Promise<void>;
  follow?(focus: CallFocus): Promise<CallFocus | undefined>;
  connect(focus: CallFocus, opus: boolean, signal: AbortSignal, debug?: boolean): Promise<WebSocket>;
  /** Jitter source for reconnect backoff, in [0, 1). Defaults to Math.random. */
  random?(): number;
  capture(events: CaptureEvents, settings: VadSettings, signal: AbortSignal, audioContext?: AudioContext, playbackReference?: AudioNode): Promise<Capture>;
  playback(playing: (playing: boolean) => void, log: VoiceLog): CallPlayback;
  supportsOpus(): Promise<boolean>;
  encodeOpus(frames: Float32Array[], signal: AbortSignal): Promise<Uint8Array[]>;
  speakerModel?: { warm: typeof warmSpeakerModel; embed: typeof embedSpeaker };
  speakerHoldMs?: number;
  send(target: CallTarget, text: string, voice: VoiceInput, signal: AbortSignal, focus?: CallFocus): Promise<string>;
  cancel(agentId: string, expected?: TurnHandle): Promise<unknown>;
  decrypt(sealed: string): Promise<string>;
  speakStatus(text: string, language: string | undefined, events: StatusSpeechEvents): () => void;
}
const PRE_ROLL = 10; // 10 Silero v5 frames at 32ms, inclusive of the onset frame.
const MAX_UTTERANCE_FRAMES = 1750; // 56s, below the relay cap.
const MAX_ENDED_SPEAKER_SEGMENTS = 3; // Keep one additional slot for live capture.
const BUFFER_LIMIT = 256 * 1024;
const PAUSE_GRACE_MS = 120_000;
// Paused calls retry with bounded exponential backoff (1.25s, 2.5s, 5s, 10s, then 15s),
// each delay jittered down by up to half (reconnectBackoffMs). A fixed short retry
// kept feeding Firefox's per-host WebSocket reconnect delay
// (network.websocket.delay-failed-reconnects).
const RECONNECT_BACKOFF = { baseMs: 1_250, maxMs: 15_000 };
const PING_TIMEOUT_MS = 65_000;
const STATUS_TIMEOUT_MS = 8_000;
const ACK_WINDOW = 64;
const DEBUG_REPLY_BUFFER_UNITS = 1024 * 1024;
const ECHO_TAIL_MS = 1500;
const TRANSCRIPT_RESULT_MS = 5000;
/** A Speaker lock rejection hint shows at most once per this interval, and for this long. */
export const SPEAKER_HINT_MS = 10_000;
/** Silence after held speech before the "say over" reminder. */
export const WALKIE_HINT_MS = 10_000;
const WALKIE_STORAGE_KEY = 'heimdall:voice:walkieTalkie';
function readWalkieTalkie(): boolean {
  try { return globalThis.localStorage?.getItem(WALKIE_STORAGE_KEY) === '1'; } catch { return false; }
}
const MAX_NATIVE_HYPOTHESIS_CHARS = 4096;

interface EchoOutput {
  sequence: number;
  text: string;
  hasStarted: () => boolean;
  browserSpeech?: boolean;
  until?: number;
}

interface Utterance {
  id: string;
  frames: Float32Array[];
  count: number;
  finishing: boolean;
  endSent?: boolean;
  discarded: boolean;
  nativeHypothesis?: string | null;
  final?: string;
  language?: string;
  echoOutput: Map<number, string>;
  legacyEcho?: string;
  confirmed?: boolean;
  speakerVerified?: boolean;
  diagnosticOutcome?: { state: Exclude<TranscriptCaption['state'], 'preview'>; reason?: TranscriptNotSentReason };
}
interface SpeakerCandidate {
  speech: Utterance;
  started: number;
  preRoll: number;
  onsetSamples: number;
  totalSamples: number;
  voicedThrough: number;
  nextCheck: number;
  checking?: boolean;
  ended?: boolean;
  overlap?: { turn: Turn; samples: number };
}
interface Turn {
  id: string;
  seq: number;
  status: boolean;
  inputs: Set<string>;
  acpTurnId: string;
  replyId: string;
  raw: string;
  heard: number;
  progress?: Pick<SpokenReply, 'chunks' | 'heard' | 'preview'>;
  replyIds: Set<string>;
  /** Live revision of the first streamed segment; only that segment is spoken before the durable final. */
  streamRevision?: number;
  /** The first streamed segment closed: later live text waits for the durable final. */
  streamClosed: boolean;
  cancelled: boolean;
  final: boolean;
  playbackDone: boolean;
  audioBytes: number;
}

function replyDebugFields(event: ReplyObservation, text: string): DebugFields {
  return {
    messageId: event.messageId, acpTurnId: event.turnId, revision: event.revision,
    final: event.final, segmentComplete: event.segmentComplete, text,
  };
}

function durableSuffix(turn: Turn, text: string, check?: (fields: DebugFields) => void): string | undefined {
  const { raw } = turn;
  const prefix = text.startsWith(raw);
  check?.({ check: 'durable_starts_with_streamed', streamed: raw, durable: text, result: prefix });
  if (prefix) return text.slice(raw.length);

  // Compare whitespace runs in place to keep the cut in the original durable
  // text. Only the edges may add or omit a whole run.
  const space = /\s/;
  let streamed = 0;
  let durable = 0;
  const traceOverlap = check && ((result: boolean, reason: string) =>
    check({ check: 'durable_overlap', streamedOffset: streamed, durableOffset: durable, result, reason }));
  while (streamed < raw.length) {
    const start = streamed;
    const durableStart = durable;
    while (streamed < raw.length && space.test(raw[streamed])) streamed++;
    while (durable < text.length && space.test(text[durable])) durable++;
    if ((start === streamed) !== (durableStart === durable) && start !== 0) {
      if (streamed === raw.length) {
        // A closed segment at the end is still the edge of the spoken prefix.
        // Punctuation can separate the continuation without a space. Keep it
        // in the suffix, but don't mistake an in-word joiner (e.g. passed-off)
        // for a boundary when it changes the word we already sent.
        const tail = text.slice(durable);
        if (tail && !/^\p{P}/u.test(tail)) { traceOverlap?.(false, 'missing punctuation'); return undefined; }
        if (/^[-‐‑'’\p{Pc}][\p{L}\p{M}\p{N}]/u.test(tail) &&
            /[\p{L}\p{M}\p{N}]$/u.test(raw.slice(0, start))) { traceOverlap?.(false, 'in-word joiner'); return undefined; }
      } else { traceOverlap?.(false, 'whitespace mismatch'); return undefined; }
    }
    if (streamed === raw.length) break;
    if (raw[streamed] !== text[durable]) { traceOverlap?.(false, 'different character'); return undefined; }
    streamed++;
    durable++;
  }
  traceOverlap?.(true, 'stable prefix');
  return text.slice(durable);
}
interface TurnHandle { turnId: string; launchEpoch: string }
interface StopRequest {
  expected?: TurnHandle;
  result?: Promise<boolean>;
  failed?: boolean;
}
interface ObservedTurn {
  turnId?: string;
  launchEpoch?: string;
  replyId?: string;
  final?: boolean;
}
interface DebugInterruption {
  reason: string;
  heard: number;
  turn?: { id: string; seq: number };
}
interface Run {
  target: CallTarget;
  debug?: VoiceDebugRecorder;
  debugRelaySeq?: { stt: number; tts: number };
  debugInterruptions?: Map<string, DebugInterruption>;
  debugReplies?: Set<string>;
  debugDecryptions?: WeakMap<ReplyObservation, Promise<string>>;
  debugPendingDecryptions?: { count: number; units: number };
  debugEarlyReplies?: ReplyObservation[];
  playback: CallPlayback;
  abort: AbortController;
  focus?: CallFocus;
  acquisition?: ReturnType<CallEnvironment['acquire']>;
  socket?: WebSocket;
  capture?: Capture;
  captureAbort?: AbortController;
  attachment?: AbortController;
  activation?: symbol;
  wakeLock?: WakeLockSentinel;
  wakeRequest?: symbol;
  codec?: string;
  ready: boolean;
  muted: boolean;
  muteRevision: number;
  pausedAt?: number;
  /** Reconnect attempts scheduled since the call was last ready; drives the backoff. */
  reconnectAttempts: number;
  timer?: ReturnType<typeof setTimeout>;
  watchdog?: ReturnType<typeof setTimeout>;
  statusTimer?: ReturnType<typeof setTimeout>;
  statusQueue: string[];
  transferCue?: string;
  ttsUnavailable: boolean;
  wakeFailed: boolean;
  sawWake: boolean;
  up: number;
  down: number;
  turnSeq: number;
  turn?: Turn;
  segment?: { id: string; text: string; sequence: number; hasStarted?: () => boolean;
    receivedAudio?: boolean; progressIndex?: number };
  played: boolean;
  ring: Float32Array[];
  speech?: Utterance;
  speakerCandidate?: SpeakerCandidate;
  endedSpeakerSegments?: SpeakerCandidate[];
  transcriptUtterance?: string;
  transcriptTimer?: ReturnType<typeof setTimeout>;
  recentOutput: EchoOutput[];
  outputSeq: number;
  held: boolean;
  overlap?: { turn: Turn; samples: number; confirmed?: boolean };
  heard?: { interrupted_reply_id: string; heard_until: number };
  sent: Set<string>;
  pending: ReplyObservation[];
  resolved: Set<string>;
  finalized: Set<string>;
  completedReplies: Set<string>;
  interrupted: Map<string, number>;
  observed: Map<string, ObservedTurn>;
  agentBusy?: boolean;
  stoppedBusy?: boolean;
  work: Promise<void>;
  opus: boolean;
  stop?: StopRequest;
  posting: Map<string, { interrupted: boolean; debugInterruptionReason?: string; deliveredInput?: string; earlyInputs?: readonly string[] }>;
  retrySpeech?: { speech: Utterance; text: string };
  profile: VoiceProfile;
  /** Walkie-talkie mode: final transcripts not sent yet. */
  walkieHeld: string[];
  walkieTimer?: ReturnType<typeof setTimeout>;
  /** When the Speaker lock rejection hint last appeared (performance.now()). */
  speakerHintAt?: number;
  speakerHintTimer?: ReturnType<typeof setTimeout>;
}
function withoutSpeakerLock(profile: VoiceProfile): VoiceProfile {
  return profile.speaker_lock ? { ...profile, speaker_lock: { ...profile.speaker_lock, enabled: false } } : profile;
}
const NO_HEARD = new Map<string, number>();
export const EMPTY_CALL: CallSnapshot = { heard: NO_HEARD };
const id = () => crypto.randomUUID();

function statusCaption(event: any, fallback: string, sawWake: boolean, language?: string) {
  const name = event.agent || fallback;
  const model = [event.provider, event.model].filter(Boolean).join(' ');
  const error = event.error ? ' (' + event.error + ')' : '';
  const hindi = /^(?:hi)(?:-|$)/i.test(language && language !== 'auto' ? language : navigator.language);
  if (event.error === 'transfer_target_unavailable') {
    return hindi ? name + ' अब कॉल के लिए उपलब्ध नहीं है।' : name + ' is no longer available for the call.';
  }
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
function speechServiceError(code: string): string {
  switch (code) {
    case 'voice_stt_invalid_response': return 'The transcription service returned an unreadable response. Affected audio was not sent.';
    case 'voice_stt_response_limit': return 'The transcription response was too large. Affected audio was not sent.';
    case 'voice_speech_invalid_response': return 'The speech service returned an unreadable response.';
    case 'voice_speech_response_limit': return 'The speech service response was too large.';
    case 'voice_speech_connection_failed': return 'Could not reach the speech service.';
    case 'voice_speech_timeout': return 'The speech service timed out.';
    case 'voice_stt_timeout':
    case 'voice_realtime_timeout': return 'The transcription service timed out. Affected audio was not sent.';
    case 'voice_realtime_commit_failed':
    case 'voice_realtime_provider_error': return 'The transcription service could not finish processing the recording. Affected audio was not sent.';
    case 'voice_elevenlabs_commit_throttled': return 'ElevenLabs could not finish the recording yet. Wait a moment and try again.';
    case 'voice_elevenlabs_insufficient_audio_activity': return 'ElevenLabs did not detect enough speech. Affected audio was not sent.';
    case 'voice_stt_connection_failed': return 'Could not reach the transcription service. Affected audio was not sent.';
    case 'voice_transcript_limit': return 'The transcription was too long. Affected audio was not sent.';
    case 'voice_utterance_limit': return 'The recording was too long. Affected audio was not sent.';
    case 'voice_audio_outside_utterance': return 'The call received audio outside the recording window. It was not sent.';
    case 'voice_bridge_closed':
    case 'voice_bridge_disconnected': return 'The call lost its connection to the speech bridge.';
    case 'voice_backpressure': return 'The speech bridge could not keep up with the call audio.';
    case 'voice_tts_connection_failed': return 'Could not reach the reply playback service.';
    case 'voice_tts_timeout': return 'Reply playback timed out.';
    case 'voice_tts_failed':
    case 'voice_tts_worker_unavailable': return 'The reply could not be played.';
    case 'voice_stt_failed': return 'Transcription failed. Affected audio was not sent.';
    case 'voice_tts_queue_full': return 'Speech playback is backed up. Some reply audio was not played.';
    case 'voice_tts_text_limit': return 'The reply was too long for speech playback.';
    case 'voice_elevenlabs_provider_error': return 'ElevenLabs could not process call audio.';
  }
  // The caller supplies an allowlisted classification, never the wire value.
  return `Call audio could not be processed. Try again. (${code})`;
}
const word = /[\p{L}\p{M}\p{N}]+/gu;
function words(text: string) { return Array.from(text.matchAll(word)); }

/**
 * Walkie-talkie ending: "over" or "over and out" as the LAST words (case and
 * punctuation ignored). body is the text before it, punctuation trimmed.
 */
export function walkieEnding(text: string): { body: string; end: 'over' | 'out' | null } {
  const trimmed = text.trim();
  const m = trimmed.match(/^(.*?)[\s,.;:!?-]*\bover(?:[\s,.;:!?-]+and[\s,.;:!?-]+out)?[\s,.;:!?]*$/isu);
  if (!m) return { body: trimmed, end: null };
  const out = /\band[\s,.;:!?-]+out[\s,.;:!?]*$/iu.test(trimmed);
  return { body: m[1].replace(/[\s,;:-]+$/u, '').trim(), end: out ? 'out' : 'over' };
}
function signature(token: RegExpMatchArray) { return token[0].normalize('NFC').toLowerCase(); }

function withoutEcho(text: string, references: string[]): string {
  const candidate = words(text);
  if (!candidate.length) return '';
  const tokens = candidate.map(signature);
  let best: { start: number; length: number } | undefined;
  for (const reference of references) {
    const spoken = words(reference).map(signature);
    // Single-row longest common substring. Joining adjacent segments must
    // not make a repeated word run take cubic time on phones.
    const matches = new Uint32Array(spoken.length + 1);
    for (const [end, token] of tokens.entries()) {
      for (let j = spoken.length - 1; j >= 0; j--) {
        const length = matches[j + 1] = token === spoken[j] ? matches[j] + 1 : 0;
        if (length === tokens.length) return '';
        // Short overlaps are common in real requests. Strip only a
        // recognizable span, preserving the user's words on either side.
        const start = end - length + 1;
        if (length >= 3 && (!best || length > best.length || length === best.length && start < best.start)) {
          best = { start, length };
        }
      }
    }
  }
  const clean = best ? [
    best.start ? text.slice(0, candidate[best.start].index).trimEnd() : '',
    best.start + best.length < candidate.length ? text.slice(candidate[best.start + best.length].index) : '',
  ].filter(Boolean).join(' ') : text;
  return words(clean).some(token => !/^(?:um+|uh+|hmm+|mm+|ah+|erm+)$/.test(signature(token))) ? clean.trim() : '';
}

export class CallManager {
  private state = EMPTY_CALL;
  private readonly diagnostics = new VoiceDiagnostics();
  diagnosticsText = () => this.diagnostics.text();
  private listeners = new Set<() => void>();
  // Playback markers only repaint the message, not the call controls or list.
  private spokenReply?: SpokenReply;
  private spokenReplyListeners = new Set<() => void>();
  private run?: Run;
  private publishedDebug?: VoiceDebugRecorder;
  private releasePending?: Promise<void>;
  // The failed-wake cue may outlive its run while the error is shown.
  private statusCancel?: () => void;
  private foreground = true;
  private walkieTalkie = readWalkieTalkie();
  constructor(private readonly env: CallEnvironment) {}

  /** Walkie-talkie mode (kept across calls): hold speech until "over"; "over and out" ends the call. */
  setWalkieTalkie = (on: boolean) => {
    this.walkieTalkie = on;
    try { globalThis.localStorage?.setItem(WALKIE_STORAGE_KEY, on ? '1' : '0'); } catch { /* storage unavailable */ }
    const r = this.run;
    if (!r) return;
    if (!on && r.walkieHeld.length) {
      // Turning it off sends nothing held: the user never said "over".
      r.walkieHeld = [];
      clearTimeout(r.walkieTimer);
      this.clearTranscript(r);
    }
    this.view(r, { walkieTalkie: on, walkieHint: false });
  };
  subscribe = (listener: () => void) => { this.listeners.add(listener); return () => { this.listeners.delete(listener); }; };
  snapshot = () => this.state;
  spokenReplySnapshot = () => this.spokenReply;
  subscribeSpokenReply = (listener: () => void) => {
    this.spokenReplyListeners.add(listener);
    return () => { this.spokenReplyListeners.delete(listener); };
  };
  private showSpokenReply(r?: Run, turn?: Turn) {
    const previous = this.spokenReply;
    const progress = turn?.progress;
    if (r && turn && progress) {
      if (previous?.turnId === turn.id && previous.chunks === progress.chunks &&
          previous.heard === progress.heard && previous.preview === progress.preview &&
          previous.replyIds.length === turn.replyIds.size) return;
      this.spokenReply = { conversationId: r.target.conversationId, turnId: turn.id,
        replyIds: [...turn.replyIds], ...progress };
    } else {
      if (!previous) return;
      this.spokenReply = undefined;
    }
    for (const listener of this.spokenReplyListeners) listener();
  }
  private queueSpokenChunk(r: Run, turn: Turn, segment: NonNullable<Run['segment']>) {
    if (turn.status || turn.cancelled || turn.playbackDone || !segment.receivedAudio) return;
    const text = segment.text.trim();
    const previous = turn.progress;
    if (segment.progressIndex === undefined) {
      if (!text) return;
      const chunks = previous?.chunks ?? [];
      segment.progressIndex = chunks.length;
      turn.progress = { chunks: [...chunks, text], heard: previous?.heard ?? 0, preview: previous?.preview ?? true };
    } else {
      if (!previous || previous.chunks[segment.progressIndex] === text) return;
      // The end marker can provide text unavailable in the start marker.
      const chunks = [...previous.chunks];
      chunks[segment.progressIndex] = text;
      turn.progress = { ...previous, chunks };
    }
    this.showSpokenReply(r, turn);
  }
  readDebugReport = () => this.run?.debug?.snapshot() ?? this.state.debugReport;
  dismissDebugReport = () => {
    this.publishedDebug = undefined;
    this.update({ debugReport: undefined });
  };
  private update(value: Partial<CallSnapshot>) {
    this.state = { ...this.state, ...value };
    for (const listener of this.listeners) listener();
  }
  private view(r: Run, value: Partial<Active>) {
    const active = this.state.active;
    if (this.run !== r || !active) return;
    if (value.state && value.state !== active.state) {
      this.log(r, 'log', 'call.phase', { from: active.state, to: value.state });
    }
    this.update({ active: { ...active, ...value } });
  }
  private isCurrent(r: Run, socket?: WebSocket) {
    return r === this.run && !r.abort.signal.aborted && (!socket || r.socket === socket);
  }
  private log(r: Run, level: Parameters<VoiceLog>[0], event: string, values?: Parameters<VoiceLog>[2], cause?: unknown) {
    if (level === 'warn' && event !== 'call.error') {
      r.debug?.add('warning', { ...values, code: event, message: values?.detail ?? event.replaceAll(/[._]/g, ' '),
        stack: debugStack(cause) }, r.turn);
    }
    const audio = r.playback.audioContext;
    this.diagnostics.log(level, event, {
      codec: r.codec, playbackRate: AUDIO_RATE, audioState: audio?.state, contextRate: audio?.sampleRate,
      sttProviderId: shortProviderId(r.profile.stt_provider_id), ttsProviderId: shortProviderId(r.profile.tts_provider_id),
      turnId: shortVoiceId(r.turn?.id), turnSeq: r.turn?.seq, utteranceId: shortVoiceId(r.speech?.id),
      upSeq: r.up, downSeq: r.down, socketBufferedBytes: r.socket?.bufferedAmount,
      ...values,
    });
  }
  private error(r: Run, code: string, text: string, retrySpeech = false, cause?: unknown, reportMessage = text) {
    if (!this.isCurrent(r)) return;
    r.debug?.add('error', { code, message: reportMessage, stack: debugStack(cause) }, r.turn);
    this.log(r, 'warn', 'call.error', { code });
    this.update({ error: { target: r.target, text, retrySpeech } });
  }
  private clearTranscript(r: Run) {
    clearTimeout(r.transcriptTimer);
    r.transcriptTimer = undefined;
    r.transcriptUtterance = undefined;
    if (this.state.active?.transcript) this.view(r, { transcript: undefined });
  }
  private showTranscript(r: Run, speech: Utterance, transcript: TranscriptCaption) {
    if (!this.isCurrent(r)) return;
    // A newer utterance can take the caption while this send is still pending.
    // Deduplicate against the originating utterance, not the displayed caption.
    const { state } = transcript;
    const reason = transcript.state === 'not-sent' ? transcript.reason : undefined;
    const previous = speech.diagnosticOutcome;
    if (state !== 'preview' && (state !== previous?.state || reason !== previous?.reason)) {
      speech.diagnosticOutcome = { state, reason };
      const failed = reason === 'delivery failed' || reason === 'transcription failed';
      this.log(r, failed ? 'warn' : 'log', 'speech.transcript_state', {
        state, utteranceId: shortVoiceId(speech.id), reason,
      });
    }
    if (r.transcriptUtterance !== speech.id) return;
    clearTimeout(r.transcriptTimer);
    r.transcriptTimer = undefined;
    this.view(r, { transcript });
    if (transcript.state === 'sent' || transcript.state === 'not-sent' || transcript.state === 'command') {
      r.transcriptTimer = setTimeout(() => this.clearTranscript(r), TRANSCRIPT_RESULT_MS);
    }
  }
  private setPhase(r: Run) {
    const state = r.pausedAt ? 'paused' : !r.ready ? 'waking' : r.played ? 'speaking' :
      (!r.muted && r.speech?.finishing && !r.speech.discarded || r.sent.size > 0 || r.agentBusy && !r.stoppedBusy) ? 'thinking' : 'listening';
    this.view(r, { state });
  }

  async start(target: CallTarget, profile: VoiceProfile, choice?: 'move' | 'replace') {
    const conflict = this.state.conflict;
    if (!this.foreground) return;
    if (this.run && !choice) {
      if (this.run.focus && this.run.target.agentId !== target.agentId) {
        this.update({ conflict: { target, focus: this.run.focus }, error: undefined });
      }
      return;
    }
    if (choice && !conflict) return;
    // Moving the local call must preserve muted delivery. A call claimed
    // from another device has no local mute setting to carry forward.
    const localFocus = this.run?.focus;
    const muted = choice === 'move' && !!conflict && !!localFocus &&
      localFocus.session_id === conflict.focus.session_id && localFocus.epoch === conflict.focus.epoch &&
      !!this.state.active?.muted;
    this.statusCancel?.();
    this.update({ conflict: undefined, error: undefined });
    if (this.run) this.dispose(this.run, false);
    const debug = this.env.debugEnabled?.() ? new VoiceDebugRecorder() : undefined;
    debug?.add('call_start', { language: profile.language || 'auto' });
    if (this.state.debugReport) this.dismissDebugReport();
    let playback: CallPlayback;
    try {
      playback = this.env.playback(playing => {
        const active = this.run;
        if (active && active.playback === playback) { active.played = playing; this.setPhase(active); }
      }, debug ? (level, event, values) => {
        if (level === 'warn') debug.add('warning', { ...values, code: event, message: event.replaceAll(/[._]/g, ' ') }, this.run?.playback === playback ? this.run?.turn : undefined);
        this.diagnostics.log(level, event, values);
      } : this.diagnostics.log);
    } catch (cause) {
      debug?.add('error', { code: 'playback.create_failed', message: 'Audio playback is unavailable.', stack: debugStack(cause) });
      if (debug) this.update({ debugReport: debug.finish({ reason: 'playback unavailable' }) });
      this.diagnostics.log('warn', 'playback.create_failed');
      this.update({ error: { target, text: 'Audio playback is unavailable in this browser.' } });
      return;
    }
    // An enrollment this client cannot score would reject every utterance.
    // Run this call unlocked instead, and say so (REQ-VOICE-LOCK-3).
    const enrollmentProblem = profile.speaker_lock?.enabled ? speakerEnrollmentProblem(profile.speaker_lock) : undefined;
    const r = this.newRun(target, enrollmentProblem ? withoutSpeakerLock(profile) : profile, playback, muted, debug);
    this.run = r;
    if (r.profile.speaker_lock?.enabled) {
      // Start in parallel with call setup. Neither cold loading nor inference
      // waits inside playback, prompt delivery or a relay utterance.
      void this.speakerModel().warm().catch(() => {});
    }
    this.log(r, 'log', 'call.start', { phase: 'waking',
      sttProviderKind: 'stt', ttsProviderKind: 'tts',
      maxSocketBytes: BUFFER_LIMIT, maxFrameBytes: FRAME_BYTES, speakerLock: r.profile.speaker_lock?.enabled === true });
    if (enrollmentProblem) this.log(r, 'warn', 'speaker.enrollment_unusable', { reason: enrollmentProblem, fallback: 'unlocked' });
    this.update({ debugging: debug?.startedAt, active: { target, since: Date.now(), state: 'waking', muted, caption: '', analyser: playback.analyser, walkieTalkie: this.walkieTalkie,
      speakerNotice: enrollmentProblem ? { kind: 'unusable', reason: enrollmentProblem } : undefined } });
    this.keepAwake(r);
    try {
      // A redial must not race a preceding Hang up, including one whose
      // focus selection is still in flight.
      if (this.releasePending) await this.releasePending;
      if (!this.isCurrent(r)) return;
      const opus = this.env.supportsOpus().catch(() => {
        this.log(r, 'warn', 'capture.opus_probe_failed');
        return false;
      });
      r.acquisition = this.env.acquire(target, choice, conflict?.focus);
      const result = await r.acquisition;
      if (!this.isCurrent(r)) return;
      if (result.conflict) {
        this.log(r, 'log', 'call.device_conflict');
        this.dispose(r, false);
        this.update({ conflict: { target, focus: result.focus } });
        return;
      }
      r.focus = result.focus;
      // Never start listening if the server selected a different agent
      // from the conversation that will receive the transcript.
      if (r.focus.agent_instance_id !== target.agentId) {
        throw new Error('The call did not switch to ' + target.name + '.');
      }
      r.opus = await opus;
      if (!this.isCurrent(r)) return;
      await this.attach(r);
    } catch (error) {
      this.error(r, 'start_failed', error instanceof Error ? error.message : 'Could not start the call.', false, error, 'Could not start the call.');
      this.dispose(r, Boolean(r.focus));
    }
  }

  private newRun(target: CallTarget, profile: VoiceProfile, playback: CallPlayback, muted: boolean, debug?: VoiceDebugRecorder): Run {
    return { target, debug, playback, abort: new AbortController(), ready: false, muted, muteRevision: 0, reconnectAttempts: 0, statusQueue: [], walkieHeld: [], ttsUnavailable: false,
      wakeFailed: false, sawWake: false, up: 0, down: 0, turnSeq: 0, played: false, ring: [], held: false,
      sent: new Set(), pending: [], resolved: new Set(), finalized: new Set(), completedReplies: new Set(), interrupted: new Map(), work: Promise.resolve(),
      opus: false, profile, posting: new Map(), observed: new Map(), recentOutput: [], outputSeq: 0 };
  }

  private followFocus(r: Run, next: CallFocus): boolean {
    const old = r.focus;
    if (!this.isCurrent(r) || !old || next?.session_id !== old.session_id || next.device_id !== old.device_id ||
        !Number.isSafeInteger(next.epoch) || next.epoch <= old.epoch || !next.agent_instance_id || !next.conversation_id || !next.agent_name) return false;
    // Abort the old Run, not just its socket. Encryption, HTTP delivery and
    // playback continuations capture that Run and can never target the new one.
    const active = this.state.active;
    this.closeAttachment(r);
    r.abort.abort();
    clearTimeout(r.timer);
    clearTimeout(r.speakerHintTimer);
    this.releaseWakeLock(r);
    const target: CallTarget = {
      agentId: next.agent_instance_id, conversationId: next.conversation_id, name: next.agent_name,
      href: buildConversationHash([next.agent_instance_id]), transferred: true,
    };
    const moved = this.newRun(target, r.profile, r.playback, r.muted, r.debug);
    moved.focus = next;
    moved.opus = r.opus;
    this.run = moved;
    const caption = 'Call transferred to ' + target.name + '.';
    this.update({ conflict: undefined, error: undefined, active: {
      target, since: active?.since ?? Date.now(), state: 'waking', muted: moved.muted, caption, analyser: moved.playback.analyser,
      // The unlocked fallback moves with the call, so its warning does too.
      speakerNotice: active?.speakerNotice?.kind === 'unusable' ? active.speakerNotice : undefined,
    } });
    this.keepAwake(moved);
    // Use the new attachment's existing status/echo pipeline for the cue.
    moved.transferCue = caption;
    void this.attach(moved);
    return true;
  }

  dismiss = () => {
    if (!this.run) this.statusCancel?.();
    this.update({ conflict: undefined, error: undefined });
  };
  hangup = () => { if (this.run) this.dispose(this.run, true); };
  /** Speaker lock "Turn off for this call": later speech is sent without verification. */
  disableSpeakerLock = () => {
    const r = this.run;
    if (!r || !r.profile.speaker_lock?.enabled) return;
    r.profile = withoutSpeakerLock(r.profile);
    this.log(r, 'log', 'speaker.lock_off', { source: 'user' });
    // Held segments were never verified; drop them rather than send them unchecked.
    this.clearSpeaker(r, 'speaker lock turned off');
    this.clearSpeakerNotice(r);
  };
  dismissSpeakerNotice = () => { if (this.run) this.clearSpeakerNotice(this.run); };
  destroy = () => {
    this.statusCancel?.();
    if (this.run) this.dispose(this.run, false);
  };
  setForeground = (visible: boolean) => {
    if (this.foreground === visible) return;
    this.foreground = visible;
    const r = this.run;
    if (!r) {
      if (!visible) this.statusCancel?.();
      return;
    }
    if (visible) this.resumeAudio();
    else {
      r.activation = undefined;
      this.releaseWakeLock(r);
      this.pause(r, 'backgrounded');
      r.playback.suspend?.();
    }
  };
  resumeAudio = () => {
    const r = this.run;
    if (!r || !r.pausedAt || !this.foreground) return;
    const attempt = r.activation = Symbol();
    this.log(r, 'log', 'playback.resume_requested');
    this.keepAwake(r);
    void Promise.resolve(r.playback.activate?.()).then(() => {
      if (!this.isCurrent(r) || !this.foreground || r.activation !== attempt) return;
      r.activation = undefined;
      void this.attach(r);
    }).catch(() => {
      if (this.isCurrent(r) && r.activation === attempt) {
        r.activation = undefined;
        this.log(r, 'warn', 'playback.resume_failed');
      }
    });
  };
  private keepAwake(r: Run) {
    if (!this.isCurrent(r) || !this.foreground || r.wakeRequest || r.wakeLock || !navigator.wakeLock) return;
    const attempt = r.wakeRequest = Symbol();
    void navigator.wakeLock.request('screen').then(lock => {
      if (r.wakeRequest !== attempt || !this.isCurrent(r) || !this.foreground) {
        void lock.release().catch(() => {});
        return;
      }
      if (lock.released) return;
      r.wakeLock = lock;
      lock.addEventListener('release', () => {
        if (r.wakeLock === lock) r.wakeLock = undefined;
      }, { once: true });
    }).catch(() => {
      if (this.isCurrent(r)) this.log(r, 'warn', 'call.wake_lock_unavailable');
    }).finally(() => {
      if (r.wakeRequest === attempt) r.wakeRequest = undefined;
    });
  }
  private releaseWakeLock(r: Run) {
    r.wakeRequest = undefined;
    const lock = r.wakeLock;
    r.wakeLock = undefined;
    void lock?.release().catch(() => {});
  }
  private duck(r: Run, ducked: boolean, reason: string) {
    r.debug?.add('duck', { ducked, reason }, r.turn);
    r.playback.duck(ducked);
  }
  private send(r: Run, data: object | Uint8Array): boolean {
    if (r.debug && !(data instanceof Uint8Array) && 'type' in data &&
        (data.type === 'speech.discard' || data.type === 'barge_in' || data.type === 'tts.cancel')) {
      r.debug.add('cancellation', { operation: data.type, utteranceId: 'utterance_id' in data ? String(data.utterance_id) : undefined }, r.turn);
    }
    if (!this.isCurrent(r)) return false;
    if (r.socket?.readyState !== 1) {
      this.log(r, 'warn', 'socket.send_unavailable', { readyState: r.socket?.readyState });
      return false;
    }
    if (r.socket.bufferedAmount > BUFFER_LIMIT) { this.pause(r, 'socket_backpressure'); return false; }
    try { r.socket.send(data instanceof Uint8Array ? data : JSON.stringify(data)); return true; }
    catch { this.pause(r, 'socket_send_failed'); return false; }
  }
  private closeAttachment(r: Run, keepStatus = false) {
    this.clearSpeaker(r, 'capture closed');
    this.clearTranscript(r);
    clearTimeout(r.watchdog);
    clearTimeout(r.statusTimer);
    r.statusTimer = undefined;
    r.attachment?.abort();
    r.attachment = undefined;
    const socket = r.socket;
    r.socket = undefined;
    if (socket) { socket.onopen = socket.onclose = socket.onmessage = socket.onerror = null; socket.close(); }
    r.captureAbort?.abort();
    r.capture?.close();
    r.capture = undefined;
    r.captureAbort = undefined;
    if (r.debug && (r.turn || r.speech)) r.debug.add('cancellation', { operation: 'attachment closed', utteranceId: r.speech?.id }, r.turn);
    r.playback.clear();
    this.duck(r, false, 'attachment_closed');
    if (!keepStatus) this.statusCancel?.();
    r.statusQueue = [];
    r.segment = undefined;
    r.turn = undefined;
    this.showSpokenReply();
    r.ready = r.held = false;
    r.overlap = undefined;
    r.speech = undefined;
    r.recentOutput = [];
    r.outputSeq = 0;
    r.ring = [];
    r.codec = undefined;
    r.sent.clear();
    r.observed.clear();
    r.finalized.clear();
    r.posting.clear();
    // Stop and the unsent replacement belong to the call, not this socket.
    r.pending = [];
    if (r.debug) r.debugEarlyReplies = undefined;
    r.up = r.down = r.turnSeq = 0;
  }
  private settleDebug(debug: VoiceDebugRecorder | undefined, kind: Parameters<VoiceDebugRecorder['addSettlement']>[0],
    fields: DebugFields, turn?: { id: string; seq?: number }) {
    // A transferred Run shares the recorder but retains its own playback fences.
    // Only the active call or its still-visible report can receive settlements.
    if (!debug || (this.run?.debug !== debug && this.publishedDebug !== debug)) return;
    debug.addSettlement(kind, fields, turn);
    if (this.publishedDebug === debug) this.update({ debugReport: debug.snapshot() });
  }

  private dispose(r: Run, hangup: boolean, keepStatus = false) {
    if (!this.isCurrent(r)) return;
    this.log(r, 'log', 'call.end', { from: this.state.active?.state, hangup });
    const lastTurn = r.turn;
    if (hangup && (r.focus || r.acquisition)) {
      const work = (async () => {
        const result = r.focus ? undefined : await r.acquisition?.catch(() => undefined);
        const focus = r.focus ?? (result && !result.conflict ? result.focus : undefined);
        if (focus) {
          await this.env.release(focus);
          this.settleDebug(r.debug, 'call_release', { outcome: 'released' }, lastTurn);
        }
      })();
      this.releasePending = work;
      const clear = () => { if (this.releasePending === work) this.releasePending = undefined; };
      void work.then(clear, cause => {
        clear();
        const message = 'Could not release the call. Try again when connected.';
        this.log(r, 'warn', 'call.release_failed');
        this.settleDebug(r.debug, 'warning', {
          code: 'call.release_failed', outcome: 'failed', message, stack: debugStack(cause),
        }, lastTurn);
        if (!this.run) this.update({ error: { target: r.target, text: message } });
      });
    }
    this.run = undefined;
    r.abort.abort();
    clearTimeout(r.timer);
    clearTimeout(r.walkieTimer);
    clearTimeout(r.speakerHintTimer);
    this.releaseWakeLock(r);
    this.closeAttachment(r, keepStatus);
    r.playback.close();
    this.publishedDebug = r.debug;
    const debugReport = this.publishedDebug?.finish({ hangup }, lastTurn);
    this.update({ active: undefined, debugging: undefined, debugReport });
    return true;
  }
  private pause(r: Run, reason: string) {
    if (!this.isCurrent(r)) return;
    this.log(r, reason === 'backgrounded' ? 'log' : 'warn', 'call.pause', { reason });
    this.closeAttachment(r);
    r.pausedAt ??= Date.now();
    this.view(r, { caption: '' });
    this.setPhase(r);
    clearTimeout(r.timer);
    const remaining = PAUSE_GRACE_MS - (Date.now() - r.pausedAt);
    const delay = this.reconnectDelay(r.reconnectAttempts);
    if (remaining <= 0) this.expirePause(r);
    else if (this.foreground && remaining > delay) {
      r.reconnectAttempts++;
      r.timer = setTimeout(() => { void this.attach(r); }, delay);
    } else r.timer = setTimeout(() => this.expirePause(r), remaining);
  }
  private reconnectDelay(attempt: number) {
    return reconnectBackoffMs(attempt, RECONNECT_BACKOFF, this.env.random ?? Math.random);
  }
  private expirePause(r: Run) {
    if (!this.isCurrent(r) || !r.pausedAt) return;
    this.error(r, 'reconnect_expired', 'The call could not reconnect. Start a new call to try again.');
    this.dispose(r, false);
  }
  private watch(r: Run) {
    clearTimeout(r.watchdog);
    r.watchdog = setTimeout(() => this.pause(r, 'socket_ping_timeout'), PING_TIMEOUT_MS);
  }
  private async attach(r: Run) {
    if (!this.isCurrent(r) || !this.foreground || !r.focus || r.attachment || r.activation) return;
    if (r.pausedAt && Date.now() - r.pausedAt >= PAUSE_GRACE_MS) { this.expirePause(r); return; }
    const attachment = r.attachment = new AbortController();
    clearTimeout(r.timer);
    if (r.pausedAt) r.timer = setTimeout(() => this.expirePause(r), PAUSE_GRACE_MS - (Date.now() - r.pausedAt));
    this.log(r, 'log', 'socket.connect', { reconnect: Boolean(r.pausedAt), opusSupported: r.opus });
    try {
      if (r.pausedAt && this.env.follow) {
        const latest = await this.env.follow(r.focus);
        if (!this.isCurrent(r) || attachment.signal.aborted) return;
        if (latest && this.followFocus(r, latest)) return;
      }
      const socket = await this.env.connect(r.focus, r.opus, attachment.signal, Boolean(r.debug));
      if (!this.isCurrent(r) || attachment.signal.aborted) { socket.close(); return; }
      r.socket = socket;
      if (r.debug) r.debugRelaySeq = { stt: 0, tts: 0 };
      socket.binaryType = 'arraybuffer';
      socket.onopen = () => {
        if (!this.isCurrent(r, socket)) return;
        this.log(r, 'log', 'socket.open');
        this.watch(r);
      };
      socket.onerror = () => {
        if (this.isCurrent(r, socket)) this.log(r, 'warn', 'socket.error');
      };
      socket.onclose = event => {
        if (!this.isCurrent(r, socket)) return;
        this.log(r, event?.wasClean ? 'log' : 'warn', 'socket.close', { closeCode: event?.code });
        if (r.wakeFailed) {
          if (r.ttsUnavailable) this.speakFallback(r, this.state.active?.caption ?? '');
          this.finishFailed(r);
        } else this.pause(r, 'socket_closed');
      };
      socket.onmessage = event => {
        if (!this.isCurrent(r, socket)) return;
        if (typeof event.data === 'string') this.control(r, event.data);
        else if (event.data instanceof ArrayBuffer) this.audio(r, event.data);
      };
      this.watch(r);
    } catch { if (!attachment.signal.aborted) this.pause(r, 'socket_connect_failed'); }
  }

  toggleMute = () => {
    const r = this.run;
    if (r) this.setMuted(r, !r.muted);
  };
  private setMuted(r: Run, muted: boolean) {
    if (!this.isCurrent(r) || r.muted === muted) return false;
    r.muted = muted;
    r.muteRevision++;
    this.log(r, 'log', 'capture.mute', { muted });
    this.view(r, { muted });
    // Call mute is a delivery gate. The microphone and STT must stay
    // available for commands, so do not send the relay's hard mute.
    r.ring = [];
    r.held = false;
    this.clearSpeaker(r, 'mute changed');
    if (muted) {
      this.clearRetrySpeech(r);
      r.overlap = undefined;
      this.duck(r, false, 'muted');
    }
    const speech = r.speech;
    if (speech && !speech.discarded) {
      speech.discarded = speech.finishing = true;
      speech.frames = [];
      // Once speech.end has been sent, the relay is already preparing
      // speech.ready and no longer accepts a discard for this utterance.
      if (!speech.endSent) {
        speech.endSent = true;
        this.send(r, { type: 'speech.discard', utterance_id: speech.id });
      }
      this.showTranscript(r, speech, { state: 'not-sent', reason: 'call muted' });
    }
    this.setPhase(r);
    return true;
  }
  private ensureCapture(r: Run) {
    if (!this.isCurrent(r) || !r.ready || !r.codec || r.captureAbort) return;
    const abort = new AbortController();
    r.captureAbort = abort;
    // A cue is output-only, but speakers can feed it back into the mic.
    // Do not buffer those frames as pre-roll, or let a VAD burst that began
    // during playback open STT or barge in when the cue ends.
    let cueBurst = false;
    const events: CaptureEvents = {
      frame: (frame, speech) => {
        if (r.captureAbort !== abort) return;
        if (cueBurst || this.env.capturingCommandCue?.()) r.ring.length = 0;
        else this.frame(r, frame, speech);
      },
      debugLevels: r.debug ? (kind, probability, rms) => {
        if (r.captureAbort === abort) r.debug?.add(kind, { probability, rms, threshold: r.profile.vad?.threshold || 0.55 }, r.turn);
      } : undefined,
      start: samples => {
        if (r.captureAbort !== abort) return;
        cueBurst = this.env.capturingCommandCue?.() === true;
        if (!cueBurst) this.speechStart(r, samples);
      },
      end: valid => {
        if (r.captureAbort !== abort) return;
        // Let speech that started before a cue end normally, without the
        // captured cue frames. Ignore the end of a suppressed VAD burst.
        if (!cueBurst) void this.speechEnd(r, valid);
        cueBurst = false;
      },
      lost: () => { if (r.captureAbort === abort) this.pause(r, 'microphone_lost'); },
      log: (level, event, values) => {
        if (this.isCurrent(r) && r.captureAbort === abort) this.log(r, level, event, values);
      },
    };
    void this.env.capture(events, r.profile.vad ?? {}, abort.signal, r.playback.audioContext, r.playback.analyser).then(capture => {
      if (!this.isCurrent(r) || r.captureAbort !== abort || abort.signal.aborted) capture.close();
      else {
        r.capture = capture;
        this.log(r, 'log', 'capture.open');
      }
    }).catch(cause => {
      if (!abort.signal.aborted && this.isCurrent(r)) {
        this.error(r, 'capture_open_failed', 'Could not start the microphone. Check microphone permissions and try again.', false, cause);
        this.dispose(r, true);
      }
    });
  }
  private frame(r: Run, frame: Float32Array, speech: boolean) {
    if (!this.isCurrent(r) || !r.ready) return;
    const locked = r.profile.speaker_lock?.enabled;
    if (!locked || !r.held) {
      r.ring.push(frame);
      if (r.ring.length > PRE_ROLL) r.ring.shift();
    }
    if (locked && r.speakerCandidate) {
      const candidate = r.speakerCandidate;
      candidate.speech.frames.push(frame);
      candidate.totalSamples += frame.length;
      this.trackEcho(r, candidate.speech);
      if (speech) {
        candidate.voicedThrough = candidate.totalSamples;
        this.trackSpeakerOverlap(r, candidate, frame.length);
      }
      if (++candidate.speech.count >= MAX_UTTERANCE_FRAMES) void this.speechEnd(r, true);
      else if (r.codec !== 'ogg-opus') this.checkSpeaker(r, candidate);
      return;
    }
    const current = r.speech?.finishing ? undefined : r.speech;
    if (current) this.trackEcho(r, current);
    if (speech && r.held) this.detectOverlap(r, frame.length, current);
    if (!current) return;
    if (++current.count >= MAX_UTTERANCE_FRAMES) { void this.speechEnd(r, true); return; }
    if (r.codec === 'ogg-opus') current.frames.push(frame);
    else this.sendAudio(r, pcm16(frame));
  }
  private sendAudio(r: Run, bytes: Uint8Array) {
    for (let i = 0; i < bytes.length; i += FRAME_BYTES) {
      if (!this.send(r, audioFrame(r.up, bytes.subarray(i, i + FRAME_BYTES)))) break;
      if (r.up++ === 0) this.log(r, 'log', 'capture.first_frame', { bytes: Math.min(bytes.length, FRAME_BYTES) });
    }
  }
  private playingReply(r: Run): Turn | undefined {
    const turn = r.turn;
    if (r.played && turn && !turn.status && !turn.cancelled && !turn.playbackDone) return turn;
  }
  private detectOverlap(r: Run, speechSamples: number, speech?: Utterance, onset = false) {
    if (r.profile.speaker_lock?.enabled && !speech?.speakerVerified) return;
    const turn = this.playingReply(r);
    if (r.muted || !turn || speech?.confirmed || r.overlap?.confirmed) {
      if (r.debug && onset) r.debug.add('barge_in_overlap', {
        result: false, reason: r.muted ? 'muted' : !turn ? 'no active playback' : 'already confirmed',
        speechSamples,
      }, turn);
      return;
    }
    if (r.overlap?.turn !== turn) {
      r.overlap = { turn, samples: 0 };
      this.duck(r, true, 'vad_playback_overlap');
    }
    // Count positive frames of this local VAD burst over the same reply.
    // Neither the STT slot nor an interim command guess owns the VAD
    // burst. Silence hangover and pre-roll do not count.
    const configured = r.profile.vad?.barge_in_ms ?? DEFAULT_BARGE_IN_MS;
    const ms = configured >= 1 && configured <= MAX_BARGE_IN_MS ? configured : DEFAULT_BARGE_IN_MS;
    const overlap = r.overlap;
    overlap.samples += speechSamples;
    const reached = overlap.samples * 1000 >= ms * VAD_SAMPLE_RATE;
    r.debug?.add('barge_in_overlap', { overlapMs: overlap.samples * 1000 / VAD_SAMPLE_RATE,
      bargeInMs: ms, result: reached }, turn);
    if (reached && this.interrupt(r, 'vad_overlap_threshold')) {
      overlap.confirmed = true;
      if (speech) speech.confirmed = true;
    }
  }
  private speechStart(r: Run, onsetSamples = 0) {
    if (!this.isCurrent(r) || !r.ready) return;
    if (r.walkieHeld.length) {
      clearTimeout(r.walkieTimer);
      if (this.state.active?.walkieHint) this.view(r, { walkieHint: false });
    }
    r.held = true;
    if (r.profile.speaker_lock?.enabled) {
      if (r.speakerCandidate) this.dropSpeaker(r, r.speakerCandidate, 'superseded by new speech');
      const frames = r.ring;
      r.ring = [];
      const onset = Math.min(onsetSamples, frames.at(-1)?.length ?? 0);
      const speech: Utterance = { id: id(), frames, count: 0, finishing: false, discarded: false,
        echoOutput: new Map(), legacyEcho: this.legacyEcho(r) };
      const candidate: SpeakerCandidate = {
        speech, started: performance.now(), preRoll: frames.length, onsetSamples: onset,
        totalSamples: onset, voicedThrough: onset, nextCheck: this.speakerHoldSamples(),
      };
      r.speakerCandidate = candidate;
      this.trackEcho(r, speech);
      this.trackSpeakerOverlap(r, candidate, onsetSamples);
      return;
    }
    this.detectOverlap(r, onsetSamples, r.speech?.finishing ? undefined : r.speech, true);
    if (r.speech) return;
    const speech: Utterance = { id: id(), frames: [], count: 0, finishing: false, discarded: false,
      confirmed: r.overlap?.confirmed, echoOutput: new Map(), legacyEcho: this.legacyEcho(r) };
    this.trackEcho(r, speech);
    if (!this.openSpeech(r, speech, onsetSamples, r.ring.length)) return;
    if (r.codec === 'ogg-opus') speech.frames = [...r.ring];
    else for (const frame of r.ring) this.sendAudio(r, pcm16(frame));
  }
  private openSpeech(r: Run, speech: Utterance, onsetSamples: number, prerollFrames: number) {
    if (!this.send(r, { type: 'speech.start', utterance_id: speech.id })) return false;
    r.speech = speech;
    r.debug?.add('speech_start', { utteranceId: speech.id, onsetSamples }, r.turn);
    this.log(r, 'log', 'speech.start', { prerollFrames });
    if (!r.muted) {
      this.clearTranscript(r);
      r.transcriptUtterance = speech.id;
    }
    return true;
  }
  private speakerModel() {
    return this.env.speakerModel ?? { warm: warmSpeakerModel, embed: embedSpeaker };
  }
  private speakerHoldSamples() {
    const seconds = (this.env.speakerHoldMs ?? 0) / 1000;
    return Math.ceil(VAD_SAMPLE_RATE * (Number.isFinite(seconds)
      ? Math.min(SPEAKER_WINDOW_SECONDS, Math.max(SPEAKER_MIN_SECONDS, seconds)) : SPEAKER_MIN_SECONDS));
  }
  private trackSpeakerOverlap(r: Run, candidate: SpeakerCandidate, samples: number) {
    const turn = this.playingReply(r);
    if (!turn) return;
    if (candidate.overlap?.turn !== turn) candidate.overlap = { turn, samples: 0 };
    candidate.overlap.samples += samples;
  }
  private reportSpeaker(r: Run, candidate: SpeakerCandidate,
    fields: { accepted: boolean; reason?: string; score?: number; verificationMs?: number; activeMs?: number }) {
    const threshold = r.profile.speaker_lock?.threshold ?? SPEAKER_THRESHOLD;
    const holdMs = Math.round(performance.now() - candidate.started);
    r.debug?.add('speaker_decision', {
      utteranceId: candidate.speech.id, codec: r.codec, threshold, holdMs, ...fields,
    }, r.turn);
    // REQ-VOICE-LOCK-1: every decision reaches the call diagnostics. Scalars
    // only: never the audio or either embedding.
    const round = (value: number | undefined, places: number) =>
      value === undefined || !Number.isFinite(value) ? undefined : Number(value.toFixed(places));
    this.log(r, 'log', 'speaker.decision', {
      result: fields.accepted ? 'accepted' : 'rejected', reason: fields.reason,
      score: round(fields.score, 3), threshold: round(threshold, 3),
      activeMs: round(fields.activeMs, 0), verificationMs: round(fields.verificationMs, 0), holdMs,
      utteranceId: shortVoiceId(candidate.speech.id),
    });
  }
  /** A voice-match rejection: show the hint at most once per SPEAKER_HINT_MS (REQ-VOICE-LOCK-2). */
  private speakerRejected(r: Run, reason: Extract<SpeakerLockNotice, { kind: 'rejected' }>['reason']) {
    if (!this.isCurrent(r) || this.state.active?.speakerNotice?.kind === 'unusable') return;
    const now = performance.now();
    if (r.speakerHintAt !== undefined && now - r.speakerHintAt < SPEAKER_HINT_MS) return;
    r.speakerHintAt = now;
    clearTimeout(r.speakerHintTimer);
    r.speakerHintTimer = setTimeout(() => this.clearSpeakerNotice(r, 'rejected'), SPEAKER_HINT_MS);
    this.view(r, { speakerNotice: { kind: 'rejected', reason } });
  }
  private clearSpeakerNotice(r: Run, kind?: SpeakerLockNotice['kind']) {
    const notice = this.state.active?.speakerNotice;
    if (!notice || (kind && notice.kind !== kind)) return;
    clearTimeout(r.speakerHintTimer);
    r.speakerHintTimer = undefined;
    this.view(r, { speakerNotice: undefined });
  }
  private unlinkSpeaker(r: Run, candidate: SpeakerCandidate) {
    if (r.speakerCandidate === candidate) r.speakerCandidate = undefined;
    const ended = r.endedSpeakerSegments;
    if (!ended) return;
    const index = ended.indexOf(candidate);
    if (index >= 0) ended.splice(index, 1);
  }
  private dropSpeaker(r: Run, candidate: SpeakerCandidate, reason?: string, activeMs?: number) {
    this.unlinkSpeaker(r, candidate);
    candidate.speech.frames = [];
    if (reason && !candidate.speech.speakerVerified) this.reportSpeaker(r, candidate, { accepted: false, reason, activeMs });
  }
  private clearSpeaker(r: Run, reason: string) {
    if (r.speakerCandidate) this.dropSpeaker(r, r.speakerCandidate, reason);
    while (r.endedSpeakerSegments?.length) this.dropSpeaker(r, r.endedSpeakerSegments[0], reason);
  }
  private checkSpeaker(r: Run, candidate: SpeakerCandidate) {
    if (candidate.speech.speakerVerified || candidate.checking ||
        (!candidate.ended && candidate.totalSamples < candidate.nextCheck)) return;
    const opus = r.codec === 'ogg-opus';
    const maxSamples = SPEAKER_WINDOW_SECONDS * VAD_SAMPLE_RATE;
    // Most of VAD hangover is silence. Exclude it from the compute budget,
    // keeping a short tail after the last positive frame for quiet phonemes.
    const end = opus ? Math.max(SPEAKER_MIN_SECONDS * VAD_SAMPLE_RATE,
      candidate.voicedThrough + VAD_SAMPLE_RATE / 25) : candidate.totalSamples;
    const length = Math.min(candidate.totalSamples, end, maxSamples);
    // Score speech from onset rather than mic pre-roll. Opus scores a bounded
    // prefix at VAD end, while PCM can use a rolling window if clear speech
    // took longer to accumulate. Upload retains the original frame order.
    let skip = opus ? 0 : candidate.totalSamples - length;
    const frames = candidate.speech.frames;
    const audio = new Float32Array(length);
    let offset = 0;
    if (candidate.preRoll && candidate.onsetSamples > 0) {
      const onset = frames[candidate.preRoll - 1].subarray(-candidate.onsetSamples);
      audio.set(onset.subarray(skip, skip + length));
      offset = Math.min(length, Math.max(0, onset.length - skip));
      skip = Math.max(0, skip - onset.length);
    }
    for (let i = candidate.preRoll; i < frames.length && offset < length; i++) {
      const frame = frames[i];
      if (skip >= frame.length) { skip -= frame.length; continue; }
      const chunk = frame.subarray(skip, skip + length - offset);
      audio.set(chunk, offset);
      offset += chunk.length;
      skip = 0;
    }
    const active = activeSeconds(audio);
    const minimum = opus ? SPEAKER_MIN_SECONDS : this.speakerHoldSamples() / VAD_SAMPLE_RATE;
    if (active < minimum) {
      if (candidate.ended) this.dropSpeaker(r, candidate, 'not enough clear speech', active * 1000);
      else candidate.nextCheck = candidate.totalSamples + VAD_SAMPLE_RATE / 10;
      return;
    }
    const lock = r.profile.speaker_lock;
    const threshold = lock?.threshold ?? SPEAKER_THRESHOLD;
    // start() already falls back to unlocked for an unusable enrollment; this
    // guards a profile that changes shape mid-call.
    if (!lock?.embedding || speakerEnrollmentProblem(lock)) {
      this.dropSpeaker(r, candidate, 'speaker enrollment unavailable', active * 1000);
      return;
    }
    const enrollment = lock.embedding;
    candidate.checking = true;
    const current = () => this.isCurrent(r) && r.ready &&
      (r.speakerCandidate === candidate || r.endedSpeakerSegments?.includes(candidate));
    void this.speakerModel().embed(audio, VAD_SAMPLE_RATE).then(({ embedding, ms }) => {
      if (!current()) return;
      const score = speakerCosine(enrollment, embedding);
      const accepted = score >= threshold;
      this.reportSpeaker(r, candidate, { accepted, score, verificationMs: ms, activeMs: active * 1000,
        reason: accepted ? undefined : 'below threshold' });
      if (accepted) {
        candidate.speech.speakerVerified = true;
        this.clearSpeakerNotice(r, 'rejected');
      } else {
        this.dropSpeaker(r, candidate);
        this.speakerRejected(r, 'below threshold');
      }
      this.admitSpeaker(r);
    }).catch(() => {
      if (!current()) return;
      this.dropSpeaker(r, candidate, 'speaker verification failed', active * 1000);
      this.speakerRejected(r, 'speaker verification failed');
      this.admitSpeaker(r);
    });
  }
  private admitSpeaker(r: Run) {
    // A completed VAD segment stays queued while the next physical burst is
    // captured. Admit in capture order, not asynchronous inference order.
    const candidate = r.endedSpeakerSegments?.[0] ?? r.speakerCandidate;
    if (!candidate?.speech.speakerVerified || r.speech || !r.ready || !this.isCurrent(r)) return;
    const { speech, overlap } = candidate;
    this.unlinkSpeaker(r, candidate);
    if (!this.openSpeech(r, speech, candidate.onsetSamples, candidate.preRoll)) return;
    if (overlap && this.playingReply(r) === overlap.turn) this.detectOverlap(r, overlap.samples, speech, true);
    if (r.codec !== 'ogg-opus') {
      for (const frame of speech.frames) {
        if (r.speech !== speech) return;
        this.sendAudio(r, pcm16(frame));
      }
      speech.frames = [];
    }
    if (candidate.ended) void this.finishSpeech(r, true);
  }
  private async speechEnd(r: Run, valid: boolean) {
    r.held = false;
    if (r.profile.speaker_lock?.enabled) {
      r.ring = [];
      const candidate = r.speakerCandidate;
      if (candidate) {
        candidate.ended = true;
        if (!valid) this.dropSpeaker(r, candidate, 'VAD misfire');
        else if ((r.endedSpeakerSegments?.length ?? 0) >= MAX_ENDED_SPEAKER_SEGMENTS) {
          this.dropSpeaker(r, candidate, 'speaker queue full');
        } else {
          r.speakerCandidate = undefined;
          (r.endedSpeakerSegments ??= []).push(candidate);
          this.checkSpeaker(r, candidate);
        }
        this.admitSpeaker(r);
        return;
      }
      if (!r.speech || r.speech.finishing) return;
    }
    return this.finishSpeech(r, valid);
  }
  private async finishSpeech(r: Run, valid: boolean) {
    r.overlap = undefined;
    r.debug?.add('speech_end', { valid, utteranceId: r.speech?.id }, r.turn);
    this.duck(r, false, 'speech_ended');
    const speech = r.speech;
    if (!speech || speech.finishing) return;
    const capture = r.captureAbort;
    this.trackEcho(r, speech);
    speech.finishing = true;
    speech.discarded = !valid;
    this.log(r, 'log', 'speech.end', { frames: speech.count, valid });
    if (!valid && !r.muted) this.showTranscript(r, speech, { state: 'not-sent', reason: 'no speech' });
    this.setPhase(r);
    try {
      if (valid && speech.frames.length && capture) {
        const pages = await this.env.encodeOpus(speech.frames, capture.signal);
        const clip = new Uint8Array(pages.reduce((size, page) => size + page.length, 0));
        this.log(r, 'log', 'capture.opus_encoded', { bytes: clip.length, pages: pages.length });
        let offset = 0;
        for (const page of pages) { clip.set(page, offset); offset += page.length; }
        const batch = 4 * FRAME_BYTES;
        for (let i = 0; i < clip.length; i += batch) {
          if (!this.isCurrent(r) || r.speech !== speech || speech.discarded) return;
          this.sendAudio(r, clip.subarray(i, i + batch));
          if (i + batch < clip.length) await new Promise<void>(resolve => setTimeout(resolve, 16));
        }
      }
    } catch {
      if (!this.isCurrent(r) || r.captureAbort !== capture || r.speech !== speech) return;
      // The advertised encoder may still fail at runtime. Re-negotiate on
      // a clean attachment so a partial Ogg utterance is never sent as PCM.
      r.opus = false;
      this.error(r, 'capture_encode_failed', 'Audio encoding failed. Reconnecting with PCM. Please repeat that.');
      this.pause(r, 'capture_codec_fallback');
      return;
    }
    finally { speech.frames = []; }
    if (this.isCurrent(r) && r.speech === speech && !speech.endSent) {
      speech.endSent = true;
      this.send(r, { type: speech.discarded ? 'speech.discard' : 'speech.end', utterance_id: speech.id });
    }
  }
  private pruneEcho(r: Run) {
    const now = Date.now();
    r.recentOutput = r.recentOutput.filter(output => output.until === undefined || output.until >= now);
  }
  private legacyEcho(r: Run) {
    // Older speech bridges do not include text on segment start.
    return r.played && !r.segment?.text && !r.recentOutput.length ? r.turn?.raw : undefined;
  }
  private trackEcho(r: Run, speech: Utterance) {
    if (speech.finishing) return;
    this.pruneEcho(r);
    for (const output of r.recentOutput) {
      if (output.hasStarted()) speech.echoOutput.set(output.sequence, output.text);
    }
    speech.legacyEcho ??= this.legacyEcho(r);
  }
  private rememberOutput(r: Run, entry: EchoOutput) {
    if (!entry.text) return;
    this.pruneEcho(r);
    const existing = r.recentOutput.find(output => output.sequence === entry.sequence);
    if (existing) existing.text = entry.text;
    else r.recentOutput.push(entry);
  }
  private clearPlayback(r: Run) {
    this.showSpokenReply();
    const until = Date.now() + ECHO_TAIL_MS;
    // Clearing the graph cancels drain markers. Keep only the real audible
    // tail, never references for segments that did not start playing.
    r.recentOutput = r.recentOutput.filter(output => output.hasStarted());
    // Browser status speech is separate from the PCM graph.
    for (const output of r.recentOutput) if (!output.browserSpeech) output.until ??= until;
    this.pruneEcho(r);
    r.playback.clear();
  }
  private cleanSpeech(r: Run, speech: Utterance, text: string) {
    this.trackEcho(r, speech);
    // Stitch only adjacent output in playback order. A transcript can cross
    // a segment boundary, including when the first segment has since drained.
    const ordered = [...speech.echoOutput].sort(([a], [b]) => a - b);
    const references: string[] = [];
    let previous = 0;
    for (const [sequence, line] of ordered) {
      if (references.length && sequence === previous + 1) references[references.length - 1] += ' ' + line;
      else references.push(line);
      previous = sequence;
    }
    if (speech.legacyEcho) references.push(speech.legacyEcho);
    return withoutEcho(text, references);
  }
  private confirm(r: Run, speech: Utterance) {
    if (r.profile.speaker_lock?.enabled && !speech.speakerVerified) return;
    if (!r.muted && !speech.confirmed) speech.confirmed = this.interrupt(r, 'transcript_confirmed');
  }

  agentActivity(conversationId: string, busy: boolean) {
    const r = this.run;
    if (!r || r.target.conversationId !== conversationId || r.agentBusy === busy) return;
    r.agentBusy = busy;
    r.stoppedBusy = false;
    this.setPhase(r);
  }

  expectsEarlyDelivery(conversationId: string, input: string) {
    const r = this.run;
    return Boolean(r?.ready && r.target.conversationId === conversationId &&
      !r.sent.has(input) && !r.resolved.has(input) && !r.interrupted.has(input) &&
      [...r.posting.values()].some(post => !post.interrupted && !post.deliveredInput));
  }

  observeDelivery(conversationId: string, input: string, turnId: string, launchEpoch: string, utteranceId?: string) {
    const r = this.run;
    if (!r?.ready || r.target.conversationId !== conversationId || r.resolved.has(input) || r.interrupted.has(input)) return;
    if (!r.sent.has(input)) {
      // The query also contains old delivery rows. Only a matching outstanding
      // utterance can establish ownership before we know its message ID.
      const post = utteranceId ? r.posting.get(utteranceId) : undefined;
      if (!post || post.interrupted || (post.deliveredInput && post.deliveredInput !== input)) return;
      post.deliveredInput = input;
      if (r.debug) this.reportEarlyReplies(r, input);
    }
    this.noteTurn(r, input, { turnId, launchEpoch });
  }

  private noteTurn(r: Run, input: string, update: ObservedTurn) {
    if (!r.observed.has(input) && r.observed.size >= ACK_WINDOW) r.observed.delete(r.observed.keys().next().value!);
    r.observed.set(input, { ...r.observed.get(input), ...update });
  }

  private interrupt(r: Run, reason: string): boolean {
    if (!this.isCurrent(r) || !r.ready || r.wakeFailed) {
      r.debug?.add('interrupt', { reason, result: false, decision: 'call not ready' }, r.turn);
      return false;
    }
    const audio = r.turn && !r.turn.status && !r.turn.cancelled && !r.turn.playbackDone ? r.turn : undefined;
    // Delivery can identify a prompt before its POST returns a message ID.
    // Prefer that match to provisional IDs from the live reply stream.
    const earlyInputs = [...r.posting.values()].flatMap(post =>
      post.interrupted ? [] : post.deliveredInput ? [post.deliveredInput] : post.earlyInputs ?? []);
    const pendingInputs = [...new Set([...r.sent, ...earlyInputs])]
      .filter(input => !r.resolved.has(input) && !r.interrupted.has(input) &&
        (r.sent.has(input) || r.observed.has(input)));
    const liveInputs = pendingInputs.filter(input => !r.observed.get(input)?.final && !r.finalized.has(input));
    const current = r.observed.get(liveInputs.at(-1) ?? '');
    // A previous reply may still be draining while the next prompt is
    // already running. Select the stop target independently of the audio.
    const active = liveInputs.length > 0 || (!audio?.final && r.agentBusy && !r.stoppedBusy);
    const unplayedInputs = pendingInputs.filter(input => r.observed.get(input)?.replyId);
    if (!audio && !active && !unplayedInputs.length) {
      // A failed stop outlives the locally cleared playback and sent IDs.
      r.debug?.add('interrupt', { reason, result: Boolean(r.stop), decision: r.stop ? 'retry stop' : 'nothing to interrupt' }, r.turn);
      if (!r.stop) return false;
      this.requestStop(r, r.stop);
      return true;
    }

    const unplayed = r.observed.get(unplayedInputs.at(-1) ?? '');
    const replyId = audio?.replyId || current?.replyId || unplayed?.replyId;
    const heard = audio?.heard ?? 0;
    r.debug?.add('interrupt', { reason, result: true, heard_until: heard, replyId, cancelledPlayback: Boolean(audio), cancelAgent: Boolean(active) }, audio ?? r.turn);
    if (replyId) {
      r.heard = { interrupted_reply_id: replyId, heard_until: heard };
      this.rememberHeard(replyId, heard);
    }
    for (const input of new Set([...liveInputs, ...unplayedInputs, ...(audio?.inputs ?? [])])) {
      const offset = audio?.inputs.has(input) ? heard : 0;
      r.interrupted.set(input, offset);
      if (r.debug) this.rememberDebugInterruption(r, input, reason, offset, audio?.inputs.has(input) ? audio : undefined);
      const observedReply = r.observed.get(input)?.replyId;
      if (observedReply && observedReply !== replyId) this.rememberHeard(observedReply, offset);
      if (r.interrupted.size > ACK_WINDOW) r.interrupted.delete(r.interrupted.keys().next().value!);
      r.sent.delete(input);
    }
    if (audio) {
      this.log(r, 'log', 'playback.interrupt', { bytes: audio.audioBytes });
      audio.cancelled = true;
      this.clearPlayback(r);
      this.send(r, { type: 'barge_in', stage: 'confirm', turn_id: audio.id, turn_seq: audio.seq });
    }
    this.duck(r, false, reason);
    if (active && this.isCurrent(r)) {
      r.stoppedBusy = true;
      const expected = current?.turnId && current.launchEpoch
        ? { turnId: current.turnId, launchEpoch: current.launchEpoch } : undefined;
      // A reply can precede its POST acknowledgement. Mark existing sends
      // by utterance now, and bind the fence to the message ID at register().
      for (const post of r.posting.values()) {
        if (r.debug) post.debugInterruptionReason ??= reason;
        post.interrupted = true;
      }
      this.requestStop(r, r.stop ??= { expected });
    } else if (r.stop) this.requestStop(r, r.stop);
    this.setPhase(r);
    this.drainReplies(r);
    return true;
  }
  private requestStop(r: Run, stop: StopRequest) {
    if (stop.result && !stop.failed) return;
    stop.failed = false;
    // Both success and a stale, already-ended turn are handled by the
    // environment. A genuine failure must never release the next POST.
    r.debug?.add('cancellation', { operation: 'agent.stop', stage: 'request', acpTurnId: stop.expected?.turnId }, r.turn);
    stop.result = this.env.cancel(r.target.agentId, stop.expected).then(() => {
      r.debug?.add('cancellation', { operation: 'agent.stop', stage: 'accepted_or_stale', acpTurnId: stop.expected?.turnId }, r.turn);
      if (r.stop === stop) r.stop = undefined;
      return true;
    }, cause => {
      stop.failed = true;
      if (r.stop === stop) this.error(r, 'turn_stop_failed', 'Could not stop the previous agent turn.', Boolean(r.retrySpeech), cause);
      return false;
    });
  }

  private async stopAcknowledged(r: Run) {
    while (r.stop) {
      if (!await r.stop.result) return false;
    }
    return true;
  }

  retrySpeech = () => {
    const r = this.run;
    const retry = r?.retrySpeech;
    if (!r?.ready || r.muted || !retry) return;
    r.retrySpeech = undefined;
    this.interrupt(r, 'retry_speech');
    void this.sendSpeech(r, retry.speech, retry.text);
  };

  private rememberHeard(replyId: string, heard: number) {
    if (!replyId) return;
    const values = new Map(this.state.heard);
    values.set(replyId, heard);
    if (values.size > ACK_WINDOW) values.delete(values.keys().next().value!);
    this.update({ heard: values });
  }

  async typed(conversationId: string): Promise<VoiceInput | undefined> {
    const r = this.run;
    if (!r || r.target.conversationId !== conversationId || r.wakeFailed) return;
    if (!r.ready) {
      if (r.stop) throw new Error('Reconnect the call before retrying your message.');
      return;
    }
    const socket = r.socket;
    this.interrupt(r, 'typed_input');
    const heard = r.heard;
    if (!await this.stopAcknowledged(r)) throw new Error('Could not stop the previous agent turn. Try sending again.');
    if (!socket || !this.isCurrent(r, socket)) throw new Error('The call changed before your message was sent. Try sending again.');
    const utterance_id = id();
    r.posting.set(utterance_id, { interrupted: false });
    this.clearRetrySpeech(r);
    return { utterance_id, source: 'typed', ...heard };
  }
  discardTyped(conversationId: string, voice: VoiceInput) {
    const r = this.run;
    if (r?.target.conversationId === conversationId) this.dropPost(r, voice.utterance_id);
  }
  private dropPost(r: Run, utteranceId: string) {
    r.posting.delete(utteranceId);
    if (r.debugEarlyReplies && !r.posting.size) r.debugEarlyReplies = undefined;
  }
  register(conversationId: string, voice: VoiceInput, messageId: string) {
    const r = this.run;
    if (!r?.ready || r.target.conversationId !== conversationId) return;
    const post = r.posting.get(voice.utterance_id);
    if (voice.source === 'typed' && !post) return;
    r.posting.delete(voice.utterance_id);
    if (!messageId || r.resolved.has(messageId)) {
      if (r.debug && messageId) this.reportEarlyReplies(r, messageId);
      else if (r.debugEarlyReplies && !r.posting.size) r.debugEarlyReplies = undefined;
      return;
    }
    if (post?.interrupted || r.interrupted.has(messageId)) {
      if (!r.interrupted.has(messageId)) {
        r.interrupted.set(messageId, 0);
        if (r.debug) this.rememberDebugInterruption(r, messageId, post?.debugInterruptionReason ?? 'interrupted_before_delivery', 0);
      }
      if (r.interrupted.size > ACK_WINDOW) r.interrupted.delete(r.interrupted.keys().next().value!);
    } else {
      r.sent.add(messageId);
      if (r.sent.size > ACK_WINDOW) r.sent.delete(r.sent.values().next().value!);
    }
    if (r.debug) this.reportEarlyReplies(r, messageId);
    if (voice.interrupted_reply_id === r.heard?.interrupted_reply_id) r.heard = undefined;
    this.setPhase(r);
    if (r.statusTimer && !post?.interrupted) return;
    const ready = r.pending.filter(item => item.inputIds.includes(messageId));
    r.pending = r.pending.filter(item => !item.inputIds.includes(messageId));
    for (const item of ready) this.observeReply(item, false);
  }
  private submit(r: Run, speech: Utterance) {
    if (r.profile.speaker_lock?.enabled && !speech.speakerVerified) return;
    const text = speech.final;
    if (!text || speech.discarded || r.muted) return;
    if (this.walkieTalkie) { this.submitWalkie(r, speech, text); return; }
    void this.sendSpeech(r, speech, text);
  }
  /**
   * Walkie-talkie: each utterance is held until one ENDS with "over" (an "over"
   * mid-sentence is just a word); then everything held is sent as one message.
   * "Over and out" sends what is held, if anything, and ends the call.
   */
  private submitWalkie(r: Run, speech: Utterance, text: string) {
    const { body, end } = walkieEnding(text);
    clearTimeout(r.walkieTimer);
    if (body) r.walkieHeld.push(body);
    const held = r.walkieHeld.join(' ').trim();
    if (!end) {
      this.view(r, { walkieHint: false });
      if (held) {
        this.showTranscript(r, speech, { state: 'held', text: held });
        r.walkieTimer = setTimeout(() => {
          if (this.isCurrent(r) && r.walkieHeld.length && !r.speech) this.view(r, { walkieHint: true });
        }, WALKIE_HINT_MS);
      }
      return;
    }
    r.walkieHeld = [];
    this.view(r, { walkieHint: false });
    const send = held ? this.sendSpeech(r, speech, held) : Promise.resolve();
    if (end === 'out') {
      void send.finally(() => {
        if (this.dispose(r, true)) this.env.playCommandCue?.('hangup');
      });
    }
  }
  private async sendSpeech(r: Run, speech: Utterance, text: string) {
    const socket = r.socket;
    const muteRevision = r.muteRevision;
    this.duck(r, false, 'submit_speech');
    const voice: VoiceInput = { utterance_id: speech.id, source: 'call', ...r.heard,
      ...(speech.language ? { language: speech.language } : {}) };
    try {
      const acknowledged = await this.stopAcknowledged(r);
      if (!this.isCurrent(r)) return;
      if (r.muted || muteRevision !== r.muteRevision) {
        this.showTranscript(r, speech, { state: 'not-sent', reason: 'call muted' });
        return;
      }
      if (!acknowledged || !socket || !this.isCurrent(r, socket)) {
        r.retrySpeech = { speech, text };
        this.showTranscript(r, speech, { state: 'not-sent', reason: 'delivery failed' });
        this.error(r, 'transcript_delivery_failed', acknowledged
          ? 'The call disconnected before your message was sent.'
          : 'Could not stop the previous agent turn. Your message was not sent.', true);
        return;
      }
      this.clearRetrySpeech(r);
      r.posting.set(voice.utterance_id, { interrupted: false });
      const mid = await this.env.send(r.target, text, voice, r.captureAbort?.signal ?? r.abort.signal, r.focus);
      if (this.isCurrent(r, socket)) {
        this.register(r.target.conversationId, voice, mid);
        this.showTranscript(r, speech, { state: 'sent', text });
      }
    } catch {
      if (socket && this.isCurrent(r, socket)) {
        this.showTranscript(r, speech, { state: 'not-sent', reason: 'delivery failed' });
        this.error(r, 'transcript_send_failed', 'The transcript could not be sent.');
      }
    }
    finally { this.dropPost(r, voice.utterance_id); }
  }
  private clearRetrySpeech(r: Run) {
    r.retrySpeech = undefined;
    if (this.state.error?.target === r.target && this.state.error.retrySpeech) this.update({ error: undefined });
  }

  observe = (event: ReplyObservation) => this.observeReply(event, true);

  private observeReply(event: ReplyObservation, incoming: boolean) {
    const r = this.run;
    if (!r?.ready || r.target.conversationId !== event.conversationId || !event.inputIds.length) return;
    if (incoming && r.debug) this.reportReplyObservation(r, event);
    if (r.completedReplies.has(event.messageId) || this.skipInterrupted(r, event)) return;
    const segmentSuffix = event.turnId?.match(/:s(\d+)$/);
    const root = event.turnId?.slice(0, segmentSuffix?.index) ?? '';
    if (event.turnId) {
      for (const input of event.inputIds) {
        if (!r.resolved.has(input)) this.noteTurn(r, input, {
          turnId: root, ...(event.launchEpoch ? { launchEpoch: event.launchEpoch } : {}),
          replyId: event.messageId, ...(event.final ? { final: true } : {}),
        });
      }
    }
    const belongsHere = () => event.inputIds.some(input => r.sent.has(input));
    if (!belongsHere()) {
      if (event.turnId) {
        const early = event.inputIds.filter(input => !r.resolved.has(input));
        if (early.length) for (const post of r.posting.values()) {
          if (!post.interrupted) post.earlyInputs = early;
        }
      } else {
        // The durable result may be the first terminal event to arrive.
        for (const input of event.inputIds) {
          if (r.observed.has(input)) this.noteTurn(r, input, { final: true });
        }
      }
      this.deferReply(r, event);
      return;
    }
    if (r.statusTimer) { this.deferReply(r, event); return; }
    const socket = r.socket;
    r.work = r.work.then(async () => {
      if (!socket || !this.isCurrent(r, socket)) return;
      if (!belongsHere() || r.completedReplies.has(event.messageId) || this.skipInterrupted(r, event)) return;
      const previous = r.turn;
      const same = previous && !previous.status &&
        (Boolean(root && previous.acpTurnId === root) ||
          event.messageId === previous.replyId || event.inputIds.some(id => previous.inputs.has(id)));
      if (same) for (const id of event.inputIds) previous.inputs.add(id);
      const inputs = same ? previous.inputs : event.inputIds;

      if (!event.turnId) {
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
      const diagnostic = r.debug && r.debugDecryptions?.get(event);
      const text = diagnostic ? await diagnostic : event.sealed ? await this.env.decrypt(event.sealed) : '';
      if (!this.isCurrent(r, socket) || this.skipInterrupted(r, event) || !belongsHere()) return;
      const turn = r.turn === previous && same ? previous : this.newTurn(r, event.inputIds, event.messageId, false, root);
      if (turn.cancelled || turn.final) return;
      if (event.turnId) {
        this.streamSegment(r, turn, Number(segmentSuffix?.[1] ?? 0), event, text);
      } else {
        turn.replyId = event.messageId;
        turn.replyIds.add(event.messageId);
        this.showSpokenReply(r, turn);
        const suffix = durableSuffix(turn, text, r.debug ? fields => r.debug?.add('consistency_check', fields, turn) : undefined);
        r.debug?.add('consistency_check', { check: 'durable_suffix', streamed: turn.raw, durable: text,
          result: suffix !== undefined, suffix }, turn);
        // A final that continues the spoken text adds only the rest. Otherwise
        // (e.g. it holds only a later piece of the turn) speak all of it.
        this.sendText(r, turn, suffix ?? (turn.raw && !/\s$/.test(turn.raw) ? ` ${text}` : text), true);
        this.finishReply(r, event.messageId, turn.inputs);
      }
    }).catch(cause => {
      if (this.isCurrent(r)) this.log(r, 'warn', 'reply.processing_failed', undefined, cause);
    });
  }

  private rememberDebugInterruption(r: Run, input: string, reason: string, heard: number, turn?: Turn) {
    // Keep a small diagnostic record after playback retires its own fence.
    const interruptions = r.debugInterruptions ??= new Map();
    interruptions.set(input, { reason, heard, turn: turn && { id: turn.id, seq: turn.seq } });
    if (interruptions.size > ACK_WINDOW) interruptions.delete(interruptions.keys().next().value!);
  }

  private reportEarlyReplies(r: Run, input: string) {
    if (!r.debugEarlyReplies) return;
    const early = r.debugEarlyReplies;
    r.debugEarlyReplies = r.posting.size ? early.filter(event => !event.inputIds.includes(input)) : undefined;
    for (const event of early) if (event.inputIds.includes(input)) this.reportReplyObservation(r, event, input);
  }

  private reportReplyObservation(r: Run, event: ReplyObservation, confirmedInput?: string) {
    const debug = r.debug!;
    const interruptedInput = event.inputIds.find(input => r.debugInterruptions?.has(input));
    const input = interruptedInput ?? confirmedInput ?? event.inputIds.find(id => r.sent.has(id) || r.resolved.has(id))
      ?? [...r.posting.values()].find(post => post.deliveredInput && event.inputIds.includes(post.deliveredInput))?.deliveredInput;
    if (input === undefined) {
      // A reply may arrive before delivery identifies its input. Retain only
      // bounded candidates and never decrypt them until ownership is confirmed.
      if (!r.posting.size) return;
      const early = r.debugEarlyReplies ??= [];
      const size = (event.sealed?.length ?? 0) + early.reduce((sum, reply) => sum + (reply.sealed?.length ?? 0), 0);
      if (early.length < ACK_WINDOW && size <= DEBUG_REPLY_BUFFER_UNITS) early.push(event);
      else debug.addOmitted('reply_observation');
      return;
    }

    const observations = r.debugReplies ??= new Set();
    const key = JSON.stringify([event.messageId, event.turnId, event.launchEpoch, event.revision, event.segmentComplete, event.final]);
    if (observations.has(key)) return;
    this.remember(observations, key);

    const interruption = interruptedInput === undefined ? undefined : r.debugInterruptions?.get(interruptedInput);
    const previous = r.turn;
    const root = event.turnId?.replace(/:s\d+$/, '');
    const same = previous && !previous.status &&
      ((root && previous.acpTurnId === root) || previous.replyId === event.messageId ||
        event.inputIds.some(id => previous.inputs.has(id)));
    const turn = interruption?.turn ?? (same ? { id: previous.id, seq: previous.seq } : { id: root || input });
    const fields = interruption
      ? { skipReason: 'interrupted', interruptedInputId: interruptedInput, interruptReason: interruption.reason,
        heard_until: interruption.heard }
      : !event.turnId && (same && (previous.cancelled || previous.final) ||
        event.inputIds.some(id => r.finalized.has(id)))
        ? { skipReason: same && previous.cancelled ? 'playback_cancelled' : 'live_finalized' }
        : undefined;

    const units = event.sealed?.length ?? 0;
    const pending = r.debugPendingDecryptions ??= { count: 0, units: 0 };
    if (pending.count >= ACK_WINDOW || pending.units + units > DEBUG_REPLY_BUFFER_UNITS) {
      debug.addOmitted('reply_observation');
      return;
    }
    pending.count++;
    pending.units += units;
    // This is independent of playback deferral/coalescing. If playback uses
    // this same event it can reuse the read without another vault request.
    const decrypted = Promise.resolve().then(() => event.sealed ? this.env.decrypt(event.sealed) : '');
    (r.debugDecryptions ??= new WeakMap()).set(event, decrypted);
    void decrypted.then(text => {
      this.settleDebug(debug, 'reply_observation', { ...replyDebugFields(event, text), ...fields }, turn);
    }, cause => {
      r.debugDecryptions?.delete(event);
      this.settleDebug(debug, 'warning', { code: 'reply.debug_decrypt_failed',
        message: 'Could not decrypt the reply for the report.', messageId: event.messageId,
        ...fields, stack: debugStack(cause) }, turn);
    }).finally(() => {
      pending.count--;
      pending.units -= units;
    });
  }

  private streamSegment(r: Run, turn: Turn, index: number, event: ReplyObservation, text: string) {
    // Speak only the first streamed piece (segment 0 and its growing revisions)
    // for low latency. Later pieces wait for the durable final reply.
    const revision = event.revision ?? 0;
    const speak = index === 0 && !turn.streamClosed &&
      (turn.streamRevision === undefined || revision > turn.streamRevision) && text.startsWith(turn.raw);
    r.debug?.add('consistency_check', { check: 'first_segment', index, revision,
      previousRevision: turn.streamRevision, closed: turn.streamClosed, result: speak }, turn);
    if (!speak) return;
    turn.streamRevision = revision;
    turn.streamClosed = Boolean(event.segmentComplete || event.final);
    turn.replyIds.add(event.messageId);
    this.showSpokenReply(r, turn);
    this.sendText(r, turn, text.slice(turn.raw.length), event.final);
    if (event.final) for (const id of turn.inputs) this.remember(r.finalized, id);
  }
  private skipInterrupted(r: Run, event: ReplyObservation): boolean {
    const heard = event.inputIds.map(input => r.interrupted.get(input)).find(value => value !== undefined);
    if (heard === undefined) return false;
    this.rememberHeard(event.messageId, heard);
    if (!event.turnId) this.finishReply(r, event.messageId, event.inputIds.filter(input => r.interrupted.has(input)));
    return true;
  }
  private deferReply(r: Run, event: ReplyObservation) {
    if (r.completedReplies.has(event.messageId) || event.inputIds.every(value => r.resolved.has(value))) return;
    // Fast output can precede the normal POST ack or the previous turn's playback tail.
    r.pending = [...r.pending.filter(item => item.messageId !== event.messageId ||
      item.turnId !== event.turnId || (item.revision ?? 0) > (event.revision ?? 0)), event].slice(-ACK_WINDOW);
  }
  private drainReplies(r: Run) {
    const ready = r.pending.filter(item => item.inputIds.some(input => r.sent.has(input)));
    r.pending = r.pending.filter(item => !ready.includes(item));
    for (const item of ready) this.observeReply(item, false);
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
      r.observed.delete(input);
      r.interrupted.delete(input);
      this.remember(r.resolved, input);
    }
    this.setPhase(r);
  }
  private newTurn(r: Run, inputs: readonly string[], replyId: string, status: boolean, acpTurnId = ''): Turn {
    // Relay switches to the newer sequence. Buffered audio from the older one
    // is only kept for status transitions, where the same audio queue is intentional.
    if (r.turn && !r.turn.status) this.clearPlayback(r);
    clearTimeout(r.statusTimer);
    r.segment = undefined;
    const turn: Turn = r.turn = { id: id(), seq: ++r.turnSeq, inputs: new Set(inputs), acpTurnId, replyId, status, raw: '', heard: 0,
      cancelled: false, final: false, playbackDone: false, audioBytes: 0, replyIds: new Set([replyId]), streamClosed: false };
    this.log(r, 'log', 'playback.turn_start', { status });
    return turn;
  }
  private sendText(r: Run, turn: Turn, delta: string, final: boolean) {
    turn.raw += delta;
    turn.final = final;
    // At most 4 KB UTF-8 on the wire. Use code point boundaries.
    const chars = Array.from(delta);
    const chunk = 900;
    if (!chars.length && !final) return;
    for (let i = 0; i < Math.max(1, chars.length); i += chunk) {
      const text = chars.slice(i, i + chunk).join('');
      const last = final && i + chunk >= chars.length;
      const sent = this.send(r, { type: 'tts.text', turn_id: turn.id, turn_seq: turn.seq, text, final: last });
      r.debug?.add('tts_client_chunk', { text, final: last, sent }, turn);
      if (!sent) break;
    }
  }
  private audio(r: Run, frame: ArrayBuffer) {
    if (frame.byteLength <= 5 || frame.byteLength > 5 + FRAME_BYTES) {
      this.log(r, 'warn', 'playback.invalid_frame_size', { bytes: frame.byteLength });
      return;
    }
    const view = new DataView(frame);
    if (view.getUint8(0) !== 2 || view.getUint32(1) !== r.down) {
      this.log(r, 'warn', 'playback.invalid_frame_header', { bytes: frame.byteLength, receivedSeq: view.getUint32(1) });
      this.pause(r, 'invalid_audio_frame');
      return;
    }
    r.down++;
    const turn = r.turn;
    const segment = r.segment;
    if (!segment || !turn || turn.cancelled) return;
    const scheduled = segment.hasStarted ? undefined : (hasStarted: () => boolean) => {
      // Several PCM frames can be waiting for this segment's first schedule.
      if (segment.hasStarted) return;
      segment.hasStarted = hasStarted;
      this.rememberOutput(r, { sequence: segment.sequence, text: segment.text, hasStarted });
    };
    const bytes = frame.byteLength - 5;
    if (!turn.audioBytes) this.log(r, 'log', 'playback.first_frame', { bytes });
    if (!r.playback.push(new Uint8Array(frame, 5), scheduled)) this.playbackOverflow(r, turn);
    else {
      turn.audioBytes += bytes;
      if (!segment.receivedAudio) {
        segment.receivedAudio = true;
        this.queueSpokenChunk(r, turn, segment);
      }
    }
  }
  private playbackOverflow(r: Run, turn: Turn) {
    // Fail the complete spoken turn. Never resume at a later segment, and
    // invalidate playback markers before clearing the queue.
    turn.cancelled = true;
    r.segment = undefined;
    this.clearPlayback(r);
    this.duck(r, false, 'playback_overflow');
    this.log(r, 'warn', 'playback.buffer_limit', { acceptedBytes: turn.audioBytes });
    this.error(r, 'playback_buffer_full', turn.status
      ? 'Status audio exceeded the audio buffer limit.'
      : 'This reply exceeded the audio buffer limit. Read the complete reply in chat.');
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
      else {
        if (r.turn?.status) r.turn.playbackDone = true;
        this.drainReplies(r);
      }
      return;
    }
    if (r.ttsUnavailable) {
      this.speakFallback(r, text);
      if (r.wakeFailed) this.finishFailed(r);
      else {
        if (r.turn?.status) r.turn.playbackDone = true;
        this.drainReplies(r);
      }
      return;
    }
    this.sendText(r, this.newTurn(r, [], '', true), text, true);
    r.statusTimer = setTimeout(() => {
      this.log(r, 'warn', 'playback.status_timeout');
      this.statusNext(r);
    }, STATUS_TIMEOUT_MS);
  }
  private speakFallback(r: Run, text: string) {
    this.statusCancel?.();
    let output: EchoOutput | undefined;
    let cancel: (() => void) | undefined;
    const finish = (ended: boolean) => {
      if (this.statusCancel !== stop) return;
      this.statusCancel = undefined;
      if (output) {
        if (ended) output.until = Date.now() + ECHO_TAIL_MS;
        else r.recentOutput = r.recentOutput.filter(entry => entry !== output);
      }
    };
    const stop = () => {
      r.debug?.add('cancellation', { operation: 'browser status speech' }, r.turn);
      finish(false);
      cancel?.();
    };
    this.statusCancel = stop;
    r.debug?.add('tts_browser_fallback', { stage: 'request_start', text, language: r.profile.language }, r.turn);
    cancel = this.env.speakStatus(text, r.profile.language, {
      start: () => {
        if (!this.isCurrent(r) || this.statusCancel !== stop || output) return;
        // The browser may enqueue a line without ever speaking it.
        r.debug?.add('tts_browser_fallback', { stage: 'first_audio' }, r.turn);
        output = { sequence: ++r.outputSeq, text, hasStarted: () => true, browserSpeech: true };
        this.rememberOutput(r, output);
      },
      end: () => { r.debug?.add('tts_browser_fallback', { stage: 'request_end' }, r.turn); finish(true); },
      error: () => {
        this.log(r, 'warn', 'playback.browser_speech_failed');
        finish(false);
      },
    });
  }
  private finishFailed(r: Run) {
    this.error(r, 'agent_wake_failed', this.state.active?.caption || 'The agent did not start. Try again.');
    // The call ends in the relay, but the manager still owns the final cue.
    this.dispose(r, true, r.ttsUnavailable);
  }
  private control(r: Run, raw: string) {
    let event: any;
    try { event = JSON.parse(raw); }
    catch { this.log(r, 'warn', 'socket.invalid_control'); return; }
    switch (event?.type) {
      case 'ping': this.watch(r); this.send(r, { type: 'pong' }); break;
      case 'voice_tts_unavailable':
        this.log(r, 'warn', 'playback.provider_unavailable');
        r.ttsUnavailable = true;
        if (r.turn?.status) this.speakFallback(r, r.turn.raw);
        break;
      case 'voice_status': {
        const phase = event.phase;
        if (phase !== 'waking' && phase !== 'ready' && phase !== 'failed') break;
        this.log(r, phase === 'failed' ? 'warn' : 'log', 'relay.agent_phase', { phase });
        const caption = statusCaption(event, r.target.name, r.sawWake, r.profile.language);
        r.sawWake ||= phase === 'waking';
        r.wakeFailed = phase === 'failed';
        this.view(r, { caption });
        if (r.transferCue) {
          r.statusQueue.push(r.transferCue);
          r.transferCue = undefined;
        }
        r.statusQueue.push(caption);
        if (!r.statusTimer || r.ttsUnavailable) this.statusNext(r);
        if (phase === 'ready' && this.isCurrent(r)) {
          r.ready = true;
          r.pausedAt = undefined;
          r.reconnectAttempts = 0;
          clearTimeout(r.timer);
          this.setPhase(r);
          this.ensureCapture(r);
        }
        break;
      }
      case 'voice_codec':
        if (event.codec === 'pcm16' || event.codec === 'ogg-opus' && r.opus) {
          r.codec = event.codec;
          this.log(r, 'log', 'capture.codec_selected', { captureRate: 16_000, maxFrameBytes: FRAME_BYTES });
          this.ensureCapture(r);
        } else this.log(r, 'warn', 'capture.codec_unsupported');
        break;
      case 'voice_call_moved':
        this.followFocus(r, event.focus);
        break;
      case 'voice_device_revoked':
        this.error(r, 'device_revoked', 'The call moved to another device.');
        this.dispose(r, false);
        break;
      case 'voice_call_state':
        if (event.state === 'ended') this.dispose(r, false);
        break;
      case 'debug.stt':
      case 'debug.tts': {
        if (!r.debug) break;
        const { stage, text, utterance_id, segment_id, turn_id, turn_seq, language, codec, final, debug_ms, debug_part, debug_last, debug_seq } = event;
        const turn = typeof turn_id === 'string' && Number.isSafeInteger(turn_seq) ? { id: turn_id, seq: turn_seq } : undefined;
        const str = (value: unknown) => typeof value === 'string' ? value : undefined;
        const provider = event.type === 'debug.stt' ? 'stt' : 'tts';
        if (r.debugRelaySeq && Number.isSafeInteger(debug_seq) && debug_seq > r.debugRelaySeq[provider]) {
          const omitted = debug_seq - r.debugRelaySeq[provider] - 1;
          if (omitted) r.debug.add('warning', { code: 'debug_relay_gap',
            message: 'The voice relay omitted diagnostic frames.', provider, omitted }, turn);
          r.debugRelaySeq[provider] = debug_seq;
        }
        r.debug.add(provider === 'stt' ? 'stt_provider' : 'tts_provider', {
          stage: str(stage), text: str(text), utteranceId: str(utterance_id), segmentId: str(segment_id), language: str(language),
          mode: str(codec), final: final === true,
          requestMs: Number.isFinite(debug_ms) ? debug_ms : undefined,
          relaySequence: Number.isSafeInteger(debug_seq) ? debug_seq : undefined,
          part: Number.isSafeInteger(debug_part) ? debug_part : undefined, last: debug_last === true,
        }, turn);
        break;
      }
      case 'transcript.partial': {
        r.debug?.add('stt_result', { final: event.type === 'transcript.final',
          utteranceId: typeof event.utterance_id === 'string' ? event.utterance_id : undefined,
          text: typeof event.text === 'string' ? event.text : undefined,
          language: typeof event.language === 'string' ? event.language : undefined,
          stage: typeof event.stage === 'string' ? event.stage : undefined }, r.turn);
        const speech = r.speech;
        if (speech && speech.id === event.utterance_id && !speech.discarded && speech.final === undefined &&
            typeof event.text === 'string') {
          const snapshot = event.stage === 'snapshot';
          let raw = event.text;
          if (!snapshot && event.stage !== 'replacement') {
            // Native STT sends deltas, not replacements. Keep whitespace at
            // the join and filter the whole hypothesis, including split echo.
            const prior = speech.nativeHypothesis;
            speech.nativeHypothesis = prior !== null && (prior?.length ?? 0) + raw.length <= MAX_NATIVE_HYPOTHESIS_CHARS
              ? (prior ?? '') + raw : null;
            raw = speech.nativeHypothesis ?? '';
          }
          const text = this.cleanSpeech(r, speech, raw);
          if (r.muted) break;
          const commandCandidate = couldBeCallCommand(raw);
          if (!speech.finishing && r.transcriptUtterance === speech.id) {
            // Replace the entire hypothesis, including when filtering removes it.
            this.view(r, { transcript: text && !commandCandidate ? { state: 'preview', text } : undefined });
          }
          r.debug?.add('command_candidate', { result: commandCandidate, stage: 'partial', utteranceId: speech.id }, r.turn);
          if (!commandCandidate && text && !snapshot) this.confirm(r, speech);
        }
        break;
      }
      case 'transcript.final': {
        r.debug?.add('stt_result', { final: event.type === 'transcript.final',
          utteranceId: typeof event.utterance_id === 'string' ? event.utterance_id : undefined,
          text: typeof event.text === 'string' ? event.text : undefined,
          language: typeof event.language === 'string' ? event.language : undefined,
          stage: typeof event.stage === 'string' ? event.stage : undefined }, r.turn);
        const speech = r.speech;
        if (speech && speech.id === event.utterance_id && !speech.discarded && typeof event.text === 'string') {
          speech.nativeHypothesis = undefined;
          const text = this.cleanSpeech(r, speech, event.text);
          speech.echoOutput.clear();
          speech.legacyEcho = undefined;
          // Match the whole raw utterance and require it to survive echo
          // filtering. Removing an echoed prefix must not create a command.
          const command = callCommand(event.text);
          r.debug?.add('command_candidate', { result: Boolean(command), command, stage: 'final', utteranceId: speech.id }, r.turn);
          if (command && callCommand(text) === command) {
            speech.discarded = true;
            if (command === 'hangup') {
              if (this.dispose(r, true)) this.env.playCommandCue?.(command);
            } else {
              const changed = this.setMuted(r, command === 'mute');
              this.clearTranscript(r);
              r.transcriptUtterance = speech.id;
              this.showTranscript(r, speech, { state: 'command', text: r.muted ? 'Muted' : 'Unmuted' });
              if (changed) this.env.playCommandCue?.(command);
            }
            break;
          }
          if (r.muted) {
            speech.discarded = true;
            break;
          }
          speech.final = text;
          speech.language = typeof event.language === 'string' ? event.language : undefined;
          if (speech.final) {
            this.showTranscript(r, speech, { state: 'sending', text: speech.final });
            this.confirm(r, speech);
          } else {
            speech.discarded = true;
            this.showTranscript(r, speech, { state: 'not-sent',
              reason: withoutEcho(event.text, []) ? 'filtered as echo' : 'no speech' });
          }
        }
        break;
      }
      case 'speech.ready':
      case 'speech.busy':
        r.debug?.add('stt_client_end', { utteranceId: typeof event.utterance_id === 'string' ? event.utterance_id : undefined, busy: event.type === 'speech.busy' }, r.turn);
        if (event.error || event.type === 'speech.busy') {
          this.log(r, 'warn', 'relay.speech_error', bridgeVoiceError(event.error ?? 'voice_stt_busy'));
        }
        if (r.speech && r.speech.id === event.utterance_id) {
          const speech = r.speech;
          r.speech = undefined;
          if (!speech.discarded && !speech.final) {
            this.showTranscript(r, speech, { state: 'not-sent',
              reason: event.error || event.type === 'speech.busy' ? 'transcription failed' : 'no speech' });
          }
          if (event.type === 'speech.ready') void this.submit(r, speech);
          else if (!speech.endSent) this.send(r, { type: 'speech.discard', utterance_id: speech.id });
          if (r.profile.speaker_lock?.enabled) {
            r.overlap = undefined;
            this.duck(r, false, 'stt_ready');
            this.admitSpeaker(r);
          }
          else if (r.held) this.speechStart(r);
          else this.duck(r, false, 'stt_ready');
          this.setPhase(r);
        }
        break;
      case 'tts.segment':
        if (r.turn && !r.turn.cancelled && event.turn_seq === r.turn.seq && event.turn_id === r.turn.id) {
          const text = typeof event.text === 'string' ? event.text : '';
          r.segment = { id: event.segment_id, text, sequence: ++r.outputSeq };
        }
        break;
      case 'tts.segment.end':
        if (r.turn && event.turn_seq === r.turn.seq && event.turn_id === r.turn.id && r.segment?.id === event.segment_id) {
          const turn = r.turn;
          const segment = r.segment!;
          // A pending segment's start marker may not have registered yet.
          if (typeof event.text === 'string') segment.text = event.text;
          const { text } = segment;
          r.segment = undefined;
          // The end control can arrive ahead of its scheduled PCM. Use
          // the playback cursor—not arrival time—to select references.
          if (segment.hasStarted) this.rememberOutput(r, { sequence: segment.sequence, text, hasStarted: segment.hasStarted });
          this.queueSpokenChunk(r, turn, segment);
          r.playback.afterQueued(() => {
            if (this.run !== r) return;
            const output = r.recentOutput.find(entry => entry.sequence === segment.sequence);
            if (output) output.until = Date.now() + ECHO_TAIL_MS;
            if (r.turn !== turn || turn.cancelled) return;
            if (!turn.status && text) {
              // Conservative boundary. Do not claim filtered or transformed text was heard.
              const index = turn.raw.indexOf(text, turn.heard);
              if (index >= 0) turn.heard = index + text.length;
            }
            if (turn.progress && segment.progressIndex !== undefined) {
              const heard = segment.progressIndex + 1;
              if (heard > turn.progress.heard) {
                turn.progress = { ...turn.progress, heard };
                this.showSpokenReply(r, turn);
              }
            }
          });
        }
        break;
      case 'tts.turn.end':
        if (r.turn && event.turn_seq === r.turn.seq && event.turn_id === r.turn.id) {
          const turn = r.turn;
          this.log(r, 'log', 'playback.turn_end_received', { bytes: turn.audioBytes });
          if (!turn.cancelled && turn.progress?.preview) {
            turn.progress = { ...turn.progress, preview: false };
            this.showSpokenReply(r, turn);
          }
          r.playback.afterQueued(() => {
            if (this.run !== r || r.turn !== turn || turn.cancelled) return;
            turn.playbackDone = true;
            this.showSpokenReply();
            this.log(r, 'log', 'playback.turn_drained', { bytes: turn.audioBytes });
            if (turn.status) this.statusNext(r);
            else this.drainReplies(r);
          });
        }
        break;
      case 'error': {
        const info = bridgeVoiceError(event.error);
        this.log(r, 'warn', 'relay.error', {
          ...info, wireTurnId: shortVoiceId(event.turn_id),
          wireTurnSeq: Number.isSafeInteger(event.turn_seq) && event.turn_seq >= 0 ? event.turn_seq : undefined,
        });
        this.error(r, info.code, speechServiceError(info.code));
        break;
      }
    }
  }
}
