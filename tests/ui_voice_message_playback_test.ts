import './helpers/vaultEndpointHarness.ts';
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../src/ui/api/heimdallApi.ts';
import { invalidateVoiceCallProfile } from '../src/ui/api/endpoints/voiceCall.ts';
import ChatMessageList from '../src/ui/components/chat/ChatMessageList.tsx';
import { CallProvider } from '../src/ui/components/voice/CallProvider.tsx';
import { EMPTY_CALL } from '../src/ui/services/voice/CallManager.ts';
import { PaneVisibilityProvider } from '../src/ui/components/workbench/paneVisibility.tsx';
import vault from '../src/ui/store/vaultSlice.ts';

const message = (key: string, isUser = false, messageType = 'text') => ({
  key, messageId: key, body: key + ' body', isUser, messageType, createdUnixMs: 0, deliveredUnixMs: 0,
  readUnixMs: 0, deliveryFailedUnixMs: 0, deliveryError: '', sending: false, authorLabel: 'Fixture',
});
const messages = [message('one'), message('two'), message('user', true), message('tool', false, 'tool_activity')];

test('message read-aloud follows the profile and owns one cancellable audio route across chats', async t => {
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.test/', pretendToBeVisual: true });
  const contexts: AudioFixture[] = [];
  class AudioFixture {
    currentTime = 0;
    started = 0;
    stopped = 0;
    closed = 0;
    buffers: Float32Array[] = [];
    starts: number[] = [];
    constructor() { contexts.push(this); }
    createGain() { return { connect() {}, disconnect() {} }; }
    createAnalyser() { return { connect() {}, disconnect() {} }; }
    createBuffer(_channels: number, samples: number, rate: number) {
      const duration = samples / rate;
      assert.ok(duration <= 14, 'the browser queue cannot accept a larger audio piece');
      const channel = new Float32Array(samples);
      this.buffers.push(channel);
      return { duration, getChannelData: () => channel };
    }
    createBufferSource() {
      return { connect() {}, disconnect() {}, start: (at: number) => { this.started++; this.starts.push(at); }, stop: () => this.stopped++ };
    }
    async resume() {}
    async close() { this.closed++; }
  }
  let profile = { enabled: true, tts_provider_id: '' };
  const requests: Array<{
    body: { provider_id: string; text: string; offset: number };
    signal: AbortSignal;
    reply: (next?: number, audio?: string) => void;
    fail: (message: string) => void;
  }> = [];
  const json = (data: unknown) => new Response(JSON.stringify({ data }));
  const fetch = async (input: string, init?: RequestInit) => {
    if (input.endsWith('/voice/profile')) return json(profile);
    assert.ok(input.endsWith('/voice/playback'), input);
    assert.equal(init?.method, 'POST');
    return await new Promise<Response>(resolve => requests.push({
      body: JSON.parse(String(init?.body)), signal: init!.signal!,
      // Intentionally deliver even after abort. The UI also has to fence late responses.
      reply: (next = 0, audio = 'AAE=') => resolve(json({ audio_b64: audio, next_offset: next })),
      fail: message => resolve(new Response(JSON.stringify({ error: { message } }), { status: 409 })),
    }));
  };
  const globals = {
    fetch, window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true, AudioContext: AudioFixture,
    ResizeObserver: class { observe() {} disconnect() {} },
    requestAnimationFrame: () => 1, cancelAnimationFrame: () => {},
  };
  const previous = Object.fromEntries(Object.keys(globals).map(key => [key, (globalThis as any)[key]]));
  Object.assign(globalThis, globals);
  dom.window.HTMLElement.prototype.scrollTo = () => {};
  const store = configureStore({
    reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer, vault, chat: (state = { session: {} }) => state },
    middleware: get => get().concat(heimdallApi.middleware),
    enhancers: get => get({ autoBatch: false }),
  });
  const root = createRoot(dom.window.document.getElementById('root')!);
  let mounted = true;
  let call = EMPTY_CALL;
  const changes = new Set<() => void>();
  const manager = {
    snapshot: () => call, subscribe: (fn: () => void) => { changes.add(fn); return () => changes.delete(fn); },
    observe() {}, setForeground() {}, destroy() {},
  };
  const h = React.createElement;
  const render = async (conversationKey = 'first', visible = true) => act(async () => {
    root.render(h(Provider, { store, children: h(CallProvider, { manager: manager as any, children:
      h(PaneVisibilityProvider, { visible, children: h(ChatMessageList, { conversationKey, messages, debugPrefix: 'fixture' }) }),
    }) }));
  });
  const button = (id: string) => dom.window.document.querySelector<HTMLButtonElement>(`[data-debug-id="fixture-message-play-${id}"]`);
  const click = (id: string) => act(async () => { button(id)!.click(); });
  const save = (value: typeof profile) => act(async () => {
    profile = value;
    store.dispatch(invalidateVoiceCallProfile());
  });
  try {
    await render();
    assert.equal(button('one'), null);
    await save({ enabled: false, tts_provider_id: 'vp_fixture' });
    assert.equal(button('one'), null);
    await save({ enabled: true, tts_provider_id: 'vp_fixture' });
    assert.equal(button('one')?.getAttribute('aria-label'), 'Read message aloud');
    const copy = dom.window.document.querySelector('[data-debug-id="fixture-message-copy-btn-one"]')!;
    assert.equal(copy.nextElementSibling, button('one'));
    assert.ok(button('one')?.parentElement?.classList.contains('mr-auto'));
    assert.equal(button('one')?.className, copy.className.trim());
    assert.equal(button('one')?.querySelector('path')?.getAttribute('fill'), 'none');
    assert.ok(button('one')?.classList.contains('h-11'));
    assert.ok(button('one')?.classList.contains('md:h-8'));
    assert.equal(button('one')?.tabIndex, 0);
    assert.equal(button('user'), null);
    assert.equal(button('tool'), null);

    await click('one');
    assert.equal(button('one')?.getAttribute('aria-label'), 'Stop reading message');
    assert.equal(button('one')?.querySelector('rect')?.getAttribute('fill'), 'none');
    assert.deepEqual(requests[0].body, { provider_id: 'vp_fixture', text: 'one body', offset: 0 });
    await act(async () => requests[0].reply(6));
    assert.equal(contexts[0].started, 1);
    assert.equal(requests[1].body.offset, 6);
    await click('two');
    assert.ok(requests[1].signal.aborted);
    assert.equal(contexts[0].stopped, 1);
    assert.equal(contexts[0].closed, 1);
    await act(async () => requests[1].reply());
    assert.equal(contexts[0].started, 1);

    await click('two');
    assert.ok(requests[2].signal.aborted);
    assert.equal(contexts[1].closed, 1);
    await act(async () => requests[2].reply());
    assert.equal(contexts[1].started, 0);

    await click('one');
    await render('other');
    assert.ok(requests[3].signal.aborted, 'same mounted list navigating to a new conversation');
    await click('one');
    await render('other', false);
    assert.ok(requests[4].signal.aborted, 'hidden pane remains mounted');
    assert.equal(button('one'), null);
    await render('other');
    await click('one');
    await act(async () => {
      call = { ...EMPTY_CALL, active: {} } as typeof call;
      changes.forEach(fn => fn());
    });
    assert.ok(requests[5].signal.aborted, 'starting a call stops playback');
    assert.equal(button('one'), null);
    await act(async () => { call = EMPTY_CALL; changes.forEach(fn => fn()); });
    t.mock.timers.enable({ apis: ['setTimeout'] });
    try {
      await click('one');
      const audio = contexts.at(-1)!;
      const longPcm = Buffer.alloc(23 * 24_000 * 2);
      const sample = (index: number) => (index % 32749) - 16374;
      for (let i = 0; i < longPcm.length / 2; i++) longPcm.writeInt16LE(sample(i), 2 * i);
      await act(async () => requests[6].reply(6, longPcm.toString('base64')));
      await act(async () => requests[7].reply());
      const scheduledSamples = () => audio.buffers.reduce((n, buffer) => n + buffer.length, 0);
      const advanceAudioTo = async (seconds: number) => {
        while (audio.currentTime < seconds) {
          await act(async () => { audio.currentTime++; t.mock.timers.tick(1000); });
        }
      };
      // The shared output can split a clip into multiple Web Audio sources.
      // The next synthesized clip must not enter that queue until this one drains.
      assert.ok(scheduledSamples() > 0);
      await advanceAudioTo(22);
      assert.equal(scheduledSamples(), longPcm.length / 2, 'prefetch has not entered the audio queue');
      assert.equal(button('one')?.getAttribute('aria-label'), 'Stop reading message');
      await advanceAudioTo(26);
      assert.equal(scheduledSamples(), longPcm.length / 2 + 1);
      let index = 0;
      for (const [i, buffer] of audio.buffers.entries()) {
        if (i > 0) {
          const priorEnd = audio.starts[i - 1] + audio.buffers[i - 1].length / 24_000;
          assert.ok(audio.starts[i] >= priorEnd - 1e-9, 'scheduled audio sources do not overlap');
        }
        assert.ok(buffer.every(value => {
          const expected = index < longPcm.length / 2 ? sample(index) : 256;
          index++;
          return value === expected / 32768;
        }), 'both clips preserve exact sample order');
      }
      assert.equal(index, longPcm.length / 2 + 1);
      assert.equal(button('one')?.getAttribute('aria-label'), 'Read message aloud');
      assert.equal(audio.closed, 1);
    } finally {
      t.mock.timers.reset();
    }
    await click('one');
    await act(async () => requests.at(-1)!.fail('voice_elevenlabs_provider_error: voice_not_found - Choose another voice.'));
    assert.match(dom.window.document.body.textContent ?? '', /ElevenLabs could not generate speech[.] voice_not_found - Choose another voice[.]/);
    assert.equal(button('one')?.getAttribute('aria-label'), 'Read message aloud');
    await click('one');
    const pending = requests.at(-1)!;
    await act(async () => root.unmount());
    mounted = false;
    assert.ok(pending.signal.aborted, 'unmount stops in-flight playback');
    await act(async () => requests.slice(3).forEach(request => request.reply()));
    assert.equal(contexts.at(-1)?.started, 0, 'unmount prevents the late response from scheduling audio');
    assert.ok(contexts.every(audio => audio.closed === 1));
  } finally {
    if (mounted) await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    dom.window.close();
    Object.assign(globalThis, previous);
  }
});
