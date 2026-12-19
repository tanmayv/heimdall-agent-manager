import { test } from 'node:test';
import assert from 'node:assert/strict';
import { setImmediate } from 'node:timers/promises';
import { CallManager, type CallEnvironment, type CallFocus, type VoiceInput } from '../src/ui/services/voice/CallManager.ts';
import { callCommand, couldBeCallCommand } from '../src/ui/services/voice/callCommands.ts';
import { deliveryObservation, observeAssistantOutput, publishAssistantOutput } from '../src/ui/services/voice/assistantObservation.ts';
import { openPlayback } from '../src/ui/services/voice/browserAudio.ts';
import { PlaybackEchoCanceller } from '../src/ui/services/voice/echoCapture.js';
import { AUDIO_RATE, FRAME_BYTES } from '../src/ui/services/voice/pcm.ts';
import { SPEAKER_DIM, SPEAKER_MODEL, SPEAKER_THRESHOLD } from '../src/ui/services/voice/speakerModelConfig.ts';

const target = { agentId: 'agent', conversationId: 'chat', name: 'Agent', href: '#chat' };
const profile = { enabled: true, stt_provider_id: 'vp_18eda432beefabcd', tts_provider_id: 'vp_18eda432cafeabcd', language: 'en' };
const playbackStub = () => ({
  push(_pcm: Uint8Array, scheduled?: (hasStarted: () => boolean) => void) { scheduled?.(() => true); return true; },
  afterQueued(done: () => void) { done(); }, duck() {}, clear() {}, close() {},
});

async function fixture(t, playback: CallEnvironment['playback'] = playbackStub, policy: 'cancel' | 'queue' = 'cancel',
  speakStatus: CallEnvironment['speakStatus'] = () => () => {}, stop?: () => Promise<void>, postAck?: (messageId: string) => Promise<void>, vad?: Parameters<CallManager['start']>[1]['vad'], debug?: boolean,
  hooks?: { release?: () => Promise<void>; decrypt?: (sealed: string) => Promise<string>; providerStatus?: boolean;
    playCommandCue?: CallEnvironment['playCommandCue']; capturingCommandCue?: CallEnvironment['capturingCommandCue'];
    codec?: 'pcm16' | 'ogg-opus'; speakerLock?: Parameters<CallManager['start']>[1]['speaker_lock'];
    speakerModel?: CallEnvironment['speakerModel']; speakerHoldMs?: number }) {
  const wire: any[] = [];
  const cancellations: any[] = [];
  const spoken: string[] = [];
  const voiceInputs: VoiceInput[] = [];
  const releases: string[] = [];
  let capture: any, playing: (value: boolean) => void;
  let debugRequested = false;
  const socket: any = {
    readyState: 1, bufferedAmount: 0,
    send(value: string | Uint8Array) { wire.push(typeof value === 'string' ? JSON.parse(value) : { type: 'audio', bytes: value }); },
    close() {},
  };
  const focus = { session_id: 'call', epoch: 1, device_id: 'tab', agent_instance_id: 'agent' };
  const env: CallEnvironment = {
    deviceId: 'tab', async acquire() { return { conflict: false, focus }; },
    async release(selected) { releases.push(selected.session_id); await hooks?.release?.(); },
    ...(debug === undefined ? {} : { debugEnabled: () => debug }),
    playCommandCue: hooks?.playCommandCue,
    capturingCommandCue: hooks?.capturingCommandCue,
    speakerModel: hooks?.speakerModel,
    speakerHoldMs: hooks?.speakerHoldMs,
    async connect(_focus, _opus, _signal, report) { debugRequested = Boolean(report); return socket; },
    async capture(events) { capture = events; return { mute() {}, close() {} }; },
    playback(update) { playing = update; return playback(update); },
    async supportsOpus() { return hooks?.codec === 'ogg-opus'; },
    async encodeOpus() { return [Uint8Array.of(79, 103, 103, 83)]; },
    async send(_, text, voice) {
      spoken.push(text);
      voiceInputs.push(voice);
      const messageId = 'speech_' + spoken.length;
      await postAck?.(messageId);
      return messageId;
    },
    async cancel(...args) { cancellations.push(args); await stop?.(); },
    async decrypt(text) { return hooks?.decrypt ? hooks.decrypt(text) : text; },
    speakStatus,
  };
  const manager = new CallManager(env);
  t.after(() => manager.destroy());
  await manager.start(target, { ...profile, interrupt_policy: policy, vad, speaker_lock: hooks?.speakerLock });
  const control = (data: object) => socket.onmessage({ data: JSON.stringify(data) });
  if (!hooks?.providerStatus) control({ type: 'voice_tts_unavailable' }); // isolate reply TTS from the status line
  control({ type: 'voice_status', phase: 'ready' });
  control({ type: 'voice_codec', codec: hooks?.codec ?? 'pcm16' });
  const acknowledge = (id: string) => manager.register('chat', { utterance_id: id, source: 'call' }, id);
  const observe = (sealed: string, inputIds: string[], event: Record<string, any>) => manager.observe({
    conversationId: 'chat', final: false, messageId: 'reply', sealed, inputIds, ...event,
  });
  const tts = () => wire.filter(evt => evt.type === 'tts.text');
  const interruptSpeech = (text: string) => {
    playing(true);
    capture.start();
    const start = wire.filter(event => event.type === 'speech.start').at(-1);
    control({ type: 'transcript.partial', utterance_id: start.utterance_id, text });
  };
  const beginSpeech = (simulatePlayback = true) => {
    if (simulatePlayback) playing(true);
    capture.start();
    return wire.filter(event => event.type === 'speech.start').at(-1).utterance_id;
  };
  const endSpeech = () => capture.end(true);
  const speechFrame = () => capture.frame(new Float32Array(512));
  const speechFrames = (count: number, positive = true) => {
    const frame = new Float32Array(512); // Silero v5 uses 32 ms frames at 16 kHz.
    for (let i = 0; i < count; i++) capture.frame(frame, positive);
  };
  const deliverTranscript = async (utterance_id: string, text: string) => {
    control({ type: 'transcript.final', utterance_id, text });
    if (socket.onmessage) control({ type: 'speech.ready', utterance_id });
    await setImmediate();
  };
  const say = async (text: string) => {
    const utterance = beginSpeech();
    control({ type: 'transcript.partial', utterance_id: utterance, text });
    await endSpeech();
    await deliverTranscript(utterance, text);
  };
  let down = 0;
  const sendPCM = (bytesOrSamples: number | Float32Array = 2, sample = 0) => {
    const pcm = new Uint8Array(5 + (typeof bytesOrSamples === 'number' ? bytesOrSamples : bytesOrSamples.length * 2));
    pcm[0] = 2;
    const view = new DataView(pcm.buffer);
    view.setUint32(1, down++);
    if (typeof bytesOrSamples === 'number') pcm[5] = sample;
    else bytesOrSamples.forEach((value, i) => view.setInt16(5 + 2 * i, Math.round(value * 32768), true));
    socket.onmessage({ data: pcm.buffer });
  };
  return { manager, acknowledge, control, observe, tts, socket, wire, cancellations, interruptSpeech,
    beginSpeech, endSpeech, speechFrame, speechFrames, deliverTranscript, say, spoken, voiceInputs, sendPCM, releases,
    captureStart: (samples?: number) => capture.start(samples), captureFrame: (frame: Float32Array) => capture.frame(frame, true),
    captureEnd: (valid: boolean) => capture.end(valid), setPlaying: (value: boolean) => playing(value),
    get debugRequested() { return debugRequested; }, level: (...args: unknown[]) => capture.debugLevels?.(...args) };
}

const speakerReference = (axis: number) => Float32Array.from({ length: SPEAKER_DIM }, (_, i) => Number(i === axis));
const speakerLock = { enabled: true, threshold: SPEAKER_THRESHOLD, model: SPEAKER_MODEL,
  dim: SPEAKER_DIM, embedding: Array.from(speakerReference(0)) };
const voicedFrames = (f: Awaited<ReturnType<typeof fixture>>, n: number, value = 0.2) => {
  for (let i = 0; i < n; i++) f.captureFrame(new Float32Array(512).fill(value));
};
const mediaEvents = (f: Awaited<ReturnType<typeof fixture>>, from: number) =>
  f.wire.slice(from).filter(event => ['speech.start', 'audio', 'speech.end', 'speech.discard', 'barge_in', 'tts.cancel'].includes(event.type));

for (const codec of ['pcm16', 'ogg-opus'] as const) {
  test(`speaker lock on ${codec} rejects before STT and only lets the verified speaker interrupt and deliver`, async t => {
    type Extraction = Awaited<ReturnType<NonNullable<CallEnvironment['speakerModel']>['embed']>>;
    const checks: Array<ReturnType<typeof Promise.withResolvers<Extraction>>> = [];
    const gains: boolean[] = [];
    let warms = 0;
    const f = await fixture(t, () => ({ ...playbackStub(), duck(value) { gains.push(value); } }),
      'cancel', undefined, undefined, undefined, { barge_in_ms: 64 }, true, {
        codec, speakerLock, speakerModel: {
          async warm() { warms++; },
          embed() { const check = Promise.withResolvers<Extraction>(); checks.push(check); return check.promise; },
        },
      });
    assert.equal(warms, 1);
    f.acknowledge('previous');
    f.observe('The agent is talking.', ['previous'], { turnId: 'acp:prior:s0', launchEpoch: 'epoch', revision: 1 });
    await setImmediate();
    f.setPlaying(true);
    const offset = f.wire.length;

    voicedFrames(f, 1, 0.6);
    f.captureStart(512);
    voicedFrames(f, 36, 0.6);
    assert.equal(checks.length, 0, '1,184 ms does not meet the 1.2 s floor');
    voicedFrames(f, 1, 0.6);
    if (codec === 'ogg-opus') {
      assert.equal(checks.length, 0, 'batch scores at VAD end');
      await f.endSpeech();
    }
    assert.equal(checks.length, 1);
    assert.deepEqual(mediaEvents(f, offset), []);
    assert.ok(!gains.includes(true));

    const prior = f.wire.length;
    checks[0].resolve({ embedding: speakerReference(1), ms: 95 });
    await setImmediate();
    if (codec === 'pcm16') {
      voicedFrames(f, 3, 0.6);
      await f.endSpeech();
    }
    assert.deepEqual(mediaEvents(f, prior), []);
    assert.ok(!gains.includes(true), 'a rejected segment never ducks');
    assert.deepEqual(f.cancellations, []);
    assert.deepEqual(f.spoken, []);
    assert.equal(f.manager.readDebugReport()?.entries.filter(entry => entry.kind === 'speaker_decision').length, 1);
    const rejected = f.manager.readDebugReport()!.entries.find(entry => entry.kind === 'speaker_decision')!.fields;
    assert.equal(rejected.score, 0);
    assert.equal(rejected.accepted, false);
    f.control({ type: 'transcript.partial', utterance_id: rejected.utteranceId, text: 'Unexpected partial' });
    await f.deliverTranscript(String(rejected.utteranceId), 'Unexpected final');
    assert.deepEqual(f.cancellations, []);
    assert.deepEqual(f.spoken, []);

    voicedFrames(f, 1);
    f.captureStart(512);
    voicedFrames(f, 37);
    if (codec === 'ogg-opus') await f.endSpeech();
    assert.equal(checks.length, 2);
    assert.deepEqual(mediaEvents(f, offset), []);
    checks[1].resolve({ embedding: speakerReference(0), ms: 105 });
    await setImmediate();
    let media = mediaEvents(f, offset);
    assert.equal(media[0].type, 'speech.start');
    const utterance = media[0].utterance_id;
    assert.equal(media.filter(event => event.type === 'barge_in' && event.stage === 'confirm').length, 1);
    assert.equal(f.cancellations.length, 1);
    if (codec === 'pcm16') {
      const buffered = media.filter(event => event.type === 'audio');
      assert.equal(buffered.length, 38, 'each held frame flushes once, including onset');
      for (const { bytes } of buffered) assert.equal(new DataView(bytes.buffer, bytes.byteOffset).getInt16(5, true), 6553);
      assert.ok(!media.some(event => event.type === 'speech.end'));
      voicedFrames(f, 1);
      await f.endSpeech();
      media = mediaEvents(f, offset);
      assert.equal(media.filter(event => event.type === 'audio').length, 39);
    }
    assert.equal(media.at(-1).type, 'speech.end');
    await f.deliverTranscript(utterance, 'Please check the build.');
    assert.deepEqual(f.spoken, ['Please check the build.']);
    const decisions = f.manager.readDebugReport()!.entries.filter(entry => entry.kind === 'speaker_decision');
    assert.deepEqual(decisions.map(entry => [entry.fields.accepted, entry.fields.score]), [[false, 0], [true, 1]]);
    assert.equal(decisions[1].fields.verificationMs, 105);
  });
}

test('a pending PCM speaker check cannot hold the previous STT receipt or survive a mute transition', async t => {
  const pending = Promise.withResolvers<{ embedding: Float32Array; ms: number }>();
  let calls = 0;
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, true, {
    speakerLock, speakerHoldMs: 1375, speakerModel: {
      async warm() {},
      async embed() { return ++calls === 1 ? { embedding: speakerReference(0), ms: 40 } : pending.promise; },
    },
  });
  f.captureStart();
  voicedFrames(f, 43);
  assert.equal(calls, 0, '1360 ms is below the local 1375 ms hold override');
  voicedFrames(f, 5);
  await setImmediate();
  const { utterance_id } = f.wire.find(event => event.type === 'speech.start');
  await f.endSpeech();
  const offset = f.wire.length;
  f.captureStart();
  voicedFrames(f, 48);
  assert.equal(calls, 2);
  assert.deepEqual(mediaEvents(f, offset), []);
  await f.deliverTranscript(utterance_id, 'Dispatch the first request on time.');
  assert.deepEqual(f.spoken, ['Dispatch the first request on time.']);
  f.manager.toggleMute();
  pending.resolve({ embedding: speakerReference(0), ms: 120 });
  await setImmediate();
  assert.deepEqual(mediaEvents(f, offset), [], 'an old asynchronous match cannot reopen capture after mute');
  assert.equal(f.manager.readDebugReport()?.entries.filter(entry => entry.kind === 'speaker_decision').at(-1)?.fields.reason, 'mute changed');
});

test('speaker inference failure, short speech, and a VAD misfire while verification is pending all fail closed', async t => {
  const pending = Promise.withResolvers<{ embedding: Float32Array; ms: number }>();
  let calls = 0;
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, true, {
    speakerLock, speakerModel: {
      async warm() {},
      async embed() {
        if (++calls === 1) return pending.promise;
        throw new Error('Model backend failed');
      },
    },
  });
  const offset = f.wire.length;
  f.captureStart();
  voicedFrames(f, 38);
  f.captureEnd(false);
  f.captureStart();
  voicedFrames(f, 5);
  await f.endSpeech();
  assert.equal(calls, 1, 'a short segment never reaches the model');
  f.captureStart();
  voicedFrames(f, 38);
  pending.resolve({ embedding: speakerReference(0), ms: 49 });
  await setImmediate();
  await f.endSpeech();
  assert.equal(calls, 2);
  assert.deepEqual(mediaEvents(f, offset), []);
  assert.deepEqual(f.manager.readDebugReport()?.entries.filter(entry => entry.kind === 'speaker_decision')
    .map(entry => entry.fields.reason), ['VAD misfire', 'not enough clear speech', 'speaker verification failed']);
});

test('an ended Opus segment survives the next onset and misfire during verification', async t => {
  const pending = Promise.withResolvers<{ embedding: Float32Array; ms: number }>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, true, {
    codec: 'ogg-opus', speakerLock,
    speakerModel: { async warm() {}, embed: () => pending.promise },
  });
  f.captureStart();
  voicedFrames(f, 42);
  await f.endSpeech();
  f.captureStart();
  voicedFrames(f, 2);
  f.captureEnd(false);
  pending.resolve({ embedding: speakerReference(0), ms: 100 });
  await setImmediate();
  assert.deepEqual(mediaEvents(f, 0).map(event => event.type), ['speech.start', 'audio', 'speech.end']);
  await f.deliverTranscript(f.wire.find(event => event.type === 'speech.start').utterance_id, 'Keep the earlier request.');
  assert.deepEqual(f.spoken, ['Keep the earlier request.']);
});

test('completed speaker segments admit in VAD order even if a newer match resolves first', async t => {
  const first = Promise.withResolvers<{ embedding: Float32Array; ms: number }>();
  const second = Promise.withResolvers<{ embedding: Float32Array; ms: number }>();
  let checks = 0;
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, true, {
    codec: 'ogg-opus', speakerLock,
    speakerModel: { async warm() {}, embed: () => (++checks === 1 ? first : second).promise },
  });
  for (let i = 0; i < 2; i++) {
    f.captureStart();
    voicedFrames(f, 42);
    await f.endSpeech();
  }
  const match = { embedding: speakerReference(0), ms: 100 };
  second.resolve(match);
  await setImmediate();
  assert.deepEqual(mediaEvents(f, 0), [], 'the second result must wait for the earlier decision');
  first.resolve(match);
  await setImmediate();
  const firstId = f.wire.find(event => event.type === 'speech.end').utterance_id;
  await f.deliverTranscript(firstId, 'First request.');
  const ends = f.wire.filter(event => event.type === 'speech.end');
  assert.equal(ends.length, 2);
  await f.deliverTranscript(ends[1].utterance_id, 'Second request.');
  assert.deepEqual(f.spoken, ['First request.', 'Second request.']);
});

