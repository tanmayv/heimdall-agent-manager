import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createUiSoundPlayer } from '../src/ui/services/uiSounds/playback.ts';
import { createVoiceCommandCuePlayer } from '../src/ui/services/uiSounds/voiceCommandCue.ts';
import { loadUiSoundPreferences } from '../src/ui/services/uiSounds/preferences.ts';
import { default as notifications, uiSoundChoiceSet, uiSoundsEnabledSet, voiceCommandSoundEnabledSet } from '../src/ui/store/notificationsSlice.ts';

test('app sounds use their own persisted master and retain None independently of OS permissions', (t) => {
  const storage = new Map([['heimdall:notifications:v1', JSON.stringify({ enabled: true, categories: { chat: false } })]]);
  const priorWindow = Object.getOwnPropertyDescriptor(globalThis, 'window');
  Object.defineProperty(globalThis, 'window', { configurable: true, value: {
    Notification: { permission: 'granted' },
    localStorage: {
      getItem: (key: string) => storage.get(key),
      setItem: (key: string, value: string) => storage.set(key, value),
    },
  } });
  t.after(() => {
    if (priorWindow) Object.defineProperty(globalThis, 'window', priorWindow);
    else Reflect.deleteProperty(globalThis, 'window');
  });
  const reload = () => notifications(undefined, { type: '@@init' });
  let state = reload();
  assert.deepEqual(state.sounds, { enabled: true, voiceCommandEnabled: true, choices: {
    sent: 'receive', received: 'action-card', requestAnswer: 'request-answer', actionCard: 'send',
  } });
  state = notifications(state, uiSoundChoiceSet({ event: 'sent', choice: 'none' }));
  state = notifications(state, uiSoundChoiceSet({ event: 'requestAnswer', choice: 'receive' }));
  state = notifications(state, voiceCommandSoundEnabledSet(false));
  notifications(state, uiSoundsEnabledSet(false));
  assert.deepEqual(reload().sounds, { enabled: false, voiceCommandEnabled: false, choices: {
    sent: 'none', received: 'action-card', requestAnswer: 'receive', actionCard: 'send',
  } });
  assert.equal(reload().enabled, true);
  assert.equal(reload().categories.chat, false);
});

test('saved defaults still win over new defaults when a notification setting was persisted', () => {
  const savedChoices = {
    sent: 'send', received: 'receive', requestAnswer: 'request-answer', actionCard: 'action-card',
  };
  assert.deepEqual(loadUiSoundPreferences({ choices: savedChoices }).choices, savedChoices);
});

test('voice command cues honor both switches, never overlap, and fence capture through their output tail', () => {
  let now = 0;
  let audible: Float32Array | undefined;
  const heard: Float32Array[] = [];
  let finish: () => void;
  const destination = {};
  const audio = {
    state: 'running', sampleRate: 48_000, baseLatency: 0.01, outputLatency: 0.02, destination,
    createBuffer(_channels: number, length: number) {
      const samples = new Float32Array(length);
      return { getChannelData: () => samples };
    },
    createBufferSource() {
      return {
        buffer: undefined as ReturnType<typeof audio.createBuffer> | undefined,
        onended: null as (() => void) | null,
        connect(node: unknown) { assert.equal(node, destination); },
        disconnect() {},
        start() {
          assert.equal(audible, undefined, 'only one command cue can sound at once');
          audible = this.buffer!.getChannelData();
          heard.push(audible);
          finish = () => { audible = undefined; this.onended?.(); };
        },
        stop() { audible = undefined; },
      };
    },
  };
  const player = createVoiceCommandCuePlayer(() => audio as unknown as AudioContext, () => now);
  const defaults = loadUiSoundPreferences(undefined);
  player.play('mute', { ...defaults, enabled: false });
  player.play('hangup', { ...defaults, voiceCommandEnabled: false });
  assert.equal(heard.length, 0);
  assert.equal(player.capturingCue(), false);

  for (const command of ['mute', 'unmute', 'hangup'] as const) {
    player.play(command, defaults);
    assert.equal(player.capturingCue(), true);
  }
  assert.equal(heard.length, 3);
  // Count upward crossings over the first/second note to verify their
  // pitch direction from the actual samples rather than the tone table.
  const crossings = (samples: Float32Array, start: number, end: number) =>
    samples.subarray(start, end).reduce((count, sample, i, note) => count + Number(sample > 0 && note[i - 1] <= 0), 0);
  const [fall, rise, end] = heard.map(samples => [
    crossings(samples, 0, 3072), crossings(samples, 4128, 7200),
  ]);
  assert.ok(fall[0] > fall[1] && rise[0] < rise[1]);
  assert.equal(end[0], end[1]);
  assert.ok(end[0] < fall[1]);
  assert.ok(heard.every(samples => samples.length / audio.sampleRate <= 0.4));

  finish!();
  now = 125;
  assert.equal(player.capturingCue(), true, 'include playback latency and buffered capture');
  now = 127;
  assert.equal(player.capturingCue(), false);
});

