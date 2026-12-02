import { test } from 'node:test';
import assert from 'node:assert/strict';
import { setImmediate } from 'node:timers/promises';
import { CallManager, type CallEnvironment } from '../src/ui/services/voice/CallManager.ts';
import { openPlayback } from '../src/ui/services/voice/browserAudio.ts';

const target = { agentId: 'agent', conversationId: 'chat', name: 'Agent', href: '#chat' };
const profile = { enabled: true, stt_provider_id: 'stt', tts_provider_id: 'tts', language: 'en' };
const playbackStub = () => ({
  push: () => true, afterQueued(done: () => void) { done(); }, duck() {}, clear() {}, close() {},
});

async function fixture(t, playback: CallEnvironment['playback'] = playbackStub) {
  const wire: any[] = [];
  const socket: any = {
    readyState: 1, bufferedAmount: 0, send(text: string) { wire.push(JSON.parse(text)); }, close() {},
  };
  const focus = { session_id: 'call', epoch: 1, device_id: 'tab', agent_instance_id: 'agent' };
  const env: CallEnvironment = {
    deviceId: 'tab', async acquire() { return { conflict: false, focus }; },
    async connect() { return socket; },
    async capture() { return { mute() {}, close() {} }; },
    playback,
    async supportsOpus() { return false; }, async encodeOpus() { return []; },
    async send() { return 'irrelevant'; }, async cancel() {},
    async decrypt(text) { return text; },
    async resolveTarget() { return target; }, speakStatus: () => () => {},
  };
  const manager = new CallManager(env);
  t.after(() => manager.destroy());
  await manager.start(target, profile);
  const control = (data: object) => socket.onmessage({ data: JSON.stringify(data) });
  control({ type: 'voice_tts_unavailable' }); // isolate reply TTS from the status line
  control({ type: 'voice_status', phase: 'ready' });
  const acknowledge = (id: string) => manager.register('chat', manager.typed('chat')!, id);
  const observe = (sealed: string, inputIds: string[], event: Record<string, any>) => manager.observe({
    conversationId: 'chat', final: false, messageId: 'reply', sealed, inputIds, ...event,
  });
  const tts = () => wire.filter(evt => evt.type === 'tts.text');
  return { manager, acknowledge, control, observe, tts, socket, wire };
}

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

test('segments from one batched ACP turn share a TTS sequence before its durable reply', async t => {
  const f = await fixture(t);
  f.acknowledge('one');
  f.acknowledge('two');
  f.observe('First segment. ', ['one'], { turnId: 'acp', messageId: 'root', revision: 1 });
  f.observe('Second segment.', ['two'], { turnId: 'acp:s1', messageId: 'tail', revision: 1 });
  await setImmediate();
  f.observe('First segment. Second segment.', ['one', 'two'], { messageId: 'root', final: true });
  await setImmediate();
  const sent = f.tts();
  assert.equal(new Set(sent.map(item => item.turn_id)).size, 1);
  assert.deepEqual(sent.map(({ text, final }) => ({ text, final })), [
    { text: 'First segment. ', final: false }, { text: 'Second segment.', final: false }, { text: '', final: true },
  ]);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
});

test('fast TTS cannot clear audio and later restart mid-sentence or advance heard position', async t => {
  const original = globalThis.AudioContext;
  let scheduled = 0;
  let stopped = 0;
  const context = {
    currentTime: 0,
    destination: {},
    makeNode() { return { connect(next) { return next; }, disconnect() {} }; },
    createGain() { return { ...this.makeNode(), gain: { setTargetAtTime() {} } }; },
    createAnalyser() { return this.makeNode(); },
    createBuffer(_channels, count, rate) {
      const data = new Float32Array(count);
      return { getChannelData: () => data, duration: count / rate };
    },
    createBufferSource() {
      return { ...this.makeNode(), start() { scheduled++; }, stop() { stopped++; } };
    },
    async resume() {}, async close() {},
  };
  globalThis.AudioContext = class { constructor() { return context; } } as any;
  t.after(() => { globalThis.AudioContext = original; });
  const f = await fixture(t, openPlayback);
  f.acknowledge('overflow');
  f.observe('A long response. The unheard ending.', ['overflow'], { final: true });
  await setImmediate();
  const [turn] = f.tts();
  const mark = { turn_id: turn.turn_id, turn_seq: turn.turn_seq, segment_id: 'segment' };
  let seq = 0;
  const pcm = () => {
    const wire = new Uint8Array(5 + 4096);
    wire[0] = 2;
    new DataView(wire.buffer).setUint32(1, seq++);
    f.socket.onmessage({ data: wire.buffer });
  };
  f.control({ type: 'tts.segment', ...mark });
  pcm();
  f.control({ type: 'tts.segment.end', ...mark, text: 'A long response.' }); // a pending marker for audio not played yet
  const long = { ...mark, segment_id: 'long' };
  f.control({ type: 'tts.segment', ...long });
  for (let i = 0; i < 220; i++) pcm(); // 18.77s of audio, zero playback time advanced
  const scheduledAtFailure = scheduled;
  f.control({ type: 'tts.segment.end', ...long, text: 'The unheard ending.' });
  f.control({ type: 'tts.segment', ...mark, segment_id: 'late' });
  pcm();
  f.control({ type: 'tts.turn.end', turn_id: mark.turn_id, turn_seq: mark.turn_seq });
  assert.equal(f.wire.filter(event => event.type === 'tts.cancel' && event.turn_id === turn.turn_id).length, 1);
  assert.equal(scheduled, scheduledAtFailure, 'late audio cannot restart a failed turn');
  assert.equal(stopped, scheduled, 'the overflowed turn was stopped explicitly');
  assert.match(f.manager.snapshot().error?.text ?? '', /playback/i);
  assert.equal(f.manager.snapshot().heard.size, 0);
  assert.equal(f.manager.snapshot().active?.state, 'listening');
  f.acknowledge('next');
  f.observe('A new reply plays.', ['next'], { messageId: 'next-reply', final: true });
  await setImmediate();
  assert.equal(f.tts().at(-1)?.text, 'A new reply plays.');
});