for (const action of ['toggleMute', 'hangup'] as const) {
  test(`${action} invalidates an ended speaker segment before its pending score returns`, async t => {
    const pending = Promise.withResolvers<{ embedding: Float32Array; ms: number }>();
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, true, {
      codec: 'ogg-opus', speakerLock, speakerModel: { async warm() {}, embed: () => pending.promise },
    });
    f.captureStart();
    voicedFrames(f, 42);
    await f.endSpeech();
    f.manager[action]();
    pending.resolve({ embedding: speakerReference(0), ms: 100 });
    await setImmediate();
    assert.deepEqual(mediaEvents(f, 0), []);
    const [decision] = f.manager.readDebugReport()!.entries.filter(entry => entry.kind === 'speaker_decision');
    assert.equal(decision.fields.accepted, false);
    assert.equal(decision.fields.reason, action === 'toggleMute' ? 'mute changed' : 'capture closed');
  });
}

// REQ-VOICE-LOCK-1..4: Speaker lock decisions are visible in diagnostics and the call UI.
const diagnosticLines = (f: Awaited<ReturnType<typeof fixture>>, event: string) => f.manager.diagnosticsText().split('\n')
  .map(line => line.match(/^\[voice\] \S+ (INFO|WARN) (\S+) (.*)$/))
  .filter(match => match?.[2] === event).map(match => ({ level: match![1], values: JSON.parse(match![3]) }));
const speakerNotice = (f: Awaited<ReturnType<typeof fixture>>) => f.manager.snapshot().active?.speakerNotice;

test('a below-threshold speaker rejection is logged, shows a rate-limited hint, and an accepted utterance clears it', async t => {
  const axes = [1, 0, 1, 1]; // reject, accept, reject (inside 10 s), reject (after 10 s)
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, undefined, {
    speakerLock, speakerModel: { async warm() {}, async embed() { return { embedding: speakerReference(axes.shift()!), ms: 30 }; } },
  });
  const utter = async () => {
    f.captureStart();
    voicedFrames(f, 38);
    await setImmediate();
    await f.endSpeech();
  };
  assert.equal(speakerNotice(f), undefined);
  await utter();
  assert.deepEqual(mediaEvents(f, 0), [], 'the rejected utterance is not sent');
  assert.deepEqual(speakerNotice(f), { kind: 'rejected', reason: 'below threshold' });
  const [rejected] = diagnosticLines(f, 'speaker.decision');
  assert.equal(rejected.level, 'INFO');
  const { result, reason, score, threshold, activeMs, verificationMs, holdMs, utteranceId } = rejected.values;
  assert.deepEqual({ result, reason, score, threshold, activeMs, verificationMs },
    { result: 'rejected', reason: 'below threshold', score: 0, threshold: SPEAKER_THRESHOLD, activeMs: 1200, verificationMs: 30 });
  assert.ok(Number.isInteger(holdMs) && typeof utteranceId === 'string');
  // Scalars only: never the audio samples or either embedding.
  for (const value of Object.values(rejected.values)) assert.ok(['string', 'number', 'boolean'].includes(typeof value));
  assert.doesNotMatch(f.manager.diagnosticsText(), /embedding|\[\s*-?\d/);

  await utter();
  assert.equal(diagnosticLines(f, 'speaker.decision').at(-1)!.values.result, 'accepted');
  assert.equal(speakerNotice(f), undefined, 'cleared on the next accepted utterance');
  const accepted = mediaEvents(f, 0);
  assert.deepEqual([accepted[0].type, accepted.at(-1).type], ['speech.start', 'speech.end']);
  await f.deliverTranscript(accepted[0].utterance_id, 'Accepted speech.');
  assert.deepEqual(f.spoken, ['Accepted speech.']);

  await utter();
  assert.equal(diagnosticLines(f, 'speaker.decision').at(-1)!.values.result, 'rejected');
  assert.equal(speakerNotice(f), undefined, 'at most once per 10 s');

  const now = performance.now();
  t.mock.method(performance, 'now', () => now + 10_001);
  await utter();
  assert.deepEqual(speakerNotice(f), { kind: 'rejected', reason: 'below threshold' }, 'shows again after 10 s');
});

test('a speaker verification failure is logged and shows the hint; Turn off for this call sends later speech unchecked', async t => {
  let embeds = 0;
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, undefined, {
    speakerLock, speakerModel: { async warm() {}, async embed() { embeds++; throw new Error('Model backend failed'); } },
  });
  f.captureStart();
  voicedFrames(f, 38);
  await setImmediate();
  await f.endSpeech();
  assert.deepEqual(speakerNotice(f), { kind: 'rejected', reason: 'speaker verification failed' });
  const decision = diagnosticLines(f, 'speaker.decision').at(-1)!.values;
  assert.equal(decision.result, 'rejected');
  assert.equal(decision.reason, 'speaker verification failed');
  assert.equal(decision.threshold, SPEAKER_THRESHOLD);
  assert.equal(decision.activeMs, 1200);
  assert.deepEqual(mediaEvents(f, 0), []);

  f.manager.disableSpeakerLock();
  assert.equal(speakerNotice(f), undefined);
  assert.equal(diagnosticLines(f, 'speaker.lock_off').length, 1);
  const utterance = f.beginSpeech(false);
  voicedFrames(f, 3);
  await f.endSpeech();
  await f.deliverTranscript(utterance, 'Sent without the lock.');
  assert.equal(embeds, 1, 'no further verification after Turn off');
  assert.deepEqual(f.spoken, ['Sent without the lock.']);
});

const unusableLocks: Array<[string, Record<string, unknown>]> = [
  ['missing embedding', { embedding: null }],
  ['model mismatch', { model: 'some-older-model' }],
  ['dimension mismatch', { dim: 192 }],
  ['dimension mismatch', { embedding: Array.from({ length: 192 }, () => 0.1) }],
  ['invalid threshold', { threshold: 0 }],
];
for (const [reason, change] of unusableLocks) {
  test(`an unusable enrollment (${reason}: ${Object.keys(change)[0]}) warns at call start and the call runs unlocked`, async t => {
    let warms = 0;
    let embeds = 0;
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, undefined, {
      speakerLock: { ...speakerLock, ...change } as typeof speakerLock,
      speakerModel: { async warm() { warms++; }, async embed() { embeds++; return { embedding: speakerReference(1), ms: 1 }; } },
    });
    assert.deepEqual(speakerNotice(f), { kind: 'unusable', reason });
    const [warning] = diagnosticLines(f, 'speaker.enrollment_unusable');
    assert.equal(warning.level, 'WARN');
    assert.deepEqual(warning.values.reason, reason);
    assert.equal(diagnosticLines(f, 'call.start')[0].values.speakerLock, false);
    assert.equal(warms, 0);
    const utterance = f.beginSpeech(false);
    voicedFrames(f, 40);
    await f.endSpeech();
    await f.deliverTranscript(utterance, 'Speech still reaches the agent.');
    assert.equal(embeds, 0);
    assert.deepEqual(f.spoken, ['Speech still reaches the agent.']);
    assert.deepEqual(diagnosticLines(f, 'speaker.decision'), []);
    // A rejection hint cannot replace the warning, and Dismiss clears it.
    assert.equal(speakerNotice(f)?.kind, 'unusable');
    f.manager.dismissSpeakerNotice();
    assert.equal(speakerNotice(f), undefined);
  });
}

test('a usable enrollment shows no Speaker lock warning', async t => {
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, undefined, {
    speakerLock, speakerModel: { async warm() {}, async embed() { return { embedding: speakerReference(0), ms: 1 }; } },
  });
  assert.equal(speakerNotice(f), undefined);
  assert.deepEqual(diagnosticLines(f, 'speaker.enrollment_unusable'), []);
  assert.equal(diagnosticLines(f, 'call.start')[0].values.speakerLock, true);
});

for (const receipt of ['speech.ready', 'speech.busy']) {
  test(`verified PCM restores playback gain after early ${receipt} and resets VAD overlap`, async t => {
    const gains: boolean[] = [];
    const f = await fixture(t, () => ({ ...playbackStub(), duck(value) { gains.push(value); } }),
      'cancel', undefined, undefined, undefined, { barge_in_ms: 1500 }, true, {
        speakerLock,
        speakerModel: { async warm() {}, async embed() { return { embedding: speakerReference(0), ms: 70 }; } },
      });
    f.acknowledge('prior');
    f.observe('Reply still playing.', ['prior'], { turnId: 'acp:prior:s0', revision: 1 });
    await setImmediate();
    f.setPlaying(true);
    f.captureStart();
    voicedFrames(f, 38);
    await setImmediate();
    assert.equal(gains.at(-1), true, 'verified overlap may duck before the barge-in threshold');
    const { utterance_id } = f.wire.find(event => event.type === 'speech.start');
    f.control({ type: receipt, utterance_id, error: 'voice_stt_busy' });
    assert.equal(gains.at(-1), false, 'retiring the relay slot immediately restores playback');
    await f.endSpeech();
    f.captureStart();
    voicedFrames(f, 38);
    await setImmediate();
    assert.equal(gains.at(-1), true);
    assert.ok(!f.wire.some(event => event.type === 'barge_in'), 'the previous overlap cannot count toward the next one');
  });
}

test('an ended PCM segment below the configured hold never opens STT', async t => {
  let checks = 0;
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, true, {
    speakerLock, speakerHoldMs: 2000, speakerModel: {
      async warm() {},
      async embed() { checks++; return { embedding: speakerReference(0), ms: 70 }; },
    },
  });
  f.captureStart();
  voicedFrames(f, 40);
  await f.endSpeech();
  await setImmediate();
  assert.equal(checks, 0);
  assert.deepEqual(mediaEvents(f, 0), []);
  assert.equal(f.manager.readDebugReport()?.entries.filter(entry => entry.kind === 'speaker_decision').at(-1)?.fields.reason,
    'not enough clear speech');
});

test('voice message progress follows the audio cursor and retires interrupted turns', async t => {
  const marks: Array<() => void> = [];
  const f = await fixture(t, () => ({ ...playbackStub(), afterQueued(done) { marks.push(done); } }));
  const current = f.manager.spokenReplySnapshot;
  const notifications: Array<number | undefined> = [];
  t.after(f.manager.subscribeSpokenReply(() => notifications.push(current()?.heard)));
  const first = 'Build is green.';
  f.acknowledge('first');
  f.observe(first + ' ', ['first'], { messageId: 'reply-first', turnId: 'acp:first:s0', revision: 1, segmentComplete: true });
  f.observe(first + ' ' + first + ' Check the logs.', ['first'], { messageId: 'reply-second', final: true });
  await setImmediate();
  const { turn_id, turn_seq } = f.tts()[0];
  const play = (segment_id: string, text: string, audio = true) => {
    const segment = { segment_id, turn_id, turn_seq, text };
    f.control({ type: 'tts.segment', ...segment });
    if (audio) f.sendPCM();
    f.control({ type: 'tts.segment.end', ...segment });
  };
  const call = f.manager.snapshot();
  play('empty', 'Never played.', false);
  assert.equal(current(), undefined, 'a segment with no accepted audio does not dim the message');
  marks.shift()!();
  play('first', first);
  play('second', first);
  play('third', 'Check the logs.');
  assert.deepEqual(current(), { conversationId: 'chat', turnId: turn_id,
    replyIds: ['reply-first', 'reply-second'], chunks: [first, first, 'Check the logs.'], heard: 0, preview: true });
  marks.shift()!();
  marks.shift()!();
  assert.equal(current()?.heard, 2, 'repeated chunks advance only when the queued samples drain');
  assert.equal(f.manager.snapshot(), call, 'progress does not rerender other call consumers');
  assert.ok(notifications.includes(1));
  const replacement = await f.manager.typed('chat');
  assert.equal(replacement?.heard_until, (first + ' ' + first).length, 'existing interrupt metadata is unchanged');
  assert.equal(current(), undefined);

  f.manager.register('chat', replacement!, 'second');
  f.observe('Next reply.', ['second'], { messageId: 'replacement', turnId: 'acp:second:s0', revision: 1, final: true });
  await setImmediate();
  const next = f.tts().at(-1);
  const segment = { turn_id: next.turn_id, turn_seq: next.turn_seq, segment_id: 'new', text: 'Next reply.' };
  f.control({ type: 'tts.segment', ...segment });
  f.sendPCM();
  f.control({ type: 'tts.segment.end', ...segment });
  marks.shift()!();
  assert.equal(current()?.heard, 0, 'the retired callback cannot advance the new turn');
  assert.deepEqual(current()?.replyIds, ['replacement']);
  f.control({ type: 'tts.turn.end', ...segment });
  assert.equal(current()?.heard, 0, 'network end is not the playback end');
  assert.equal(current()?.preview, false, 'but it ends the preview of text without relay audio');
  marks.shift()!();
  assert.equal(current()?.heard, 1);
  marks.shift()!();
  assert.equal(current(), undefined, 'turn drain clears progress');
});

test('hanging up during a voice reply clears pending playback progress', async t => {
  const marks: Array<() => void> = [];
  const f = await fixture(t, () => ({ ...playbackStub(), afterQueued(done) { marks.push(done); } }));
  f.acknowledge('input');
  f.observe('Playing now.', ['input'], { turnId: 'acp:input:s0', revision: 1, final: true });
  await setImmediate();
  const { turn_id, turn_seq } = f.tts()[0];
  const segment = { turn_id, turn_seq, segment_id: 'playing', text: 'Playing now.' };
  f.control({ type: 'tts.segment', ...segment });
  f.sendPCM();
  f.control({ type: 'tts.segment.end', ...segment });
  assert.deepEqual(f.manager.spokenReplySnapshot()?.chunks, ['Playing now.']);
  f.manager.hangup();
  assert.equal(f.manager.spokenReplySnapshot(), undefined);
  marks.shift()!();
  assert.equal(f.manager.spokenReplySnapshot(), undefined);
});

for (const debug of [false, true]) {
  test('voice debug opt-in records a non-matching final without logging reply text, enabled=' + debug, async t => {
    const logs: string[] = [];
    t.mock.method(console, 'log', (line: string) => logs.push(line));
    t.mock.method(console, 'warn', (line: string) => logs.push(line));
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, debug);
    assert.equal(f.debugRequested, debug);
    assert.equal(Boolean(f.manager.snapshot().debugging), debug);
    f.acknowledge('spoken');
    f.observe('The check passed ', ['spoken'], { turnId: 'acp:s0', revision: 1 });
    f.observe('The check failed.', ['spoken'], { final: true });
    await setImmediate();
    const [{ turn_id, turn_seq }] = f.tts();
    f.control({ type: 'debug.tts', stage: 'filter_before', text: 'Hidden code', turn_id, turn_seq });
    f.control({ type: 'debug.tts', stage: 'filter_after', text: '', turn_id, turn_seq });
    assert.deepEqual(f.tts().map(({ text, final }) => [text, final]), [['The check passed ', false], ['The check failed.', true]]);
    assert.equal(f.manager.snapshot().error, undefined);
    f.manager.hangup();
    const report = f.manager.snapshot().debugReport;
    assert.doesNotMatch(logs.join('\n'), /The check passed|The check failed|Hidden code/);
    if (!debug) { assert.equal(report, undefined); return; }
    assert.ok(report?.endedAt);
    assert.equal(report.entries.at(-1)?.kind, 'call_end');
    assert.ok(report.entries.every((entry, i) => i === 0 || entry.elapsedMs >= report.entries[i - 1].elapsedMs));
    const comparison = report.entries.find(entry => entry.fields.check === 'durable_suffix');
    assert.equal(comparison?.turnId, turn_id);
    assert.deepEqual(comparison?.fields, { check: 'durable_suffix', streamed: 'The check passed ',
      durable: 'The check failed.', result: false, suffix: undefined });
    assert.ok(!report.entries.some(entry => entry.kind === 'error'));
    assert.ok(report.entries.some(entry => entry.kind === 'reply_observation' && entry.fields.acpTurnId === 'acp:s0' && entry.fields.revision === 1));
    assert.ok(report.entries.some(entry => entry.kind === 'tts_provider' && entry.fields.stage === 'filter_after' && entry.fields.text === ''));
  });
}

for (const debug of [false, true]) {
  test('voice debug records both revisions deferred behind a status cue, enabled=' + debug, async t => {
    const decryptions: string[] = [];
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, debug, {
      providerStatus: true,
      async decrypt(sealed) { decryptions.push(sealed); return 'Plain ' + sealed + '.'; },
    });
    const [cue] = f.tts();
    assert.ok(cue, 'the provider is playing the status cue');
    f.acknowledge('spoken');
    const segment = { turnId: 'acp:s0', revision: 1 };
    f.observe('first revision', ['spoken'], segment);
    f.observe('second revision', ['spoken'], { ...segment, revision: 2, final: true });
    await setImmediate();
    assert.deepEqual(f.tts(), [cue], 'reply playback still waits for the cue');
    assert.deepEqual(decryptions, debug ? ['first revision', 'second revision'] : []);
    f.control({ type: 'tts.turn.end', turn_id: cue.turn_id, turn_seq: cue.turn_seq });
    await setImmediate();

    assert.deepEqual(f.tts().slice(1).map(({ text, final }) => [text, final]), [['Plain second revision.', true]]);
    assert.deepEqual(decryptions, debug ? ['first revision', 'second revision'] : ['second revision']);
    const report = f.manager.readDebugReport();
    if (!debug) { assert.equal(report, undefined); return; }
    const revisions = report?.entries.filter(entry => entry.kind === 'reply_observation')
      .map(({ fields }) => [fields.acpTurnId, fields.revision, fields.final, fields.text]);
    assert.deepEqual(revisions, [
      ['acp:s0', 1, false, 'Plain first revision.'],
      ['acp:s0', 2, true, 'Plain second revision.'],
    ]);
  });
}