test('one sound per message or card, one per burst, and no delayed catch-up', () => {
  let now = 0;
  const heard: string[] = [];
  const player = createUiSoundPlayer(async (sound) => { heard.push(sound); return undefined; }, () => now);
  const prefs = loadUiSoundPreferences({ choices: { sent: 'none', received: 'send' } });
  player.cue({ event: 'requestAnswer', id: 'question-1' }, prefs);
  player.cue({ event: 'received', id: 'message-1' }, prefs);
  player.cue({ event: 'sent', id: 'sent:1' }, prefs);
  now = 500;
  player.cue({ event: 'requestAnswer', id: 'question-1' }, prefs);
  player.cue({ event: 'received', id: 'message-1' }, prefs);
  player.cue({ event: 'received', id: 'message-2' }, prefs);
  assert.deepEqual(heard, ['request-answer', 'send']);
});

test('speech stops an arrival already playing and cancels one still loading', async () => {
  let now = 0;
  let completeLoad: (() => void) | undefined;
  const heard: string[] = [];
  const stopped: string[] = [];
  const player = createUiSoundPlayer(async (sound, isCurrent) => {
    if (sound === 'action-card') await new Promise<void>(done => { completeLoad = done; });
    if (!isCurrent()) return;
    heard.push(sound);
    return () => { stopped.push(sound); };
  }, () => now);
  const prefs = loadUiSoundPreferences({ choices: { sent: 'send', received: 'receive', actionCard: 'action-card' } });
  player.cue({ event: 'received', id: 'message-1' }, prefs);
  await Promise.resolve();
  player.setCallSpeaking(true);
  assert.deepEqual(stopped, ['receive']);

  player.setCallSpeaking(false);
  now = 500;
  player.cue({ event: 'actionCard', id: 'card-1' }, prefs);
  player.setCallSpeaking(true);
  player.cue({ event: 'received', id: 'message-2' }, prefs);
  player.cue({ event: 'sent', id: 'sent:1' }, prefs);
  completeLoad?.();
  await Promise.resolve();
  player.setCallSpeaking(false);
  player.cue({ event: 'received', id: 'message-2' }, prefs);
  assert.deepEqual(heard, ['receive', 'send']);
});

test('live chat and attention events agree on stable identities for a question and an attached card', async () => {
  const { uiSoundArrivals } = await import('../src/ui/services/uiSounds/arrivals.ts');
  const message = { type: 'chat_event', event: 'message_created', created: true, direction: 'agent_to_user', message_id: 'msg_1' };
  assert.deepEqual(uiSoundArrivals(message), [{ event: 'received', id: 'message:msg_1' }]);
  const question = uiSoundArrivals({ ...message, event: 'chat_updated', sound_kind: 'request_answer' });
  assert.deepEqual(question, [{ event: 'requestAnswer', id: 'message:msg_1' }]);
  const attachedCard = uiSoundArrivals({ ...message, card_ids: ['crd_a'] });
  assert.deepEqual(attachedCard, [{ event: 'actionCard', id: 'card:crd_a' }]);
  assert.deepEqual(uiSoundArrivals({ type: 'attention_changed', cards: [
    { card_id: 'crd_task_a', kind: 'task', created: true, sound_kind: 'request_answer', message_id: 'msg_1' },
    { card_id: 'crd_a', kind: 'approval', created: true, sound_kind: 'other' },
    { card_id: 'crd_task_b', kind: 'task', created: true, sound_kind: 'other', request_id: 'request_a' },
    { card_id: 'crd_edited', kind: 'approval', sound_kind: 'other' },
  ] }), [...question, ...attachedCard, { event: 'actionCard', id: 'card:crd_task_b:request_a' }]);
  assert.deepEqual(uiSoundArrivals({ type: 'attention_changed', first_arrival:
      { card_id: 'crd_a', kind: 'approval', created: true, sound_kind: 'other' },
  }), attachedCard);
});

test('history, reconnect replay, status, edits, dismissals, and repairs are silent', async () => {
  const { uiSoundArrivals } = await import('../src/ui/services/uiSounds/arrivals.ts');
  const { UserWsStreamTracker } = await import('../src/ui/api/userWsRecovery.ts');
  const event = { type: 'chat_event', event: 'chat_updated', direction: 'agent_to_user',
    created: true, message_id: 'msg_1', stream_epoch: 'epoch', stream_seq: 10 };
  const tracker = new UserWsStreamTracker();
  tracker.onReady({ stream_epoch: 'epoch', stream_seq: 9 });
  assert.equal(tracker.onEvent(event).deliver, true);
  assert.deepEqual(uiSoundArrivals(event), [{ event: 'received', id: 'message:msg_1' }]);
  tracker.onReady({ stream_epoch: 'epoch', stream_seq: 12 });
  assert.equal(tracker.onEvent(event).deliver, false, 'pre-ready duplicate is rejected on reconnect');
  for (const payload of [
    { messages: [event] },
    { type: 'catalog_replay', events: [event] },
    { ...event, created: undefined },
    { ...event, event: 'messages_read' },
    { ...event, message_type: 'system' },
    { ...event, direction: 'user_to_agent' },
    { type: 'card_updated', card_id: 'crd_a' },
    { type: 'card_discarded', card_id: 'crd_a' },
    { type: 'attention_changed', cards: [{ card_id: 'crd_a', kind: 'task' }] },
  ]) assert.deepEqual(uiSoundArrivals(payload), []);
});