for (const debug of [false, true]) {
  test('voice debug preserves a durable final ignored after the live final, enabled=' + debug, async t => {
    const durable = Promise.withResolvers<string>();
    const decryptions: string[] = [];
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, debug, {
      async decrypt(text) {
        decryptions.push(text);
        return text === 'durable ciphertext' ? durable.promise : text;
      },
    });
    f.acknowledge('spoken');
    f.observe('The live text.', ['spoken'], { turnId: 'acp:s0', revision: 5, final: true });
    await setImmediate();
    f.observe('durable ciphertext', ['spoken'], { messageId: 'durable', final: true });
    await setImmediate();
    assert.deepEqual(decryptions, debug ? ['The live text.', 'durable ciphertext'] : ['The live text.']);
    assert.deepEqual(f.tts().map(({ text, final }) => [text, final]), [['The live text.', true]]);
    assert.equal(f.manager.snapshot().error, undefined);
    f.manager.hangup();
    durable.resolve('This is a different durable text.');
    await setImmediate();
    const report = f.manager.snapshot().debugReport;
    if (!debug) { assert.equal(report, undefined); return; }
    const skipped = report?.entries.find(entry => entry.kind === 'reply_observation' && entry.fields.messageId === 'durable');
    assert.equal(skipped?.turnId, f.tts()[0].turn_id);
    assert.equal(skipped?.fields.text, 'This is a different durable text.');
    assert.equal(skipped?.fields.skipReason, 'live_finalized');
    assert.equal(skipped?.fields.final, true);
    assert.equal(f.tts().length, 1);
  });
}

for (const state of ['transferred', 'ended', 'dismissed', 'new_call', 'decrypt_failed'] as const) {
  test('voice debug settles pre-transfer reply decryption only into the same call: ' + state, async t => {
    const pending = Promise.withResolvers<string>();
    const began = Promise.withResolvers<void>();
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, true, {
      decrypt() { began.resolve(); return pending.promise; },
    });
    f.acknowledge('spoken');
    f.observe('sealed old reply', ['spoken'], { messageId: 'old-reply', turnId: 'acp:s0', revision: 1, final: true });
    await began.promise;
    const initial = f.manager.readDebugReport()!;
    f.control({ type: 'voice_call_moved', focus: {
      session_id: 'call', device_id: 'tab', epoch: 2, agent_instance_id: 'scout', conversation_id: 'scout-chat', agent_name: 'Scout',
    } });
    assert.equal(f.manager.snapshot().active?.target.agentId, 'scout');
    assert.equal(f.manager.readDebugReport()?.startedAt, initial.startedAt);
    await setImmediate();
    if (state !== 'transferred') f.manager.hangup();
    if (state === 'dismissed') f.manager.dismissDebugReport();
    if (state === 'new_call') await f.manager.start(target, profile);
    if (state === 'decrypt_failed') pending.reject(new Error('Private provider error.'));
    else pending.resolve('Old reply must not play.');
    await setImmediate();

    const report = f.manager.readDebugReport();
    const reply = report?.entries.filter(entry => entry.kind === 'reply_observation' && entry.fields.messageId === 'old-reply') ?? [];
    if (state === 'dismissed') assert.equal(report, undefined);
    if (state === 'ended' || state === 'decrypt_failed') assert.ok(report?.endedAt);
    if (state === 'new_call') {
      assert.equal(f.manager.snapshot().active?.target.agentId, 'agent');
      assert.ok(report && !report.endedAt);
    }
    if (state === 'decrypt_failed') {
      assert.equal(report?.entries.filter(entry => entry.kind === 'warning' &&
        entry.fields.code === 'reply.debug_decrypt_failed' && entry.fields.messageId === 'old-reply').length, 1);
      assert.doesNotMatch(JSON.stringify(report), /Private provider error/);
    }
    assert.deepEqual(reply.map(entry => entry.fields.text),
      state === 'transferred' || state === 'ended' ? ['Old reply must not play.'] : []);
    assert.ok(f.tts().every(({ text }) => text !== 'Old reply must not play.'));
  });
}

test('a delayed hangup failure updates only the originating voice report without recording exception secrets', async t => {
  const release = Promise.withResolvers<void>();
  const started = Promise.withResolvers<void>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, true, {
    release() { started.resolve(); return release.promise; },
  });
  f.manager.hangup();
  await started.promise;
  const initial = f.manager.snapshot().debugReport;
  assert.ok(initial?.endedAt);
  assert.ok(!initial.entries.some(entry => entry.fields.code === 'call.release_failed'));
  release.reject(new Error('sensitive transport detail'));
  await setImmediate();
  const completed = f.manager.snapshot().debugReport!;
  assert.equal(completed.startedAt, initial.startedAt);
  assert.equal(completed.endedAt, initial.endedAt);
  assert.match(f.manager.snapshot().error?.text ?? '', /Could not release the call/);
  const error = completed.entries.find(entry => entry.kind === 'warning' && entry.fields.code === 'call.release_failed');
  assert.equal(error?.fields.outcome, 'failed');
  assert.doesNotMatch(JSON.stringify(completed), /sensitive transport detail/);
});

test('voice debug shows when VAD partially ducks and crosses the barge-in threshold', async t => {
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, { barge_in_ms: 64 }, true);
  f.acknowledge('spoken');
  f.observe('The reply is still speaking.', ['spoken'], { turnId: 'acp:s0', revision: 1 });
  await setImmediate();
  f.level('vad_start', 0.87, 0.16);
  const utterance = f.beginSpeech();
  f.speechFrames(1);
  f.control({ type: 'transcript.partial', utterance_id: utterance, stage: 'snapshot', text: 'Computer' });
  f.speechFrames(1);
  f.level('vad_end', 0.12, 0.02);
  await f.endSpeech();
  const entries = f.manager.readDebugReport()?.entries ?? [];
  assert.ok(entries.some(entry => entry.kind === 'vad_start' && entry.fields.rms === 0.16));
  assert.ok(entries.some(entry => entry.kind === 'vad_end' && entry.fields.probability === 0.12));
  assert.ok(entries.some(entry => entry.kind === 'duck' && entry.fields.ducked === true && entry.fields.reason === 'vad_playback_overlap'));
  assert.ok(entries.some(entry => entry.kind === 'command_candidate' && entry.fields.stage === 'partial' && entry.fields.result === true));
  assert.ok(!entries.some(entry => entry.kind === 'duck' && entry.fields.ducked === false && entry.fields.reason === 'command_candidate'));
  assert.ok(entries.some(entry => entry.kind === 'barge_in_overlap' && entry.fields.overlapMs === 32 &&
    entry.fields.bargeInMs === 64 && entry.fields.result === false));
  assert.ok(entries.some(entry => entry.kind === 'barge_in_overlap' && entry.fields.overlapMs === 64 &&
    entry.fields.bargeInMs === 64 && entry.fields.result === true));
  assert.ok(entries.some(entry => entry.kind === 'interrupt' && entry.fields.reason === 'vad_overlap_threshold' &&
    entry.fields.result === true && entry.fields.heard_until === 0));
  assert.ok(entries.some(entry => entry.kind === 'stt_result' && entry.fields.text === 'Computer'));
});

test('shows only the stable ElevenLabs reason in a call, even for legacy error envelopes', async t => {
  const f = await fixture(t);
  f.control({ type: 'error', error: 'voice_elevenlabs_provider_error: quota_exceeded - Check your credits.' });
  assert.equal(f.manager.snapshot().error?.text, 'ElevenLabs could not process call audio.');
  f.control({ type: 'error', error: { unexpected: true } });
  assert.match(f.manager.snapshot().error?.text ?? '', /voice_speech_failed/);
});

test('Computer accepts short call commands, call-prefixed forms, and the observed verb substitution', () => {
  const commands = {
    mute: ['Computer mute.', 'Computer call mute', 'computer newt'],
    unmute: ['Computer unmute', 'Computer un mute', 'Computer, call un-mute.', 'Computer call unmute'],
    hangup: ['Computer, end call', 'Computer end the call', 'Computer hang up'],
  } as const;
  for (const [command, transcripts] of Object.entries(commands)) {
    for (const text of transcripts) {
      assert.equal(callCommand(text), command, text);
      assert.equal(couldBeCallCommand(text), true, text);
    }
  }
});

test('only a possible whole-utterance call command suppresses transcript confirmation', () => {
  for (const text of ['Compu', 'Computer', 'Computer mu', 'Computer un m', 'Computer end the c',
    'Computer hang u', 'Computer. call m', 'COMPUTER NE']) {
    assert.equal(couldBeCallCommand(text), true, text);
    assert.equal(callCommand(text), undefined, text);
  }
  for (const text of [
    'the computer is slow, mute it later', 'computer science', 'Please Computer mute',
    'Computer mute it later', 'Computer unmuted', 'Computer, hang up now',
    'Computer end call. Computer mute.', 'Computer Benji mute',
    'newt', 'Computer call newt', 'Computer newts', 'Computer spotted a newt',
    'Nin', 'Ninjy call mute', 'Ninja call unmute', 'Ninji end call', 'Ninjie hang up',
    'Injy call un-mute', 'Menchi Mute', 'Benji. mute.', 'Nenji. Mute.', 'Benji Mute',
    'Benji. call mute.', 'NINJEE NEWT', 'Nenji? Mute',
  ]) {
    assert.equal(couldBeCallCommand(text), false, text);
    assert.equal(callCommand(text), undefined, text);
  }
});

test('spoken mute keeps STT open without ducking or sending muted speech to the agent', async t => {
  const ducks: boolean[] = [];
  const f = await fixture(t, () => ({ ...playbackStub(), duck: value => ducks.push(value) }));
  f.acknowledge('running');
  f.observe('Still working.', ['running'], { turnId: 'ham:epoch:1', launchEpoch: 'epoch', revision: 1 });
  await setImmediate();
  // This command overlaps a thinking turn, not audio playback.
  const id = f.beginSpeech(false);
  for (const text of ['Com', 'puter. ', 'MUTE!']) {
    f.control({ type: 'transcript.partial', utterance_id: id, text });
    assert.equal(f.manager.snapshot().active?.muted, false, 'drafts are not commands yet');
  }
  f.speechFrames(50); // Exceeds the 1500 ms threshold while the draft is a command.
  assert.deepEqual(f.cancellations, []);
  await f.endSpeech();
  await f.deliverTranscript(id, 'Computer. MUTE!');
  assert.equal(f.manager.snapshot().active?.muted, true);
  assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'command', text: 'Muted' });
  ducks.length = 0;

  const mutedSpeech = f.beginSpeech(false);
  f.speechFrames(50);
  f.control({ type: 'transcript.partial', utterance_id: mutedSpeech, text: 'Do not post this' });
  await f.endSpeech();
  await f.deliverTranscript(mutedSpeech, 'Do not post this');
  assert.ok(f.wire.some(event => event.type === 'audio'), 'muted audio still goes to the STT relay');
  assert.ok(!ducks.includes(true));
  assert.deepEqual(f.cancellations, []);
  assert.ok(!f.wire.some(event => ['barge_in', 'mute', 'unmute'].includes(event.type)));
  assert.deepEqual(f.spoken, []);

  await f.say('Computer, un-mute.');
  assert.equal(f.manager.snapshot().active?.muted, false);
  assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'command', text: 'Unmuted' });
  await f.say('Please continue.');
  assert.deepEqual(f.spoken, ['Please continue.']);
  assert.equal(f.cancellations.length, 1, 'ordinary speech can interrupt again');
});

test('cues confirm applied wake-word commands once, after the state change or hang-up teardown', async t => {
  const heard: unknown[] = [];
  let closed = false;
  const f = await fixture(t, () => ({ ...playbackStub(), close: () => { closed = true; } }), 'cancel',
    undefined, undefined, undefined, undefined, undefined, {
      playCommandCue: command => heard.push([command, f.manager.snapshot().active?.muted, closed]),
    });
  f.manager.toggleMute();
  await f.say('Computer mute'); // Already muted, so no cue.
  f.manager.toggleMute();
  await f.say('Computer unmute'); // Already unmuted, so no cue.
  await f.say('Computer science');
  assert.deepEqual(heard, []);

  const id = f.beginSpeech(false);
  const final = { type: 'transcript.final', utterance_id: id, text: 'Computer mute' };
  f.control({ ...final, type: 'transcript.partial', stage: 'snapshot' });
  assert.deepEqual(heard, [], 'a recognized draft is not an applied command');
  await f.endSpeech();
  f.control(final);
  f.control(final);
  f.control({ type: 'speech.ready', utterance_id: id });
  await f.say('Computer unmute');
  await f.say('Computer mute');
  await f.say('Computer hang up');
  assert.deepEqual(heard, [
    ['mute', true, false], ['unmute', false, false], ['mute', true, false], ['hangup', undefined, true],
  ]);
});

test('looped-back command audio cannot open STT, seed pre-roll or barge in during a reply', async t => {
  let cue = false;
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, { barge_in_ms: 128 }, undefined, {
    playCommandCue: command => { cue = command === 'unmute'; },
    capturingCommandCue: () => cue,
  });
  f.manager.toggleMute();
  f.acknowledge('running');
  f.observe('Still speaking.', ['running'], { turnId: 'ham:epoch:1', launchEpoch: 'epoch', revision: 1 });
  await setImmediate();
  const [turn] = f.tts();
  f.control({ type: 'tts.segment', turn_id: turn.turn_id, turn_seq: turn.turn_seq,
    segment_id: 'assistant', text: 'Still speaking.' });
  f.sendPCM();
  await f.say('Computer unmute');
  assert.equal(f.manager.snapshot().active?.muted, false);
  const marker = f.wire.length;
  f.speechFrames(2);
  f.captureStart(512);
  f.speechFrames(6);
  cue = false;
  f.speechFrames(3); // VAD still holds the same burst after output stops.
  await f.endSpeech();
  assert.deepEqual(f.wire.slice(marker), []);
  assert.deepEqual(f.cancellations, []);

  const genuine = f.beginSpeech(false);
  assert.deepEqual(f.wire.slice(marker).map(event => event.type), ['speech.start'], 'no cue samples in pre-roll');
  f.speechFrames(6);
  await f.endSpeech();
  await f.deliverTranscript(genuine, 'Please continue.');
  assert.deepEqual(f.spoken, ['Please continue.']);
  assert.equal(f.cancellations.length, 1, 'genuine speech still interrupts');
});

test('a command-shaped interim transcript does not consume a longer final sentence', async t => {
  const f = await fixture(t);
  const id = f.beginSpeech();
  f.control({ type: 'transcript.partial', stage: 'snapshot', utterance_id: id, text: 'Computer, end the call' });
  assert.ok(f.manager.snapshot().active);
  await f.endSpeech();
  await f.deliverTranscript(id, 'Computer, end the call is the phrase I want you to explain.');
  await f.say('What happens if I say Computer mute?');
  await f.say('the computer is slow, mute it later');
  await f.say('computer science');
  await f.say('Ninjy call mute');
  assert.deepEqual(f.spoken, [
    'Computer, end the call is the phrase I want you to explain.',
    'What happens if I say Computer mute?',
    'the computer is slow, mute it later',
    'computer science',
    'Ninjy call mute',
  ]);
  assert.equal(f.manager.snapshot().active?.muted, false);
  assert.deepEqual(f.releases, []);
});

test('speaker echo cannot issue a spoken command or turn a longer transcript into a command', async t => {
  const f = await fixture(t);
  f.acknowledge('running');
  f.observe('Computer end call.', ['running'], { turnId: 'ham:epoch:1', launchEpoch: 'epoch', revision: 1 });
  await setImmediate();
  const [turn] = f.tts();
  f.control({ type: 'tts.segment', turn_id: turn.turn_id, turn_seq: turn.turn_seq,
    segment_id: 'echo', text: 'Computer end call.' });
  f.sendPCM();
  await f.say('Computer end call.');
  assert.ok(f.manager.snapshot().active, 'the call did not hang up on its own reply');
  assert.deepEqual(f.spoken, []);
  await f.say('Computer end call. Computer mute.');
  assert.equal(f.manager.snapshot().active?.muted, false);
  assert.deepEqual(f.spoken, ['Computer mute.'], 'the raw non-command stays ordinary speech after echo removal');
});

test('the mute button discards open audio once without disabling subsequent spoken commands', async t => {
  const f = await fixture(t);
  const id = f.beginSpeech();
  f.speechFrame();
  f.manager.toggleMute();
  await f.endSpeech();
  assert.deepEqual(f.wire.filter(event => event.utterance_id === id).map(event => event.type), ['speech.start', 'speech.discard']);
  await f.deliverTranscript(id, 'Speech from before the button press.');
  await f.say('Computer call unmute');
  assert.equal(f.manager.snapshot().active?.muted, false);
  assert.deepEqual(f.spoken, []);
});

for (const command of [
  'Computer end call',
  'Computer, end the call!',
  'Computer, hang up.',
  'COMPUTER. HANG UP!',
  'Computer? End call',
]) {
  test('spoken hang-up releases the call while muted (' + command + ')', async t => {
    const f = await fixture(t);
    f.manager.toggleMute();
    await f.say(command);
    assert.equal(f.manager.snapshot().active, undefined);
    assert.deepEqual(f.releases, ['call']);
    assert.deepEqual(f.spoken, []);
    assert.deepEqual(f.cancellations, []);
  });
}

test('a mute cycle cannot release a spoken turn still waiting for a stop acknowledgement', async t => {
  const stop = Promise.withResolvers<void>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, () => stop.promise);
  f.acknowledge('running');
  f.observe('Still working.', ['running'], { turnId: 'ham:epoch:1', launchEpoch: 'epoch', revision: 1 });
  await setImmediate();
  await f.say('This was queued before mute');
  assert.equal(f.cancellations.length, 1);
  assert.deepEqual(f.spoken, []);
  f.manager.toggleMute();
  f.manager.toggleMute();
  stop.resolve();
  await setImmediate();
  assert.deepEqual(f.spoken, []);
  await f.say('This was recorded after unmute.');
  assert.deepEqual(f.spoken, ['This was recorded after unmute.']);
});

test('call errors show a short reason without exposing provider detail', async t => {
  const f = await fixture(t);
  const utterance_id = f.beginSpeech();
  await f.endSpeech();
  f.control({ type: 'error', error: 'voice_stt_invalid_response' });
  assert.match(f.manager.snapshot().error?.text ?? '', /unreadable response/);
  f.control({ type: 'speech.ready', utterance_id, error: 'voice_stt_failed' });
  assert.equal(f.spoken.length, 0);
  f.control({ type: 'error', error: 'voice_provider_http_error' });
  assert.match(f.manager.snapshot().error?.text ?? '', /voice_provider_http_error/);
  f.control({ type: 'error', error: 'unexpected provider payload with sensitive request data' });
  assert.doesNotMatch(f.manager.snapshot().error?.text ?? '', /sensitive request/);
});

test('reply playback connection errors do not say the delivered speech was lost', async t => {
  const f = await fixture(t);
  await f.say('Please read the result.');
  f.observe('The job finished successfully.', ['speech_1'], { turnId: 'acp', revision: 1, final: true });
  await setImmediate();
  assert.ok(f.tts().length > 0);
  f.control({ type: 'error', error: 'voice_tts_connection_failed' });
  assert.equal(f.manager.snapshot().error?.text, 'Could not reach the reply playback service.');
  assert.deepEqual(f.spoken, ['Please read the result.']);
  assert.equal(f.manager.snapshot().active?.transcript?.state, 'sent');
});

test('a legacy error at speech commit has a stable reason and the next utterance still sends', async t => {
  const f = await fixture(t);
  const utterance_id = f.beginSpeech();
  f.control({ type: 'transcript.partial', utterance_id, text: 'Do not send this partial' });
  await f.endSpeech();
  assert.ok(f.wire.some(frame => frame.type === 'speech.end' && frame.utterance_id === utterance_id));
  f.control({ type: 'error', error: 'response too large' });
  f.control({ type: 'speech.ready', utterance_id, error: 'voice_stt_failed' });
  assert.match(f.manager.diagnosticsText(), /relay\.error .*"code":"voice_speech_response_limit"/);
  assert.match(f.manager.snapshot().error?.text ?? '', /response was too large/);
  assert.deepEqual(f.spoken, []);
  await f.say('Send the next utterance.');
  assert.deepEqual(f.spoken, ['Send the next utterance.']);
});

test('a durable reply inserts the missing suffix before a late final snapshot arrives', async t => {
  const f = await fixture(t);
  f.acknowledge('spoken');
  f.observe('The build passed. ', ['spoken'], { turnId: 'acp', revision: 1 });
  await setImmediate();
  f.observe('The build passed. Two warnings remain.', ['spoken'], { final: true });
  await setImmediate();
  f.observe('The build passed. Two warnings remain.', ['spoken'], { turnId: 'acp', revision: 2, final: true });
  f.observe('The build passed. Two warnings remain.', ['spoken'], { final: true });
  await setImmediate();
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
    { text: 'The build passed. ', final: false }, { text: 'Two warnings remain.', final: true },
  ]);
  assert.equal(new Set(f.tts().map(item => item.turn_id)).size, 1);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
});

function liveAssistantReply(t, f: Awaited<ReturnType<typeof fixture>>) {
  t.after(observeAssistantOutput(f.manager.observe));
  return (body: string, revision: number, tail = false, message_status = 'pending', stop_reason = '') => {
    publishAssistantOutput({ event: 'assistant_segment', kind: 'text', conversation_id: 'chat',
      message_id: tail ? 'tail' : 'reply', turn_id: tail ? 'acp:s1' : 'acp', input_ids: ['spoken'],
      body, revision, message_status, stop_reason });
  };
}

test('a tool-separated reply speaks the first piece live and the rest from the durable final', async t => {
  const f = await fixture(t);
  const live = liveAssistantReply(t, f);
  f.acknowledge('spoken');
  live('Checking. ', 1);
  // The bridge was publishing revision 1 when the tool closed segment zero.
  // Its replacement can move behind the new segment in the outbox.
  live('The checks passed. ', 1, true);
  live('Checking. Thanks for waiting. ', 2, false, 'complete');
  await setImmediate();
  const final = 'Checking. Thanks for waiting. The checks passed. There are no warnings.';
  f.observe(final, ['spoken'], { final: true });
  live('The checks passed. There are no warnings.', 2, true, 'complete', 'end_turn');
  f.observe(final, ['spoken'], { final: true });
  await setImmediate();

  assert.equal(f.manager.snapshot().error, undefined);
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
    { text: 'Checking. ', final: false },
    { text: 'Thanks for waiting. ', final: false },
    { text: 'The checks passed. There are no warnings.', final: true },
  ]);
  assert.equal(new Set(f.tts().map(item => item.turn_id)).size, 1);
});

test('a live terminal snapshot cannot close the turn ahead of an earlier segment', async t => {
  const f = await fixture(t);
  const live = liveAssistantReply(t, f);
  f.acknowledge('spoken');
  live('Second. ', 2, true, 'complete', 'end_turn');
  live('First. ', 2, false, 'complete');
  f.observe('First. Second. ', ['spoken'], { final: true });
  await setImmediate();
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
    { text: 'First. ', final: false }, { text: 'Second. ', final: true },
  ]);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
});

test('the durable reply fills a missing live revision without replaying the prefix', async t => {
  const f = await fixture(t);
  const live = liveAssistantReply(t, f);
  f.acknowledge('spoken');
  live('Checking. ', 1);
  live('Nothing failed.', 2, true, 'complete', 'end_turn');
  await setImmediate();
  assert.deepEqual(f.tts().map(item => item.text), ['Checking. ']);
  f.observe('Checking. All done. Nothing failed.', ['spoken'], { final: true });
  live('Checking. All done. ', 2, false, 'complete');
  await setImmediate();
  assert.equal(f.manager.snapshot().error, undefined);
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
    { text: 'Checking. ', final: false }, { text: 'All done. Nothing failed.', final: true },
  ]);
});

test('the durable suffix is spoken once despite whitespace changes at the streamed edge', async t => {
  const f = await fixture(t);
  const live = liveAssistantReply(t, f);
  f.acknowledge('spoken');
  live('  I checked.', 2, false, 'complete');
  live('All  clear. ', 1, true);
  f.observe('I checked.\n\nAll clear. One optional update remains.', ['spoken'], { final: true });
  await setImmediate();
  assert.equal(f.manager.snapshot().error, undefined);
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
    { text: '  I checked.', final: false },
    { text: '\n\nAll clear. One optional update remains.', final: true },
  ]);
});

for (const [boundary, prefix, suffix] of [
  ['sentence ending', 'The check passed', '. Next step is ready.'],
  ['quoted ending', 'She said "done', '." Then she left.'],
  ['CJK full stop', '检查完成', '。下一步是发布。'],
  ['closing bracket and quote', '他确认「检查（完成', '）」下一步是发布。'],
  ['em dash', 'The check passed', '—next is release.'],
  ['hyphen with separating space', 'The check passed', '- next is release.'],
]) {
  test('trimming the streamed edge preserves the durable suffix before ' + boundary, async t => {
    const f = await fixture(t);
    const streamed = prefix + ' ';
    const final = prefix + suffix;
    f.acknowledge('spoken');
    f.observe(streamed, ['spoken'], { turnId: 'acp', revision: 1 });
    f.observe(final, ['spoken'], { final: true });
    f.observe(final, ['spoken'], { final: true });
    await setImmediate();
    assert.equal(f.manager.snapshot().error, undefined);
    assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
      { text: streamed, final: false }, { text: suffix, final: true },
    ]);
    assert.equal(f.manager.snapshot().active?.state, 'listening');
  });
}

for (const final of [
  ' The check failed. Fix it before release.',
  'The check passed-off as genuine.',
  'The check passed‑off as genuine.',
  'The check passed’s spelling was different.',
]) {
  test('a rewritten durable reply is spoken in full after the streamed piece: ' + final, async t => {
    const f = await fixture(t);
    f.acknowledge('spoken');
    f.observe('The check passed ', ['spoken'], { turnId: 'acp', revision: 1 });
    f.observe(final, ['spoken'], { final: true });
    await setImmediate();
    assert.equal(f.manager.snapshot().error, undefined);
    assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
      { text: 'The check passed ', final: false }, { text: final, final: true },
    ]);
    assert.equal(f.manager.snapshot().active?.state, 'listening');
  });
}

test('a rewritten durable reply after a closed first segment is spoken in full', async t => {
  const f = await fixture(t);
  const live = liveAssistantReply(t, f);
  f.acknowledge('spoken');
  live('The check passed ', 1);
  live('The check passed ', 2, false, 'complete');
  f.observe('The check passed-off as genuine.', ['spoken'], { final: true });
  await setImmediate();
  assert.equal(f.manager.snapshot().error, undefined);
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
    { text: 'The check passed ', final: false }, { text: 'The check passed-off as genuine.', final: true },
  ]);
});

for (const pendingReceipt of [false, true]) {
  test('one reply resolves both batched inputs exactly once' + (pendingReceipt ? ' even before the second POST receipt' : ''), async t => {
    const f = await fixture(t);
    f.acknowledge('first');
    if (!pendingReceipt) f.acknowledge('second');
    f.observe('Both inputs are answered.', ['first', 'second'], { final: true });
    await setImmediate();
    const [turn] = f.tts();
    assert.ok(turn);
    f.control({ type: 'tts.turn.end', turn_id: turn.turn_id, turn_seq: turn.turn_seq });
    if (pendingReceipt) f.acknowledge('second');
    f.observe('Both inputs are answered.', ['first', 'second'], { final: true });
    await setImmediate();
    assert.equal(f.manager.snapshot().active?.state, 'listening');
    assert.deepEqual(f.tts().map(item => item.text), ['Both inputs are answered.']);
  });
}

test('a batched ACP turn speaks its first segment, then the durable suffix, in one TTS sequence', async t => {
  const f = await fixture(t);
  f.acknowledge('one');
  f.acknowledge('two');
  f.observe('First segment. ', ['one'], { turnId: 'acp', messageId: 'root', revision: 1, segmentComplete: true });
  f.observe('Second segment.', ['two'], { turnId: 'acp:s1', messageId: 'tail', revision: 1 });
  await setImmediate();
  f.observe('First segment. Second segment.', ['one', 'two'], { messageId: 'root', final: true });
  await setImmediate();
  const sent = f.tts();
  assert.equal(new Set(sent.map(item => item.turn_id)).size, 1);
  assert.deepEqual(sent.map(({ text, final }) => ({ text, final })), [
    { text: 'First segment. ', final: false }, { text: 'Second segment.', final: true },
  ]);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
});

test('one streamed piece then a matching final speaks only the unspoken suffix', async t => {
  const f = await fixture(t);
  f.acknowledge('spoken');
  f.observe('Working on it.', ['spoken'], { turnId: 'acp', revision: 1 });
  f.observe('Working on it. ', ['spoken'], { turnId: 'acp', revision: 2, segmentComplete: true });
  await setImmediate();
  f.observe('Working on it. Done, all tests pass.', ['spoken'], { final: true });
  await setImmediate();
  assert.equal(f.manager.snapshot().error, undefined);
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
    { text: 'Working on it.', final: false }, { text: ' ', final: false }, { text: 'Done, all tests pass.', final: true },
  ]);
  assert.equal(new Set(f.tts().map(item => item.turn_id)).size, 1);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
});

test('several streamed pieces then a non-matching final speak the first piece and the whole final', async t => {
  const f = await fixture(t);
  f.acknowledge('spoken');
  f.observe('Let me check.', ['spoken'], { turnId: 'acp', revision: 1, segmentComplete: true });
  f.observe('Looking at the logs.', ['spoken'], { turnId: 'acp:s1', messageId: 'tail-1', revision: 1, segmentComplete: true });
  f.observe('Found it.', ['spoken'], { turnId: 'acp:s2', messageId: 'tail-2', revision: 1, segmentComplete: true, final: true });
  await setImmediate();
  // Later pieces are neither spoken nor allowed to finish the turn.
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [{ text: 'Let me check.', final: false }]);
  assert.notEqual(f.manager.snapshot().active?.state, 'listening');
  f.observe('Found it. The cache was stale.', ['spoken'], { messageId: 'tail-2', final: true });
  await setImmediate();
  assert.equal(f.manager.snapshot().error, undefined);
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [
    { text: 'Let me check.', final: false }, { text: ' Found it. The cache was stale.', final: true },
  ]);
  assert.equal(new Set(f.tts().map(item => item.turn_id)).size, 1);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
});

test('a final reply with no streamed output is spoken in full', async t => {
  const f = await fixture(t);
  f.acknowledge('spoken');
  f.observe('All done. Nothing failed.', ['spoken'], { final: true });
  await setImmediate();
  assert.equal(f.manager.snapshot().error, undefined);
  assert.deepEqual(f.tts().map(({ text, final }) => ({ text, final })), [{ text: 'All done. Nothing failed.', final: true }]);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
});

function playbackClock(t) {
  let now = 0;
  let audioTime = 0;
  let suspended = false;
  let timerId = 0;
  const timers = new Map<number, { at: number; run(): void }>();
  const blocks: Array<{ start: number; end: number; count: number; sample: number; stopped?: boolean }> = [];
  const gains: number[] = [];
  const sources = new Map<any, (typeof blocks)[number]>();
  const context = {
    get currentTime() { return audioTime / 1000; },
    get state() { return suspended ? 'suspended' : 'running'; },
    destination: {},
    makeNode() { return { connect(next) { return next; }, disconnect() {} }; },
    createGain() { return { ...this.makeNode(), gain: { setTargetAtTime(value: number) { gains.push(value); } } }; },
    createAnalyser() { return this.makeNode(); },
    createBuffer(_channels, count, rate) {
      const data = new Float32Array(count);
      return { getChannelData: () => data, duration: count / rate, count };
    },
    createBufferSource() {
      return {
        ...this.makeNode(),
        buffer: undefined as ReturnType<typeof context.createBuffer> | undefined,
        onended: null as (() => void) | null,
        start(start: number) {
          const buffer = this.buffer!;
          assert.ok(start >= context.currentTime);
          assert.ok(start + buffer.duration <= context.currentTime + 15 + 1e-9, 'Web Audio stays within the lookahead');
          const block = { start, end: start + buffer.duration, count: buffer.count, sample: buffer.getChannelData()[0] };
          blocks.push(block);
          sources.set(this, block);
        },
        stop() { sources.get(this)!.stopped = true; sources.delete(this); },
      };
    },
    async resume() { suspended = false; }, async suspend() { suspended = true; }, async close() {},
  };
  const original = globalThis.AudioContext;
  globalThis.AudioContext = class { constructor() { return context; } } as any;
  t.after(() => { globalThis.AudioContext = original; });
  t.mock.method(Date, 'now', () => now);
  t.mock.method(globalThis, 'setTimeout', (run, delay) => {
    timers.set(++timerId, { at: now + Math.max(1, delay), run });
    return timerId;
  });
  t.mock.method(globalThis, 'clearTimeout', id => timers.delete(id));
  function move(at: number) {
    if (!suspended) audioTime += at - now;
    now = at;
    for (const [source, block] of sources) {
      if (block.end <= context.currentTime) { sources.delete(source); source.onended?.(); }
    }
  }
  function advance(ms: number) {
    const until = now + ms;
    while (true) {
      let next: [number, { at: number; run(): void }] | undefined;
      for (const item of timers) if (item[1].at <= until && (!next || item[1].at < next[1].at)) next = item;
      if (!next) break;
      move(next[1].at);
      if (timers.delete(next[0])) next[1].run();
    }
    move(until);
  }
  return { blocks, gains, timers, advance, open: (playing: (value: boolean) => void) => openPlayback(playing, false) };
}

test('a streamed two-paragraph reply plays every sentence once and in order', async t => {
  const clock = playbackClock(t);
  const f = await fixture(t, clock.open);
  const sentences = [
    'Text to speech is much more expensive.',
    'ElevenLabs charges it per character, so a minute of spoken reply costs roughly 5 to 15 cents depending on your plan.',
    'Speech to text is charged per minute of audio, at about half a cent to a cent and a half per minute.',
    'Prices change, so those are rough figures.',
    "Long agent replies being read aloud are probably what's using up your credits.",
  ];
  f.acknowledge('speech-input');
  let reply = '';
  for (const [i, sentence] of sentences.entries()) {
    reply += (i === 4 ? '\n\n' : i === 0 ? '' : ' ') + sentence;
    f.observe(reply, ['speech-input'], { turnId: 'acp', revision: i + 1, final: i === 4 });
    await setImmediate();
  }
  const chunks = f.tts();
  assert.deepEqual(chunks.map(({ text }) => text.trim()), sentences);
  assert.equal(new Set(chunks.map(({ turn_id }) => turn_id)).size, 1);
  assert.equal(chunks.map(({ text }) => text).join(''), reply);
  assert.deepEqual(chunks.map(({ final }) => final), [false, false, false, false, true]);
  // A fake bridge turns each verified sentence into identifiable PCM.
  for (const [i, { turn_id, turn_seq, text }] of chunks.entries()) {
    const segment = { turn_id, turn_seq, segment_id: String(i) };
    f.control({ type: 'tts.segment', ...segment, text: text.trim() });
    f.sendPCM(FRAME_BYTES, i + 1);
    f.control({ type: 'tts.segment.end', ...segment });
  }
  const [{ turn_id, turn_seq }] = chunks;
  f.control({ type: 'tts.turn.end', turn_id, turn_seq });
  clock.advance(1000);
  assert.deepEqual(clock.blocks.filter(block => !block.stopped).map(block => block.sample),
    sentences.map((_sentence, i) => (i + 1) / 32768));
  assert.ok(!f.wire.some(event => ['barge_in', 'tts.cancel'].includes(event.type)));
  assert.equal(f.manager.snapshot().error, undefined);
});

async function fastReply(t) {
  const clock = playbackClock(t);
  const f = await fixture(t, clock.open);
  f.acknowledge('first');
  f.observe('A long response. The unheard ending.', ['first'], { final: true });
  await setImmediate();
  const [turn] = f.tts();
  const first = { turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'first' };
  const last = { ...first, segment_id: 'last' };
  f.control({ type: 'tts.segment', ...first });
  for (let i = 0; i < 352; i++) f.sendPCM(FRAME_BYTES, 1);
  f.control({ type: 'tts.segment.end', ...first, text: 'A long response.' });
  f.control({ type: 'tts.segment', ...last });
  for (let i = 0; i < 352; i++) f.sendPCM(FRAME_BYTES, 2);
  f.control({ type: 'tts.segment.end', ...last, text: 'The unheard ending.' });
  f.control({ type: 'tts.turn.end', turn_id: turn.turn_id, turn_seq: turn.turn_seq });
  return { ...f, ...clock, turn };
}

test('sustained VAD alone stops playback, drops queued PCM, and preserves the audible offset', async t => {
  const f = await fastReply(t);
  f.advance(31_000); // The first segment has drained; the second is still playing.
  const utterance = f.beginSpeech();
  assert.ok(f.gains.at(-1)! < 1, 'duck as soon as VAD detects speech');
  f.speechFrames(46); // 1,472 ms of speech, still below the default window.
  f.speechFrames(10, false); // Silence within VAD redemption does not count.
  assert.equal(f.wire.some(event => event.type === 'barge_in'), false);
  f.speechFrames(1); // 1,504 ms of actual speech, still no STT.
  assert.deepEqual(f.wire.filter(event => event.type === 'barge_in'), [{
    type: 'barge_in', stage: 'confirm', turn_id: f.turn.turn_id, turn_seq: f.turn.turn_seq,
  }]);
  assert.ok(f.blocks.filter(block => block.end > 31).every(block => block.stopped));
  assert.equal(f.manager.snapshot().heard.get('reply'), 'A long response.'.length);

  const scheduled = f.blocks.length;
  f.sendPCM(FRAME_BYTES, 3); // In-flight audio from the cancelled reply.
  await f.endSpeech();
  await f.deliverTranscript(utterance, 'Please check another route.');
  f.advance(16_000);
  assert.equal(f.blocks.length, scheduled, 'neither pending nor late PCM can restart playback');
  assert.deepEqual(f.spoken, ['Please check another route.']);
  assert.equal(f.voiceInputs[0]?.interrupted_reply_id, 'reply');
  assert.equal(f.voiceInputs[0]?.heard_until, 'A long response.'.length);
  assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 1);
});

test('a stale command-shaped interim cannot undo ducking or delay the local speech cutoff', async t => {
  const clock = playbackClock(t);
  const f = await fixture(t, clock.open, 'cancel', undefined, undefined, undefined, { barge_in_ms: 96 });
  f.acknowledge('user-input');
  f.observe('The results are almost ready.', ['user-input'], { turnId: 'acp', launchEpoch: 'launch', revision: 1 });
  await setImmediate();
  const [turn] = f.tts();
  f.control({ type: 'tts.segment', turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'audio' });
  f.sendPCM(FRAME_BYTES, 1);
  clock.advance(46);
  const utterance = f.beginSpeech(false);
  assert.ok(clock.gains.at(-1)! < 1, 'local speech onset ducks audible playback immediately');

  f.control({ type: 'transcript.partial', stage: 'snapshot', utterance_id: utterance, text: 'Com' });
  const staysDucked = clock.gains.at(-1)! < 1;
  f.speechFrames(2);
  assert.equal(f.wire.some(event => event.type === 'barge_in'), false, '64 ms is below the configured window');
  f.speechFrames(1);
  assert.deepEqual({
    staysDucked,
    bargeIns: f.wire.filter(event => event.type === 'barge_in'),
    playbackStopped: clock.blocks.every(block => block.stopped),
    cancellations: f.cancellations,
  }, {
    staysDucked: true,
    bargeIns: [{ type: 'barge_in', stage: 'confirm', turn_id: turn.turn_id, turn_seq: turn.turn_seq }],
    playbackStopped: true,
    cancellations: [['agent', { turnId: 'acp', launchEpoch: 'launch' }]],
  }, 'a guess from STT must not override 96 ms of local speech');
  assert.equal(clock.gains.at(-1), 1, 'restore normal gain when the interrupted audio is cleared');

  await f.endSpeech();
  await f.deliverTranscript(utterance, 'Compare the latest results.');
  assert.deepEqual(f.spoken, ['Compare the latest results.']);
  assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 1);
});

for (const ready of ['before onset', 'during overlap', 'after cutoff']) {
  test('brief VAD restores playback and a new burst gets its own window with speech.ready ' + ready, async t => {
    const clock = playbackClock(t);
    const f = await fixture(t, clock.open, 'cancel', undefined, undefined, undefined, { barge_in_ms: 96 });
    f.acknowledge('user-input');
    f.observe('The results are almost ready.', ['user-input'], { turnId: 'acp', launchEpoch: 'launch', revision: 1 });
    await setImmediate();
    const [turn] = f.tts();
    f.control({ type: 'tts.segment', turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'audio' });
    f.sendPCM(FRAME_BYTES, 1);
    const noise = f.beginSpeech();
    f.speechFrames(2); // 64 ms of speech.
    f.speechFrames(10, false);
    await f.endSpeech();
    assert.equal(clock.gains.at(-1), 1, 'restore gain at the VAD boundary without waiting for STT');
    const release = () => f.control({ type: 'speech.ready', utterance_id: noise });
    if (ready === 'before onset') release();

    f.beginSpeech();
    f.speechFrames(2);
    assert.equal(f.wire.some(event => event.type === 'barge_in'), false, 'prior VAD burst is not carried over');
    assert.equal(clock.blocks.some(block => block.stopped), false);
    if (ready === 'during overlap') {
      release();
      assert.ok(clock.gains.at(-1)! < 1, 'an earlier receipt must not unduck live overlap');
    }
    f.speechFrames(1);
    assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 1);
    assert.deepEqual(f.cancellations, [['agent', { turnId: 'acp', launchEpoch: 'launch' }]]);
    if (ready === 'after cutoff') release();
    const replacement = f.wire.filter(event => event.type === 'speech.start').at(-1).utterance_id;
    assert.notEqual(replacement, noise);
    await f.endSpeech();
    await f.deliverTranscript(replacement, 'Check the logs.');
    assert.deepEqual(f.spoken, ['Check the logs.']);
    assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 1);
  });
}

test('a 60-second TTS burst drains in order before the next reply takes the lane', async t => {
  const f = await fastReply(t);
  assert.equal(f.wire.some(event => event.type === 'tts.cancel'), false, 'the lookahead is not the buffer limit');
  assert.equal(f.manager.snapshot().error, undefined);
  assert.ok(f.blocks.length > 0 && f.blocks.length < 352);
  f.acknowledge('next');
  f.observe('Next reply.', ['next'], { messageId: 'next-reply', final: true });
  f.advance(59_000);
  await setImmediate();
  assert.equal(f.tts().length, 1, 'turn-end waits for pending and scheduled audio');
  f.advance(2_000);
  await setImmediate();
  assert.equal(f.blocks.length, 704);
  for (const [i, block] of f.blocks.entries()) {
    assert.equal(block.sample, (i < 352 ? 1 : 2) / 32768, 'PCM order is preserved across segments');
    assert.equal(block.count, FRAME_BYTES / 2);
    if (i > 0) assert.equal(block.start, f.blocks[i - 1].end, 'audio has no gap at the horizon');
    assert.equal(block.stopped, undefined);
  }
  assert.ok(f.blocks.at(-1)!.end >= 60);
  assert.equal(f.tts().at(-1)?.text, 'Next reply.');
  assert.equal(f.manager.snapshot().error, undefined);
});

for (const action of ['typing', 'speech', 'hangup', 'unmount'] as const) {
  test(action + ' discards pending PCM and clears scheduled sources', async t => {
    const f = await fastReply(t);
    assert.equal(f.manager.snapshot().error, undefined);
    f.advance(31_000);
    const scheduled = f.blocks.length;
    assert.ok(scheduled > 352 && scheduled < 704);
    if (action === 'typing') {
      const typing = f.manager.typed('chat');
      assert.ok(f.blocks.filter(block => block.end > 31).every(block => block.stopped), 'typing clears before awaiting the stop');
      const result = await typing;
      assert.equal(result?.heard_until, 'A long response.'.length);
    } else if (action === 'speech') {
      await f.say('The unheard ending. Please clarify');
      assert.deepEqual(f.spoken, ['Please clarify'], 'a delayed start marker uses the final segment text');
      assert.equal(f.manager.snapshot().heard.get('reply'), 'A long response.'.length);
    } else if (action === 'hangup') {
      f.manager.hangup();
    } else {
      f.manager.destroy();
    }
    assert.ok(f.blocks.filter(block => block.end > 31).every(block => block.stopped));
    if (action === 'hangup' || action === 'unmount') assert.equal(f.timers.size, 0);
    f.advance(31_000);
    assert.equal(f.blocks.length, scheduled, 'cancelled PCM never resumes');
  });
}

test('speech matching PCM that is still pending is not mistaken for echo', async t => {
  const f = await fastReply(t);
  f.advance(1_000);
  await f.say('The unheard ending.');
  assert.deepEqual(f.spoken, ['The unheard ending.']);
  assert.equal(f.manager.snapshot().heard.get('reply'), 0);
});

test('deferred PCM joins a sample split across frames', t => {
  const clock = playbackClock(t);
  const player = clock.open(() => {});
  t.after(() => player.close());
  for (let i = 0; i < 180; i++) player.push(new Uint8Array(FRAME_BYTES));
  player.push(Uint8Array.of(0x34));
  player.push(Uint8Array.of(0x12, 0xff, 0xff));
  assert.ok(clock.blocks.length < 180);
  clock.advance(16_000);
  assert.equal(clock.blocks.length, 181);
  assert.equal(clock.blocks.at(-1)!.count, 2);
  assert.equal(clock.blocks.at(-1)!.sample, 0x1234 / 32768);
});

test('clearing suspended playback removes its drain and completion timers', async t => {
  const clock = playbackClock(t);
  const player = clock.open(() => {});
  t.after(() => player.close());
  let completed = false;
  for (let i = 0; i < 200; i++) assert.equal(player.push(new Uint8Array(FRAME_BYTES)), true);
  player.afterQueued(() => { completed = true; });
  player.suspend?.();
  clock.advance(20_000);
  assert.equal(completed, false);
  const scheduled = clock.blocks.length;
  player.clear();
  assert.equal(clock.timers.size, 0);
  await player.activate?.();
  clock.advance(20_000);
  assert.equal(clock.blocks.length, scheduled);
  assert.equal(completed, false);
});

test('exceeding the PCM buffer limit stops the turn without a late restart or heard position', async t => {
  const clock = playbackClock(t);
  const f = await fixture(t, clock.open);
  f.acknowledge('overflow');
  f.observe('A long response. The unheard ending.', ['overflow'], { final: true });
  await setImmediate();
  const [turn] = f.tts();
  const mark = { turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'segment' };
  const pcm = () => f.sendPCM(FRAME_BYTES);
  f.control({ type: 'tts.segment', ...mark });
  pcm();
  f.control({ type: 'tts.segment.end', ...mark, text: 'A long response.' });
  const long = { ...mark, segment_id: 'long' };
  f.control({ type: 'tts.segment', ...long });
  for (let i = 0; i < 2400; i++) pcm(); // more than three minutes beyond the scheduling horizon
  const scheduledAtFailure = clock.blocks.length;
  f.control({ type: 'tts.segment.end', ...long, text: 'The unheard ending.' });
  f.control({ type: 'tts.segment', ...mark, segment_id: 'late' });
  pcm();
  f.control({ type: 'tts.turn.end', turn_id: mark.turn_id, turn_seq: mark.turn_seq });
  assert.equal(f.wire.filter(event => event.type === 'tts.cancel' && event.turn_id === turn.turn_id).length, 1);
  assert.ok(scheduledAtFailure > 0);
  assert.equal(clock.blocks.length, scheduledAtFailure, 'late audio cannot restart a failed turn');
  assert.ok(clock.blocks.every(block => block.stopped), 'the overflowed turn was stopped explicitly');
  assert.match(f.manager.snapshot().error?.text ?? '', /audio buffer limit/i);
  assert.ok(clock.timers.size <= 1);
  assert.equal(f.manager.snapshot().heard.size, 0);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
  f.acknowledge('next');
  f.observe('A new reply plays.', ['next'], { messageId: 'next-reply', final: true });
  await setImmediate();
  assert.equal(f.tts().at(-1)?.text, 'A new reply plays.');
});

test('barge-in over completed A stops its PCM and targets running B', async t => {
  const f = await fixture(t);
  f.acknowledge('input-a');
  f.observe('Heard this. More of A.', ['input-a'],
    { messageId: 'reply-a', turnId: 'ham:epoch:1', launchEpoch: 'epoch', revision: 2, final: true });
  f.observe('Heard this. More of A.', ['input-a'], { messageId: 'reply-a', final: true });
  await setImmediate();
  const [a] = f.tts();
  const mark = { turn_id: a.turn_id, turn_seq: a.turn_seq, segment_id: 'first-a' };
  f.control({ type: 'tts.segment', ...mark });
  f.control({ type: 'tts.segment.end', ...mark, text: 'Heard this.' });

  f.acknowledge('input-b');
  f.observe('B has started.', ['input-b'],
    { messageId: 'reply-b', turnId: 'ham:epoch:2', launchEpoch: 'epoch', revision: 1 });
  await setImmediate();
  assert.equal(f.tts().length, 1, 'A is still occupying the playback lane');
  f.interruptSpeech('Please clarify');
  await setImmediate();

  assert.deepEqual(f.cancellations, [['agent', { turnId: 'ham:epoch:2', launchEpoch: 'epoch' }]]);
  assert.ok(f.wire.some(event => event.type === 'barge_in' && event.turn_id === a.turn_id));
  assert.equal(f.manager.snapshot().heard.get('reply-a'), 'Heard this.'.length);
  assert.equal(f.tts().length, 1, 'B never starts playing after interruption');
  assert.equal(f.manager.snapshot().heard.get('reply-b'), 0);
});

test('barge-in during active A cancels its observed ACP root and launch only', async t => {
  const f = await fixture(t);
  f.acknowledge('input-a');
  f.observe('Still answering A…', ['input-a'],
    { messageId: 'reply-a', turnId: 'ham:epoch:1:s2', launchEpoch: 'epoch', revision: 1 });
  await setImmediate();
  f.interruptSpeech('Please clarify');
  await setImmediate();
  assert.deepEqual(f.cancellations, [['agent', { turnId: 'ham:epoch:1', launchEpoch: 'epoch' }]]);
});

for (const debug of [false, true]) {
  test('a late reply from an interrupted silent turn stays unheard, debug=' + debug, async t => {
    const decrypted: string[] = [];
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, undefined, undefined, debug, {
      async decrypt(text) { decrypted.push(text); return text; },
    });
    f.acknowledge('first');
    await f.say('Please do something else');
    assert.deepEqual(f.cancellations, [['agent', undefined]]);
    assert.deepEqual(f.spoken, ['Please do something else']);

    const live = { messageId: 'late', turnId: 'ham:epoch:1:s2', launchEpoch: 'epoch', revision: 7 };
    const final = { messageId: 'late-durable', final: true };
    f.observe('Late text', ['first'], live);
    f.observe('Late text', ['first'], live); // Repeated delivery is not another revision.
    f.observe('New answer', ['speech_1'], { messageId: 'new', turnId: 'ham:epoch:2', launchEpoch: 'epoch' });
    f.observe('Late durable text', ['first'], final);
    f.observe('Late durable text', ['first'], final); // Durable refresh.
    f.observe('Late text updated', ['first'], { ...live, revision: 8 });
    f.observe('Unrelated history', ['other'], { messageId: 'old-chat-reply', final: true });
    await setImmediate();
    assert.deepEqual(f.tts().map(event => event.text), ['New answer']);
    assert.equal(f.manager.snapshot().heard.get('late'), 0);
    assert.equal(f.manager.snapshot().heard.get('late-durable'), 0);
    assert.deepEqual(decrypted.sort(), (debug ? ['Late text', 'Late text updated', 'Late durable text', 'New answer'] : ['New answer']).sort());
    if (!debug) return;
    const skipped = f.manager.readDebugReport()?.entries
      .filter(entry => entry.kind === 'reply_observation' && entry.fields.skipReason === 'interrupted')
      .map(({ fields }) => [fields.messageId, fields.acpTurnId, fields.revision, fields.final, fields.text, fields.interruptReason, fields.heard_until]);
    assert.deepEqual(skipped, [
      ['late', 'ham:epoch:1:s2', 7, false, 'Late text', 'transcript_confirmed', 0],
      ['late-durable', undefined, undefined, true, 'Late durable text', 'transcript_confirmed', 0],
      ['late', 'ham:epoch:1:s2', 8, false, 'Late text updated', 'transcript_confirmed', 0],
    ]);
  });
}

test('a call can interrupt work that was already in progress when it joined', async t => {
  const f = await fixture(t);
  f.manager.agentActivity('another-chat', true);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
  f.manager.agentActivity('chat', true);
  assert.equal(f.manager.snapshot().active?.state, 'thinking');
  await f.say('Take a different approach');
  assert.deepEqual(f.cancellations, [['agent', undefined]]);
  assert.deepEqual(f.spoken, ['Take a different approach']);
});

test('a typed interruption waits for the stop acknowledgement and retains the heard offset', async t => {
  const stop = deferred<void>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, () => stop.promise);
  f.acknowledge('first');
  f.observe('Still answering', ['first'], { turnId: 'ham:epoch:1', launchEpoch: 'epoch' });
  await setImmediate();
  assert.equal(await f.manager.typed('another-chat'), undefined);
  assert.deepEqual(f.cancellations, []);
  let completed = false;
  const pending = f.manager.typed('chat').then(voice => { completed = true; return voice; });
  await setImmediate();
  assert.equal(completed, false);
  assert.deepEqual(f.cancellations, [['agent', { turnId: 'ham:epoch:1', launchEpoch: 'epoch' }]]);
  stop.resolve();
  const voice = await pending;
  assert.equal(voice?.source, 'typed');
  assert.equal(voice?.interrupted_reply_id, 'reply');
  assert.equal(voice?.heard_until, 0);
});

test('failed stop never sends spoken replacement, and retry retains the exact transcript', async t => {
  let attempts = 0;
  const allowed = deferred<void>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, async () => {
    if (++attempts === 1) throw new Error('Bridge offline');
    await allowed.promise;
  });
  f.acknowledge('first');
  const previous = { turnId: 'ham:epoch:1', launchEpoch: 'epoch' };
  f.observe('Still answering', ['first'], previous);
  await setImmediate();
  await f.say('Use the original retry text');
  assert.deepEqual(f.cancellations, [['agent', previous]]);
  assert.deepEqual(f.spoken, []);
  assert.equal(f.manager.snapshot().error?.retrySpeech, true);

  f.manager.setForeground(false);
  assert.equal(f.manager.snapshot().active?.state, 'paused');
  await assert.rejects(f.manager.typed('chat'), /reconnect/i);
  f.manager.setForeground(true);
  await setImmediate();
  f.control({ type: 'voice_tts_unavailable' });
  f.control({ type: 'voice_status', phase: 'ready' });

  f.manager.retrySpeech();
  await setImmediate();
  assert.deepEqual(f.cancellations, [['agent', previous], ['agent', previous]]);
  assert.deepEqual(f.spoken, []);
  allowed.resolve();
  await setImmediate();
  assert.deepEqual(f.spoken, ['Use the original retry text']);
  assert.equal(f.manager.snapshot().error, undefined);
});

test('failed stop prevents typed send and retains the guarded stop for a composer retry', async t => {
  let attempts = 0;
  const f = await fixture(t, playbackStub, 'cancel', undefined, async () => {
    if (++attempts === 1) throw new Error('Bridge offline');
  });
  f.acknowledge('first');
  const handle = { turnId: 'ham:epoch:1', launchEpoch: 'epoch' };
  f.manager.observeDelivery('chat', 'first', handle.turnId, handle.launchEpoch);
  const posts: string[] = [];
  const submit = async () => {
    const voice = await f.manager.typed('chat');
    if (voice) posts.push('original typed draft');
    return voice;
  };
  await assert.rejects(submit(), /previous agent turn/);
  assert.deepEqual(posts, []);
  assert.equal((await submit())?.source, 'typed');
  assert.deepEqual(posts, ['original typed draft']);
  assert.deepEqual(f.cancellations, [['agent', handle], ['agent', handle]]);
});

test('matching delivery cancels a thinking turn before its POST ACK and waits for stop ACK', async t => {
  const firstAck = deferred<void>();
  const stopAck = deferred<void>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, () => stopAck.promise,
    async id => { if (id === 'speech_1') await firstAck.promise; });
  const handle = { turnId: 'ham:epoch:1', launchEpoch: 'epoch' };
  await f.say('Start the first prompt');
  const utterance = f.wire.find(event => event.type === 'speech.start').utterance_id;
  const delivery = deliveryObservation({
    direction: 'user_to_agent', message_id: 'speech_1',
    acp_delivery: { turn_id: handle.turnId, launch_epoch: handle.launchEpoch },
    metadata_json: JSON.stringify({ voice: { source: 'call', utterance_id: utterance } }),
  });
  assert.ok(delivery);
  f.manager.observeDelivery('chat', delivery.input, delivery.turnId, delivery.launchEpoch, delivery.utteranceId);
  f.manager.observeDelivery('chat', 'historic', 'ham:historic:2', 'historic', 'older-utterance');

  await f.say('Replace it');
  assert.deepEqual(f.cancellations, [['agent', handle]]);
  assert.deepEqual(f.spoken, ['Start the first prompt'], 'replacement must wait for the stop ACK');
  stopAck.resolve();
  await setImmediate();
  assert.deepEqual(f.spoken, ['Start the first prompt', 'Replace it'], 'old POST ACK is still held');
  assert.deepEqual(f.cancellations, [['agent', handle]], 'exactly one stop was sent');

  firstAck.resolve();
  await setImmediate();
  f.observe('Too late', ['speech_1'], { messageId: 'old-answer', final: true });
  await setImmediate();
  assert.deepEqual(f.tts(), []);
  assert.equal(f.manager.snapshot().heard.get('old-answer'), 0);
});

test('historical delivery cannot stand in for a pending utterance', async t => {
  const firstAck = deferred<void>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, undefined,
    async id => { if (id === 'speech_1') await firstAck.promise; });
  await f.say('Start the first prompt');
  f.manager.observeDelivery('chat', 'historic', 'ham:epoch:1', 'epoch', 'older-utterance');
  f.manager.observeDelivery('chat', 'legacy', 'ham:epoch:2', 'epoch');
  await f.say('Send without stopping a historical turn');
  assert.deepEqual(f.cancellations, []);
  assert.equal(f.spoken.length, 2);
  firstAck.resolve();
});

test('early streamed speech triggers stop before its POST ACK or busy notification', async t => {
  const firstAck = deferred<void>();
  const stopAck = deferred<void>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, () => stopAck.promise,
    async id => { if (id === 'speech_1') await firstAck.promise; });
  const old = { messageId: 'old', turnId: 'ham:epoch:1', launchEpoch: 'epoch' };
  await f.say('Start the first prompt');
  f.observe('Deferred old stream', ['speech_1'], old);
  assert.deepEqual(f.tts(), []);

  await f.say('Replace it');
  assert.deepEqual(f.cancellations, [['agent', { turnId: old.turnId, launchEpoch: old.launchEpoch }]]);
  assert.deepEqual(f.spoken, ['Start the first prompt'], 'replacement waits for stop, not for the old POST ACK');
  stopAck.resolve();
  await setImmediate();
  assert.deepEqual(f.spoken, ['Start the first prompt', 'Replace it']);
  f.observe('Only the replacement plays', ['speech_2'], { messageId: 'new', turnId: 'ham:epoch:2', launchEpoch: 'epoch' });
  firstAck.resolve();
  await setImmediate();
  f.observe('Durable old stream', ['speech_1'], { messageId: 'durable-old', final: true });
  await setImmediate();
  assert.deepEqual(f.tts().map(event => event.text), ['Only the replacement plays']);
  assert.equal(f.manager.snapshot().heard.get('old'), 0);
  assert.equal(f.manager.snapshot().heard.get('durable-old'), 0);
});

for (const debug of [false, true]) {
  test('voice debug only reads pre-ack revisions after call ownership is confirmed, enabled=' + debug, async t => {
    const ack = Promise.withResolvers<void>();
    const decryptions: string[] = [];
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, () => ack.promise, undefined, debug, {
      async decrypt(sealed) { decryptions.push(sealed); return sealed; },
    });
    await f.say('Start the prompt');
    assert.deepEqual(f.spoken, ['Start the prompt']);
    const segment = { turnId: 'acp:s0', revision: 1 };
    f.observe('Draft answer.', ['speech_1'], segment);
    f.observe('Unrelated history.', ['historical-input'], { messageId: 'historical', final: true });
    f.observe('Final answer.', ['speech_1'], { ...segment, revision: 2, final: true });
    await setImmediate();
    assert.deepEqual(decryptions, []);
    assert.deepEqual(f.tts(), []);

    ack.resolve();
    await setImmediate();
    assert.deepEqual(f.tts().map(({ text, final }) => [text, final]), [['Final answer.', true]]);
    assert.deepEqual(decryptions, debug ? ['Draft answer.', 'Final answer.'] : ['Final answer.']);
    const report = f.manager.readDebugReport();
    if (!debug) { assert.equal(report, undefined); return; }
    assert.deepEqual(report?.entries.filter(entry => entry.kind === 'reply_observation')
      .map(({ fields }) => [fields.revision, fields.text]), [[1, 'Draft answer.'], [2, 'Final answer.']]);
  });
}

test('early streamed typing triggers stop before its POST ACK or busy notification', async t => {
  const stopAck = deferred<void>();
  const f = await fixture(t, playbackStub, 'cancel', undefined, () => stopAck.promise);
  const first = await f.manager.typed('chat');
  assert.ok(first);
  const old = { messageId: 'typed-old', turnId: 'ham:epoch:1', launchEpoch: 'epoch' };
  f.observe('Typed old reply', ['typed_1'], old);
  let posted = false;
  const replacement = f.manager.typed('chat').then(voice => { posted = true; return voice; });
  await setImmediate();
  assert.deepEqual(f.cancellations, [['agent', { turnId: old.turnId, launchEpoch: old.launchEpoch }]]);
  assert.equal(posted, false, 'typed replacement waits for stop');
  stopAck.resolve();
  const next = await replacement;
  assert.ok(next);
  assert.equal(next.interrupted_reply_id, old.messageId);
  assert.equal(next.heard_until, 0);
  f.manager.register('chat', next, 'typed_2');
  f.manager.register('chat', first, 'typed_1');
  f.observe('Replacement reply', ['typed_2'], { messageId: 'new', turnId: 'ham:epoch:2', launchEpoch: 'epoch' });
  await setImmediate();
  assert.deepEqual(f.tts().map(event => event.text), ['Replacement reply']);
  assert.equal(f.manager.snapshot().heard.get('typed-old'), 0);
});

test('a terminal early reply is silenced locally without sending a stop', async t => {
  const f = await fixture(t);
  const first = await f.manager.typed('chat');
  assert.ok(first);
  const old = { messageId: 'old', turnId: 'ham:epoch:1', launchEpoch: 'epoch' };
  f.observe('Already finished', ['first'], old);
  f.observe('Already finished', ['first'], { messageId: old.messageId, final: true });
  const replacement = await f.manager.typed('chat');
  assert.deepEqual(f.cancellations, []);
  assert.equal(replacement?.heard_until, 0);
  f.manager.register('chat', first, 'first');
  await setImmediate();
  assert.deepEqual(f.tts(), []);
});

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>(done => { resolve = done; });
  return { promise, resolve };
}

for (const scenario of ['delayed acquisition', 'paused socket', 'connecting socket']) {
  test('Hang up allows immediate redial after ' + scenario, async t => {
    const other = { ...target, agentId: 'scout', conversationId: 'scout' };
    const firstAcquisition = deferred<void>();
    const firstStarted = deferred<void>();
    const releaseStarted = deferred<void>();
    const releaseReply = deferred<void>();
    const opened: string[] = [];
    const picked: string[] = [];
    const socket = { readyState: 1, onclose: null as null | (() => void), close() { this.readyState = 3; } };
    let held: Awaited<ReturnType<CallEnvironment['acquire']>>['focus'] | undefined;
    const manager = new CallManager({
      deviceId: 'tab',
      async acquire(next) {
        picked.push(next.agentId);
        if (next === target) {
          firstStarted.resolve();
          if (scenario === 'delayed acquisition') await firstAcquisition.promise;
        }
        if (held) return { conflict: true, focus: held };
        held = { session_id: 'call_' + next.agentId, epoch: 1, device_id: 'tab', agent_instance_id: next.agentId };
        return { conflict: false, focus: held };
      },
      async release(focus) {
        assert.deepEqual(focus, held);
        releaseStarted.resolve();
        await releaseReply.promise;
        held = undefined;
      },
      async connect(focus) {
        opened.push(focus.agent_instance_id);
        socket.readyState = scenario === 'connecting socket' && focus.agent_instance_id === target.agentId ? 0 : 1;
        return socket as unknown as WebSocket;
      },
      playback: playbackStub,
      async supportsOpus() { return false; },
    } as CallEnvironment);
    t.after(() => manager.destroy());

    const first = manager.start(target, profile);
    await firstStarted.promise;
    if (scenario !== 'delayed acquisition') {
      await first;
      if (scenario === 'paused socket') {
        socket.readyState = 3;
        socket.onclose?.();
        assert.equal(manager.snapshot().active?.state, 'paused');
        assert.equal(held?.agent_instance_id, target.agentId, 'passive loss retains focus');
      }
    }

    manager.hangup();
    assert.equal(manager.snapshot().active, undefined);
    const second = manager.start(other, profile);
    firstAcquisition.resolve();
    await setImmediate();
    assert.deepEqual(picked, [target.agentId], 'redial must wait for the prior release');
    await releaseStarted.promise;
    releaseReply.resolve();
    await Promise.all([first, second]);
    assert.equal(manager.snapshot().conflict, undefined);
    assert.equal(held?.agent_instance_id, other.agentId);
    assert.deepEqual(opened, scenario === 'delayed acquisition' ? [other.agentId] : [target.agentId, other.agentId]);
  });
}

test('backgrounding aborts an in-flight attachment and its late socket cannot replace the resumed call', async t => {
  const pending = deferred<WebSocket>();
  const firstStarted = deferred<AbortSignal>();
  const resumed = deferred<void>();
  const focus = { session_id: 'call', epoch: 1, device_id: 'tab', agent_instance_id: 'agent' };
  const makeSocket = () => ({
    onmessage: null as null | ((event: { data: string }) => void),
    closes: 0,
    close() { this.closes++; },
  });
  const first = makeSocket();
  const second = makeSocket();
  let captures = 0;
  let attempts = 0;
  const manager = new CallManager({
    deviceId: 'tab',
    async acquire() { return { conflict: false, focus }; },
    async connect(selected, _opus, signal) {
      assert.deepEqual(selected, focus);
      if (++attempts === 1) { firstStarted.resolve(signal); return pending.promise; }
      resumed.resolve();
      return second as unknown as WebSocket;
    },
    async capture() { captures++; return { close() {}, mute() {} }; },
    playback: playbackStub,
    async supportsOpus() { return false; },
  } as CallEnvironment);
  t.after(() => manager.destroy());
  const start = manager.start(target, profile);
  const signal = await firstStarted.promise;
  manager.setForeground(false);
  assert.equal(signal.aborted, true);
  assert.equal(manager.snapshot().active?.state, 'paused');
  assert.equal(attempts, 1);
  manager.setForeground(true);
  await resumed.promise;
  await setImmediate();
  pending.resolve(first as unknown as WebSocket);
  await start;
  assert.equal(first.closes, 1);
  assert.equal(first.onmessage, null);
  assert.equal(second.closes, 0);
  for (const event of [{ type: 'voice_status', phase: 'ready' }, { type: 'voice_codec', codec: 'pcm16' }]) {
    second.onmessage?.({ data: JSON.stringify(event) });
  }
  assert.equal(captures, 1);
  assert.equal(manager.snapshot().active?.state, 'listening');
});

test('a call that exhausts the device-loss grace cannot reconnect on foreground', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1000 });
  let attachments = 0;
  const manager = new CallManager({
    deviceId: 'tab',
    async acquire() {
      return { conflict: false, focus: { session_id: 'call', epoch: 1, device_id: 'tab', agent_instance_id: 'agent' } };
    },
    async connect() { attachments++; return { close() {} } as WebSocket; },
    playback: playbackStub,
    async supportsOpus() { return false; },
  } as CallEnvironment);
  t.after(() => manager.destroy());
  await manager.start(target, profile);
  manager.setForeground(false);
  t.mock.timers.tick(119_999);
  assert.equal(manager.snapshot().active?.state, 'paused');
  assert.equal(attachments, 1);
  t.mock.timers.tick(1);
  manager.setForeground(true);
  await Promise.resolve();
  assert.equal(manager.snapshot().active, undefined);
  assert.match(manager.snapshot().error?.text ?? '', /could not reconnect/);
  assert.equal(attachments, 1);
});

for (const policy of ['cancel', 'queue'] as const) {
  test(policy + ' ignores two adjacent echoed segments and keeps only a genuine suffix', async t => {
    const f = await fixture(t, playbackStub, policy);
    const first = 'The build passed.';
    const second = 'Tests are green.';
    const echoed = first + ' ' + second;
    f.acknowledge('user-input');
    f.observe(echoed, ['user-input'], { turnId: 'acp', launchEpoch: 'launch', revision: 1 });
    await setImmediate();
    const [turn] = f.tts();
    const turnRef = { turn_id: turn.turn_id, turn_seq: turn.turn_seq };
    for (const [index, text] of [first, second].entries()) {
      const segment = { ...turnRef, segment_id: 'segment-' + index, text };
      f.control({ type: 'tts.segment', ...segment });
      f.sendPCM();
      if (index === 0) f.control({ type: 'tts.segment.end', ...segment });
    }
    // The first segment is now history and the second is still playing.
    // No transcript or guarded cancellation may come from silence.
    await f.say(echoed);
    assert.deepEqual(f.spoken, []);
    assert.deepEqual(f.cancellations, []);
    assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 0);

    await f.say(echoed + ' Please check the logs.');
    f.control({ type: 'tts.segment.end', ...turnRef, segment_id: 'segment-1', text: second });
    assert.equal(f.cancellations.length, 1);
    assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 1);
    assert.deepEqual(f.spoken, ['Please check the logs.']);
  });
}

// Deterministic broadband, syllable-shaped audio. Keep the reference and
// near-end speech independent so the latter cannot be inferred from playback.
function echoTestSignal(rate: number, length: number, seed: number, gain: number) {
  let smoothed = 0;
  return Float32Array.from({ length }, (_, i) => {
    seed = (Math.imul(1664525, seed) + 1013904223) >>> 0;
    smoothed = 0.88 * smoothed + 0.12 * (seed / 2147483648 - 1);
    return Math.round(smoothed * gain * (0.72 + 0.28 * Math.sin(i * 40 / rate)) * 32768) / 32768;
  });
}

function renderCapture(filter: PlaybackEchoCanceller, mic: Float32Array, playback: Float32Array) {
  const clean = new Float32Array(mic.length);
  // AudioWorklet render quanta do not line up with the canceller's blocks.
  for (let i = 0; i < mic.length; i += 128) {
    filter.process(mic.subarray(i, i + 128), playback.subarray(i, i + 128), clean.subarray(i, i + 128));
  }
  return clean;
}

const rms = (pcm: Float32Array) => Math.sqrt(pcm.reduce((sum, value) => sum + value ** 2, 0) / pcm.length);

test('misheard speaker playback with a room reflection cannot barge in, but overlapping near-end speech still can', async t => {
  const rate = 48000;
  const delay = 6185; // non-integral coarse lag; simulate the speaker and capture path
  const size = rate / 4;
  const playback = echoTestSignal(rate, size, 19, 0.8);
  const user = echoTestSignal(rate, size, 101, 0.15);
  const heard = (speech?: Float32Array) => playback.map((_, i) =>
    0.48 * (playback[i - delay] ?? 0) + 0.16 * (playback[i - delay - 384] ?? 0) + (speech?.[i] ?? 0));

  const f = await fixture(t);
  f.acknowledge('user-input');
  const reply = 'Give me a moment while I check the details.';
  f.observe(reply, ['user-input'], { turnId: 'acp', launchEpoch: 'launch', revision: 1 });
  await setImmediate();
  const [turn] = f.tts();
  const segment = { turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'echo-sample' };
  f.control({ type: 'tts.segment', ...segment, text: reply });
  f.sendPCM(playback);

  // Fake VAD/STT report the fixed recognition result only when audio is
  // audible at the capture boundary. Without cancellation, the exact-text
  // fallback cannot protect against this unrelated recognition result.
  const report = async (audio: Float32Array, hypothesis: string) => {
    if (rms(audio) < 0.005) return;
    const utterance = f.beginSpeech();
    await f.endSpeech();
    await f.deliverTranscript(utterance, hypothesis);
  };
  assert.ok(rms(heard()) > 0.005, 'the mic hears the raw playback leak');
  await report(renderCapture(new PlaybackEchoCanceller(rate), heard(), playback), 'High five.');
  assert.deepEqual({
    starts: f.wire.filter(event => event.type === 'speech.start').length,
    bargeIns: f.wire.filter(event => event.type === 'barge_in').length,
    stops: f.cancellations.length,
    messages: f.spoken,
  }, { starts: 0, bargeIns: 0, stops: 0, messages: [] });

  await report(renderCapture(new PlaybackEchoCanceller(rate), heard(user), playback), 'Please check the logs.');
  assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 1);
  assert.equal(f.cancellations.length, 1);
  assert.deepEqual(f.spoken, ['Please check the logs.']);
});

test('echo subtraction preserves independent quiet speech and recognizes delayed playback after render stops', () => {
  for (const rate of [44100, 48000]) {
    const size = Math.round(rate * 0.55);
    const delay = Math.round(rate * 0.244) + 1;
    const reflection = Math.round(rate * 0.009) + 2;
    const renderLength = Math.round(rate * 0.24);
    const playback = echoTestSignal(rate, size, 19, 0.8);
    playback.fill(0, renderLength);
    const user = echoTestSignal(rate, size, 101, 0.06);
    for (const reflectionGain of [0, 0.15]) {
      const filter = new PlaybackEchoCanceller(rate);
      const mic = playback.map((_, i) =>
        user[i] - 0.52 * (playback[i - delay] ?? 0) + reflectionGain * (playback[i - delay - reflection] ?? 0));
      const result = renderCapture(filter, mic, playback).subarray(filter.mic.length);
      const nearEnd = user.subarray(0, result.length);
      const end = delay + renderLength + reflection;
      const rawEcho = mic.map((sample, i) => sample - user[i]).subarray(delay, end);
      const residual = result.map((sample, i) => sample - nearEnd[i]).subarray(delay, end);
      assert.ok(reflectionGain ? rms(residual) < 0.25 * rms(rawEcho) : rms(residual) < 0.005,
        'old rendered audio is strongly reduced even after playback has ended');
      // Measure gain of the known independent near-end signal, not just RMS.
      // Residual echo could otherwise pass an energy check on its own.
      const speech = nearEnd.subarray(delay, end);
      const projection = result.subarray(delay, end).reduce((sum, sample, i) => sum + sample * speech[i], 0);
      const speechPower = speech.reduce((sum, sample) => sum + sample ** 2, 0);
      assert.ok(Math.abs(projection / speechPower - 1) < 0.08, 'the quiet near-end waveform retains its gain');
    }
    const passthrough = new PlaybackEchoCanceller(rate);
    assert.deepEqual(renderCapture(passthrough, user, playback).subarray(passthrough.mic.length),
      user.subarray(0, size - passthrough.mic.length), 'uncorrelated user speech passes unchanged');
  }
});

test('the first audible segment is retained while five short segments await playback drain', async t => {
  const marks: Array<() => void> = [];
  let queued = 0;
  const f = await fixture(t, () => ({
    ...playbackStub(),
    push(_pcm, scheduled) {
      const index = ++queued;
      scheduled?.(() => index === 1);
      return true;
    },
    afterQueued(callback) { marks.push(callback); },
  }));
  const texts = ['This segment plays first.', 'Second short phrase.', 'Third short phrase.',
    'Fourth distinct phrase.', 'Fifth queued phrase.'];
  f.acknowledge('user-input');
  f.observe(texts.join(' '), ['user-input'], { turnId: 'acp', launchEpoch: 'launch', revision: 1 });
  await setImmediate();
  const [turn] = f.tts();
  for (const [index, text] of texts.entries()) {
    const segment = { turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'segment-' + index, text };
    f.control({ type: 'tts.segment', ...segment });
    f.sendPCM();
    f.control({ type: 'tts.segment.end', ...segment });
  }
  assert.equal(queued, 5);
  assert.equal(marks.length, 5, 'transport outran the playback clock');
  await f.say(texts[0]);
  assert.deepEqual(f.spoken, []);
  assert.deepEqual(f.cancellations, []);
  assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 0);
});

for (const arrives of ['after speech.end', 'before speech.end but not yet audible']) {
  test('genuine speech survives matching audio ' + arrives, async t => {
    let queued = 0;
    let secondAudible = false;
    const f = await fixture(t, () => ({
      ...playbackStub(),
      push(_pcm, scheduled) {
        const index = ++queued;
        scheduled?.(() => index === 1 || secondAudible);
        return true;
      },
      afterQueued() {},
    }));
    const cue = 'The agent is answering another question.';
    const spoken = 'Please check the logs.';
    f.acknowledge('user-input');
    f.observe(cue + ' ' + spoken, ['user-input'], { turnId: 'acp', launchEpoch: 'launch', revision: 1 });
    await setImmediate();
    const [turn] = f.tts();
    const segment = (text: string, segment_id: string) => {
      const info = { turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id, text };
      f.control({ type: 'tts.segment', ...info });
      f.sendPCM();
      f.control({ type: 'tts.segment.end', ...info });
    };
    segment(cue, 'first');
    const utterance = f.beginSpeech();
    if (arrives.startsWith('before')) segment(spoken, 'late');
    await f.endSpeech();
    if (arrives.startsWith('after')) segment(spoken, 'late');
    // STT is still finalizing, but the user is no longer capturing.
    secondAudible = true;
    await f.deliverTranscript(utterance, spoken);
    assert.deepEqual(f.spoken, [spoken]);
    assert.equal(f.cancellations.length, 1);
  });
}

test('unavailable browser status speech does not discard a matching spoken request', async t => {
  const f = await fixture(t, playbackStub, 'cancel', (_text, _language, events) => {
    events.error();
    return () => {};
  });
  await f.say('Agent');
  assert.deepEqual(f.spoken, ['Agent']);
});

function fakeStatusSynthesis() {
  const lines: Array<{ events: Parameters<CallEnvironment['speakStatus']>[2]; cancelled: boolean }> = [];
  const speakStatus: CallEnvironment['speakStatus'] = (_text, _language, events) => {
    const line = { events, cancelled: false };
    lines.push(line);
    return () => { line.cancelled = true; };
  };
  return { lines, speakStatus };
}

test('delayed browser status speech does not discard a matching request captured before start', async t => {
  const { lines, speakStatus } = fakeStatusSynthesis();
  const f = await fixture(t, playbackStub, 'queue', speakStatus);
  const utterance = f.beginSpeech();
  await f.endSpeech();
  lines[0].events.start();
  await f.deliverTranscript(utterance, 'Agent');
  assert.deepEqual(f.spoken, ['Agent']);
});

test('a started browser status cue filters echo during playback and only briefly after end', async t => {
  t.mock.timers.enable({ apis: ['Date'], now: 100 });
  const { lines, speakStatus } = fakeStatusSynthesis();
  const f = await fixture(t, playbackStub, 'cancel', speakStatus);
  lines[0].events.start();
  t.mock.timers.tick(20_000);
  await f.say('Connected to Agent.');
  assert.deepEqual(f.spoken, []);
  lines[0].events.end();
  await f.say('Connected to Agent.');
  assert.deepEqual(f.spoken, []);
  t.mock.timers.tick(1501);
  await f.say('Agent');
  assert.deepEqual(f.spoken, ['Agent']);
});

for (const started of [false, true]) {
  test('a replaced browser status cue cannot filter subsequent speech ' + (started ? 'after' : 'before') + ' start', async t => {
    const { lines, speakStatus } = fakeStatusSynthesis();
    const f = await fixture(t, playbackStub, 'cancel', speakStatus);
    if (started) lines[0].events.start();
    f.control({ type: 'voice_status', phase: 'ready', agent: 'Scout' });
    assert.equal(lines[0].cancelled, true);
    lines[0].events.start(); // a stale event from the cancelled utterance
    await f.say('Agent');
    assert.deepEqual(f.spoken, ['Agent']);
    f.manager.hangup();
    assert.equal(lines[1].cancelled, true);
  });
}

test('a failed browser status cue does not filter later matching speech', async t => {
  const { lines, speakStatus } = fakeStatusSynthesis();
  const f = await fixture(t, playbackStub, 'cancel', speakStatus);
  lines[0].events.start();
  lines[0].events.error();
  await f.say('Agent');
  assert.deepEqual(f.spoken, ['Agent']);
});

for (const action of ['destroy', 'redial', 'dismiss', 'background'] as const) {
  test('a failed wake keeps the final status cue owned until ' + action, async t => {
    const { lines, speakStatus } = fakeStatusSynthesis();
    const f = await fixture(t, playbackStub, 'cancel', speakStatus);
    f.control({ type: 'voice_status', phase: 'failed' });
    const finalCue = lines.at(-1)!;
    assert.equal(lines.length, 2);
    assert.equal(f.manager.snapshot().active, undefined);
    assert.match(f.manager.snapshot().error?.text ?? '', /Could not start/);
    assert.equal(finalCue.cancelled, false, 'the final cue may still play on the error screen');
    if (action === 'redial') await f.manager.start(target, profile);
    else if (action === 'background') f.manager.setForeground(false);
    else f.manager[action]();
    assert.equal(finalCue.cancelled, true, 'owner teardown must cancel the pending browser utterance');
  });
}

test('a failed wake lets the final cue complete without cancelling it on teardown', async t => {
  const { lines, speakStatus } = fakeStatusSynthesis();
  const f = await fixture(t, playbackStub, 'cancel', speakStatus);
  f.control({ type: 'voice_status', phase: 'failed' });
  const finalCue = lines.at(-1)!;
  finalCue.events.start();
  finalCue.events.end();
  f.manager.destroy();
  assert.equal(finalCue.cancelled, false);
});

test('an oversized native draft is discarded without affecting the independent final', async t => {
  const f = await fixture(t);
  const utterance_id = f.beginSpeech();
  const delta = (text: string) => f.control({ type: 'transcript.partial', utterance_id, text });
  delta('a'.repeat(4096));
  assert.equal(f.manager.snapshot().active?.transcript?.state, 'preview');
  delta(' plus extra');
  assert.equal(f.manager.snapshot().active?.transcript, undefined);
  delta('do not restart an oversized draft');
  assert.equal(f.manager.snapshot().active?.transcript, undefined);
  await f.endSpeech();
  await f.deliverTranscript(utterance_id, 'A short final transcript');
  assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'sent', text: 'A short final transcript' });
});

test('a delayed live segment cannot submit a turn while the final commit is pending', async t => {
  const f = await fixture(t);
  const utterance_id = f.beginSpeech();
  const replace = (text: string) => f.control({ type: 'transcript.partial', stage: 'replacement', utterance_id, text });
  replace('Read the entries');
  replace('Read the entries from Monday');
  assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'preview', text: 'Read the entries from Monday' });
  await f.endSpeech();
  assert.ok(f.wire.some(event => event.type === 'speech.end' && event.utterance_id === utterance_id));
  // Scribe can settle an earlier segment while the browser's turn commit is pending.
  replace('Read the entries from Monday through');
  assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'preview', text: 'Read the entries from Monday' });
  assert.deepEqual(f.spoken, []);
  await f.deliverTranscript(utterance_id, 'Read the entries from Monday through Friday.');
  assert.deepEqual(f.spoken, ['Read the entries from Monday through Friday.']);
});

test('revised live captions interrupt once and only the final transcript becomes a turn', async t => {
  const f = await fixture(t);
  f.acknowledge('previous');
  const previous = { turnId: 'ham:epoch:1', launchEpoch: 'epoch' };
  f.observe('The previous reply is still running', ['previous'], previous);
  await setImmediate();
  const utterance_id = f.beginSpeech();
  const replace = (text: string) => f.control({ type: 'transcript.partial', stage: 'replacement', utterance_id, text });

  replace('Check the light');
  assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'preview', text: 'Check the light' });
  replace('Check the logs');
  assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'preview', text: 'Check the logs' });
  assert.deepEqual(f.cancellations, [['agent', previous]]);
  assert.deepEqual(f.spoken, []);

  await f.endSpeech();
  await f.deliverTranscript(utterance_id, 'Check the logs from today.');
  assert.deepEqual(f.spoken, ['Check the logs from today.']);
  assert.equal(f.wire.filter(event => event.type === 'barge_in').length, 1);
});

test('voice diagnostics retain operational events without exposing content from the call or relay', async t => {
  const logs = t.mock.method(console, 'log', () => {});
  const warnings = t.mock.method(console, 'warn', () => {});
  const f = await fixture(t);
  const utterance = f.beginSpeech();
  f.control({ type: 'transcript.partial', utterance_id: utterance, text: 'private microphone words' });
  f.acknowledge('voice-input');
  f.observe('private reply words', ['voice-input'], { turnId: 'private-agent-turn', revision: 1 });
  await setImmediate();
  const turn = f.tts().at(-1);
  f.control({ type: 'tts.segment', turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'segment' });
  f.sendPCM(2);
  f.control({
    type: 'error', error: 'voice_tts_connection_failed', turn_id: turn.turn_id, turn_seq: turn.turn_seq,
    detail: 'Authorization: Bearer fake-key', provider_url: 'https://private.service/keys',
  });
  f.control({ type: 'error', error: 'voice_sk_plausible_but_secret', turn_id: 'secret-turn-id' });
  assert.doesNotMatch(f.manager.snapshot().error?.text ?? '', /voice_sk_plausible_but_secret/);
  f.socket.onclose({ code: 1011, reason: 'raw private close reason', wasClean: false });

  const copied = f.manager.diagnosticsText();
  assert.match(copied, /call\.phase .*"to":"listening"/);
  assert.match(copied, /capture\.codec_selected .*"codec":"pcm16".*"captureRate":16000/);
  assert.match(copied, /"sttProviderId":"vp_…beefabcd"/);
  assert.match(copied, /playback\.first_frame .*"turnSeq":\d+.*"bytes":2/);
  assert.match(copied, /relay\.error .*"code":"voice_tts_connection_failed".*"detail":"tts connection failed"/);
  assert.match(copied, /relay\.error .*"code":"voice_speech_failed"/);
  assert.match(copied, /socket\.close .*"closeCode":1011/);
  assert.match(copied, /call\.phase .*"to":"paused"/);
  const consoleLines = [...logs.mock.calls, ...warnings.mock.calls].flatMap(call => call.arguments);
  assert.ok(consoleLines.every(line => line.startsWith('[voice] ')));
  for (const secret of ['private microphone words', 'private reply words', 'private-agent-turn', turn.turn_id,
    'fake-key', 'private.service', 'voice_sk_plausible_but_secret', 'secret-turn-id', 'raw private close reason']) {
    assert.ok(!copied.includes(secret) && consoleLines.every(line => !line.includes(secret)));
  }
});

test('voice diagnostics export only the last 200 entries in chronological order', async t => {
  t.mock.method(console, 'log', () => {});
  t.mock.method(console, 'warn', () => {});
  const f = await fixture(t);
  for (let n = 0; n < 215; n++) f.sendPCM(0);
  // Follow repeated events with a distinct transition to verify ordering.
  f.manager.toggleMute();
  const lines = f.manager.diagnosticsText().split('\n');
  assert.equal(lines.length, 200);
  assert.ok(lines.slice(0, -1).every(line => line.includes('playback.invalid_frame_size')));
  assert.match(lines.at(-1), /capture\.mute .*"muted":true/);
});

test('voice diagnostics explain delivered and echo-filtered utterances without logging their words', async t => {
  const logs = t.mock.method(console, 'log', () => {});
  const warnings = t.mock.method(console, 'warn', () => {});
  const f = await fixture(t);
  const sentWords = 'Private spoken request';
  await f.say(sentWords);
  assert.deepEqual(f.spoken, [sentWords]);
  assert.equal(f.manager.snapshot().active?.transcript?.state, 'sent');

  const echoedWords = 'Private playback sentence.';
  f.acknowledge('voice-input');
  f.observe(echoedWords, ['voice-input'], { turnId: 'acp', revision: 1 });
  await setImmediate();
  const turn = f.tts().at(-1);
  f.control({ type: 'tts.segment', turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'echo', text: echoedWords });
  f.sendPCM();
  await f.say(echoedWords);
  assert.deepEqual(f.spoken, [sentWords]);
  assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'not-sent', reason: 'filtered as echo' });

  const utteranceIds = f.wire.filter(event => event.type === 'speech.start').map(event => event.utterance_id);
  const copied = f.manager.diagnosticsText();
  const states = copied.split('\n').flatMap(line => {
    const entry = line.split(' speech.transcript_state ')[1];
    if (!entry) return [];
    const { utteranceId, state, reason } = JSON.parse(entry);
    return [{ utteranceId, state, reason }];
  });
  assert.deepEqual(states, [
    { utteranceId: utteranceIds[0].slice(0, 8), state: 'sending', reason: undefined },
    { utteranceId: utteranceIds[0].slice(0, 8), state: 'sent', reason: undefined },
    { utteranceId: utteranceIds[1].slice(0, 8), state: 'not-sent', reason: 'filtered as echo' },
  ]);
  const consoleLines = [...logs.mock.calls, ...warnings.mock.calls].flatMap(call => call.arguments);
  const isTranscriptState = (line: string) => line.includes(' speech.transcript_state ');
  assert.deepEqual(consoleLines.filter(isTranscriptState), copied.split('\n').filter(isTranscriptState));
  for (const secret of [sentWords, echoedWords, ...utteranceIds]) {
    assert.ok(!copied.includes(secret) && consoleLines.every(line => !line.includes(secret)));
  }
});

for (const terminal of ['sent', 'not-sent'] as const) {
  test('voice diagnostics preserve a delayed ' + terminal + ' outcome without replacing a newer caption', async t => {
    const logs = t.mock.method(console, 'log', () => {});
    const warnings = t.mock.method(console, 'warn', () => {});
    const firstAck = deferred<void>();
    const f = await fixture(t, playbackStub, 'cancel', undefined, undefined, async id => {
      if (id !== 'speech_1') return;
      await firstAck.promise;
      if (terminal === 'not-sent') throw new Error('Private failure payload');
    });
    const first = 'Earlier private utterance';
    const second = 'Newer private utterance';
    await f.say(first);
    assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'sending', text: first });
    await f.say(second);
    assert.deepEqual(f.spoken, [first, second]);
    assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'sent', text: second });

    firstAck.resolve();
    await setImmediate();
    assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'sent', text: second });

    const [oldId, newId] = f.wire.filter(event => event.type === 'speech.start').map(event => event.utterance_id);
    const copied = f.manager.diagnosticsText();
    const entries = copied.split('\n').filter(line => line.includes(' speech.transcript_state '));
    assert.deepEqual(entries.map(line => {
      const { utteranceId, state, reason } = JSON.parse(line.split(' speech.transcript_state ')[1]);
      return [utteranceId, state, reason];
    }), [
      [oldId.slice(0, 8), 'sending', undefined],
      [newId.slice(0, 8), 'sending', undefined],
      [newId.slice(0, 8), 'sent', undefined],
      [oldId.slice(0, 8), terminal, terminal === 'not-sent' ? 'delivery failed' : undefined],
    ]);
    const consoleLines = [...logs.mock.calls, ...warnings.mock.calls].flatMap(call => call.arguments);
    assert.ok(consoleLines.includes(entries.at(-1)));
    for (const secret of [first, second, 'Private failure payload', oldId, newId]) {
      assert.ok(!copied.includes(secret) && consoleLines.every(line => !line.includes(secret)));
    }
  });
}

test('agent handoff keeps the same call but fences old playback and routes new speech to the recipient', async t => {
  const sockets: any[] = [];
  const connected: CallFocus[] = [];
  const releases: CallFocus[] = [];
  const spoken: string[] = [];
  const inputs: Array<{ agentId: string; conversationId: string; text: string; epoch?: number }> = [];
  const start = { session_id: 'call', epoch: 1, device_id: 'tab', agent_instance_id: target.agentId };
  const returned = { ...start, epoch: 3, conversation_id: target.conversationId, agent_name: target.name };
  let capture: any;
  const env: CallEnvironment = {
    deviceId: 'tab',
    async acquire() { return { focus: start, conflict: false }; },
    async release(focus) { releases.push(focus); },
    async follow(focus) { return focus.epoch === 2 ? returned : undefined; },
    async connect(focus) {
      connected.push(focus);
      const socket = {
        readyState: 1, bufferedAmount: 0, wire: [] as any[],
        send(message: string | Uint8Array) { this.wire.push(typeof message === 'string' ? JSON.parse(message) : {}); },
        close() { this.readyState = 3; },
      };
      sockets.push(socket);
      return socket as any;
    },
    async capture(events) { capture = events; return { mute() {}, close() {} }; },
    playback: playbackStub, async supportsOpus() { return false; }, async encodeOpus() { return []; },
    async send(to, text, _, _signal, focus) {
      inputs.push({ agentId: to.agentId, conversationId: to.conversationId, text, epoch: focus?.epoch });
      return 'recipient_input';
    },
    async cancel() {}, async decrypt(text) { return text; },
    speakStatus(text, _, events) { spoken.push(text); events.start(); events.end(); return () => {}; },
  };
  const manager = new CallManager(env);
  t.after(() => manager.destroy());
  const emit = (index: number, item: object) => sockets[index].onmessage({ data: JSON.stringify(item) });
  const ready = (index: number) => {
    emit(index, { type: 'voice_tts_unavailable' });
    emit(index, { type: 'voice_status', phase: 'ready' });
    emit(index, { type: 'voice_codec', codec: 'pcm16' });
  };
  await manager.start(target, profile);
  ready(0);
  const since = manager.snapshot().active?.since;
  const oldReceiver = sockets[0].onmessage;
  capture.start();
  const stale = sockets[0].wire.find(item => item.type === 'speech.start').utterance_id;
  const next = { ...start, epoch: 2, agent_instance_id: 'inst_scout', conversation_id: 'chat_scout', agent_name: 'Scout' };
  emit(0, { type: 'voice_call_moved', focus: next });
  await setImmediate();
  assert.equal(sockets[0].readyState, 3);
  assert.deepEqual(connected, [start, next]);
  assert.equal(manager.snapshot().active?.since, since);
  assert.equal(manager.snapshot().active?.target.name, 'Scout');
  for (const type of ['transcript.final', 'speech.ready']) oldReceiver({ data: JSON.stringify({ type, utterance_id: stale, text: 'Retired speech' }) });
  ready(1);
  assert.ok(spoken.includes('Call transferred to Scout.'));
  capture.start();
  const current = sockets[1].wire.find(item => item.type === 'speech.start').utterance_id;
  await capture.end(true);
  emit(1, { type: 'transcript.final', utterance_id: current, text: 'Please check the budget.' });
  emit(1, { type: 'speech.ready', utterance_id: current });
  await setImmediate();
  assert.deepEqual(inputs, [{ agentId: 'inst_scout', conversationId: 'chat_scout', text: 'Please check the budget.', epoch: 2 }]);
  // The socket could miss the --back frame while the tab is suspended.
  manager.setForeground(false);
  manager.setForeground(true);
  await setImmediate();
  assert.deepEqual(connected, [start, next, returned]);
  assert.equal(manager.snapshot().active?.target.name, target.name);
  assert.equal(manager.snapshot().active?.since, since);
  manager.hangup();
  await setImmediate();
  assert.deepEqual(releases, [returned]);
});

test('walkie-talkie ending: only a trailing "over" or "over and out" ends a message', async () => {
  const { walkieEnding } = await import('../src/ui/services/voice/CallManager.ts');
  assert.deepEqual(walkieEnding('Check the logs, over.'), { body: 'Check the logs', end: 'over' });
  assert.deepEqual(walkieEnding('Over'), { body: '', end: 'over' });
  assert.deepEqual(walkieEnding('Can you go over the plan again'), { body: 'Can you go over the plan again', end: null });
  assert.deepEqual(walkieEnding('Looks good. Over and out.'), { body: 'Looks good', end: 'out' });
  assert.deepEqual(walkieEnding('game over and outage'), { body: 'game over and outage', end: null });
});

test('walkie-talkie mode holds speech until "over" and ends the call on "over and out"', async t => {
  const f = await fixture(t);
  f.manager.setWalkieTalkie(true);
  try {
    assert.equal(f.manager.snapshot().active?.walkieTalkie, true);
    await f.say('Check the build logs');
    assert.deepEqual(f.spoken, [], 'nothing is sent before "over"');
    assert.deepEqual(f.manager.snapshot().active?.transcript, { state: 'held', text: 'Check the build logs' });
    await f.say('and go over the failures, over.');
    assert.deepEqual(f.spoken, ['Check the build logs and go over the failures'], 'held speech goes as one message; a mid-sentence "over" does not send');
    await f.say('Looks good. Over and out.');
    await setImmediate();
    assert.deepEqual(f.spoken.at(-1), 'Looks good');
    assert.equal(f.manager.snapshot().active, undefined, '"over and out" ends the call');
  } finally {
    f.manager.setWalkieTalkie(false);
  }
});

test('a paused call reconnects with bounded exponential backoff that resets once ready and ends at the grace', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1000 });
  const sockets: any[] = [];
  let attempts = 0;
  let healthy = false;
  const flush = async () => { for (let i = 0; i < 5; i++) await setImmediate(); };
  const manager = new CallManager({
    deviceId: 'tab',
    async acquire() {
      return { conflict: false, focus: { session_id: 'call', epoch: 1, device_id: 'tab', agent_instance_id: 'agent' } };
    },
    async connect() {
      attempts++;
      if (attempts > 1 && !healthy) throw new Error('401 websocket ticket is invalid or expired');
      const socket: any = { readyState: 1, bufferedAmount: 0, send() {}, close() {} };
      sockets.push(socket);
      return socket as WebSocket;
    },
    async capture() { return { mute() {}, close() {} }; },
    playback: playbackStub,
    async supportsOpus() { return false; },
    random: () => 0, // no jitter: the full delay
  } as CallEnvironment);
  t.after(() => manager.destroy());
  await manager.start(target, profile);
  assert.equal(attempts, 1);
  sockets[0].onclose({ code: 1006, wasClean: false });
  assert.equal(manager.snapshot().active?.state, 'paused');
  // Each failed attach doubles the wait, capped at 15s.
  let expected = 1;
  for (const delay of [1_250, 2_500, 5_000, 10_000, 15_000, 15_000]) {
    t.mock.timers.tick(delay - 1);
    await flush();
    assert.equal(attempts, expected, 'no retry before ' + delay + 'ms');
    t.mock.timers.tick(1);
    await flush();
    assert.equal(attempts, ++expected, 'retry after ' + delay + 'ms');
    assert.equal(manager.snapshot().active?.state, 'paused');
  }
  // A healthy connection resets the backoff.
  healthy = true;
  t.mock.timers.tick(15_000);
  await flush();
  assert.equal(attempts, ++expected);
  const live = sockets.at(-1);
  live.onmessage({ data: JSON.stringify({ type: 'voice_status', phase: 'ready' }) });
  live.onmessage({ data: JSON.stringify({ type: 'voice_codec', codec: 'pcm16' }) });
  assert.notEqual(manager.snapshot().active?.state, 'paused');
  healthy = false;
  live.onclose({ code: 1006, wasClean: false });
  assert.equal(manager.snapshot().active?.state, 'paused');
  t.mock.timers.tick(1_249);
  await flush();
  assert.equal(attempts, expected, 'reset backoff starts at the base delay');
  t.mock.timers.tick(1);
  await flush();
  assert.equal(attempts, ++expected);
  // Retries continue (1.25s+2.5s+5s+10s+15s*n) until the next wait would outlast
  // PAUSE_GRACE_MS; then the call expires exactly at the grace, without another attach.
  let elapsed = 1_250;
  for (const delay of [2_500, 5_000, 10_000, 15_000, 15_000, 15_000, 15_000, 15_000, 15_000]) {
    t.mock.timers.tick(delay);
    await flush();
    elapsed += delay;
    assert.equal(attempts, ++expected);
  }
  assert.equal(elapsed, 108_750);
  t.mock.timers.tick(120_000 - elapsed - 1);
  await flush();
  assert.equal(manager.snapshot().active?.state, 'paused');
  t.mock.timers.tick(1);
  await flush();
  assert.equal(manager.snapshot().active, undefined);
  assert.match(manager.snapshot().error?.text ?? '', /could not reconnect/);
  assert.equal(attempts, expected, 'no attach is wasted past the grace');
});

test('reconnect backoff jitter only shortens the delay, by at most half', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1000 });
  let attempts = 0;
  const socket: any = { readyState: 1, bufferedAmount: 0, send() {}, close() {} };
  const manager = new CallManager({
    deviceId: 'tab',
    async acquire() {
      return { conflict: false, focus: { session_id: 'call', epoch: 1, device_id: 'tab', agent_instance_id: 'agent' } };
    },
    async connect() { if (++attempts > 1) throw new Error('refused'); return socket as WebSocket; },
    playback: playbackStub,
    async supportsOpus() { return false; },
    random: () => 0.9999,
  } as CallEnvironment);
  t.after(() => manager.destroy());
  await manager.start(target, profile);
  socket.onclose({ code: 1006, wasClean: false });
  t.mock.timers.tick(624);
  await setImmediate();
  assert.equal(attempts, 1);
  t.mock.timers.tick(1);
  await setImmediate();
  assert.equal(attempts, 2, 'first retry at half of 1.25s');
});
